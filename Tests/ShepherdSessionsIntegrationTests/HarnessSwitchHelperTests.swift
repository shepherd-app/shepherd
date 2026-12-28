import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A harness the stub serves, in the place of one that isn't installed: it takes over a turn, as Kestrel does.
struct StubbedHarness: AgentHarness {
    let id: AgentEngine
    let name = "Stubbed"
    let note = "fixture"
    var environment: [String: String] = [:]
    /// Run as each engine's line is made.
    var starting: @Sendable () -> Void = {}
    /// How often launch discovery asked this harness for its models.
    var probes = Locked(0)
    /// Run on the probe thread on every models read.
    var onRead: (@Sendable () -> Void)?
    /// The seed history the last spawn was given, if any.
    var seedSeen = Locked<URL?>(nil)
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing {
        probes.withValue { $0 += 1 }
        onRead?()
        return ModelListing(models: ["fixture/fixture"], defaultModel: "fixture/fixture")
    }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        starting()
        seedSeen.withValue { $0 = launch.seedHistory }
        return SessionCommand(argv: StubPi.command, env: environment.merging(["SHEPHERD_AGENT_ID": agent.id.rawValue]) { $1 })
    }
}

/// A move picked for an idle thread whose helpers still run: they end with its engine, so it waits for them and for their
/// results. The helpers are rows on the extension socket, as pi's publisher sends them.
@Suite("A thread changing harness behind its helpers", .integrationTimeLimit)
struct HarnessSwitchHelperTests {
    private struct Rig {
        let host: ScratchServer
        let pi: PiAgent
        let helpers: ExtensionClient
        var server: SessionServer { host.server }

        func publish(_ state: String, paused: Bool? = nil, resultPending: Bool = false) throws {
            try helpers.send(.setAgentChildren(agentID: pi.agent.id,
                                               children: [ChildRun(runID: "helper", label: "Helper", state: state, paused: paused)],
                                               resultPending: resultPending))
        }

        /// The thread's engine and whether its move began, nil when none waits.
        func move() async throws -> (engine: AgentEngine?, started: Bool?) {
            let server = server, id = pi.agent.id
            return try await server.enqueue { (server.state.agents.first { $0.id == id }?.engine, server.harnessSwitches[id]?.started) }
        }

        func pickOtherHarness(from s: NativeThreadSnapshot, operationID: UUID = UUID()) async throws -> NativeThreadResult {
            try await pi.request(.setModel(expectedSessionID: s.piSessionID, generation: s.generation,
                                           operationID: operationID, model: "kestrel:fixture/fixture"))
        }

        func moved() async throws {
            try await eventually("the thread to move", timeout: .seconds(60)) { try await move().engine == .kestrel }
        }
    }

    private static func rig(helper state: String = "running", paused: Bool? = nil) async throws -> (Rig, NativeThreadSnapshot) {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        h.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        h.server.setHarnesses(["kestrel": true])
        let pi = try await PiAgent.launch(on: h)
        try await pi.bindPane()
        _ = try await pi.ready()
        let rig = Rig(host: h, pi: pi, helpers: try ExtensionClient(path: h.socketPath))
        try rig.publish(state, paused: paused)
        return (rig, try await pi.snapshot("the helper's row") { !$0.running && $0.subagents?.count == 1 })
    }

    @Test func anIdleThreadStaysOnItsEngineUntilItsHelpersResultIsIn() async throws {
        let (rig, idle) = try await Self.rig()
        defer { rig.host.stop() }
        let operation = UUID()
        #expect(try await rig.pickOtherHarness(from: idle, operationID: operation) == .accepted(operationID: operation))
        var move = try await rig.move()
        #expect(move.engine == nil && move.started == false)
        #expect(try await rig.pickOtherHarness(from: idle, operationID: operation) == .accepted(operationID: operation))
        let blocker = try await rig.server.enqueue { rig.server.handoffBlocker }
        #expect(blocker != "moving a thread to another harness")

        try rig.publish("complete", resultPending: true)
        try await eventually("the result's flag") { try await rig.pi.thread { $0.childResultPending } }
        let server = rig.server, agentID = rig.pi.agent.id
        try await server.enqueue { server.harnessTurnSettled(agentID: agentID, thread: server.rpcThread(forAgent: agentID)!) }
        move = try await rig.move()
        #expect(move.started == false, "the result has not reached the thread")

        // The turn the result starts; it moves once that is over.
        _ = try await rig.pi.send("slow", from: idle)
        _ = try await rig.pi.snapshot { $0.running }
        try rig.publish("complete")
        try await eventually("the flag to clear") { try await rig.pi.thread { !$0.childResultPending } }
        #expect(try await rig.move().engine == nil)
        rig.pi.release(1)
        rig.pi.release(2)
        try await rig.moved()
    }

    @Test func aRunIsNotStoppedAtABoundaryWhileAHelpersResultIsDue() async throws {
        let (rig, idle) = try await Self.rig()
        defer { rig.host.stop() }
        #expect(try await rig.pickOtherHarness(from: idle).failureCode == nil)
        _ = try await rig.pi.send("slow", from: idle)
        _ = try await rig.pi.snapshot { $0.running }
        try rig.publish("complete", resultPending: true)
        try await eventually("the result's flag") { try await rig.pi.thread { $0.childResultPending } }

        let server = rig.server, agentID = rig.pi.agent.id, sessionID = idle.piSessionID
        let early = try await server.enqueue { server.holdForHarnessSwitch(agentID, piSessionID: sessionID, park: (-1, 0)) }
        #expect(!early, "pi's boundary would stop the run before it takes the result")
        try await server.enqueue { server.harnessBoundaryHeld(agentID: agentID, thread: server.rpcThread(forAgent: agentID)!) }
        let waiting = try await rig.move()
        #expect(waiting.engine == nil && waiting.started == false)

        try rig.publish("complete")
        try await eventually("the flag to clear") { try await rig.pi.thread { !$0.childResultPending } }
        let held = try await server.enqueue { server.holdForHarnessSwitch(agentID, piSessionID: sessionID, park: (-1, 0)) }
        #expect(held)
        try await rig.moved()
    }

    @Test func aHelperThatEndsWithNoResultDueLetsTheIdleThreadMove() async throws {
        let (rig, idle) = try await Self.rig()
        defer { rig.host.stop() }
        #expect(try await rig.pickOtherHarness(from: idle).failureCode == nil)
        #expect(try await rig.move().engine == nil)
        try rig.publish("complete")
        try await rig.moved()
    }

    @Test func pickingTheCurrentModelCallsOffAMoveWaitingOnAHelper() async throws {
        let (rig, idle) = try await Self.rig()
        defer { rig.host.stop() }
        #expect(try await rig.pickOtherHarness(from: idle).failureCode == nil)
        let back = try await rig.pi.request(.setModel(expectedSessionID: idle.piSessionID, generation: idle.generation,
                                                      operationID: UUID(), model: try #require(idle.model)))
        #expect(back.failureCode == nil, "\(back)")
        let move = try await rig.move()
        #expect(move.engine == nil && move.started == nil)
        #expect(try await rig.pi.thread { !$0.heldForHandOff && $0.session.isAlive && $0.subagents.map(\.state) == ["running"] })
    }

    @Test func aPausedHelperDoesNotHoldTheMove() async throws {
        let (rig, idle) = try await Self.rig(paused: true)
        defer { rig.host.stop() }
        #expect(try await rig.pickOtherHarness(from: idle).failureCode == nil)
        try await rig.moved()
    }

    /// A queued message keeps the result from waking pi, and the queue waits for the move: the host asks pi for the result.
    @Test func aMessageQueuedBehindTheMoveDoesNotStrandIt() async throws {
        let (rig, idle) = try await Self.rig()
        defer { rig.host.stop() }
        let children = try ExtensionClient(path: rig.host.socketPath)
        try children.send(.helloChildren(agentID: rig.pi.agent.id))
        _ = try await rig.pi.send("slow", from: idle)
        let running = try await rig.pi.snapshot { $0.running }
        #expect(try await rig.pickOtherHarness(from: running).failureCode == nil)
        _ = try await rig.pi.send("after the move", from: running)
        #expect(try await children.reply() == .parentInput())

        try rig.publish("complete", resultPending: true)
        try await eventually("the result's flag") { try await rig.pi.thread { $0.childResultPending } }
        rig.pi.release(1)
        rig.pi.release(2)
        #expect(try await children.reply() == .parentInput(moving: true))
        #expect(try await rig.move().started == false, "the result is not in the conversation yet")
        try rig.publish("complete")
        try await rig.moved()
        let moved = try await HandOff.snapshot(KestrelThread(pi: rig.pi), "the queued message on the new harness") { s in
            !s.running && s.messages.contains { $0.role == "user" && $0.blocks.first?.text == "after the move" }
        }
        #expect(moved.messages.filter { $0.role == "user" && $0.blocks.first?.text == "after the move" }.count == 1)
        #expect(rig.pi.stdin("prompt").compactMap { $0["message"] as? String } == ["slow"], "pi was never handed the queued message")
    }

    /// After a Stop or a failed run pi keeps the result for its next turn, which the person is not going to give it.
    @Test func anIdleThreadIsAskedForAResultItWillNotDeliverByItself() async throws {
        let (rig, idle) = try await Self.rig()
        defer { rig.host.stop() }
        let children = try ExtensionClient(path: rig.host.socketPath)
        try children.send(.helloChildren(agentID: rig.pi.agent.id))
        try rig.publish("complete", resultPending: true)
        try await eventually("the result's flag") { try await rig.pi.thread { $0.childResultPending } }
        #expect(try await rig.pickOtherHarness(from: idle).failureCode == nil)
        #expect(try await children.reply() == .parentInput(waiting: false, moving: true))
        #expect(try await rig.move().engine == nil)
        try rig.publish("complete")
        try await rig.moved()
        #expect(rig.pi.stdin("prompt").isEmpty)
    }

    private static let release = #"n=0; while [ ! -f release ] && [ $n -lt 600 ]; do sleep 0.1; n=$((n+1)); done"#

    /// A Kestrel thread at rest whose helper, which the host runs, works until `release` appears. pi is the stub.
    private struct KestrelRig {
        let kestrel: KestrelHost
        let thread: KestrelThread
        let runtime: HostChildren
        let idle: NativeThreadSnapshot
        var server: SessionServer { kestrel.host.server }

        func releaseHelper() throws { try Data().write(to: kestrel.project.appendingPathComponent("release")) }

        func waits() async throws -> Bool {
            let server = server, id = thread.agent.id
            return try await server.enqueue { server.harnessSwitches[id]?.started == false }
        }

        func moved() async throws {
            let server = server, id = thread.agent.id
            try await eventually("the thread to move", timeout: .seconds(60)) {
                try await server.enqueue { server.harnessSwitches[id] == nil && server.state.agents.first { $0.id == id }?.engine == nil }
            }
        }

        /// How often the helper's result is in the conversation pi was given.
        func resultsOnPi() throws -> Int {
            let file = try #require(PiSessionFile.file(sessionID: thread.agent.effectivePiSessionID, cwd: kestrel.project.path,
                                                       sessionsRoot: server.pi.sessionsRoot))
            return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { $0.contains("shepherd-child\"") }.count
        }
    }

    private static func kestrelRig() async throws -> KestrelRig {
        try StubPi.installAsEngine()
        let kestrel = try await KestrelHost.launch()
        // The conversation keeps its id on the stub, as on pi, so the move's queue is taken up there.
        try Data(#"{"sessionIdFromArgs": true}"#.utf8).write(to: kestrel.project.appendingPathComponent("stub-pi-startup.json"))
        kestrel.host.server.setHarnesses(["kestrel": true])
        var launch = AgentLaunchSettings()
        launch.nativeSubagents = true
        // No rows with the display off: the runtime alone says a helper is at work.
        launch.subagentDisplay = false
        let thread = try await kestrel.startThread(launch: launch)
        _ = try await thread.send(HostChildrenTests.call("shepherd_child_start", ["task": HostChildrenTests.call("shell", ["command": release]),
                                                                                  "model": "kestrel:fixture/fixture"]),
                                  from: try await thread.ready())
        let idle = try await thread.settled("the parent's turn over") { $0.messages.contains { $0.role == "toolResult" } }
        let runtime = try #require(HostChildren.runtime(for: thread.agent.id.rawValue))
        #expect(runtime.hasHelperAtWork)
        return KestrelRig(kestrel: kestrel, thread: thread, runtime: runtime, idle: idle)
    }

    /// The same for a parent whose helpers the host runs: a Kestrel thread moving to pi, which the stub serves.
    @Test(.enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
    func aKestrelThreadStaysUntilTheHostsHelperHasReported() async throws {
        let rig = try await Self.kestrelRig()
        defer { rig.kestrel.stop() }
        let result = try await HandOff.pick("pi:fixture/fixture", rig.thread, rig.idle)
        #expect(result.failureCode == nil, "\(result)")
        #expect(try await rig.waits())
        #expect(rig.runtime.hasHelperAtWork, "the helper goes on")

        try rig.releaseHelper()
        try await rig.moved()
        #expect(try rig.resultsOnPi() == 1, "pi's conversation holds the helper's result")
    }

    @Test(.enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
    func aKestrelThreadMovesWithItsHelpersResultAndTheMessageQueuedBehindTheMove() async throws {
        let rig = try await Self.kestrelRig()
        defer { rig.kestrel.stop() }
        _ = try await rig.thread.send("slow hold", from: rig.idle)
        let running = try await rig.thread.snapshot("the next turn") { $0.running }
        #expect(try await HandOff.pick("pi:fixture/fixture", rig.thread, running).failureCode == nil)
        _ = try await rig.thread.send("after the move", from: running)
        _ = try await rig.thread.snapshot("the run over, its message still queued") { !$0.running && $0.queue?.items.count == 1 }
        #expect(try await rig.waits())

        try rig.releaseHelper()
        try await rig.moved()
        #expect(try rig.resultsOnPi() == 1)
        let done = try await HandOff.snapshot(rig.thread, "the queued message on pi") { s in
            !s.running && s.queue?.items.isEmpty != false && s.messages.contains { $0.role == "user" && $0.blocks.first?.text == "after the move" }
        }
        #expect(done.messages.filter { $0.role == "user" && $0.blocks.first?.text == "after the move" }.count == 1, "sent once")
    }

    @Test(.enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
    func aStoppedKestrelThreadMovesWithItsHelpersResultAndNoFurtherMessage() async throws {
        let rig = try await Self.kestrelRig()
        defer { rig.kestrel.stop() }
        _ = try await rig.thread.send("slow hold", from: rig.idle)
        let running = try await rig.thread.snapshot("the reply streaming") { s in
            s.running && s.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        let stop = try await rig.thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        #expect(stop.failureCode == nil, "\(stop)")
        let stopped = try await rig.thread.settled("the stopped reply") { $0.messages.last?.status == "aborted" }
        try rig.releaseHelper()
        try await eventually("the helper's result, held after the Stop", timeout: .seconds(30)) {
            !rig.runtime.hasHelperAtWork && rig.runtime.hasPendingResult
        }

        #expect(try await HandOff.pick("pi:fixture/fixture", rig.thread, stopped).failureCode == nil)
        try await rig.moved()
        #expect(try rig.resultsOnPi() == 1)
    }

    /// pi for real, with its own children extension: the result goes into pi's session, and Kestrel gets both.
    @Test(.enabled(if: EngineSmoke.engine != nil && StagedPiEngine.found != nil, "set SHEPHERD_ENGINE_SMOKE to a staged engine"))
    func aPiThreadMovesWithItsHelpersResultAndTheMessageQueuedBehindTheMove() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        var launch = AgentLaunchSettings()
        launch.nativeSubagents = true
        let thread = try await host.startThread(model: "fixture/fixture", launch: launch)
        _ = try await thread.send(HostChildrenTests.call("shepherd_child_start", ["task": HostChildrenTests.call("bash", ["command": Self.release])]),
                                  from: try await thread.ready())
        let idle = try await thread.settled("the parent's turn over, its helper at work") { $0.subagents?.first?.state == "running" }
        let helper = try #require(idle.subagents?.first?.runID)
        _ = try await thread.send("slow hold", from: idle)
        let running = try await thread.snapshot("the next turn") { $0.running }
        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        _ = try await thread.send("after the move", from: running)
        try Data().write(to: host.project.appendingPathComponent("release"))

        let done = try await HandOff.snapshot(thread, "the queued message on Kestrel", timeout: .seconds(90)) { s in
            !s.running && s.messages.contains(where: HandOff.isSwitch) && s.messages.last?.blocks.last?.text == "ok"
        }
        #expect(done.messages.filter { $0.role == "user" }.count == 3, "the queued message was sent once")
        let context = try HandOff.kestrelContext(host, thread).map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        #expect(context.filter { $0.contains("Child \(helper)") }.count == 1, "Kestrel's model has the helper's result once: \(context)")
    }
}
