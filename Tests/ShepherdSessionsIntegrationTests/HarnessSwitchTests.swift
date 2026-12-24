import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Names this test bundle, whose folder holds the built adapter.
private final class SwitchBundle {}

/// A thread changing harness, run for real: a model on another harness picked for it (`setModel` with the harness's
/// lead) moves its conversation there, idle or mid-turn, and back. Kestrel is the built test engine against the scripted
/// provider (`KestrelHost`); these need no pi.
@Suite("A thread changing harness", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct HarnessSwitchTests {
    /// This test host has no pi engine, so pi can't start: the thread stays on Kestrel, as it was, and says why. Its own
    /// missing engine, not the process's: another suite may have put a stand-in pi in the process's place.
    @Test func aThreadWhoseNewHarnessCannotStartStaysWhereItWasAndSaysWhy() async throws {
        let kestrel = try await KestrelHost.launch(pi: PiSetup(engine: .missing(app: URL(fileURLWithPath: "/nonexistent/Shepherd.app")),
                                                               home: try makeScratchDirectory("no-pi").appendingPathComponent("pi")))
        defer { kestrel.stop() }
        kestrel.host.server.setHarnesses(["kestrel": true])
        let thread = try await kestrel.startThread()
        _ = try await thread.send("hello", from: try await thread.ready())
        let before = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }

        let result = try await thread.request(.setModel(expectedSessionID: before.piSessionID, generation: before.generation,
                                                        operationID: UUID(), model: "pi:fixture/fixture"))
        #expect(result.failureCode == "harness_failed", "\(result)")
        #expect(kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel, "the thread stays on Kestrel")
        let after = try await HandOff.snapshot(thread, "the thread back on Kestrel, saying why") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text.contains("Couldn't switch this thread to Pi") == true }
        }
        #expect(after.messages.filter { $0.role == "user" || $0.role == "assistant" }.count == 2, "nothing was lost")
        #expect(!after.messages.contains { $0.blocks.first?.text.hasPrefix("Switched to") == true })

        _ = try await thread.send("hello again", from: after)
        let next = try await thread.settled("the next reply on Kestrel") { $0.messages.filter { $0.role == "user" }.count == 2 && $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.model == "fixture/fixture")
    }

    /// A thread resumed on Kestrel from a conversation pi had (one picked from pi's sessions, or moved here) takes it along.
    @Test func aKestrelThreadStartedOnPisConversationTakesItAlong() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let root = kestrel.host.server.pi.sessionsRoot, cwd = kestrel.project.path
        #expect(PiSessionFile.seedIfMissing(sessionID: "pi-conversation", cwd: cwd, sessionsRoot: root))
        let file = try #require(PiSessionFile.file(sessionID: "pi-conversation", cwd: cwd, sessionsRoot: root))
        let lines = [#"{"type":"message","id":"a1","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"user","content":"what did we decide?","timestamp":1767225601000}}"#,
                     #"{"type":"message","id":"a2","parentId":"a1","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"to ship on Friday"}],"timestamp":1767225602000}}"#]
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        try handle.close()
        var config = kestrel.config()
        config.piSessionID = "pi-conversation"
        let thread = try kestrel.thread(try await kestrel.host.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard))
        let ready = try await thread.snapshot("pi's conversation on Kestrel") { $0.messages.count >= 2 }
        #expect(ready.messages.map(\.role) == ["user", "assistant"])
        #expect(ready.messages.last?.blocks.last?.text == "to ship on Friday")
        _ = try await thread.send("and then?", from: ready)
        let next = try await thread.settled("Kestrel's reply") { $0.messages.count == 4 }
        #expect(next.messages.last?.blocks.last?.text == "ok")
    }

    /// A bare id on a Kestrel thread is one of Kestrel's models, as every client has always sent it: it changes the model
    /// in place, and a pick on the thread's own harness moves nothing.
    @Test func aBareModelStaysOnTheThreadsHarness() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        kestrel.host.server.setHarnesses(["kestrel": true])
        let thread = try await kestrel.startThread()
        let ready = try await thread.ready()
        let result = try await thread.request(.setModel(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                                        operationID: UUID(), model: "kestrel:fixture/other"))
        #expect(result.failureCode == nil, "\(result)")
        _ = try await thread.snapshot("the model changed in place") { $0.model == "fixture/other" && $0.generation == ready.generation }
        #expect(kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel)
    }
}

/// The same with pi for real: the staged engine Shepherd ships, against the same scripted provider. Opt-in like
/// `EngineThreadTests`:
///
///     SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests HarnessSwitchEngineTests
@Suite("A thread changing harness, with pi", .integrationTimeLimit,
       .enabled(if: EngineSmoke.engine != nil && StagedPiEngine.found != nil, "set SHEPHERD_ENGINE_SMOKE to a staged engine"))
struct HarnessSwitchEngineTests {
    @Test func projectPicksSurviveTheNextOwnerDelivery() async throws {
        let host = try await HandOff.hostWithPi(listedModels: #"{"version":1,"models":[{"provider":"fixture","id":"fixture","images":true}]}"#)
        let server = host.host.server
        defer { server.onProjectRuntimeLaunch = nil; host.stop() }
        let rig = try ProjectRuntimeTests.Rig(host: host.host)
        server.onProjectRuntimeLaunch = { launch, done in
            Task { @MainActor in
                let config = NewAgentConfig(spaceID: launch.spaceID, workingDirectory: launch.cwd, reservedAgentID: launch.agentID,
                    coordinatorFor: launch.coordinator ? launch.projectID : nil, model: launch.model, thinking: .off)
                do { done(.success(try await server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard))) }
                catch { done(.failure(error)) }
            }
        }
        let space = try #require(server.state.spaces.first)
        guard case .project(let project) = try await server.logicalProjects(.create(projectID: .init(), name: "Project", goal: "Work", linkedSpaceIDs: [space.id])) else { throw WireError("missing Project") }
        let kestrel = "kestrel:fixture/fixture", pi = "fixture/fixture"
        #expect(server.projectModelListing().models.contains(kestrel))
        var settings = project.settings
        settings.conversationModel = kestrel
        settings.threadModel = kestrel
        _ = try await server.logicalProjects(.settings(projectID: project.id, expectedRevision: project.revision, settings: settings))
        let started = try await rig.perform(project.id, .message(operationID: UUID(), text: "first"))
        let coordinator = try #require(started.coordinatorAgentID)
        func reply(_ id: AgentID, count: Int, engine: AgentEngine) async throws -> NativeThreadSnapshot {
            try await eventually("a Project thread starts", timeout: .seconds(20)) {
                try await server.enqueue { server.rpcThread(forAgent: id)?.isServable == true }
            }
            let thread = try host.thread(id)
            let s = try await HandOff.snapshot(thread, "Project reply \(count) on \(engine.rawValue)") {
                !$0.running && $0.messages.filter { $0.role == "assistant" && $0.blocks.last?.text == "ok" }.count == count
            }
            let actual = try host.thread(id).agent.engine ?? .pi
            #expect(actual == engine)
            #expect(s.messages.filter { $0.role == "user" }.count == count)
            return s
        }
        var snapshot = try await reply(coordinator, count: 1, engine: .kestrel)
        let conversation = try host.thread(coordinator)
        for (i, model) in ["pi:" + pi, kestrel].enumerated() {
            #expect(try await HandOff.pick(model, conversation, snapshot).failureCode == nil)
            #expect(server.state.projects.first?.settings.conversationModel == (i == 0 ? pi : kestrel))
            _ = try await rig.perform(project.id, .message(operationID: UUID(), text: "again \(i)"))
            snapshot = try await reply(coordinator, count: i + 2, engine: i == 0 ? .pi : .kestrel)
        }
        // The Project picker can also save settings without a native setModel. Replay must switch engines
        // even when both engines name exactly the same provider and model.
        for (i, model) in [pi, kestrel].enumerated() {
            settings.conversationModel = model
            let current = try #require(server.state.projects.first)
            _ = try await server.logicalProjects(.settings(projectID: project.id, expectedRevision: current.revision, settings: settings))
            if i == 0 {
                // One queue turn pins the race: owner replay starts, then the picker submits the same destination
                // with its own operation ID before the asynchronous replacement can touch the old process.
                let ids = [UUID(), UUID()], answers = Locked<[NativeThreadResult]>([])
                let before = snapshot
                try await server.enqueue {
                    let agent = try #require(server.state.agents.first { $0.id == coordinator })
                    for id in ids {
                        let change = NativeThreadRequest.setModel(expectedSessionID: before.piSessionID,
                            generation: before.generation, operationID: id, model: "pi:" + pi)
                        let local = server.routeHarnessChange(change, agent: agent, projectReplay: id == ids[0]) { result in
                            answers.withValue { $0.append(result) }
                        }
                        #expect(local == nil)
                    }
                    #expect(answers.current.isEmpty)
                }
                try await eventually("both picker operations answered", timeout: .seconds(30)) { answers.current.count == 2 }
                #expect(answers.current == ids.map { .accepted(operationID: $0) })
            }
            _ = try await rig.perform(project.id, .message(operationID: UUID(), text: "settings \(i)"))
            let after = try await reply(coordinator, count: i + 4, engine: i == 0 ? .pi : .kestrel)
            #expect(after.messages.filter(HandOff.isSwitch).count == i + 3)
        }
        let assigned = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space.id, title: "Task", prompt: "first task", model: kestrel))
        let task = try #require(assigned.tasks.first)
        snapshot = try await reply(task.workerAgentID, count: 1, engine: .kestrel)
        for (i, model) in [pi, kestrel, "pi:" + pi].enumerated() {
            try await eventually("worker settled", timeout: .seconds(20)) { server.state.projects.first?.tasks.first?.phase == .settled }
            if i == 2 {
                #expect(try await HandOff.pick(model, host.thread(task.workerAgentID), snapshot).failureCode == nil)
                #expect(server.state.projects.first?.tasks.first?.model == pi)
                #expect(server.state.projects.first?.settings.threadModel == kestrel)
            }
            _ = try await rig.perform(project.id, .followUp(taskID: task.id, operationID: UUID(), text: "continue \(i)", model: i == 2 ? nil : model))
            snapshot = try await reply(task.workerAgentID, count: i + 2, engine: i == 1 ? .kestrel : .pi)
        }

        // Hold a real worker tool at a deterministic boundary. The replacement must finish the same activation,
        // not report a worker exit or start a second turn. No wall-clock delay controls the hand-off.
        try await eventually("last worker follow-up settled") { server.state.projects.first?.tasks.first?.phase == .settled }
        let gate = host.project.appendingPathComponent("handoff.fifo").path
        try #require(mkfifo(gate, 0o600) == 0)
        let fd = open(gate, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        let worker = try host.thread(task.workerAgentID)
        let prompt = #"call bash {"command":"read marker < handoff.fifo; echo $marker"}"#
        _ = try await rig.perform(project.id, .followUp(taskID: task.id, operationID: UUID(), text: prompt))
        let running = try await worker.snapshot("worker tool in flight") { s in
            s.running && (s.messages + s.provisional).contains { $0.role == "toolResult" }
        }
        #expect(try await HandOff.pick(kestrel, worker, running).failureCode == nil)
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: Data("continued\n".utf8))
        let finished = try await HandOff.snapshot(worker, "Kestrel finishes the worker turn") { s in
            !s.running && s.messages.last?.role == "assistant" && s.messages.last?.blocks.last?.text.contains("continued") == true
        }
        #expect(finished.messages.filter { $0.role == "user" }.count == 5)
        #expect(finished.messages.filter { $0.role == "toolResult" }.count == 1)
        #expect(try host.thread(task.workerAgentID).agent.engine == .kestrel)
        try await eventually("replacement settles the same assignment") { server.state.projects.first?.tasks.first?.phase == .settled }
    }

    @Test func anIdlePiThreadMovesToKestrelWithItsWholeConversation() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread(model: "fixture/fixture")
        _ = try await thread.send("hello", from: try await thread.ready())
        let onPi = try await thread.settled("pi's reply") { $0.messages.last?.blocks.last?.text == "ok" }

        let result = try await thread.request(.setModel(expectedSessionID: onPi.piSessionID, generation: onPi.generation,
                                                        operationID: UUID(), model: "kestrel:fixture/fixture"))
        #expect(result.failureCode == nil, "\(result)")
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel, "every client sees the new harness")
        let onKestrel = try await HandOff.snapshot(thread, "the thread on Kestrel") { $0.messages.contains(where: HandOff.isSwitch) && !$0.running }
        #expect(onKestrel.piSessionID == onPi.piSessionID, "one conversation")
        #expect(HandOff.roles(onKestrel) == ["user", "assistant", "switch"], "\(HandOff.roles(onKestrel))")
        #expect(onKestrel.messages.last?.blocks.first?.text == "Switched to Kestrel · fixture/fixture")

        _ = try await thread.send("hello again", from: onKestrel)
        let next = try await thread.settled("Kestrel's reply") { $0.messages.filter { $0.role == "user" }.count == 2 && $0.messages.last?.role == "assistant" }
        #expect(HandOff.roles(next) == ["user", "assistant", "switch", "user", "assistant"], "\(HandOff.roles(next))")
        #expect(try HandOff.kestrelContext(host, thread).count == 4, "Kestrel's model is given the whole conversation")
    }

    /// A conversation too long for the harness it moves to is compacted by pi first. When pi can't, the thread stays, whole.
    /// Picking its own harness meanwhile calls the move off.
    @Test(arguments: [(true, false), (false, false), (true, true)])
    func aConversationTooLongForTheNextHarnessIsCompactedFirst(compacts: Bool, calledOff: Bool) async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let server = host.host.server, settings = server.pi.files.settings
        var values = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        values["compaction"] = ["enabled": true, "keepRecentTokens": compacts ? 1 : 20_000, "reserveTokens": 10]
        try JSONSerialization.data(withJSONObject: values).write(to: settings)
        let codex = try StubCodex.install(in: try makeScratchDirectory("switch-codex"))
        let discovery = CodexDiscovery(runtimes: HarnessRuntimeStore(root: codex.runtimes),
                                       loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in }, timeout: 20)
        discovery.refresh()
        server.harnesses[.codex] = CodexHarness(home: codex.home, discovery: discovery, executable: Bundle(for: SwitchBundle.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("shepherd-codex-adapter"))
        server.setHarnesses(["kestrel": true, "codex": true])
        server.handoverLimit = { _ in 6_000 }

        let thread = try await host.startThread(model: "fixture/fixture"), long = "remember " + String(repeating: "x", count: 8_000)
        _ = try await thread.send(long, from: try await thread.ready())
        var s = try await thread.settled("pi's reply") { $0.messages.last?.role == "assistant" }
        _ = try await thread.send("and this", from: s)
        s = try await thread.settled("pi's next reply") { $0.messages.filter { $0.role == "user" }.count == 2 && $0.messages.last?.role == "assistant" }

        // A Stop before the move holds nothing back that is sent during it.
        _ = try await thread.request(.abort(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID()))
        // The pick is taken at once: compacting outlasts a client's wait.
        #expect(try await HandOff.pick("codex:openai/gpt-fixture", thread, s).failureCode == nil)
        // One sent meanwhile goes with the thread, or stays with it, and is answered once either way.
        if calledOff { #expect(try await HandOff.pick("fixture/fixture", thread, s).failureCode == nil) }
        if compacts { _ = try await thread.send("sent meanwhile", from: s) }
        func engine() -> AgentEngine? { server.state.agents.first { $0.id == thread.agent.id }?.engine }
        func given() -> String { codex.requests("thread/inject_items").map { String(describing: $0) }.joined() }
        if calledOff {
            s = try await thread.settled("pi's reply to it") { $0.messages.filter { $0.role == "user" }.count == 3 && $0.messages.last?.role == "assistant" }
            #expect(engine() == nil && given().isEmpty && !s.messages.contains(where: HandOff.isSwitch))
        } else if compacts {
            s = try await HandOff.snapshot(thread, "the thread on Codex") { $0.messages.contains(where: HandOff.isSwitch) && !$0.running }
            #expect(engine() == .codex)
            #expect(s.messages.contains { $0.blocks.first?.text == long }, "the thread still shows all of it")
            s = try await thread.settled("Codex's reply") { $0.messages.last?.blocks.last?.text == "Reply to sent meanwhile" }
            _ = try await thread.send("go on", from: s)
            _ = try await thread.settled("Codex's next reply") { $0.messages.last?.blocks.last?.text == "Reply to go on" }
            #expect(given().contains("compactionSummary") && !given().contains(long))
        } else {
            s = try await HandOff.snapshot(thread, "the thread to say why it stays") { s in
                (s.messages + s.provisional).contains { $0.blocks.first?.text.contains("too long for Codex, and compacting it failed") == true }
            }
            #expect(engine() == nil && given().isEmpty)
            _ = try await thread.send("still here", from: s)
            _ = try await thread.settled("pi's reply") { $0.messages.filter { $0.role == "user" }.count == 3 && $0.messages.last?.role == "assistant" }
        }
    }

    /// Kestrel to pi and back, idle: each harness keeps its own session, and gains only what was said on the other.
    @Test func aThreadGoesToPiAndBackWithoutLosingOrRepeatingAnything() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread()
        _ = try await thread.send("hello", from: try await thread.ready())
        var s = try await thread.settled("Kestrel's reply") { $0.messages.last?.blocks.last?.text == "ok" }

        #expect(try await HandOff.pick("pi:fixture/fixture", thread, s).failureCode == nil)
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil, "pi again, as older clients read it")
        s = try await HandOff.snapshot(thread, "the thread on pi") { $0.messages.contains(where: HandOff.isSwitch) && !$0.running }
        _ = try await thread.send("on pi", from: s)
        s = try await thread.settled("pi's reply") { $0.messages.filter { $0.role == "user" }.count == 2 && $0.messages.last?.role == "assistant" }

        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, s).failureCode == nil)
        s = try await HandOff.snapshot(thread, "the thread back on Kestrel") { $0.messages.filter(HandOff.isSwitch).count == 2 && !$0.running }
        _ = try await thread.send("back", from: s)
        s = try await thread.settled("Kestrel's next reply") { $0.messages.filter { $0.role == "user" }.count == 3 && $0.messages.last?.role == "assistant" }
        #expect(HandOff.roles(s) == ["user", "assistant", "switch", "user", "assistant", "switch", "user", "assistant"], "\(HandOff.roles(s))")
        #expect(s.messages.filter(HandOff.isSwitch).map { $0.blocks.first?.text } == ["Switched to Pi · fixture/fixture", "Switched to Kestrel · fixture/fixture"])
        #expect(try HandOff.kestrelContext(host, thread).count == 6, "Kestrel kept its own and took only what was said on pi")
    }

    /// The level the thread was set to after it started goes with it, both ways.
    @Test(arguments: [AgentEngine.pi, .kestrel])
    func theThinkingLevelChangedInAThreadMovesWithIt(from: AgentEngine) async throws {
        let to: AgentEngine = from == .pi ? .kestrel : .pi
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread(model: from.qualified("fixture/fixture"))
        _ = try await thread.send("hello", from: try await thread.ready())
        var s = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }
        let changed = try await thread.request(.setThinking(expectedSessionID: s.piSessionID, generation: s.generation,
                                                            operationID: UUID(), level: "high"))
        #expect(changed.failureCode == nil, "\(changed)")
        s = try await thread.settled("the new level") { $0.thinking == "high" }

        #expect(try await HandOff.pick(to.rawValue + ":fixture/fixture", thread, s).failureCode == nil)
        _ = try await HandOff.snapshot(thread, "the thread moved, at the same level") {
            $0.messages.contains(where: HandOff.isSwitch) && !$0.running && $0.thinking == "high"
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.thinkingLevel == .high)
    }

    /// Kestrel runs a slow tool; the person moves the thread to pi meanwhile. The tool finishes, Kestrel holds, pi gets the
    /// conversation with that result and finishes the same turn: no new message, the result not run again.
    @Test func aRunMovesFromKestrelToPiAfterTheToolInFlight() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread()
        _ = try await thread.send(#"call shell {"command":"sleep 2; echo handed-over"}"#, from: try await thread.ready())
        let running = try await thread.snapshot("the tool running") { s in s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" } }

        #expect(try await HandOff.pick("pi:fixture/fixture", thread, running).failureCode == nil, "taken at once; it moves at the next boundary")
        let done = try await HandOff.snapshot(thread, "pi finishing the turn", timeout: .seconds(90)) { s in
            !s.running && s.messages.last?.role == "assistant" && s.messages.contains(where: HandOff.isSwitch)
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil)
        #expect(done.messages.filter { $0.role == "user" }.count == 1, "the same turn, with nothing said in the user's name")
        #expect(HandOff.roles(done) == ["user", "assistant", "toolResult", "switch", "assistant"], "one continuous turn with a quiet line: \(HandOff.roles(done))")
        #expect(done.messages.last?.blocks.last?.text.contains("handed-over") == true, "pi read the tool's result: \(done.messages.map { $0.blocks.map(\.text) })")
        #expect(done.messages.filter { $0.role == "toolResult" }.count == 1, "the call ran once")
    }

    /// The person picks another harness mid-turn, then the model the thread is on: the move is called off.
    @Test func pickingTheModelTheThreadIsOnCallsOffAWaitingMove() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread(model: "fixture/fixture")
        let gate = host.project.appendingPathComponent("handoff.fifo").path
        try #require(mkfifo(gate, 0o600) == 0)
        let fd = open(gate, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        _ = try await thread.send(#"call bash {"command":"read marker < handoff.fifo; echo $marker"}"#, from: try await thread.ready())
        let running = try await thread.snapshot("the tool in flight") { s in s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" } }

        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        #expect(try await HandOff.pick("fixture/fixture", thread, running).failureCode == nil)
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: Data("continued\n".utf8))
        let done = try await HandOff.snapshot(thread, "pi finishing the turn", timeout: .seconds(90)) { s in
            !s.running && s.messages.last?.role == "assistant" && s.messages.last?.blocks.last?.text.contains("continued") == true
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil, "still pi")
        #expect(!done.messages.contains(where: HandOff.isSwitch))
    }

    /// pi runs a series of tool calls; the person moves the thread to Kestrel meanwhile. pi holds at its next boundary,
    /// Kestrel takes the conversation and continues the same turn to its end.
    @Test func aRunMovesFromPiToKestrelAtItsNextBoundary() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread(model: "fixture/fixture")
        _ = try await thread.send("work 3", from: try await thread.ready())
        let running = try await thread.snapshot("the first call running") { s in s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" } }

        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        let done = try await HandOff.snapshot(thread, "Kestrel finishing the turn", timeout: .seconds(90)) { s in
            !s.running && s.messages.last?.blocks.last?.text == "worked" && s.messages.contains(where: HandOff.isSwitch)
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel)
        #expect(done.messages.filter { $0.role == "user" }.count == 1, "the same turn")
        let rows = HandOff.roles(done)
        let switchAt = try #require(rows.firstIndex(of: "switch"))
        #expect(rows[switchAt - 1] == "toolResult" && rows[switchAt + 1] == "assistant",
                "it moved after a call's result, before the next request: \(rows)")
    }

    /// The model copies tool names from the conversation: moved mid-turn from pi to Kestrel, it goes on calling pi's `bash`,
    /// which Kestrel runs as its `shell`; and Kestrel's model is told its own names where the move happened.
    @Test func aRunMovedToKestrelRunsTheCallsItMakesByPisNames() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread(model: "fixture/fixture")
        _ = try await thread.send("work 3 as bash", from: try await thread.ready())
        let running = try await thread.snapshot("the first call running") { s in s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" } }

        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        let done = try await HandOff.snapshot(thread, "Kestrel finishing the turn", timeout: .seconds(90)) { s in
            !s.running && s.messages.last?.blocks.last?.text == "worked" && s.messages.contains(where: HandOff.isSwitch)
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel)
        try HandOff.expectEveryCallRan(done, after: "switch", count: 3)
        let context = try HandOff.kestrelContext(host, thread).map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        #expect(context.contains { $0.contains("moved here from Pi") && $0.contains("shell for commands") }, "Kestrel's model is told its names: \(context)")

        _ = try await thread.send("recall", from: done)
        let recalled = try await thread.settled("what Kestrel's model read") { $0.messages.last?.blocks.last?.text.hasPrefix("read:") == true }
        #expect(recalled.messages.last?.blocks.last?.text.contains("[Shepherd] This thread moved here from Pi") == true)
        #expect(!recalled.messages.dropLast().contains { $0.blocks.contains { $0.text.contains("[Shepherd] This thread moved") } }, "nobody sees the note")
    }

    /// The other way: moved mid-turn from Kestrel to pi, the model goes on calling Kestrel's `shell`, which pi runs as its
    /// `bash`, and pi's model is told pi's names.
    @Test func aRunMovedToPiRunsTheCallsItMakesByKestrelsNames() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread()
        _ = try await thread.send("work 3 as shell", from: try await thread.ready())
        let running = try await thread.snapshot("the first call running") { s in s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" } }

        #expect(try await HandOff.pick("pi:fixture/fixture", thread, running).failureCode == nil)
        let done = try await HandOff.snapshot(thread, "pi finishing the turn", timeout: .seconds(90)) { s in
            !s.running && s.messages.last?.blocks.last?.text == "worked" && s.messages.contains(where: HandOff.isSwitch)
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil)
        try HandOff.expectEveryCallRan(done, after: "switch", count: 3)

        _ = try await thread.send("recall", from: done)
        let recalled = try await thread.settled("what pi's model read") { $0.messages.last?.blocks.last?.text.hasPrefix("read:") == true }
        #expect(recalled.messages.last?.blocks.last?.text.contains("[Shepherd] This thread moved here from Kestrel") == true,
                "\(String(describing: recalled.messages.last?.blocks.last?.text))")
        #expect(!recalled.messages.dropLast().contains { $0.blocks.contains { $0.text.contains("[Shepherd] This thread moved") } }, "nobody sees the note")
    }

    /// A kind of thread only pi used to run (a side chat, like a Project's coordinator or an automation's run) moves to
    /// Kestrel too, and stays what it is there: a side chat only reads.
    @Test func aSideChatMovesToKestrelAndStillOnlyReads() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let thread = try await host.startThread(model: "fixture/fixture")
        _ = try await thread.send("hello", from: try await thread.ready())
        _ = try await thread.settled("pi's reply") { $0.messages.last?.blocks.last?.text == "ok" }
        let hosting = ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: nil, thinking: .off, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        let sideID = try await host.host.server.startSideChat(of: thread.agent.id, question: "why?", hosting: hosting)
        let side = try host.thread(sideID)
        #expect(host.host.server.state.agents.first { $0.id == sideID }?.engine == nil, "a pi thread's side chat starts on pi")
        let onPi = try await side.settled("the side chat's answer on pi") { $0.messages.last?.blocks.last?.text == "ok" && !$0.running }

        let result = try await HandOff.pick("kestrel:fixture/fixture", side, onPi)
        #expect(result.failureCode == nil, "\(result)")
        #expect(host.host.server.state.agents.first { $0.id == sideID }?.engine == .kestrel)
        let onKestrel = try await HandOff.snapshot(side, "the side chat on Kestrel") { $0.messages.contains(where: HandOff.isSwitch) && !$0.running }
        _ = try await side.send("call no_such_tool {}", from: onKestrel)
        let listed = try await side.settled("Kestrel's tools listed") { $0.messages.last?.blocks.last?.text.hasPrefix("Not offered:") == true }
        let tools = Set(try #require(listed.messages.last?.blocks.last?.text).dropFirst("Not offered: ".count).split(separator: ",").map(String.init))
        #expect(tools.isSuperset(of: ["read", "search"]) && tools.isSubset(of: ["read", "search", "read_output", "skill"]), "it only reads: \(tools)")
    }

    /// The person moves a running pi thread to a Kestrel that can't start: the turn continues on pi, nothing lost, and the
    /// thread says why.
    @Test func aRunWhoseNewHarnessCannotStartGoesOnWhereItWas() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        var broken = host.engine
        broken.command = ["/nonexistent/kestrel"]
        host.host.server.harnesses[.kestrel] = KestrelHarness(broken)
        let thread = try await host.startThread(model: "fixture/fixture")
        _ = try await thread.send("work 2", from: try await thread.ready())
        let running = try await thread.snapshot("the first call running") { s in s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" } }

        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        let done = try await HandOff.snapshot(thread, "pi finishing the turn", timeout: .seconds(90)) { s in
            !s.running && s.messages.last?.blocks.last?.text == "worked"
        }
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil, "still pi")
        #expect(done.messages.filter { $0.role == "user" }.count == 1)
        #expect(!done.messages.contains(where: HandOff.isSwitch))
        #expect((done.messages + done.provisional).contains { $0.blocks.first?.text.contains("Couldn't switch this thread to Kestrel") == true })
    }
}

/// A goal comes along when its thread changes harness, with pi and Kestrel both for real. The scripted provider finishes a
/// goal at its first continuation, so a goal that ends met was carried on.
@Suite("A thread changing harness with a goal", .integrationTimeLimit,
       .enabled(if: EngineSmoke.engine != nil && StagedPiEngine.found != nil, "set SHEPHERD_ENGINE_SMOKE to a staged engine"))
struct HarnessSwitchGoalTests {
    private static var goals: AgentLaunchSettings {
        var settings = AgentLaunchSettings()
        settings.goals = true
        return settings
    }

    /// A thread on `model` with Goals on, for the engine it starts on and the one a move starts.
    private static func thread(on host: KestrelHost, model: String) async throws -> (KestrelThread, NativeThreadSnapshot) {
        let server = host.host.server
        server.setGoalsEnabled(true)
        await MainActor.run {
            server.harnessSwitchHosting = ThreadHosting(defaults: {
                ThreadHosting.Defaults(model: nil, thinking: .off, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
            }, launch: { Self.goals }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        }
        let thread = try await host.startThread(model: model, launch: goals)
        let ready = try await thread.snapshot("goal commands") { $0.commands?.contains { $0.name == "goal" } == true }
        return (thread, ready)
    }

    /// A working goal whose first run is three tool calls, the first of them done.
    private static func working(_ thread: KestrelThread, from ready: NativeThreadSnapshot) async throws -> NativeThreadSnapshot {
        // Goal on, then the message that becomes it: the model reads the message itself, and makes its three calls.
        _ = try await thread.send("/goal", from: ready)
        let on = try await thread.snapshot("goal ready") { $0.goal?.state == .ready }
        _ = try await thread.send("work 3", from: on)
        return try await thread.snapshot("the goal's run") { s in
            s.goal?.state == .working && s.running && (s.provisional + s.messages).contains { $0.role == "toolResult" }
        }
    }

    private static func finishes(_ goal: NativeGoal, _ thread: KestrelThread) async throws -> NativeThreadSnapshot {
        let done = try await HandOff.snapshot(thread, "the goal carried on to its end", timeout: .seconds(90)) {
            !$0.running && $0.goal?.state == .met
        }
        #expect(done.goal?.id == goal.id && done.goal?.text == goal.text)
        #expect(done.goal?.deadline == goal.deadline, "a move hands out no fresh 24 hours")
        return done
    }

    @Test func aWorkingGoalMovesToKestrelAndAClearedOneStaysClearedBackOnPi() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let (thread, ready) = try await Self.thread(on: host, model: "fixture/fixture")
        let running = try await Self.working(thread, from: ready)
        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        let done = try await Self.finishes(try #require(running.goal), thread)
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == .kestrel)

        _ = try await thread.send("/goal clear", from: done)
        let cleared = try await thread.settled("no goal") { $0.goal == nil }
        #expect(try await HandOff.pick("pi:fixture/fixture", thread, cleared).failureCode == nil)
        let back = try await HandOff.snapshot(thread, "the thread on pi") { $0.messages.filter(HandOff.isSwitch).count == 2 && !$0.running }
        #expect(back.goal == nil, "the old goal does not return")
        _ = try await thread.send("hello", from: back)
        let next = try await thread.settled("pi's reply") { $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.goal == nil)
    }

    @Test func aPausedGoalMovesAndStaysPaused() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        let (thread, ready) = try await Self.thread(on: host, model: "fixture/fixture")
        let running = try await Self.working(thread, from: ready)
        _ = try await thread.send("/goal pause", from: running)
        let paused = try await thread.settled("the paused goal's run over") { $0.goal?.state == .paused }
        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, paused).failureCode == nil)
        let moved = try await HandOff.snapshot(thread, "the goal on Kestrel") {
            $0.messages.contains(where: HandOff.isSwitch) && !$0.running && $0.goal != nil
        }
        #expect(moved.goal?.id == paused.goal?.id && moved.goal?.state == .paused)
    }

    /// A provider change stops and starts Kestrel; this one says so for any model.
    @Test func aKestrelRestartForAProviderChangeKeepsTheGoalWorking() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        host.host.server.harnesses[.kestrel] = RelaunchingKestrel(base: KestrelHarness(host.engine))
        let (thread, ready) = try await Self.thread(on: host, model: "kestrel:fixture/fixture")
        let running = try await Self.working(thread, from: ready)
        #expect(try await HandOff.pick("kestrel:fixture/other", thread, running).failureCode == nil)
        _ = try await Self.finishes(try #require(running.goal), thread)
    }

    @Test func aGoalStaysWorkingWhenTheNewHarnessCannotStart() async throws {
        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        var broken = host.engine
        broken.command = ["/nonexistent/kestrel"]
        host.host.server.harnesses[.kestrel] = KestrelHarness(broken)
        let (thread, ready) = try await Self.thread(on: host, model: "fixture/fixture")
        let running = try await Self.working(thread, from: ready)
        #expect(try await HandOff.pick("kestrel:fixture/fixture", thread, running).failureCode == nil)
        _ = try await Self.finishes(try #require(running.goal), thread)
        #expect(host.host.server.state.agents.first { $0.id == thread.agent.id }?.engine == nil, "still pi")
    }
}

private struct RelaunchingKestrel: AgentHarness {
    let base: KestrelHarness
    var id: AgentEngine { base.id }
    var name: String { base.name }
    var note: String { base.note }
    func runs(_ config: NewAgentConfig) -> Bool { base.runs(config) }
    func models() throws -> ModelListing { try base.models() }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        try base.command(for: agent, cwd: cwd, launch: launch)
    }
    func relaunches(from current: String?, to model: String) -> Bool { current != model }
    func transcript(sessionID: String, cwd: String) -> URL? { base.transcript(sessionID: sessionID, cwd: cwd) }
}

enum HandOff {
    /// A switch's quiet line.
    static func isSwitch(_ message: NativeThreadMessage) -> Bool { message.entryID.hasPrefix("h:") }

    /// Every one of the turn's `count` calls ran and said so, some of them after the row named `after`.
    static func expectEveryCallRan(_ snapshot: NativeThreadSnapshot, after: String, count: Int) throws {
        let results = snapshot.messages.filter { $0.role == "toolResult" }
        let texts = results.map { $0.blocks.map(\.text).joined() }
        #expect(results.count == count, "\(texts)")
        #expect(results.allSatisfy { $0.isError != true }, "no call failed: \(texts)")
        #expect(texts.allSatisfy { $0.contains("ran-") }, "\(texts)")
        let rows = roles(snapshot)
        let at = try #require(rows.firstIndex(of: after))
        #expect(rows[at...].contains("toolResult"), "a call ran on the new harness: \(rows)")
    }

    /// The conversation's rows: its messages, with a switch named as one.
    static func roles(_ snapshot: NativeThreadSnapshot) -> [String] {
        // Notices and the hooks' rows (`shepherd-hooks.ts`) are the host's and the extensions' own lines, not the conversation.
        snapshot.messages.filter { !$0.entryID.hasPrefix("n:") && ($0.role != "custom" || isSwitch($0)) }.map { isSwitch($0) ? "switch" : $0.role }
    }

    static func pick(_ model: String, _ thread: KestrelThread, _ s: NativeThreadSnapshot) async throws -> NativeThreadResult {
        try await thread.request(.setModel(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID(), model: model))
    }

    /// The first snapshot `condition` holds for, while the thread may be between engines (no snapshot to read).
    static func snapshot(_ thread: KestrelThread, _ what: String, timeout: Duration = .seconds(60),
                         where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        var match: NativeThreadSnapshot?
        var last: NativeThreadSnapshot?
        do {
            try await eventually(what, timeout: timeout, poll: .milliseconds(50)) {
                guard let value = (try? await thread.request(.snapshot()))?.snapshotValue else { return false }
                last = value
                guard condition(value) else { return false }
                match = value
                return true
            }
        } catch {
            let rows: [NativeThreadMessage] = (last?.messages ?? []) + (last?.provisional ?? [])
            let texts = rows.map { "\($0.role)[\($0.status ?? "-")]: \($0.blocks.map(\.text).joined(separator: " | "))" }
            Issue.record(Comment(rawValue: "last seen: goal \(String(describing: last?.goal)), running \(last?.running ?? false), queue \(String(describing: last?.queue)), \(texts)"))
            throw error
        }
        return try #require(match)
    }

    /// The model's context Kestrel keeps for the thread.
    static func kestrelContext(_ host: KestrelHost, _ thread: KestrelThread) throws -> [[String: Any]] {
        let agent = try #require(host.host.server.state.agents.first { $0.id == thread.agent.id })
        let file = host.engine.sessionFile(sessionID: agent.effectivePiSessionID, cwd: host.project.path)
        var context: [[String: Any]] = []
        for line in try Data(contentsOf: file).split(separator: 10).dropFirst() {
            let record = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            if let messages = (record["messages"] as? [String: Any])?["_0"] as? [[String: Any]] { context += messages }
            if let checkpoint = (record["checkpoint"] as? [String: Any])?["_0"] as? [[String: Any]] { context = checkpoint }
        }
        return context
    }

    /// A Kestrel host whose pi is the staged engine, with the scripted provider as pi's "fixture" provider.
    static func hostWithPi(listedModels: String? = nil) async throws -> KestrelHost {
        let engine = try #require(EngineSmoke.engine)
        let host = try await KestrelHost.launch(pi: PiSetup(engine: .bundled(engine),
                                                            home: try makeScratchDirectory("switch-pi").appendingPathComponent("pi")), listedModels: listedModels)
        let home = host.host.server.pi.files
        try home.install()
        let url = try #require(host.engine.environment["HARNESS_BASE_URL"])
        try """
            {"providers":{"fixture":{"baseUrl":"\(url)","api":"openai-completions","apiKey":"fixture-key",\
            "models":[{"id":"fixture","name":"fixture","reasoning":true,"input":["text"],"contextWindow":64000,"maxTokens":1024}]}}}
            """.write(to: home.directory.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        host.host.server.setHarnesses(["kestrel": true])
        return host
    }
}
