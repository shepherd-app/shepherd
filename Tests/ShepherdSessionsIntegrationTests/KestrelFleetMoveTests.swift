import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// A Kestrel thread moves to another Mac (`fleet.move.harness.v1`) between two real scratch hosts, each with its own Kestrel home:
/// its conversation goes packed (`KestrelSessionFile.pack`), the other Mac's Kestrel makes it its own for the worktree there, and the
/// thread goes on running on Kestrel with all of it.
@Suite("Fleet move of a Kestrel thread", .mainActorExclusive, .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
@MainActor
struct KestrelFleetMoveTests {
    typealias Mac = FleetDispatchTests.Mac

    /// A Kestrel thread of `mac` in a worktree, started and bound as opening it does.
    private func thread(on mac: Mac, engine: KestrelEngine) async throws -> (KestrelThread, URL) {
        let path = try GitWorktree.add(repo: mac.folder.path, branch: FleetMoveTests.branch, from: "HEAD")
        let id = AgentID()
        let pane = LeafPane(cwd: path, agentID: id)
        let tab = ShepherdCore.Tab(spaceID: mac.space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: "Speed up checkout CI", spaceID: mac.space.id, tabID: tab.id, paneID: pane.id, status: .idle, nameIsFinal: true,
                          worktreeBranch: FleetMoveTests.branch, worktreeBase: "origin/main", worktreePath: path)
        agent.engine = .kestrel
        agent.model = "fixture/fixture"
        try await mac.server.addAgent(agent, withTab: tab)
        _ = try #require(try await mac.server.respawnAgent(AgentSpawn(agent: agent, cwd: path, settings: AgentLaunchSettings())))
        return (try await bound(id, on: mac), URL(fileURLWithPath: path))
    }

    /// `id`'s thread on `mac` once its Kestrel is bound to its pane.
    private func bound(_ id: AgentID, on mac: Mac) async throws -> KestrelThread {
        func session() -> SessionID? {
            guard let agent = mac.server.state.agents.first(where: { $0.id == id }),
                  let tab = mac.server.state.tabs.first(where: { $0.id == agent.tabID }) else { return nil }
            return agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.sessionID }
        }
        try await eventuallyOnMain("the thread's Kestrel bound") { session() != nil }
        let agent = try #require(mac.server.state.agents.first { $0.id == id })
        let session = try #require(session())
        return KestrelThread(pi: PiAgent(host: mac.host, agent: agent, sessionID: session, log: mac.host.dir.appendingPathComponent("unused.log")))
    }

    @Test func aKestrelThreadMovesWithItsConversationAndGoesOnOnKestrelThere() async throws {
        // Kestrel on each Mac lists the thread's model and says it sets no reasoning level: a Mac whose Kestrel didn't list it would
        // refuse the thread before it took it, and the thread, which named no level, takes none there.
        let kestrel = try await KestrelHost.launch(listedModels: #"{"version":1,"models":[{"provider":"fixture","id":"fixture","images":true,"reasoning":false}]}"#)
        defer { kestrel.stop() }
        let (a, b, _) = try await FleetMoveTests.pair()
        defer { a.stop(); b.stop() }
        func engine(of mac: Mac) -> KestrelEngine {
            var engine = kestrel.engine
            engine.home = mac.host.dir.appendingPathComponent("kestrel", isDirectory: true)
            return engine
        }
        // Each Mac runs Kestrel and has it switched on: the Mac that takes the thread checks that before it builds anything.
        for mac in [a, b] {
            mac.server.harnesses[.kestrel] = KestrelHarness(engine(of: mac))
            _ = mac.server.harnessOffer.set(["kestrel": true])
        }

        let (thread, _) = try await thread(on: a, engine: engine(of: a))
        _ = try await thread.send("hello", from: try await thread.ready())
        let before = try await thread.settled("the reply") { @Sendable in $0.messages.last?.blocks.last?.text == "ok" }

        let started = try await FleetMoveTests.move(thread.agent.id, from: a, to: "Mac mini")
        #expect(started.move?.messages == nil || started.move?.messages == 2)
        try await FleetMoveTests.finish(started.id, from: a)

        let moved = try #require(FleetMoveTests.copy(of: thread.agent.id, on: b))
        #expect(moved.engine == .kestrel && moved.model == "fixture/fixture", "it runs on Kestrel there too")
        #expect(FleetMoveTests.copy(of: thread.agent.id, on: a)?.movedTo != nil)
        let there = try #require(moved.worktreePath)
        #expect(KestrelSessionFile.transcriptFile(sessionID: moved.effectivePiSessionID, cwd: there, home: engine(of: b).home) != nil)

        let resumed = try await bound(moved.id, on: b)
        let arrived = try await resumed.settled("the conversation on the Mac mini") { @Sendable in $0.messages.count == 3 && $0.model != nil }
        #expect(Array(arrived.messages.prefix(2).map(\.entryID)) == before.messages.map(\.entryID), "each message keeps its identity")
        #expect(arrived.messages.last?.customType == "shepherd.move", "the divider says where it came from")
        _ = try await resumed.send("hello", from: arrived)
        _ = try await resumed.settled("a turn on the Mac mini") { @Sendable in $0.messages.last?.blocks.last?.text == "ok" && $0.messages.count == 5 }
    }

    /// A Kestrel transcript replaced by bytes with no record after it landed refuses the move back: the installed pair
    /// fails its native proof, the thread stays whole and live where it was, and the Mac it would have returned to
    /// keeps only its tombstone. The session is named by the thread's own id, so the proof must carry without a
    /// separate session id.
    @Test func aTamperedKestrelConversationRefusesTheReturnAndTheSourceKeepsIt() async throws {
        let kestrel = try await KestrelHost.launch(listedModels: #"{"version":1,"models":[{"provider":"fixture","id":"fixture","images":true,"reasoning":false}]}"#)
        defer { kestrel.stop() }
        let (a, b, _) = try await FleetMoveTests.pair()
        defer { a.stop(); b.stop() }
        func engine(of mac: Mac) -> KestrelEngine {
            var engine = kestrel.engine
            engine.home = mac.host.dir.appendingPathComponent("kestrel", isDirectory: true)
            return engine
        }
        for mac in [a, b] {
            mac.server.harnesses[.kestrel] = KestrelHarness(engine(of: mac))
            _ = mac.server.harnessOffer.set(["kestrel": true])
        }

        let (thread, _) = try await thread(on: a, engine: engine(of: a))
        _ = try await thread.send("hello", from: try await thread.ready())
        _ = try await thread.settled("the reply") { @Sendable in $0.messages.last?.blocks.last?.text == "ok" }

        // Control: the thread moves with its conversation, readable where it landed.
        let started = try await FleetMoveTests.move(thread.agent.id, from: a, to: "Mac mini")
        try await FleetMoveTests.finish(started.id, from: a)
        let moved = try #require(FleetMoveTests.copy(of: thread.agent.id, on: b))
        #expect(moved.movedTo == nil, "control: the move landed")
        let there = try #require(moved.worktreePath)
        #expect(moved.effectivePiSessionID == moved.id.rawValue, "control: the session is named by the thread's id")
        let text = KestrelSessionFile.transcriptText(sessionID: moved.effectivePiSessionID, cwd: there, home: engine(of: b).home, origins: nil)
        #expect(text?.contains("hello") == true, "control: the conversation arrived readable")

        // Tamper: the installed transcript replaced by bytes with no record (its first line decodes as no message).
        await b.server.stopPiForMove(moved.id)
        let session = KestrelSessionFile.sessionURL(sessionID: moved.effectivePiSessionID, cwd: there, home: engine(of: b).home)
        let transcript = KestrelSessionFile.transcript(beside: session)
        try Data("replaced bytes with no record at all\n".utf8).write(to: transcript)
        #expect(String(data: try Data(contentsOf: transcript), encoding: .utf8)?.contains("no record") == true)

        let back = try await FleetMoveTests.move(moved.id, from: b, to: "MacBook Pro")
        try await FleetDispatchTests.wait("the return refused") {
            FleetMoveTests.moves(b).contains { $0.id == back.id && $0.state == .failed }
        }
        let ended = try #require(FleetMoveTests.moves(b).first { $0.id == back.id })
        #expect(ended.failure == FleetDispatchCode.snapshotFailed)
        #expect(ended.failureDetail?.contains("incomplete") == true, "the tamper is said as an incomplete conversation")
        #expect(FleetMoveTests.copy(of: thread.agent.id, on: a)?.movedTo != nil, "no live copy where it would have returned")
        let kept = try #require(FleetMoveTests.copy(of: thread.agent.id, on: b))
        #expect(kept.movedTo == nil && kept.engine == .kestrel && kept.model == "fixture/fixture", "the source keeps the live thread")
    }
}
