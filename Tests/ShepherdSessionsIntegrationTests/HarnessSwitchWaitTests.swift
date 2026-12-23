import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A harness that cannot continue a turn held part way, as Muse cannot; the stub serves it. It takes Kestrel's place so
/// that no installed runtime is needed.
private struct NoContinuationHarness: AgentHarness {
    let id = AgentEngine.kestrel
    let name = "Kestrel"
    let note = "fixture"
    var continuesInterruptedTurns: Bool { false }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing { ModelListing(models: ["fixture/fixture"], defaultModel: "fixture/fixture") }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        SessionCommand(argv: StubPi.command, env: ["SHEPHERD_AGENT_ID": agent.id.rawValue]) // a start takes up the move's checkpoint by it
    }
}

@Suite("A thread moving to a harness that cannot continue a turn", .integrationTimeLimit)
struct HarnessSwitchWaitTests {
    @Test func theRunFinishesBeforeTheThreadMoves() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: NoContinuationHarness()]
        h.server.setHarnesses(["kestrel": true])
        let pi = try await PiAgent.launch(on: h)
        // The agent's own pane, as the app makes it: the move starts the new harness only into one.
        var tab = try #require(h.server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await h.server.updateTab(tab)
        _ = try await pi.send("slow", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running }

        let result = try await pi.request(.setModel(expectedSessionID: running.piSessionID, generation: running.generation,
                                                    operationID: UUID(), model: "kestrel:fixture/fixture"))
        #expect(result.failureCode == nil, "\(result)")
        let server = h.server, agentID = pi.agent.id, sessionID = running.piSessionID
        let held = try await server.enqueue { server.holdForHarnessSwitch(agentID, piSessionID: sessionID, park: (-1, 0)) }
        #expect(!held, "pi's boundary does not stop the run for this move")
        #expect(server.state.agents.first { $0.id == agentID }?.engine == nil)

        _ = try await pi.send("after the move", from: running)
        let answered = Locked(false)
        try await pi.thread { $0.deliverAtBoundary(expiresAt: Date().timeIntervalSince1970 * 1000 + 10_000) { answered.withValue { $0 = true } } }
        try await eventually("the turn-end boundary to be answered") { answered.current }

        pi.release(1)
        pi.release(2)
        try await eventually("the thread to move once its run ended", timeout: .seconds(60)) {
            let snapshot = (try? await pi.request(.snapshot()))?.snapshotValue
            return snapshot?.messages.contains(where: { $0.entryID.hasPrefix("h:") }) == true
        }
        #expect(server.state.agents.first { $0.id == agentID }?.engine == .kestrel)
        _ = try await pi.snapshot("the queued message on the new harness", timeout: .seconds(60)) { s in
            s.messages.contains { $0.role == "user" && $0.blocks.first?.text == "after the move" }
        }
        #expect(pi.stdin("prompt").compactMap { $0["message"] as? String } == ["slow"], "pi was never handed the queued message")
    }

    /// Kestrel reads a key once, as its engine starts: a saved or removed key starts the provider's threads again, each
    /// once that loses nothing, and the thread says nothing of a move.
    @Test func aReplacedKeyRestartsTheEngineOnceItsRunIsOver() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: NoContinuationHarness()]
        h.server.setHarnesses(["kestrel": true])
        let pi = try await PiAgent.launch(on: h)
        var tab = try #require(h.server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await h.server.updateTab(tab)
        let before = try await pi.ready()
        let moved = try await pi.request(.setModel(expectedSessionID: before.piSessionID, generation: before.generation,
                                                   operationID: UUID(), model: "kestrel:anthropic/fixture"))
        #expect(moved.failureCode == nil, "\(moved)")
        let server = h.server, agentID = pi.agent.id, tabID = pi.agent.tabID, paneID = pi.agent.paneID!
        func engine() -> SessionID? { server.state.tabs.first { $0.id == tabID }?.layout.leaf(withID: paneID)?.sessionID }
        func restarted(from old: SessionID?) async throws -> NativeThreadSnapshot {
            try await eventually("the engine to start again", timeout: .seconds(60)) {
                guard engine() != old else { return false }
                return try await server.enqueue { server.harnessSwitches[agentID] == nil }
            }
            return try await pi.snapshot("the thread on its new engine", timeout: .seconds(60)) { !$0.running }
        }
        let switches = { (s: NativeThreadSnapshot) in s.messages.filter { $0.entryID.hasPrefix("h:") }.count }

        let first = engine()
        await server.kestrelKeyChanged(provider: "deepseek")
        let otherProvider = await server.holdsReplacedKey(agentID)
        #expect(!otherProvider)

        await server.kestrelKeyChanged(provider: "anthropic")
        let idle = try await restarted(from: first)
        #expect(switches(idle) == 1, "only the move to Kestrel")
        let afterIdle = await server.holdsReplacedKey(agentID)
        #expect(!afterIdle)

        let second = engine()
        _ = try await pi.send("slow", from: idle)
        _ = try await pi.snapshot { $0.running }
        await server.kestrelKeyChanged(provider: "anthropic")
        let held = await server.holdsReplacedKey(agentID)
        #expect(held, "its refusals are the old key's")
        let waiting = try await server.enqueue { server.harnessSwitches[agentID] == nil }
        #expect(waiting && engine() == second, "a running thread is left to finish")

        pi.release(1)
        pi.release(2)
        let settled = try await restarted(from: second)
        #expect(switches(settled) == 1)
        let afterRun = await server.holdsReplacedKey(agentID)
        #expect(!afterRun)
    }

    /// The restart begins on the main actor and stops the engine on the server's queue: a message that comes between them
    /// runs on the engine that took it, and the restart follows its turn.
    @Test func aMessageSentAsAKeyRestartBeginsRunsBeforeTheEngineRestarts() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: NoContinuationHarness()]
        h.server.setHarnesses(["kestrel": true])
        let pi = try await PiAgent.launch(on: h)
        var tab = try #require(h.server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await h.server.updateTab(tab)
        let before = try await pi.ready()
        let moved = try await pi.request(.setModel(expectedSessionID: before.piSessionID, generation: before.generation,
                                                   operationID: UUID(), model: "kestrel:anthropic/fixture"))
        #expect(moved.failureCode == nil, "\(moved)")
        let server = h.server, agentID = pi.agent.id, tabID = pi.agent.tabID, paneID = pi.agent.paneID!
        func engine() -> SessionID? { server.state.tabs.first { $0.id == tabID }?.layout.leaf(withID: paneID)?.sessionID }
        let idle = try await pi.snapshot("the thread on Kestrel", timeout: .seconds(60)) { !$0.running }
        try await eventually("the engine free to restart") { try await pi.thread { $0.canRestartEngine } }

        let first = engine(), operation = UUID(), answer = Locked<NativeThreadResult?>(nil)
        let send = NativeThreadRequest.send(expectedSessionID: idle.piSessionID, generation: idle.generation, operationID: operation,
                                            text: "slow", delivery: .followUp)
        let begun = await Self.sendAsTheKeyRestartBegins(send, to: agentID, on: server, answer: answer)
        #expect(begun)

        _ = try await pi.snapshot("the message's turn") { $0.running }
        #expect(engine() == first, "the engine that took the message runs it")
        try await eventually("the send to be answered") { answer.current != nil }
        #expect(answer.current == .accepted(operationID: operation))
        let waiting = await server.holdsReplacedKey(agentID)
        #expect(waiting)

        pi.release(1)
        pi.release(2)
        try await eventually("the engine to start again", timeout: .seconds(60)) {
            guard engine() != first else { return false }
            return try await server.enqueue { server.harnessSwitches[agentID] == nil }
        }
        let settled = try await pi.snapshot("the thread on its new engine", timeout: .seconds(60)) { !$0.running }
        #expect(settled.queue?.items.isEmpty != false)
        let afterRun = await server.holdsReplacedKey(agentID)
        #expect(!afterRun)
    }

    /// Nothing here leaves the main actor, so the restart has begun (what this answers) and its stop waits for the send.
    @MainActor private static func sendAsTheKeyRestartBegins(_ send: NativeThreadRequest, to agentID: AgentID, on server: SessionServer,
                                                             answer: Locked<NativeThreadResult?>) -> Bool {
        server.kestrelKeyChanged(provider: "anthropic")
        return server.queue.sync {
            let begun = server.harnessSwitches[agentID]?.started == true
            server.rpcThread(forAgent: agentID)?.handle(send, completion: { @Sendable result in answer.withValue { $0 = result } })
            return begun
        }
    }
}
