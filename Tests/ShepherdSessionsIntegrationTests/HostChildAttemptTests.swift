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

    private func runtime(parentMessages: @escaping () -> [[String: Any]] = { [] }) throws -> HostChildren {
        let root = try scratch.make("child-attempt")
        let profiles = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        try ChildProfiles.defaultFiles["worker.md"]?.write(to: profiles.appendingPathComponent("worker.md"), atomically: true, encoding: .utf8)
        let launcher = ChildLauncher(instructionsDirectory: root, userHome: root.path, environment: [:])
        let configuration = HostChildren.Configuration(agentID: AgentID(), parentEngine: .pi, owner: "fixture", cwd: root.path,
            root: root, subagents: profiles, defaults: .init(concurrency: 1), userHome: root.path, display: false, launcher: launcher,
            workflowWorker: [])
        let host = HostChildren.Host(parentModel: { ("fixture/model", nil) }, piModels: { [] }, parentMessages: parentMessages,
                                     publish: { _ in }, deliver: { _, _, done in done(.accepted) })
        let runtime = HostChildren(configuration: configuration, host: host)
        runtime.parentWorking = true
        return runtime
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
        run.waiting["steer"] = (ChildGate(), nil)
        runtime.receive(run, ["type": "response", "id": "steer", "success": true])
        #expect(run.needsReply)
        runtime.receive(run, ["type": "message_end", "message": ["role": "user", "content": [["type": "text", "text": "A"]]]])
        #expect(!run.needsReply && run.questionID == nil)
        message(runtime, run, id: "next", asking: true)
        run.resumePrompt = ("prompt", "first/next")
        run.waiting["prompt"] = (ChildGate(), nil)
        runtime.receive(run, ["type": "response", "id": "prompt", "success": true])
        #expect(!run.needsReply && run.questionID == nil)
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
        #expect(throws: HostChildren.Failure.self) { try runtime.capacity() }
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
