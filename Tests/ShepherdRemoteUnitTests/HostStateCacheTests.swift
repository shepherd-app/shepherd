import Foundation
import Testing
import ShepherdCore
@testable import ShepherdRemote
import ShepherdTestKit

/// The last state of each Mac, kept so a launch draws its threads before the Mac answers (`HostStateCache`).
@Suite("Host state cache")
final class HostStateCacheTests {
    /// Each test gets its own scratch root, removed when the test ends. The cache folder inside it is
    /// not created, as a first launch has none.
    private let root: URL

    init() throws { root = try makeScratchDirectory("hsc") }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func folder() -> URL { root.appending(path: "cache", directoryHint: .isDirectory) }

    private func state(_ names: String...) -> ShepherdState {
        let space = Space(name: "acme-web", path: "/Users/dev/acme-web")
        return ShepherdState(spaces: [space], agents: names.map { Agent(name: $0, spaceID: space.id, tabID: TabID()) })
    }

    @Test func aSavedStateComesBackForItsMacAlone() {
        let cache = HostStateCache(directory: folder())
        let one = UUID(), other = UUID()
        let saved = state("Fix checkout", "Plan the migration")
        #expect(cache.save(saved, for: one))
        #expect(cache.load(one) == saved)
        #expect(cache.load(other) == nil)
    }

    @Test func theLatestSaveReplacesTheEarlierOne() {
        let cache = HostStateCache(directory: folder())
        let host = UUID()
        cache.save(state("First"), for: host)
        let latest = state("Second")
        cache.save(latest, for: host)
        #expect(cache.load(host) == latest)
    }

    @Test func forgettingAMacDropsItsState() {
        let cache = HostStateCache(directory: folder())
        let host = UUID()
        cache.save(state("Fix checkout"), for: host)
        cache.forget(host)
        #expect(cache.load(host) == nil)
    }

    @Test func aStatePastTheLimitIsNotKept() {
        let cache = HostStateCache(directory: folder(), limit: 64)
        let host = UUID()
        #expect(!cache.save(state("Fix checkout", "Plan the migration"), for: host))
        #expect(cache.load(host) == nil)
    }

    @Test func anUnreadableOrLaterFileIsNothing() throws {
        let directory = folder()
        let cache = HostStateCache(directory: directory)
        let host = UUID()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appending(path: host.uuidString + ".json"))
        #expect(cache.load(host) == nil)
        let later = Data(#"{"version":99,"state":{}}"#.utf8)
        try later.write(to: directory.appending(path: host.uuidString + ".json"))
        #expect(cache.load(host) == nil)
    }

    @Test func noDirectoryKeepsNothing() {
        let host = UUID()
        #expect(!HostStateCache.none.save(state("Fix checkout"), for: host))
        #expect(HostStateCache.none.load(host) == nil)
    }

    @Test func whatTheLaunchNeedsOfAMacBesidesItsStateComesBackWithIt() throws {
        let cache = HostStateCache(directory: folder())
        let host = UUID()
        let facts = HostFacts(unreachable: RemoteHostFailure(kind: .versionMismatch(hostNewer: true), detail: "host speaks protocol 9"), takesImages: false)
        cache.save(state("Fix checkout"), for: host, facts: facts)
        #expect(cache.facts(host) == facts)
        #expect(cache.facts(UUID()) == HostFacts())
        // A save with no facts says nothing is known, as a Mac that answered and has not shown an agent.
        cache.save(state("Fix checkout"), for: host)
        #expect(cache.facts(host) == HostFacts())
    }

    @Test func aFileFromBeforeFactsWereKeptHasNone() throws {
        let directory = folder()
        let cache = HostStateCache(directory: directory)
        let host = UUID()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let saved = state("Fix checkout")
        let kept = try String(decoding: JSONEncoder().encode(saved), as: UTF8.self)
        try Data(#"{"version":1,"state":\#(kept)}"#.utf8).write(to: directory.appending(path: host.uuidString + ".json"))
        #expect(cache.load(host) == saved)
        #expect(cache.facts(host) == HostFacts())
    }

    @Test func onlyAFailureANewLaunchWouldMeetAgainIsKept() {
        let kept: [RemoteHostFailure.Kind] = [.unreachable, .tokenRefused, .sharedTokenRetired, .versionMismatch(hostNewer: nil), .tokenMissing]
        let dropped: [RemoteHostFailure.Kind] = [.lost, .tokenUnreadable, .other]
        #expect(kept.allSatisfy { RemoteHostFailure(kind: $0, detail: "").persists })
        #expect(dropped.allSatisfy { !RemoteHostFailure(kind: $0, detail: "").persists })
    }
}

/// The composer's + is decided from what the host is known to offer, and does not change once drawn (`ComposerAttachPlan`).
@Suite("Composer attach plan")
struct ComposerAttachPlanTests {
    @Test func aSettledThreadIsWhatItsAgentSays() {
        #expect(ComposerAttachPlan.decide(settled: true, agentTakesImages: true, hostTakesImages: false, offersCommands: false)
                == ComposerAttachPlan(offersImages: true, drawn: true))
        #expect(ComposerAttachPlan.decide(settled: true, agentTakesImages: false, hostTakesImages: true, offersCommands: false)
                == ComposerAttachPlan(offersImages: false, drawn: false))
        // Commands alone keep the + (its menu is Commands).
        #expect(ComposerAttachPlan.decide(settled: true, agentTakesImages: false, hostTakesImages: true, offersCommands: true)
                == ComposerAttachPlan(offersImages: false, drawn: true))
    }

    @Test func beforeTheAgentHasSaidAHostThatTookNoImagesDrawsNoPlus() {
        #expect(ComposerAttachPlan.decide(settled: false, agentTakesImages: false, hostTakesImages: false, offersCommands: false)
                == ComposerAttachPlan(offersImages: false, drawn: false))
    }

    @Test func beforeTheAgentHasSaidAHostThatTookImagesOrNeverSaidDrawsTheOneItWillHave() {
        for known in [true, nil] as [Bool?] {
            #expect(ComposerAttachPlan.decide(settled: false, agentTakesImages: false, hostTakesImages: known, offersCommands: false)
                    == ComposerAttachPlan(offersImages: true, drawn: true))
        }
    }

    @Test func aStartingAgentsFirstFramesDoNotChangeThePlan() {
        // The same inputs a launch with the host remembered gives before and after the agent has started: one answer.
        let before = ComposerAttachPlan.decide(settled: false, agentTakesImages: false, hostTakesImages: true, offersCommands: false)
        let after = ComposerAttachPlan.decide(settled: true, agentTakesImages: true, hostTakesImages: true, offersCommands: false)
        #expect(before == after)
    }

    @Test func aDesignChatIsDecidedByItsOwnThread() {
        #expect(ComposerAttachPlan.decide(settled: false, agentTakesImages: false, hostTakesImages: true, offersCommands: false, decidedByThread: true)
                == ComposerAttachPlan(offersImages: false, drawn: false))
    }
}
