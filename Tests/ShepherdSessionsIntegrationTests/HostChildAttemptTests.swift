import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing

@Suite(.integrationTimeLimit)
struct HostChildAttemptTests {
    private let scratch = ScratchDirectories()

    private func runtime(parentMessages: @escaping () -> [[String: Any]] = { [] },
                         awakeClock: @escaping () -> Double = HostChildren.awake) throws -> HostChildren {
        let root = try scratch.make("child-attempt")
        let profiles = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        try ChildProfiles.defaultFiles["worker.md"]?.write(to: profiles.appendingPathComponent("worker.md"), atomically: true, encoding: .utf8)
        let launcher = ChildLauncher(instructionsDirectory: root, userHome: root.path, environment: [:])
        var configuration = HostChildren.Configuration(agentID: AgentID(), parentEngine: .pi, owner: "fixture", cwd: root.path,
            root: root, subagents: profiles, defaults: .init(), userHome: root.path, display: false, launcher: launcher,
            workflowWorker: [])
        configuration.awakeClock = awakeClock
        let host = HostChildren.Host(parentModel: { ("fixture/model", nil) }, piModels: { [] }, parentMessages: parentMessages,
                                     publish: { _ in }, deliver: { _, _, done in done(.accepted) })
        let runtime = HostChildren(configuration: configuration, host: host)
        runtime.parentWorking = true
        return runtime
    }

    @Test func speedRequiresFreshHostAuthorityBeforeRegistration() throws {
        let runtime = try runtime()
        for bad: Any in ["priority", "Fast", false, NSNull()] {
            #expect(throws: HostChildren.Failure.self) { try runtime.checkStart(["task": "inspect", "speed": bad]) }
        }
        let task = "user approved fast"
        #expect(throws: HostChildren.Failure.self) { try runtime.start(["task": task, "speed": "fast"], cancellation: nil) }
        let model = "codex:openai/gpt-fixture"
        for speed: ServiceTier? in [nil, .standard] {
            try runtime.authorizeSpeed(speed, engine: .codex, model: model, cwd: "/", message: task, cancellation: nil)
        }
        #expect(throws: HostChildren.Failure.self) {
            try runtime.authorizeSpeed(.fast, engine: .codex, model: model, cwd: "/", message: task, cancellation: nil)
        }
        // Every Kestrel Fast route is excluded fail-closed before the host is asked, however offered.
        for kestrel in ["kestrel:openai-codex/gpt-fixture", "kestrel:anthropic/fixture"] {
            #expect(throws: HostChildren.Failure.self) {
                try runtime.authorizeSpeed(.fast, engine: .kestrel, model: kestrel, cwd: "/", message: task, cancellation: nil)
            }
        }
        #expect(runtime.runs.isEmpty)
    }

    private func fixture(_ runtime: HostChildren) -> HostChildren.Run {
        let root = runtime.configuration.root
        let run = HostChildren.Run(id: "native-fixture", dir: root, owner: "fixture", role: "worker", name: nil, model: "fixture/model",
            engine: .pi, cwd: root.path, thinking: "off", task: "fixture", context: "fresh", delivery: "report", tools: [],
            sessionFile: root.appendingPathComponent("session.jsonl").path)
        run.exited = false; run.state = "running"; run.closed = ChildGate(); run.attempt = "first"
        runtime.runs[run.id] = run; runtime.order.append(run.id)
        return run
    }

    private func message(_ runtime: HostChildren, _ run: HostChildren.Run, id: String, asking: Bool) {
        let details: [String: Any] = ["shepherdParentMessage": asking ? "Which option?" : "Progress", "needsReply": asking, "options": ["A", "B"]]
        runtime.receive(run, ["type": "tool_execution_end", "toolCallId": id, "toolName": "shepherd_parent_message", "result": ["details": details]])
    }

    @Test(arguments: [true, false])
    func handoffRetainsExplicitEffortWithoutPromotingDefaults(_ explicit: Bool) throws {
        let original = try runtime(), adopted = try runtime()
        defer { original.shutdown(); adopted.shutdown() }
        let run = fixture(original)
        run.thinking = "high"
        run.requestedThinking = explicit ? "high" : nil
        run.state = "complete"; run.exited = true
        let saved = try #require(original.handoff())
        adopted.adopt(try JSONDecoder().decode(HostChildren.Handoff.self, from: JSONEncoder().encode(saved)))
        let restored = try adopted.get(run.id)
        #expect(restored.thinking == "high")
        #expect(restored.requestedThinking == run.requestedThinking)
    }

    @Test func progressAndFailedExitPreserveAnUnconsumedQuestion() throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        message(runtime, run, id: "ask", asking: true)
        run.pendingAnswer = ("first/ask", "A")
        message(runtime, run, id: "progress", asking: false)
        runtime.receive(run, ["type": "message_start", "message": ["role": "user", "content": "unrelated"]])
        runtime.finish(run, code: 1, signal: nil)
        #expect(run.state == "failed")
        #expect(run.needsReply && run.questionID == "first/ask")
        #expect(run.questionText == "Which option?" && run.questionOptions == ["A", "B"])
        #expect(runtime.pending[run.id]?.question == true)
        #expect(throws: HostChildren.Failure.self) {
            _ = try runtime.answer(run, "A", question: "obsolete/ask", mode: nil, cancellation: nil)
        }
        try Data().write(to: URL(fileURLWithPath: run.sessionFile))
        // This fixture deliberately has no engine. A failed launch cannot consume the answer.
        #expect(throws: ChildLauncher.Unavailable.self) {
            _ = try runtime.answer(run, "A", question: "first/ask", mode: nil, cancellation: nil)
        }
        #expect(run.needsReply && run.questionID == "first/ask")
        #expect(run.closed.isOpen && run.token == nil)
    }

    @Test func onlyMatchingConsumptionOrResumeAcknowledgementClearsAQuestion() throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        message(runtime, run, id: "ask", asking: true)
        run.pendingAnswer = ("first/ask", "A")
        run.waiting["steer"] = HostChildren.CommandWaiter(ChildGate())
        runtime.receive(run, ["type": "response", "id": "steer", "success": true])
        #expect(run.needsReply)
        runtime.receive(run, ["type": "message_end", "message": ["role": "user", "content": [["type": "text", "text": "A"]]]])
        #expect(!run.needsReply && run.questionID == nil)
        message(runtime, run, id: "next", asking: true)
        run.resumePrompt = ("prompt", "first/next")
        run.waiting["prompt"] = HostChildren.CommandWaiter(ChildGate())
        runtime.receive(run, ["type": "response", "id": "prompt", "success": true])
        #expect(!run.needsReply && run.questionID == nil)
    }

    @Test(arguments: ["agent_start", "turn_start", "message_start"])
    func resumedAnswerConsumedBeforeExitIsNotOfferedAgain(_ frame: String) throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        message(runtime, run, id: "ask", asking: true)
        let question = try #require(run.questionID)
        let gate = ChildGate()
        run.resumePrompt = ("prompt", question)
        run.launchPromptID = "prompt"
        run.waiting["prompt"] = HostChildren.CommandWaiter(gate)
        runtime.receive(run, ["type": frame], expected: ChildGate())
        runtime.receive(run, ["type": frame, "operationID": "older"], expected: run.closed)
        #expect(run.needsReply && !gate.isOpen)
        runtime.receive(run, ["type": frame, "operationID": "prompt", "message": ["role": "user", "content": "A"]], expected: run.closed)
        runtime.finish(run, code: 1, signal: nil)
        #expect(gate.isOpen && !run.needsReply && run.questionID == nil)
        #expect(runtime.pending[run.id]?.question == false)
        #expect(throws: HostChildren.Failure.self) {
            _ = try runtime.answer(run, "A", question: question, mode: nil, cancellation: nil)
        }
    }

    @Test func overlappingToolsRetainRunningActivityAndStaleCallbacksCannotCloseTheAttempt() throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        let stale = ChildGate()
        runtime.receive(run, ["type": "tool_execution_start", "toolCallId": "a", "toolName": "bash", "args": ["command": "fixture"]])
        runtime.receive(run, ["type": "tool_execution_start", "toolCallId": "b", "toolName": "read"])
        runtime.receive(run, ["type": "tool_execution_end", "toolCallId": "b", "toolName": "read"])
        runtime.receive(run, ["type": "tool_execution_end", "toolCallId": "a", "toolName": "bash"], expected: stale)
        runtime.finish(run, code: 1, signal: nil, expected: stale)
        runtime.stop(run, expected: stale)
        #expect(run.currentTool == "bash" && run.lastActivity?["preview"] as? String == "fixture")
        #expect(run.lastActivity?["kind"] as? String == "running")
        #expect(!run.closed.isOpen && !run.exited && !run.cancelled)
        runtime.receive(run, ["type": "tool_execution_end", "toolCallId": "a", "toolName": "bash"])
        #expect(run.currentTool == nil && run.toolCalls == 2)
    }

    @Test func reservationSurvivesContendersAndCancellationDuringForkPreparation() async throws {
        let entered = ChildGate(), release = ChildGate(), stopped = ChildGate()
        let runtime = try runtime { entered.open(); release.wait(timeout: 5); return [] }
        defer { release.open(); runtime.shutdown() }
        let launch = Task.detached {
            try runtime.queueStart(requestID: "one", text: "test", images: [])
        }
        try await eventually("fork preparation") { entered.isOpen }
        let run = try #require(runtime.lock.withLock { runtime.runs.values.first })
        let token = try #require(runtime.lock.withLock { run.token })
        #expect(throws: HostChildren.Failure.self) { try runtime.lock.withLock { try runtime.takeWriter(run) } }
        #expect(runtime.lock.withLock { run.token } == token)
        let duplicate = Task.detached { try runtime.queueStart(requestID: "one", text: "test", images: []) }
        Thread.detachNewThread { runtime.cancel(run); stopped.open() }
        try await eventually("cancel reserved launch") { runtime.lock.withLock { run.cancelled } }
        release.open()
        await #expect(throws: HostChildren.Failure.self) { try await launch.value }
        await #expect(throws: HostChildren.Failure.self) { try await duplicate.value }
        try await eventually("stop release") { stopped.isOpen }
        #expect(runtime.runs.count == 1 && run.state == "stopped")
        #expect(run.closed.isOpen && run.starting?.isOpen == true && run.process == nil && run.token == nil)
        #expect(!FileManager.default.fileExists(atPath: run.dir.appendingPathComponent("writer").path))
    }

    /// A crash or power loss leaves the writer folder behind: a resume takes it over unless its owner still runs.
    @Test(arguments: ["dead owner", "written before this boot", "no owner file", "no owner file yet", "unreadable"])
    func aLeaseLeftByACrashIsTakenOver(_ left: String) throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        let folder = run.dir.appendingPathComponent("writer"), owner = folder.appendingPathComponent("owner.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let old: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1)]
        switch left {
        // No process has a pid this high.
        case "dead owner": try Data(#"{"pid":99999999,"token":"old"}"#.utf8).write(to: owner)
        case "written before this boot":
            // Its pid is another process's by now: this one stands in for it.
            try Data(#"{"pid":\#(getpid()),"token":"old"}"#.utf8).write(to: owner)
            try FileManager.default.setAttributes(old, ofItemAtPath: owner.path)
        case "no owner file": try FileManager.default.setAttributes(old, ofItemAtPath: folder.path)
        case "unreadable": try Data("{".utf8).write(to: owner)
        default: break
        }
        if ["no owner file yet", "unreadable"].contains(left) {
            #expect(throws: HostChildren.Failure.self) { try runtime.lock.withLock { try runtime.takeWriter(run) } }
            #expect(run.token == nil)
        } else {
            try runtime.lock.withLock { try runtime.takeWriter(run) }
            #expect(run.token != nil)
            runtime.releaseWriter(run)
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func silenceIsMeasuredInTimeAwake() throws {
        var now = 5_000.0
        let runtime = try runtime(awakeClock: { now })
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        run.process = ChildProcess(argv: ["/usr/bin/true"], environment: [:], cwd: run.cwd)
        defer { run.process = nil }
        runtime.receive(run, ["type": "tool_execution_end", "toolCallId": "a", "toolName": "read"])
        #expect(run.lastOutputAt == 5_000)
        // However far the wall clock moved, a moment awake is a moment of silence.
        now += 1
        #expect(runtime.stalledReason(run) == nil)
        now += HostChildren.stallBound * 1000
        #expect(runtime.stalledReason(run) != nil)
    }

    @Test func aQueuedHelpersLimitsCountOnlyThisLaunchAndItsNewTokens() throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        run.queueRequestID = "queued"
        run.turns = 300; run.launchCounts = (0, 300); run.tokens = 5_000_000
        #expect(runtime.queuedLimit(run, now: run.startedAt) == nil)
        runtime.receive(run, ["type": "message_end", "message": ["role": "assistant", "stopReason": "stop",
                                                                 "usage": ["totalTokens": 900_000, "cacheRead": 850_000]]])
        #expect(run.tokens == 5_900_000 && run.launchTokens == 50_000)
        #expect(runtime.queuedLimit(run, now: run.startedAt) == nil)
        run.launchTokens = 1_000_000
        runtime.tick()
        #expect(run.stalled, "stopped by the host, so it ends failed and its row says why")
        runtime.finish(run, code: 0, signal: nil)
        #expect(run.state == "failed")
    }

    @Test(arguments: [AgentEngine.kestrel, .muse], [NativeSubagentAction.pause, .continue])
    func onlyAPiHelperCanPause(_ engine: AgentEngine, _ action: NativeSubagentAction) throws {
        let runtime = try runtime()
        defer { runtime.shutdown() }
        let run = fixture(runtime)
        run.engine = engine
        let failure = #expect(throws: HostChildren.Failure.self) {
            try runtime.appCommand(runID: run.id, action: action, text: nil, mode: nil)
        }
        #expect(failure?.description.contains("can’t pause") == true)
        #expect(!run.paused && run.waiting.isEmpty)
    }

    @Test func nonreadingChildCannotBlockACommandOrClose() throws {
        let process = ChildProcess(argv: ["/bin/sh", "-c", "kill -STOP $$"], environment: [:], cwd: try scratch.make().path)
        let closed = ChildGate()
        process.onClose = { _, _ in closed.open() }
        try process.start()
        let watchdog = DispatchWorkItem { process.signal(SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        defer {
            watchdog.cancel()
            process.signal(SIGKILL)
            #expect(closed.wait(timeout: 5))
        }
        let before = ContinuousClock.now
        #expect(!process.send(["message": String(repeating: "x", count: 1024 * 1024)], timeout: 0.1))
        process.closeInput()
        #expect(ContinuousClock.now - before < .seconds(2))
        #expect(!process.send(["type": "abort"]))
    }
}
