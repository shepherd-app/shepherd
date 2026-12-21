import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Helpers of a thread whose harness has no child runtime of its own (Kestrel): the host runs them (`HostChildren`), on
/// whichever harness their model names, with the same tools, rows, questions, notices and controls as a pi thread's.
/// Real Kestrel threads and helpers against the scripted provider (`engine-provider.mjs`), and a real pi for a pi helper.
@Suite("Helpers across harnesses", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct HostChildrenTests {
    static var subagents: AgentLaunchSettings {
        var settings = AgentLaunchSettings()
        settings.nativeSubagents = true
        return settings
    }

    static func json(_ value: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    /// The parent's tool call: what the scripted provider makes the model call.
    static func call(_ tool: String, _ arguments: [String: Any]) -> String { "call \(tool) \(json(arguments))" }

    static func row(_ snapshot: NativeThreadSnapshot) -> ChildRun? { snapshot.subagents?.first }

    static func transcript(_ thread: KestrelThread, _ snapshot: NativeThreadSnapshot, runID: String) async throws -> [NativeThreadMessage] {
        guard case .transcript(let page) = try await thread.request(.subagentTranscript(expectedSessionID: snapshot.piSessionID, runID: runID)) else {
            Issue.record("no transcript page")
            return []
        }
        return page.messages
    }

    @Test func aKestrelThreadsKestrelHelperAsksItsParentAndFinishesWithTheAnswer() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread(launch: Self.subagents)
        let ready = try await thread.ready()
        let question = Self.call("shepherd_parent_message", ["message": "Which file?", "needsReply": true, "short": "which file"])
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": question, "agent": "scout", "name": "finder", "model": "kestrel:fixture/fixture"]), from: ready)

        // The helper asks; its row says so, and the question wakes the parent with a notice it never shows.
        let asked = try await thread.settled("the helper's question") { Self.row($0)?.needsAttention == true && $0.messages.count >= 5 }
        let run = try #require(Self.row(asked))
        #expect(run.model == "kestrel:fixture/fixture")
        #expect(run.role == "scout" && run.name == "finder")
        #expect(run.question?.text == "Which file?")
        #expect(run.question?.short == "which file")
        #expect(run.sessionFile?.hasSuffix("session.harness-transcript") == true)
        #expect(!asked.messages.contains { $0.blocks.contains { $0.text.contains("Needs reply") } }, "the notice is the model's, not the thread's")

        // The parent answers with the question's id; the helper resumes and finishes.
        let questionID = "\(try #require(run.attempt))/call_shepherd_parent_message"
        _ = try await thread.send(Self.call("shepherd_child_resume", ["id": run.runID, "message": "a.txt", "questionID": questionID]), from: asked)
        let done = try await thread.settled("the helper's answer") { Self.row($0)?.state == "complete" && Self.row($0)?.needsAttention == false }
        let finished = try #require(Self.row(done))
        #expect(finished.output == "ok")
        #expect(finished.result?.tools == 1)

        // Its transcript reads in the inspector: the task, the question it asked, the answer and its reply.
        let messages = try await Self.transcript(thread, done, runID: finished.runID)
        let texts = messages.flatMap { $0.blocks.map(\.text) }
        #expect(texts.contains(question))
        #expect(texts.contains("a.txt"))
        #expect(messages.last?.role == "assistant" && messages.last?.blocks.last?.text == "ok")
    }

    @Test func aKestrelThreadRunsAPiHelper() async throws {
        let staged = try #require(StagedPiEngine.found)
        let directory = try makeScratchDirectory("children-pi")
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let pi = PiSetup(engine: .bundled(engine),
                         home: directory.appendingPathComponent("pi"), userHome: directory.appendingPathComponent("home").path)
        let kestrel = try await KestrelHost.launch(pi: pi)
        defer { kestrel.stop() }
        try pi.files.install()
        let port = try #require(kestrel.engine.environment["HARNESS_BASE_URL"])
        try """
            {"providers":{"fixture":{"baseUrl":"\(port)","api":"openai-completions","apiKey":"fixture-key",\
            "models":[{"id":"fixture","name":"fixture","reasoning":true,"input":["text"],"contextWindow":64000,"maxTokens":1024}]}}}
            """.write(to: pi.files.directory.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)

        let thread = try await kestrel.startThread(launch: Self.subagents)
        let ready = try await thread.ready()
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "tool run", "agent": "worker", "model": "fixture/fixture"]), from: ready)
        let done = try await thread.settled("the pi helper's result") { Self.row($0)?.state == "complete" && $0.messages.count >= 5 }
        let run = try #require(Self.row(done))
        #expect(run.model == "fixture/fixture", "a bare model runs on pi")
        #expect(run.sessionFile?.hasSuffix("session.jsonl") == true)
        #expect(run.output == "tool done")
        #expect(run.result?.tools == 1, "its bash call")
        let messages = try await Self.transcript(thread, done, runID: run.runID)
        #expect(messages.contains { $0.role == "toolResult" })
    }

    @Test func aWorkflowOnAKestrelThreadRunsItsHelpersAndReportsBack() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread(launch: Self.subagents)
        let ready = try await thread.ready()
        let script = #"const [a, b] = await Promise.all([runs.run("a", {task: "first", model: "kestrel:fixture/fixture"}), runs.run("b", {task: "second", model: "kestrel:fixture/fixture"})]); return {a: a.output, b: b.state};"#
        _ = try await thread.send(Self.call("shepherd_workflow", ["workflowScript": script, "async": false]), from: ready)
        let done = try await thread.settled("the workflow's result") {
            $0.messages.last?.blocks.last?.text.contains("\"state\":\"complete\"") == true && $0.subagents?.count == 2
                && $0.subagents?.allSatisfy { $0.state == "complete" } == true
        }
        let answer = try #require(done.messages.last?.blocks.last?.text)
        #expect(answer.contains(#""output":{"a":"ok","b":"complete"}"#), "\(answer)")
        #expect(done.subagents?.count == 2)
        #expect(done.subagents?.allSatisfy { $0.state == "complete" && $0.step != nil } == true)

        // A script that loops without yielding is stopped, as pi's two-second limit stops it.
        _ = try await thread.send(Self.call("shepherd_workflow", ["workflowScript": "while (true) {}", "async": false]), from: done)
        let stuck = try await thread.settled("the stopped script") { $0.messages.last?.blocks.last?.text.contains("timed out") == true }
        #expect(stuck.messages.last?.blocks.last?.text.contains("Workflow script failed: Script execution timed out after 2000ms") == true)
    }

    @Test func theCardsStopAndMessageAHelperOnAKestrelThread() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread(launch: Self.subagents)
        let ready = try await thread.ready()
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "slow work", "model": "kestrel:fixture/fixture", "delivery": "report"]), from: ready)
        let running = try await thread.snapshot("the helper at work") { Self.row($0)?.state == "running" }
        let run = try #require(Self.row(running))
        let stop = try await thread.request(.subagentCommand(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID(),
                                                             runID: run.runID, action: .cancel))
        #expect(stop.failureCode == nil)
        let stopped = try await thread.snapshot("the stopped helper") { Self.row($0)?.state == "stopped" }
        let reply = try await thread.request(.subagentCommand(expectedSessionID: stopped.piSessionID, generation: stopped.generation, operationID: UUID(),
                                                              runID: run.runID, action: .message, text: "carry on"))
        #expect(reply.failureCode == nil)
        let resumed = try await thread.snapshot("the helper resumed with the message") { Self.row($0)?.state == "complete" }
        let messages = try await Self.transcript(thread, resumed, runID: run.runID)
        #expect(messages.last { $0.role == "user" }?.origin == .user, "the person's message reads as theirs, not the parent's")
    }

    @Test func aPiThreadRunsAKestrelHelperThatAsksAndIsAnswered() async throws {
        let staged = try #require(StagedPiEngine.found)
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let parent = try await RealPi.launch(engine: engine, nativeChildren: true, on: kestrel.host,
                                             environment: [KestrelLaunch.childKey: KestrelLaunch.childLaunch(kestrel.engine)])
        defer { parent.stop() }
        let ready = try await parent.ready()
        let question = Self.call("shepherd_parent_message", ["message": "Which branch?", "needsReply": true])
        _ = try await parent.send(Self.call("shepherd_child_start", ["task": question, "agent": "scout", "model": "kestrel:fixture/fixture"]), from: ready)
        let asked = try await parent.snapshot("the Kestrel helper's question") { !$0.running && Self.row($0)?.needsAttention == true }
        let run = try #require(Self.row(asked))
        #expect(run.model == "kestrel:fixture/fixture")
        #expect(run.question?.text == "Which branch?")
        #expect(run.sessionFile?.hasSuffix("session.harness-transcript") == true)

        let questionID = "\(try #require(run.attempt))/call_shepherd_parent_message"
        _ = try await parent.send(Self.call("shepherd_child_resume", ["id": run.runID, "message": "main", "questionID": questionID]), from: asked)
        let done = try await parent.snapshot("the Kestrel helper's answer") { !$0.running && Self.row($0)?.state == "complete" && Self.row($0)?.needsAttention == false }
        #expect(Self.row(done)?.output == "ok")
        guard case .transcript(let page) = try await parent.request(.subagentTranscript(expectedSessionID: done.piSessionID, runID: run.runID)) else {
            Issue.record("no transcript page")
            return
        }
        #expect(page.messages.flatMap { $0.blocks.map(\.text) }.contains("main"))
    }

    @Test func aKestrelThreadsHelpersAreThereAfterTheHostRestartsAndResume() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread(launch: Self.subagents)
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "first task", "name": "keeper", "model": "kestrel:fixture/fixture"]),
                                  from: try await thread.ready())
        let done = try await thread.settled("the helper's result") { Self.row($0)?.state == "complete" && $0.messages.count >= 5 }
        let run = try #require(Self.row(done))

        let restarted = try await kestrel.restart()
        defer { restarted.stop() }
        let reopened = try await restarted.respawn(thread.agent, settings: Self.subagents)
        let after = try await reopened.settled("the helper's row again") { Self.row($0)?.runID == run.runID }
        let kept = try #require(Self.row(after))
        #expect(kept.state == "complete" && kept.output == "ok" && kept.name == "keeper")

        _ = try await reopened.send(Self.call("shepherd_child_resume", ["id": run.runID, "message": "second task"]), from: after)
        let resumed = try await reopened.settled("the resumed helper") { s in
            Self.row(s)?.state == "complete" && (Self.row(s)?.attempt ?? "") != (run.attempt ?? "")
        }
        let messages = try await Self.transcript(reopened, resumed, runID: run.runID)
        let texts = messages.flatMap { $0.blocks.map(\.text) }
        #expect(texts.contains("first task") && texts.contains("second task"), "the resumed helper keeps its conversation")
    }

    @Test func settingsLimitAKestrelThreadsHelpersAndAForkCarriesItsConversation() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        var settings = Self.subagents
        // Settings ▸ Agents ▸ Subagents: run at most one, on Kestrel's fixture model, with the parent's conversation.
        settings.childEnvironment = ["SHEPHERD_CHILD_CONCURRENCY": "1", "SHEPHERD_CHILD_MODEL": "kestrel:fixture/fixture", "SHEPHERD_CHILD_CONTEXT": "fork"]
        let thread = try await kestrel.startThread(launch: settings)
        var snapshot = try await thread.ready()
        _ = try await thread.send("remember the word heron", from: snapshot)
        snapshot = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }

        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "slow work", "delivery": "report"]), from: snapshot)
        snapshot = try await thread.settled("the first helper at work") { $0.subagents?.first?.state == "running" && $0.messages.count >= 5 }
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "second"]), from: snapshot)
        let refused = try await thread.settled("the second start's answer") { $0.messages.count >= 8 }
        let answer = refused.messages.last { $0.role == "toolResult" }?.blocks.map(\.text).joined() ?? ""
        #expect(answer.contains("1 helpers are already running"), "\(answer)")

        let done = try await thread.settled("the first helper's result") { $0.subagents?.first?.state == "complete" }
        let run = try #require(done.subagents?.first)
        #expect(run.model == "kestrel:fixture/fixture", "the Settings model")
        #expect(run.context == "background", "a card says how it runs, as a pi thread's does")
        let messages = try await Self.transcript(thread, done, runID: run.runID)
        #expect(messages.contains { $0.blocks.contains { $0.text == "remember the word heron" } }, "the fork starts from the parent's conversation")
    }
}
