import Foundation
import Testing
import os
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("A harness's offered models")
struct HarnessOfferTests {
    private final class Flaky: AgentHarness, @unchecked Sendable {
        var id = AgentEngine.kestrel
        let name = "Kestrel"
        let note = "Experimental"
        var listed: ModelListing?
        var asks = 0
        var signedOut = true
        var forgotten = 0
        var retries = false
        var retriesFailedListing: Bool { retries }
        var revised: (@Sendable (ModelListing) -> Void)?

        func models(revised: @escaping @Sendable (ModelListing) -> Void) throws -> ModelListing {
            self.revised = revised
            return try models()
        }

        func listingFailed(_ error: any Error) -> Bool { !signedOut }
        func forgetFailedListing() { forgotten += 1 }

        func models() throws -> ModelListing {
            asks += 1
            guard let listed else { throw CocoaError(.fileReadUnknown) }
            return listed
        }

        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: [], env: [:]) }
    }

    @Test func expiredClaudeRowsLoseEffortUntilConfirmedAgain() async throws {
        let root = try makeScratchDirectory("claude-offer")
        defer { try? FileManager.default.removeItem(at: root) }
        let install = root.appendingPathComponent("harnesses/claude")
        let version = install.appendingPathComponent("versions/1.0.0")
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
        try Data(#"{"active":"1.0.0"}"#.utf8).write(to: install.appendingPathComponent("current.json"))
        let executable = version.appendingPathComponent("claude")
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: root), home: root.appendingPathComponent("pi")))
        let harness = Flaky()
        harness.id = .claude
        harness.signedOut = false
        let id = "anthropic/opus"
        harness.listed = ModelListing(models: [id], defaultModel: id, thinkingLevels: [id: ["high"]])
        let now = Date()
        #expect(offer.models(of: harness, clock: { now }).offeredThinkingLevels(id) == [.high])
        let later = now.addingTimeInterval(61)
        await withCheckedContinuation { told in
            offer.modelsChanged = { told.resume() }
            let pending = offer.offer(of: harness, refreshing: true, clock: { later }).listing
            #expect(pending.models == [id] && pending.launchThinking(.high, model: id) == nil)
        }
        offer.modelsChanged = nil
        #expect(offer.models(of: harness, clock: { later }).offeredThinkingLevels(id) == [.high])
        harness.listed = nil
        let failed = offer.models(of: harness, clock: { later.addingTimeInterval(61) })
        #expect(failed.models == [id] && failed.launchThinking(.high, model: id) == nil)
    }

    @Test func museKeepsModelsButMarksAStaleListForRetry() throws {
        // Muse is downloaded-only: the offer checks the installation before asking even a mock.
        let root = try makeScratchDirectory("muse-offer")
        defer { try? FileManager.default.removeItem(at: root) }
        let install = root.appendingPathComponent("harnesses/muse")
        let helpers = install.appendingPathComponent("versions/1.0.0-R100.1/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try Data(#"{"active":"1.0.0-R100.1"}"#.utf8).write(to: install.appendingPathComponent("current.json"))
        try Data("fixture".utf8).write(to: helpers.appendingPathComponent("muse"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helpers.appendingPathComponent("muse").path)
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: root), home: root.appendingPathComponent("pi")))
        let harness = Flaky()
        harness.id = .muse
        harness.signedOut = false
        harness.listed = ModelListing(models: ["meta/fixture"], defaultModel: nil)
        var now = Date(timeIntervalSince1970: 0)
        let initial = offer.offer(of: harness, clock: { now })
        #expect(!initial.failed && initial.listing.models == ["meta/fixture"])
        now += 61
        harness.listed = nil
        let stale = offer.offer(of: harness, clock: { now })
        #expect(stale.failed && stale.listing.models == ["meta/fixture"])
        offer.retryFailed([harness])
        harness.listed = ModelListing(models: [], defaultModel: nil, museEmptyReason: .loggedOut)
        let confirmed = offer.offer(of: harness, clock: { now })
        #expect(!confirmed.failed && confirmed.listing.models.isEmpty)
        var merged = ModelListing(models: [], defaultModel: nil)
        merged.add(confirmed.listing, of: .muse)
        #expect(merged.forNewThreads.museEmptyReason == .loggedOut)
        now += 61
        harness.listed = nil
        let expired = offer.offer(of: harness, refreshing: true, clock: { now })
        #expect(expired.failed && expired.listing.museEmptyReason == nil)
        offer.retryFailed([harness])
        harness.listed = ModelListing(models: ["meta/saved"], defaultModel: nil, failedHarnesses: ["muse"])
        let discovered = offer.offer(of: harness, clock: { now })
        #expect(discovered.failed && discovered.listing.models == ["meta/saved"])
        offer.retryFailed([harness])
        harness.listed = ModelListing(models: ["meta/current"], defaultModel: nil)
        let recovered = offer.offer(of: harness, clock: { now })
        #expect(!recovered.failed && recovered.listing.models == ["meta/current"])
    }

    @Test func aFailedListingKeepsTheLastOneAndAsksAgainSoon() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky()
        var now = Date(timeIntervalSince1970: 0)
        func ids() -> [String] { offer.models(of: harness, clock: { now }).models }

        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        #expect(ids() == ["acme/large"])
        harness.listed = nil
        now += 61
        #expect(ids() == ["acme/large"], "the last good list stands in")
        now += 5
        #expect(ids() == ["acme/large"] && harness.asks == 2, "the failure isn't asked again at once")
        harness.listed = ModelListing(models: ["acme/small"], defaultModel: "acme/small")
        now += 6
        #expect(ids() == ["acme/small"], "but well within the minute")

        offer.invalidate(.kestrel)
        harness.listed = nil
        #expect(ids() == [], "an account change drops the old list")
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        now += 11
        #expect(ids() == ["acme/large"], "an empty failure is not kept for the minute")
    }

    @Test func aFailureWithNoListToGiveIsSaidAndAskedAgainAtOnceWhenRetried() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky(), now = Date(timeIntervalSince1970: 0)
        func ask() -> (listing: ModelListing, failed: Bool) { offer.offer(of: harness, clock: { now }) }

        #expect(!ask().failed, "signed out is not a failure to load")
        offer.invalidate(.kestrel)
        harness.signedOut = false
        #expect(ask().failed)
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        #expect(ask().failed && harness.asks == 2, "kept for a while")
        offer.retryFailed([harness])
        #expect(harness.forgotten == 1)
        let again = ask()
        #expect(!again.failed && again.listing.models == ["acme/large"] && harness.asks == 3)

        // A list that was read is not asked for again.
        offer.retryFailed([harness])
        #expect(ask().listing.models == ["acme/large"] && harness.asks == 3)
    }

    /// The waits a `HarnessOffer` asked for, run by the test instead of the clock.
    private final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var queued: [(TimeInterval, @Sendable () -> Void)] = []
        private(set) var delays: [TimeInterval] = []
        var pending: Int { lock.withLock { queued.count } }
        func add(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
            lock.withLock { queued.append((delay, work)); delays.append(delay) }
        }
        func elapse() { lock.withLock { queued.isEmpty ? nil : queued.removeFirst() }?.1() }
    }

    private func retryingOffer(_ waits: Waits) -> HarnessOffer {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere), retryDelays: [2, 5],
                                 after: { waits.add($0, $1) })
        _ = offer.set(["kestrel": true])
        return offer
    }

    @Test func aListThatCouldNotBeHadIsAskedForAgainWithoutAnyoneAsking() {
        let waits = Waits(), offer = retryingOffer(waits), harness = Flaky()
        let now = Date(timeIntervalSince1970: 0)
        harness.retries = true
        harness.signedOut = false
        let told = OSAllocatedUnfairLock(initialState: 0)
        offer.modelsChanged = { told.withLock { $0 += 1 } }

        #expect(offer.offer(of: harness, clock: { now }).failed)
        #expect(offer.offer(of: harness, clock: { now }).failed && waits.pending == 1, "one wait at a time")
        waits.elapse()
        #expect(harness.asks == 2 && harness.forgotten == 1 && waits.delays == [2, 5])
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        waits.elapse()
        #expect(told.withLock { $0 } == 1, "whoever holds the failure is told")
        let found = offer.offer(of: harness, clock: { now })
        #expect(!found.failed && found.listing.models == ["acme/large"] && harness.asks == 3 && waits.pending == 0)
    }

    @Test func theAsksOnItsOwnStopAfterAWhileAndStartOverOnAChange() {
        let waits = Waits(), offer = retryingOffer(waits), harness = Flaky()
        let now = Date(timeIntervalSince1970: 0)
        harness.retries = true
        harness.signedOut = false

        _ = offer.offer(of: harness, clock: { now })
        waits.elapse()
        waits.elapse()
        #expect(harness.asks == 3 && waits.pending == 0, "no more than the waits it was given")

        offer.invalidate(.kestrel)
        _ = offer.offer(of: harness, clock: { now })
        #expect(waits.pending == 1, "an account change starts them over")
        offer.invalidate(.kestrel)
        waits.elapse()
        #expect(harness.asks == 4, "a wait from before the change asks nothing")

        _ = offer.offer(of: harness, clock: { now })
        _ = offer.set(["kestrel": false])
        waits.elapse()
        #expect(harness.asks == 5, "a harness turned off is left alone")
    }

    @Test func signedOutAndHarnessesThatDoNotRetryAreNotAskedAgain() {
        let waits = Waits(), offer = retryingOffer(waits), harness = Flaky()
        harness.retries = true
        _ = offer.offer(of: harness)
        #expect(waits.pending == 0, "signed out")
        offer.invalidate(.kestrel)
        harness.retries = false
        harness.signedOut = false
        #expect(offer.offer(of: harness).failed && waits.pending == 0)
    }

    @Test func aNewerListBehindAnAnswerReplacesItAndSaysSo() {
        let waits = Waits(), offer = retryingOffer(waits), harness = Flaky()
        let old = ModelListing(models: ["acme/old"], defaultModel: "acme/old")
        let new = ModelListing(models: ["acme/new"], defaultModel: "acme/new")
        let told = OSAllocatedUnfairLock(initialState: 0)
        offer.modelsChanged = { told.withLock { $0 += 1 } }
        harness.listed = old

        #expect(offer.models(of: harness).models == ["acme/old"])
        harness.revised?(new)
        #expect(offer.models(of: harness).models == ["acme/new"] && harness.asks == 1 && told.withLock { $0 } == 1)
        harness.revised?(new)
        #expect(told.withLock { $0 } == 1, "the same list is no change")

        offer.invalidate(.kestrel)
        harness.listed = ModelListing(models: [], defaultModel: nil)
        #expect(offer.models(of: harness).models.isEmpty)
        let stale = harness.revised
        offer.invalidate(.kestrel)
        stale?(new)
        #expect(offer.models(of: harness).models.isEmpty, "an answer from before an account change is dropped")
    }

    @Test func claudeAndKestrelAsksThatFailAreNotReadAsSignedOut() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let harnesses: [any AgentHarness] = [ClaudeHarness(support: nowhere), KestrelHarness(KestrelEngine(command: ["/nonexistent"], home: nowhere))]
        for harness in harnesses {
            #expect(harness.listingFailed(CocoaError(.fileReadUnknown)) && harness.retriesFailedListing)
        }
    }

    /// A picker never waits for a list the host already has: past its minute the old one is given and the harness asked again.
    @Test func aPickersReadGivesTheLastListAndSaysWhenANewOneDiffers() async {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky()
        var now = Date(timeIntervalSince1970: 0)
        func ids() -> [String] { offer.offer(of: harness, refreshing: true, clock: { [now] in now }).listing.models }

        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        #expect(ids() == ["acme/large"], "the first read has nothing to give, so it asks")
        harness.listed = ModelListing(models: ["acme/small"], defaultModel: "acme/small")
        now += 61
        await withCheckedContinuation { told in
            offer.modelsChanged = { told.resume() }
            #expect(ids() == ["acme/large"], "the old list, at once")
        }
        #expect(ids() == ["acme/small"] && harness.asks == 2)

        // Whoever asks and finds a change says so: a thread's start waits for a current list, and the pickers hold the old one.
        harness.listed = ModelListing(models: ["acme/huge"], defaultModel: "acme/huge")
        now += 61
        let told = OSAllocatedUnfairLock(initialState: 0)
        offer.modelsChanged = { told.withLock { $0 += 1 } }
        let current = offer.models(of: harness, clock: { [now] in now }).models
        #expect(current == ["acme/huge"])
        let notices = told.withLock { $0 }
        #expect(notices == 1)

    }

    /// A sign-in changes a harness's models: a picker has the ones from before it until they are read, and nobody else does.
    @Test func aPickerNeverWaitsForAnAccountChange() async {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky()
        func ids() -> [String] { offer.offer(of: harness, refreshing: true).listing.models }
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        #expect(ids() == ["acme/large"])

        offer.invalidate(.kestrel)
        harness.listed = ModelListing(models: ["acme/next"], defaultModel: "acme/next")
        await withCheckedContinuation { told in
            offer.modelsChanged = { told.resume() }
            #expect(ids() == ["acme/large"], "at once")
        }
        offer.modelsChanged = nil
        #expect(ids() == ["acme/next"])

        offer.invalidate(.kestrel)
        harness.listed = ModelListing(models: [], defaultModel: nil)
        #expect(offer.models(of: harness).models.isEmpty, "a thread's start waits for the current list")
        #expect(ids().isEmpty, "signed out keeps none")
    }

    @Test func piIsAskedBehindItsLastList() async {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let old = ModelListing(models: ["acme/old"], defaultModel: "acme/old"), new = ModelListing(models: ["acme/new"], defaultModel: "acme/new")
        #expect(offer.piListing(current: { false }, ask: { old }) == old, "with nothing to give, it asks")
        let before = offer.invalidations
        await withCheckedContinuation { told in
            offer.modelsChanged = { told.resume() }
            #expect(offer.piListing(current: { false }, ask: { new }) == old)
        }
        offer.modelsChanged = nil
        #expect(offer.invalidations > before, "the fleet's report is made again")
        #expect(offer.piListing(current: { true }, ask: { new }) == new)
    }
}
