import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdRemote

/// Which failures of a `createAgent` leave its outcome to the host's state, and what that state is read to say
/// (`UnansweredCreation`), for the Mac and the phone alike.
@MainActor
@Suite("Unanswered creation")
struct UnansweredCreationTests {
    @Test func onlyALostAnswerLeavesTheOutcomeUnknown() {
        let cases: [(error: RemoteHostClientError, unknown: Bool, ended: Bool)] = [
            (.disconnected, true, true),
            (.system(call: "write", errno: EPIPE), true, true),
            (.timeout, true, false),
            (.outcomeUnknown(message: "?"), true, false),
            (.rejected(code: NativeThreadCode.starting, message: "still starting"), true, false),
            (.rejected(code: "create_failed", message: "no"), false, false),
            (.rejected(code: "not_sent", message: "no"), false, false),
            (.resolveFailed(host: "mac"), false, false),
        ]
        for item in cases {
            #expect(item.error.leavesOutcomeUnknown == item.unknown, "\(item.error)")
            #expect(item.error.endedConnection == item.ended, "\(item.error)")
        }
    }

    private struct Wait: Equatable {
        var there: Bool
        var looks: Int
    }

    /// Runs the wait over `sights`, one per look (the last repeats), with limits of five looks, or three for a thread never seen.
    private func landed(_ sights: [UnansweredCreation.Sight]) async -> Wait {
        var looks = 0
        let there = await UnansweredCreation.landed(
            interval: .seconds(1), absentLimit: .seconds(3), awayLimit: .seconds(5), startingLimit: .seconds(5), pause: { _ in }
        ) {
            looks += 1
            return sights[min(looks, sights.count) - 1]
        }
        return Wait(there: there, looks: looks)
    }

    @Test func theHostsStateDecides() async {
        let away = UnansweredCreation.Sight.away(counts: true)
        #expect(await landed([away, away, .running]) == Wait(there: true, looks: 3))
        #expect(await landed([.starting, .unverified]) == Wait(there: false, looks: 2))
        #expect(await landed([.starting, .running]) == Wait(there: true, looks: 2))
        #expect(await landed([.starting, away, .absent]) == Wait(there: false, looks: 3), "a checkout that fails later removes the thread")
    }

    @Test func aHostThatHasNotAddedTheThreadYetIsGivenTime() async {
        let away = UnansweredCreation.Sight.away(counts: true)
        #expect(await landed([.absent, .absent, .running]) == Wait(there: true, looks: 3))
        #expect(await landed([.absent, .starting, .absent]) == Wait(there: false, looks: 3), "seen, then gone: it failed")
        #expect(await landed([away, .absent]) == Wait(there: false, looks: 4))
    }

    @Test func theWaitIsBounded() async {
        #expect(await landed([.away(counts: true)]) == Wait(there: false, looks: 5))
        #expect(await landed([.hostGone]) == Wait(there: false, looks: 1))
        #expect(await landed([.starting]) == Wait(there: false, looks: 5), "provisional starting never counts as success")
        #expect(await landed([.starting, .hostGone]) == Wait(there: false, looks: 2), "provisional starting without a bound session never counts as success")
        #expect(await landed([.starting, .away(counts: true)]) == Wait(there: false, looks: 6), "losing connection while provisional never counts as success")
    }

    @Test func timeInTheBackgroundIsNotCounted() async {
        var sights = Array(repeating: UnansweredCreation.Sight.away(counts: false), count: 20)
        sights.append(.running)
        #expect(await landed(sights) == Wait(there: true, looks: 21))
    }

    @Test func aThreadIsRunningOnceItsPaneHasASession() throws {
        let proof = CreationProof()
        let space = SpaceID()
        let agent = AgentID()
        var pane = LeafPane(cwd: "/tmp", agentID: agent)
        let request = RemoteRequest.startThread(id: 42, thread: RemoteThreadStart(spaceID: space, agentID: agent))
        try proof.record(request)
        let receipt = Agent.CreationReceipt(caller: "local", digest: try #require(CreationProof.digest(request)), spaceID: space)
        func state(_ record: Agent.CreationReceipt? = receipt) -> ShepherdState {
            let tab = Tab(spaceID: space, order: 0, layout: .leaf(pane))
            var row = Agent(id: agent, name: "a", spaceID: space, tabID: tab.id, paneID: pane.id)
            row.creationReceipt = record
            return ShepherdState(tabs: [tab], agents: [row])
        }
        #expect(UnansweredCreation.Sight(agent, in: ShepherdState(), proof: proof) == .absent)
        #expect(UnansweredCreation.Sight(agent, in: state(), proof: proof) == .starting)
        pane.sessionID = SessionID()
        #expect(UnansweredCreation.Sight(agent, in: state(), proof: proof) == .running)
        #expect(UnansweredCreation.Sight(agent, in: state(nil), proof: proof) == .unverified)
        let decoded = try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(state().agents[0]))
        #expect(decoded.creationReceipt == receipt)
        let retry = CreationProof(existing: decoded)
        try retry.record(request)
        #expect(!retry.awaitsNewRow)
        #expect(throws: RemoteHostClientError.self) { try CreationProof(existing: state(nil).agents[0]).record(request) }
        try proof.record(.startThread(id: 43, thread: RemoteThreadStart(spaceID: space, initialPrompt: "changed", agentID: agent)))
        #expect(UnansweredCreation.Sight(agent, in: state(), proof: proof) == .unverified)
    }

    @Test func oneDraftKeepsOneCreationIdAcrossTaps() {
        var ids = CreationAttemptIDs()
        let host = UUID()
        var creation = NewThreadCreation(spaceID: SpaceID(), cwd: nil, model: nil, thinking: .low,
                                         initialPrompt: "go", worktreeBranch: nil, worktreeBase: nil, worktreeFetchFirst: nil)
        let first = ids.id(for: creation, images: [], host: host)
        let second = ids.id(for: creation, images: [], host: host)
        #expect(first.0 == second.0 && first.1 == 1 && second.1 == 2)
        creation.initialPrompt = "go edited"
        let changed = ids.id(for: creation, images: [], host: host)
        #expect(changed.0 != first.0 && changed.1 == 1)
        let elsewhere = ids.id(for: creation, images: [], host: UUID())
        #expect(elsewhere.0 != changed.0 && elsewhere.1 == 1)
        ids.opened()
        let fresh = ids.id(for: creation, images: [], host: host)
        #expect(fresh.0 != changed.0 && fresh.1 == 1)
    }
}
