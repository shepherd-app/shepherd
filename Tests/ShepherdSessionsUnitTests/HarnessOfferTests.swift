import Foundation
import Testing
import os
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("A harness's offered models")
struct HarnessOfferTests {
    private final class Flaky: AgentHarness, @unchecked Sendable {
        let id = AgentEngine.kestrel
        let name = "Kestrel"
        let note = "Experimental"
        var listed: ModelListing?
        var fallback: ModelListing?
        var asks = 0
        var signedOut = true
        var forgotten = 0

        func listingFailed(_ error: any Error) -> Bool { !signedOut }
        func forgetFailedListing() { forgotten += 1 }

        func models() throws -> ModelListing {
            asks += 1
            guard let listed else {
                if let fallback { throw HarnessModelsUnlisted(reason: CocoaError(.fileReadUnknown), offering: fallback) }
                throw CocoaError(.fileReadUnknown)
            }
            return listed
        }

        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: [], env: [:]) }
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

    @Test func aFailureOffersItsStandInsOnlyWithoutAnEarlierList() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky()
        var now = Date(timeIntervalSince1970: 0)
        func ids() -> [String] { offer.models(of: harness, clock: { now }).models }

        harness.fallback = ModelListing(models: ["acme/default"], defaultModel: "acme/default")
        harness.signedOut = false
        #expect(ids() == ["acme/default"])
        #expect(!offer.offer(of: harness, clock: { now }).failed, "a picker with stand-ins has models to show, not a failure page")
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        now += 11
        #expect(ids() == ["acme/large"], "stand-ins are asked about again soon")
        harness.listed = nil
        now += 61
        #expect(ids() == ["acme/large"], "a good list is not replaced by stand-ins")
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

        offer.invalidate(.kestrel)
        harness.listed = nil
        #expect(ids() == [], "an account change still drops the old list")
    }
}
