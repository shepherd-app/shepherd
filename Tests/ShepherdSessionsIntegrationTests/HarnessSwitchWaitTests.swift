import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A harness that cannot continue a turn held part way, as Muse cannot; the stub serves it. It takes Kestrel's place so
/// that no installed runtime is needed.
private struct NoContinuationHarness: AgentHarness {
    var id = AgentEngine.kestrel
    let name = "Kestrel"
    let note = "fixture"
    var continuesInterruptedTurns: Bool { false }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing { ModelListing(models: ["fixture/fixture"], defaultModel: "fixture/fixture") }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        SessionCommand(argv: StubPi.command, env: ["SHEPHERD_AGENT_ID": agent.id.rawValue]) // a start takes up the move's checkpoint by it
    }
}

/// A harness whose threads have no goals, as Muse's don't.
private struct GoallessHarness: AgentHarness {
    let id = AgentEngine.kestrel
    let name = "Kestrel"
    let note = "fixture"
    var keepsGoals: Bool { false }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing { ModelListing(models: ["fixture/fixture"], defaultModel: "fixture/fixture") }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: StubPi.command, env: [:]) }
}

/// Claude Code's own launch environment and answers, served by the stub in Kestrel's place.
private struct ClaudeLikeHarness: AgentHarness {
    let claude: ClaudeHarness
    let id = AgentEngine.kestrel
    let name = "Kestrel"
    let note = "fixture"
    var continuesInterruptedTurns: Bool { claude.continuesInterruptedTurns }
    var keepsGoals: Bool { claude.keepsGoals }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing { ModelListing(models: ["anthropic/sonnet"], defaultModel: "anthropic/sonnet") }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        let launched = try claude.command(for: agent, cwd: cwd, launch: launch, executable: URL(fileURLWithPath: "/nonexistent/claude"), environment: [:])
        return SessionCommand(argv: StubPi.command, env: launched.env)
    }
}

@Suite("A thread moving to a harness that cannot continue a turn", .integrationTimeLimit)
struct HarnessSwitchWaitTests {
    /// As Codex too, which cannot continue a turn either.
    @Test(arguments: [AgentEngine.kestrel, .codex])
    func theRunFinishesBeforeTheThreadMoves(engine: AgentEngine) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [engine: NoContinuationHarness(id: engine)]
        // Codex is offered only with a codex found; the stand-in never runs it.
        h.server.harnessOffer.codex = CodexDiscovery(found: .ready(version: "0.154.0", binary: URL(fileURLWithPath: "/fixture/codex")))
        h.server.setHarnesses([engine.rawValue: true])
        let pi = try await PiAgent.launch(on: h)
        // The agent's own pane, as the app makes it: the move starts the new harness only into one.
        var tab = try #require(h.server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await h.server.updateTab(tab)
        _ = try await pi.send("slow", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running }

        let result = try await pi.request(.setModel(expectedSessionID: running.piSessionID, generation: running.generation,
                                                    operationID: UUID(), model: "\(engine.rawValue):fixture/fixture"))
        #expect(result.failureCode == nil, "\(result)")
        let server = h.server, agentID = pi.agent.id, sessionID = running.piSessionID
        let held = try await server.enqueue { server.holdForHarnessSwitch(agentID, piSessionID: sessionID, park: (-1, 0)) }
        #expect(!held, "pi's boundary does not stop the run for this move")
        #expect(server.state.agents.first { $0.id == agentID }?.engine == nil)
        let said = try await pi.snapshot("the thread to say the move waits for the turn") { $0.movesTo != nil }
        #expect(said.running)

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
        #expect(server.state.agents.first { $0.id == agentID }?.engine == engine)
        #expect((try await pi.request(.snapshot())).snapshotValue?.movesTo == nil, "the line goes once the thread has moved")
        _ = try await pi.snapshot("the queued message on the new harness", timeout: .seconds(60)) { s in
            s.messages.contains { $0.role == "user" && $0.blocks.first?.text == "after the move" }
        }
        #expect(pi.stdin("prompt").compactMap { $0["message"] as? String } == ["slow"], "pi was never handed the queued message")
    }

    /// The wait for an engine is over at once here, so the harness gone back to is one still coming up.
    @Test func aFailedMoveWhoseThreadIsSlowToComeBackStillSaysWhyAndResumesItsGoal() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let file = h.dir.appendingPathComponent("goal.json"), log = h.dir.appendingPathComponent("stdin.log")
        var goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .working)
        try JSONEncoder().encode(goal).write(to: file)
        goal.state = .paused
        let paused = try JSONEncoder().encode(goal)
        let kestrel = StubbedHarness(id: .kestrel, environment: ["STUB_PI_GOAL_FILE": file.path, "STUB_PI_LOG": log.path,
                                                                 "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        // Made once the thread's engine is stopped: the move left the goal paused.
        h.server.harnesses = [.kestrel: kestrel, .claude: StubbedHarness(id: .claude, starting: { try? paused.write(to: file, options: .atomic) })]
        try RefusedStartTests.install(.claude, in: h.server.pi.home.deletingLastPathComponent())
        h.server.setHarnesses(["kestrel": true, "claude": true])
        h.server.setGoalsEnabled(true)
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let id = AgentID()
        let pane = LeafPane(cwd: h.dir.path, agentID: id)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: "Goal", spaceID: space.id, tabID: tab.id, paneID: pane.id, model: "fixture/fixture")
        agent.engine = .kestrel
        try await h.server.addAgent(agent, withTab: tab)
        let info = try #require(try await h.server.respawnAgent(AgentSpawn(agent: agent, cwd: "", settings: AgentLaunchSettings())))
        let thread = PiAgent(host: h, agent: agent, sessionID: info.id, log: log)
        let ready = try await thread.snapshot("the goal") { $0.goal?.state == .working }
        let server = h.server
        try await server.enqueue { server.handOffStartLimit = .zero }

        _ = try await thread.request(.setModel(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                               operationID: UUID(), model: "claude:fixture/fixture"))
        try await eventually("the thread to say why", timeout: .seconds(20)) {
            let snapshot = (try? await thread.request(.snapshot()))?.snapshotValue
            return ((snapshot?.messages ?? []) + (snapshot?.provisional ?? []))
                .contains { $0.blocks.first?.text.contains("Couldn't switch this thread to") == true }
        }
        #expect(server.state.agents.first { $0.id == id }?.engine == .kestrel)
        try await eventually("the goal to be resumed", timeout: .seconds(20)) {
            thread.stdin("prompt").contains {
                let text = $0["message"] as? String ?? ""
                return text.hasPrefix("/shepherd-goal ") && text.contains("\"resume\"")
            }
        }
    }

    @Test func aThreadWithAWorkingGoalIsNotMovedToAHarnessWithoutGoals() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: GoallessHarness()]
        h.server.setHarnesses(["kestrel": true])
        h.server.setGoalsEnabled(true)
        let file = h.dir.appendingPathComponent("goal.json")
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .working)
        try JSONEncoder().encode(goal).write(to: file)
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_GOAL_FILE": file.path, "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        let ready = try await pi.snapshot("the goal") { $0.goal == goal }

        let result = try await pi.request(.setModel(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                                    operationID: UUID(), model: "kestrel:fixture/fixture"))
        #expect(result.failureCode == "harness_refused", "\(result)")
        let server = h.server, agentID = pi.agent.id
        #expect(try await server.enqueue { server.harnessSwitches[agentID] == nil })
        #expect(server.state.agents.first { $0.id == agentID }?.engine == nil)
        #expect(try await pi.request(.snapshot()).snapshotValue?.goal == goal)
    }

    /// A working goal would keep the run going for up to a day, so it steps aside for the move, and carries on when it's called off.
    @Test func aWorkingGoalLetsTheRunEndForTheMove() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: NoContinuationHarness()]
        h.server.setHarnesses(["kestrel": true])
        h.server.setGoalsEnabled(true)
        let file = h.dir.appendingPathComponent("goal.json")
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .working)
        try JSONEncoder().encode(goal).write(to: file)
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_GOAL_FILE": file.path, "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        var tab = try #require(h.server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await h.server.updateTab(tab)
        let server = h.server, agentID = pi.agent.id
        func yields() -> [String] {
            pi.stdin("prompt").compactMap { row in
                let text = row["message"] as? String ?? ""
                return ["yield", "unyield"].first { text.hasPrefix("/shepherd-goal ") && text.contains("\"\($0)\"") }
            }
        }
        func pick(_ model: String, from s: NativeThreadSnapshot) async throws {
            let result = try await pi.request(.setModel(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID(), model: model))
            #expect(result.failureCode == nil, "\(result)")
        }
        _ = try await pi.snapshot("the goal") { $0.goal == goal }
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        let running = try await pi.snapshot("the running tool") { s in
            s.running && s.provisional.contains { $0.toolCallID == "call_q1" && $0.status == "running" }
        }

        try await pick("kestrel:fixture/fixture", from: running)
        try await eventually("the goal to step aside") { yields() == ["yield"] }
        #expect(try await pi.thread { $0.goalYieldGeneration != nil }, "an empty queue doesn't end it")
        try await pick(try #require(running.model), from: running)
        try await eventually("the goal to carry on here") { yields() == ["yield", "unyield"] }
        #expect(server.state.agents.first { $0.id == agentID }?.engine == nil)

        try await pick("kestrel:fixture/fixture", from: running)
        try await eventually("the goal to step aside again") { yields() == ["yield", "unyield", "yield"] }
        pi.finishTool(1)
        try await eventually("the thread to move once its run ended", timeout: .seconds(60)) {
            server.state.agents.first { $0.id == agentID }?.engine == .kestrel
        }
        #expect(yields() == ["yield", "unyield", "yield"], "nothing woke the goal before the move")
    }

    /// A goal that waits on a question when the move is picked works again once it's answered, in the run the move waits for.
    @Test func aGoalAnsweredWhileAMoveWaitsStepsAside() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: NoContinuationHarness()]
        h.server.setHarnesses(["kestrel": true])
        h.server.setGoalsEnabled(true)
        let file = h.dir.appendingPathComponent("goal.json")
        var goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .needsYou, reason: "waiting for your answer")
        try JSONEncoder().encode(goal).write(to: file, options: .atomic)
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_GOAL_FILE": file.path, "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        var tab = try #require(h.server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await h.server.updateTab(tab)
        let server = h.server, agentID = pi.agent.id
        func yields() -> Int {
            pi.stdin("prompt").filter { ($0["message"] as? String)?.contains("\"yield\"") == true }.count
        }
        _ = try await pi.snapshot("the goal") { $0.goal?.state == .needsYou }
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        let running = try await pi.snapshot("the running tool") { s in
            s.running && s.provisional.contains { $0.toolCallID == "call_q1" && $0.status == "running" }
        }
        let picked = try await pi.request(.setModel(expectedSessionID: running.piSessionID, generation: running.generation,
                                                    operationID: UUID(), model: "kestrel:fixture/fixture"))
        #expect(picked.failureCode == nil, "\(picked)")
        #expect(yields() == 0, "a goal at rest holds nothing up")

        goal.state = .working
        goal.reason = nil
        try JSONEncoder().encode(goal).write(to: file, options: .atomic)
        try await eventually("the answered goal to step aside") { yields() == 1 }
        pi.finishTool(1)
        try await eventually("the thread to move once its run ended", timeout: .seconds(60)) {
            server.state.agents.first { $0.id == agentID }?.engine == .kestrel
        }
    }

    /// The host runs a Claude Code thread's goal, so a working one goes on after a move there and after one back.
    @Test func aWorkingGoalGoesOnAfterAMoveToClaudeCodeAndBack() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let server = h.server
        server.harnesses = [.kestrel: ClaudeLikeHarness(claude: ClaudeHarness(support: h.dir))]
        server.setHarnesses(["kestrel": true])
        server.setGoalsEnabled(true)
        await MainActor.run {
            server.harnessSwitchHosting = ThreadHosting(defaults: {
                ThreadHosting.Defaults(model: nil, thinking: .off, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
            }, launch: {
                var settings = AgentLaunchSettings()
                settings.goals = true
                return settings
            }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        }
        let file = h.dir.appendingPathComponent("goal.json")
        var goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .working,
                              deadline: (Date().timeIntervalSince1970 * 1000).rounded() + 3_600_000)
        try JSONEncoder().encode(goal).write(to: file, options: .atomic)
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_GOAL_FILE": file.path, "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        var tab = try #require(server.state.tabs.first { $0.id == pi.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(pi.agent.paneID!) { $0.agentID = pi.agent.id }
        try await server.updateTab(tab)
        let thread = KestrelThread(pi: pi), agentID = pi.agent.id
        _ = try await pi.ready()
        let onPi = try await pi.snapshot("the goal") { $0.goal == goal }
        // pi's goal extension keeps it in pi's session, which the stub doesn't write.
        let sessionID = try #require(server.state.agents.first { $0.id == agentID }).effectivePiSessionID
        let cwd = h.dir.path, root = server.pi.sessionsRoot
        try HarnessHistory.appendGoal(goal, sessionID: sessionID, cwd: cwd, sessionsRoot: root)

        #expect(try await HandOff.pick("kestrel:anthropic/sonnet", thread, onPi).failureCode == nil)
        let moved = try await HandOff.snapshot(thread, "the goal working on Claude Code") {
            $0.messages.contains(where: HandOff.isSwitch) && $0.goal?.state == .working
        }
        #expect(server.state.agents.first { $0.id == agentID }?.engine == .kestrel)
        #expect(moved.goal?.id == goal.id && moved.goal?.text == goal.text && moved.goal?.deadline == goal.deadline)

        // The next pi shows the goal as its session has it, and starts a run when it is resumed.
        goal.state = .paused
        try JSONEncoder().encode(goal).write(to: file, options: .atomic)
        try JSONSerialization.data(withJSONObject: ["goalFile": file.path]).write(to: h.dir.appendingPathComponent("stub-pi-startup.json"))
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("goal-resume-run").path, contents: nil)
        #expect(try await HandOff.pick("pi:stub/model-a", thread, moved).failureCode == nil)
        let back = try await HandOff.snapshot(thread, "the goal working back on pi") {
            $0.messages.filter(HandOff.isSwitch).count == 2 && $0.goal?.state == .working
        }
        #expect(server.state.agents.first { $0.id == agentID }?.engine == nil)
        #expect(back.goal?.id == goal.id)
        let session = try #require(PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root))
        let kept = try #require(HarnessHistory.goal(piSession: Data(contentsOf: session)))
        #expect(kept.id == goal.id && kept.state == .paused && kept.deadline == goal.deadline)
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
