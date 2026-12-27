import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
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

    /// A host whose Settings have Kestrel on, as one with a Kestrel thread does: a helper's named model starts only on a
    /// harness that is on (`HostChildren.resolveModel`).
    static func kestrelHost(pi: PiSetup = .app) async throws -> KestrelHost {
        let kestrel = try await KestrelHost.launch(pi: pi)
        kestrel.host.server.setHarnesses(["kestrel": true])
        return kestrel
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

    @Test func goalContinuationConsumesTheChildResultBeforeTheNextModelRequest() async throws {
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        kestrel.host.server.setGoalsEnabled(true)
        var launch = Self.subagents
        launch.goals = true
        let thread = try await kestrel.startThread(launch: launch)
        let ready = try await thread.snapshot("goal commands") { $0.commands?.contains { $0.name == "goal" } == true }
        _ = try await thread.send("/goal", from: ready)
        let on = try await thread.snapshot("goal ready") { $0.goal?.state == .ready }
        _ = try await thread.send("slow hold for result", from: on)
        let runtime = try #require(HostChildren.runtime(for: thread.agent.id.rawValue))
        try await eventually("parent working") { runtime.lock.withLock { runtime.parentWorking } }
        runtime.enqueueNotice("fixture", "goal handoff marker")
        let met = try await thread.settled("goal received the handoff") { $0.goal?.state == .met }
        #expect(met.goal?.summary == "saw one handoff")
        #expect(runtime.lock.withLock { runtime.pending.isEmpty })
    }

    /// With subagent display off no row says a helper is running: the runtime does. A report-only result then starts no
    /// turn, and the restart still follows its delivery.
    @Test func aReplacedKeyWaitsForAHelperNoRowShows() async throws {
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        var launch = Self.subagents
        launch.subagentDisplay = false
        let thread = try await kestrel.startThread(launch: launch)
        let agentID = thread.agent.id, tabID = thread.agent.tabID, paneID = try #require(thread.agent.paneID)
        func engine() -> SessionID? { server.state.tabs.first { $0.id == tabID }?.layout.leaf(withID: paneID)?.sessionID }
        let release = #"n=0; while [ ! -f release ] && [ $n -lt 600 ]; do sleep 0.1; n=$((n+1)); done"#
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": Self.call("shell", ["command": release]),
                                                                     "model": "kestrel:fixture/fixture", "delivery": "report"]),
                                  from: try await thread.ready())
        let started = try await thread.settled("the parent's turn over") { $0.messages.contains { $0.role == "toolResult" } }
        #expect(Self.row(started) == nil)
        let runtime = try #require(HostChildren.runtime(for: agentID.rawValue))
        #expect(runtime.lock.withLock { runtime.runs.values.contains { $0.live } })

        let first = engine()
        await server.kestrelKeyChanged(provider: "fixture")
        let waiting = try await server.enqueue { server.harnessSwitches[agentID] == nil && server.staleKeyEngines[agentID] != nil }
        #expect(waiting && engine() == first)
        #expect(runtime.lock.withLock { runtime.runs.values.contains { $0.live } })

        try Data().write(to: kestrel.project.appendingPathComponent("release"))
        try await eventually("the engine to start again", timeout: .seconds(60)) { engine() != first }
        #expect(runtime.lock.withLock { runtime.runs.values.allSatisfy { $0.state == "complete" } })
        try await eventually("the restart to finish", timeout: .seconds(60)) {
            try await server.enqueue { server.harnessSwitches[agentID] == nil }
        }
    }

    @Test func aKestrelThreadsKestrelHelperAsksItsParentAndFinishesWithTheAnswer() async throws {
        let kestrel = try await Self.kestrelHost()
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

    /// Write the same Markdown the profile form saves. A call overrides the profile, which overrides the default.
    static func fixtureProfile(in folder: URL, model: String?) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var profile = SubagentProfileText("---\nname: picked\ndescription: Run a fixture task\n---\nFollow the task.\n")
        profile.set("model", scalar: model)
        try profile.text.write(to: folder.appendingPathComponent("picked.md"), atomically: true, encoding: .utf8)
    }

    @Test(arguments: ["call", "profile", "default"])
    func aKestrelThreadRunsAPiHelper(_ source: String) async throws {
        let staged = try #require(StagedPiEngine.found)
        let directory = try makeScratchDirectory("children-pi")
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let pi = PiSetup(engine: .bundled(engine),
                         home: directory.appendingPathComponent("pi"), userHome: directory.appendingPathComponent("home").path)
        let kestrel = try await Self.kestrelHost(pi: pi)
        defer { kestrel.stop() }
        try pi.files.install()
        let port = try #require(kestrel.engine.environment["HARNESS_BASE_URL"])
        try """
            {"providers":{"fixture":{"baseUrl":"\(port)","api":"openai-completions","apiKey":"fixture-key",\
            "models":[{"id":"fixture","name":"fixture","reasoning":true,"input":["text"],"contextWindow":64000,"maxTokens":1024}]}}}
            """.write(to: pi.files.directory.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)

        let piModel = "fixture/fixture", other = "kestrel:fixture/fixture"
        try Self.fixtureProfile(in: pi.files.sharedSubagents, model: source == "default" ? nil : source == "profile" ? piModel : other)
        var settings = Self.subagents
        settings.childEnvironment = ["SHEPHERD_CHILD_MODEL": source == "default" ? piModel : other]
        let thread = try await kestrel.startThread(launch: settings)
        let ready = try await thread.ready()
        var call = ["task": "tool run", "agent": "picked"]
        // A profile's and Settings' bare id is a picker's Pi row. A call names Pi: bare, it would be this thread's Kestrel,
        // which offers the same model (`HostChildLaunchTests`).
        if source == "call" { call["model"] = "pi:" + piModel }
        _ = try await thread.send(Self.call("shepherd_child_start", call), from: ready)
        let done = try await thread.settled("the pi helper's result") { Self.row($0)?.state == "complete" && $0.messages.count >= 5 }
        let run = try #require(Self.row(done))
        #expect(run.model == "fixture/fixture", "it runs on pi")
        #expect(run.sessionFile?.hasSuffix("session.jsonl") == true)
        #expect(run.output == "tool done")
        #expect(run.result?.tools == 1, "its bash call")
        let messages = try await Self.transcript(thread, done, runID: run.runID)
        #expect(messages.contains { $0.role == "toolResult" })
    }

    @Test func aWorkflowOnAKestrelThreadRunsItsHelpersAndReportsBack() async throws {
        let kestrel = try await Self.kestrelHost()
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

    @Test func aCutAnswerAndWorkflowResultSayWhereTheRestIs() async throws {
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread(launch: Self.subagents)
        let ready = try await thread.ready()
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "long 20000", "model": "kestrel:fixture/fixture"]), from: ready)
        // Rows are published up to 0.4 s behind the helper, so its notice can be answered before its row shows.
        let told = try await thread.settled("the cut answer's notice") {
            Self.row($0)?.state == "complete" && $0.messages.last?.blocks.last?.text.hasPrefix("read: ") == true
        }
        let run = try #require(Self.row(told))
        let file = try #require(run.sessionFile)
        let notice = try #require(told.messages.last?.blocks.last?.text)
        let mark = "[Cut at 16 KiB. The full conversation is in \(file)]"
        #expect(notice.contains("\(mark)\nSession: \(file)\nAttempt: "), "\(notice)")
        let runtime = try #require(HostChildren.runtime(for: thread.agent.id.rawValue))
        let output = try #require(runtime.lock.withLock { runtime.runs[run.runID]?.output })
        #expect(output.utf8.count <= HostChildren.maxText)
        #expect(output.hasSuffix("\n\(mark)"))

        _ = try await thread.send(Self.call("shepherd_workflow", ["workflowScript": "return 'x'.repeat(20000);"]), from: told)
        _ = try await thread.settled("the cut workflow result's notice") {
            $0.messages.last?.blocks.last?.text.contains("returns the whole output.]") == true
        }
    }

    @Test func theCardsStopAndMessageAHelperOnAKestrelThread() async throws {
        let kestrel = try await Self.kestrelHost()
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

    @Test func aPiThreadRunsAReadOnlyClaudeHelper() async throws {
        let staged = try #require(StagedPiEngine.found)
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let dir = try makeScratchDirectory("pi-claude")
        defer { try? FileManager.default.removeItem(at: dir) }
        // Stand in for --claude-rpc. Never start Claude or open an account.
        let adapter = dir.appendingPathComponent("adapter")
        let script = """
            #!/bin/sh
            exec "\(engine.node.path)" --input-type=module -e '
            import { createInterface } from "node:readline";
            import { writeFileSync } from "node:fs";
            const args = process.argv.slice(1);
            const value = key => args[args.indexOf(key) + 1];
            const emit = frame => console.log(JSON.stringify(frame));
            const model = {provider:"anthropic", id:value("--model")};
            const tools = value("--helper").split(",");
            emit({type:"extension_ui_request", method:"notify", message:JSON.stringify({shepherdChildTools:tools})});
            for await (const line of createInterface({input:process.stdin})) {
              const {type,id} = JSON.parse(line);
              emit({type:"response", id, success:true, data:{model, models:[model]}});
              if (type === "prompt") {
                const text = [args[0], model.id, value("--tools"), value("--thinking")].join(" ");
                const message = {role:"assistant", stopReason:"stop", content:[{type:"text",text}]};
                writeFileSync(value("--session"), JSON.stringify(message) + "\\n");
                emit({type:"message_end", message});
                emit({type:"agent_settled"});
              }
            }
            ' -- "$@"
            """
        try script.write(to: adapter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)
        let setup = Self.json(["command": adapter.path, "binary": "/fixture/claude", "home": dir.path, "tools": ClaudeHarness.helperTools] as [String: Any])
        let parent = try await RealPi.launch(engine: engine, nativeChildren: true, environment: ["SHEPHERD_CLAUDE_CHILD": setup])
        defer { parent.stop() }
        // No default profiles ship: a space's own read-only one, as the profile form saves it.
        let agents = parent.project.appendingPathComponent(".shepherd/agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        var profile = SubagentProfileText("---\nname: reader\ndescription: Read only\n---\nInspect and report.\n")
        profile.set("tools", list: ["read", "grep", "find", "ls"])
        try profile.text.write(to: agents.appendingPathComponent("reader.md"), atomically: true, encoding: .utf8)
        let ready = try await parent.ready()
        let model = "claude:anthropic/claude-opus-5-6"
        _ = try await parent.send(Self.call("shepherd_child_start", ["task": "inspect", "agent": "reader", "model": model + ":minimal", "delivery": "report"]), from: ready)
        let answer = try await parent.settled("the helper start reply") { $0.messages.last?.role == "assistant" }
        let reply = answer.messages.last?.blocks.last?.text ?? ""
        try #require(reply.contains(model), "Pi did not start the requested helper: \(reply)")
        let done = try await parent.snapshot("the Claude helper's result") { Self.row($0)?.isTerminal == true }
        let run = try #require(Self.row(done))
        try #require(run.state == "complete", "Claude helper did not finish: \(run.exitReason ?? run.state)")
        #expect(run.model == model)
        #expect(run.sessionFile?.hasSuffix("/messages.jsonl") == true)
        let expected = "--claude-rpc claude-opus-5-6 Glob,Grep,Read low"
        #expect(run.output == expected)
        guard case .transcript(let page) = try await parent.request(.subagentTranscript(expectedSessionID: done.piSessionID, runID: run.runID)) else {
            Issue.record("no Claude helper transcript")
            return
        }
        #expect(page.messages.flatMap { $0.blocks.map(\.text) }.contains(expected))
    }

    @Test(arguments: ["call", "profile", "default"])
    func aPiThreadRunsAKestrelHelperThatAsksAndIsAnswered(_ source: String) async throws {
        let staged = try #require(StagedPiEngine.found)
        let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        let picked = "kestrel:fixture/fixture", other = "fixture/fixture"
        let profiles = kestrel.host.dir.appendingPathComponent("profiles")
        try Self.fixtureProfile(in: profiles, model: source == "default" ? nil : source == "profile" ? picked : other)
        let parent = try await RealPi.launch(engine: engine, nativeChildren: true, on: kestrel.host,
                                             environment: [KestrelLaunch.childKey: KestrelLaunch.childLaunch(kestrel.engine),
                                                           "SHEPHERD_SUBAGENTS_DIR": profiles.path,
                                                           "SHEPHERD_CHILD_MODEL": source == "default" ? picked : other])
        defer { parent.stop() }
        let ready = try await parent.ready()
        let question = Self.call("shepherd_parent_message", ["message": "Which branch?", "needsReply": true])
        var call = ["task": question, "agent": "picked"]
        if source == "call" { call["model"] = picked }
        _ = try await parent.send(Self.call("shepherd_child_start", call), from: ready)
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
        let kestrel = try await Self.kestrelHost()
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

    @Test func settingsShapeAKestrelThreadsHelpersAndAForkCarriesItsConversation() async throws {
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        var settings = Self.subagents
        // Settings ▸ Agents ▸ Subagents: on Kestrel's fixture model, with the parent's conversation.
        settings.childEnvironment = ["SHEPHERD_CHILD_MODEL": "kestrel:fixture/fixture", "SHEPHERD_CHILD_CONTEXT": "fork"]
        let thread = try await kestrel.startThread(launch: settings)
        var snapshot = try await thread.ready()
        _ = try await thread.send("remember the word heron", from: snapshot)
        snapshot = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }

        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "slow work", "delivery": "report"]), from: snapshot)
        snapshot = try await thread.settled("the first helper at work") { $0.subagents?.first?.state == "running" && $0.messages.count >= 5 }
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "second"]), from: snapshot)
        let second = try await thread.settled("the second start's answer") { $0.messages.count >= 8 }
        let answer = second.messages.last { $0.role == "toolResult" }?.blocks.map(\.text).joined() ?? ""
        #expect(answer.contains("native-") && !answer.contains("already running"), "\(answer)")

        let done = try await thread.settled("the first helper's result") { $0.subagents?.first?.state == "complete" }
        let run = try #require(done.subagents?.first)
        #expect(run.model == "kestrel:fixture/fixture", "the Settings model")
        #expect(run.context == "background", "a card says how it runs, as a pi thread's does")
        let messages = try await Self.transcript(thread, done, runID: run.runID)
        #expect(messages.contains { $0.blocks.contains { $0.text == "remember the word heron" } }, "the fork starts from the parent's conversation")
    }

    /// Run in subagent: a message queued behind a Kestrel thread's turn starts a helper instead of reaching the parent.
    @Test func aQueuedMessageRunsInASubagentOnAKestrelThread() async throws {
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        var settings = Self.subagents
        settings.childEnvironment = ["SHEPHERD_CHILD_MODEL": "kestrel:fixture/fixture"]
        let thread = try await kestrel.startThread(launch: settings)
        let ready = try await thread.ready()
        _ = try await thread.send("slow please", from: ready)
        let running = try await thread.snapshot("the parent at work") { $0.running }
        let queuedID = UUID()
        _ = try await thread.pi.send("look into the flaky test", operationID: queuedID, from: running)
        let queued = try await thread.snapshot("the queued message") { $0.queue?.items.contains { $0.id == queuedID } == true }
        let result = try await thread.request(.queue(expectedSessionID: queued.piSessionID, generation: queued.generation, operationID: UUID(),
                                                     action: .subagent(id: queuedID)))
        #expect(result.failureCode == nil, "\(result)")
        let done = try await thread.settled("the helper's result and the parent's own turn") { Self.row($0)?.state == "complete" }
        #expect(Self.row(done)?.output == "ok")
        #expect(!done.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "look into the flaky test" } },
                "the message went to the helper, not the parent")
        let messages = try await Self.transcript(thread, done, runID: try #require(Self.row(done)).runID)
        #expect(messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "look into the flaky test" } })
    }

    /// A Project worker on Kestrel: the host stops its activation's helpers with the activation, and a drain returns once
    /// they and the turn their result started are done. (Admission itself is the server's `admitProjectChild`, shared with
    /// pi's children extension; here the helpers are placed in the activation directly.)
    @Test func aKestrelProjectWorkersHelpersStopAndDrainWithTheirActivation() async throws {
        let kestrel = try await Self.kestrelHost()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let thread = try await kestrel.startThread(launch: Self.subagents)
        var snapshot = try await thread.ready()
        let runtime = try #require(HostChildren.runtime(for: thread.agent.id.rawValue))
        func activation(_ generation: String) -> ProjectChildScope {
            ProjectChildScope(key: ProjectExecutionKey(ownerID: UUID(), projectID: ProjectID(rawValue: "acme"), operationID: UUID()),
                              workerAgentID: thread.agent.id, sessionID: snapshot.piSessionID, generation: generation)
        }
        func place(_ runID: String, in scope: ProjectChildScope) {
            runtime.lock.withLock { runtime.runs[runID]?.projectScope = scope }
            runtime.publish()
        }
        func command(_ scope: ProjectChildScope, _ action: ProjectChildAction) async throws -> String? {
            try await withCheckedThrowingContinuation { done in
                server.queue.async { server.commandProjectChildren(scope, action: action, sweepChildren: true) { done.resume(returning: $0) } }
            }
        }

        let first = activation("one")
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "slow work", "model": "kestrel:fixture/fixture", "delivery": "report"]), from: snapshot)
        snapshot = try await thread.settled("the helper at work") { Self.row($0)?.state == "running" && $0.messages.count >= 4 }
        place(try #require(Self.row(snapshot)).runID, in: first)
        _ = try await thread.snapshot("its row in the activation") { Self.row($0)?.projectScope == first }
        #expect(try await command(first, .stop) == nil)
        snapshot = try await thread.snapshot("the helper stopped with its activation") { Self.row($0)?.state == "stopped" }
        #expect(runtime.scopeClosed(first), "the activation takes no more helpers")

        let second = activation("two")
        _ = try await thread.send(Self.call("shepherd_child_start", ["task": "slow work", "name": "drained", "model": "kestrel:fixture/fixture"]), from: snapshot)
        let running = try await thread.settled("the second helper at work") { $0.subagents?.contains { $0.name == "drained" && $0.state == "running" } == true }
        let drainedID = try #require(running.subagents?.first { $0.name == "drained" }).runID
        place(drainedID, in: second)
        #expect(try await command(second, .drain) == nil)
        #expect(runtime.lock.withLock { runtime.runs[drainedID]?.state } == "complete", "a drain returns once the helper is done")
        let after = try await thread.snapshot("after the drain") { _ in true }
        #expect(!after.running, "and once the turn its result started has ended")
        #expect(after.messages.last?.blocks.last?.text == "ok", "the parent's turn on the helper's result")
    }
}
