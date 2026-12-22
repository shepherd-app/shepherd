import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// What pi's Shepherd extensions give a thread (a question to the person, a goal, Settings ▸ Hooks, its title), on a real
/// Kestrel thread: the host runs them itself over Kestrel's RPC (`KestrelFeatures`), against the scripted provider.
@Suite("A Kestrel thread's questions, goals, hooks and title", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct KestrelInteractionTests {
    /// ask_user opens the thread's question dock with its options; the answer reaches the model, and a dismissed
    /// question is reported as no answer. Each ends as a question row in the thread.
    @Test func askUserWaitsForThePersonsAnswer() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send(#"call ask_user {"question":"Which color?","options":["Red","Blue"],"recommended":"Blue"}"#,
                                  from: try await thread.ready())
        let asking = try await thread.snapshot("the question") { !$0.dialogs.isEmpty }
        let dialog = try #require(asking.dialogs.first)
        #expect(dialog.title == "Which color?")
        #expect(dialog.options == ["Red", "Blue (Recommended)"])
        #expect(try await thread.request(.answer(expectedSessionID: asking.piSessionID, generation: asking.generation, operationID: UUID(),
                                                 dialogID: dialog.id, answer: .input(value: "Blue (Recommended)"))).failureCode == nil)
        var settled = try await thread.settled("the answer reaching the model") { $0.messages.last?.blocks.last?.text == "The person answered: Blue" }
        #expect(settled.dialogs.isEmpty)
        #expect(settled.messages.contains { $0.role == "question" && $0.question?.answer == "Blue" })

        _ = try await thread.send(#"call ask_user {"question":"Ship it?"}"#, from: settled)
        let again = try await thread.snapshot("the second question") { !$0.dialogs.isEmpty }
        let second = try #require(again.dialogs.first)
        _ = try await thread.request(.answer(expectedSessionID: again.piSessionID, generation: again.generation, operationID: UUID(),
                                             dialogID: second.id, answer: .cancel))
        settled = try await thread.settled("the dismissal") { $0.messages.last?.blocks.last?.text.hasPrefix("The person did not answer") == true }
        #expect(settled.messages.filter { $0.role == "question" }.count == 2)
    }

    /// /goal turns Goal on; the next message becomes the goal, the run carries on through Kestrel's settle gate with a
    /// hidden continuation, and the agent's goal_finish ends it met. The goal outlives the host's restart.
    @Test func aGoalRunsUntilTheAgentFinishesIt() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        kestrel.host.server.setGoalsEnabled(true)
        var launch = AgentLaunchSettings()
        launch.goals = true
        let thread = try await kestrel.startThread(launch: launch)
        let ready = try await thread.snapshot("goal commands") { $0.commands?.contains { $0.name == "goal" } == true && $0.goal == nil }
        #expect(try await thread.send("/goal", from: ready).failureCode == nil)
        let on = try await thread.snapshot("Goal on") { $0.goal?.state == .ready }
        _ = try await thread.send("ok make it pass", from: on)
        let met = try await thread.settled("the goal met") { $0.goal?.state == .met }
        #expect(met.goal?.text == "ok make it pass")
        try await eventually("the ready goal's worked title") {
            let agent = kestrel.host.server.state.agents.first { $0.id == thread.agent.id }
            return agent?.nameIsFinal == true && agent?.name == "Worked fixture title"
        }
        #expect(met.goal?.summary == "all done")
        #expect((met.goal?.tokensUsed ?? 0) > 0, "the run's tokens count toward the goal")
        // The continuation is the model's, never a row the person reads.
        #expect(!met.messages.contains { $0.blocks.contains { $0.text.hasPrefix("Continue work on the entire current goal") } })
        #expect(met.messages.contains { $0.role == "toolResult" && $0.blocks.first?.text.hasPrefix("Goal marked met") == true })

        // The goal is the conversation's: it is there after the host restarts.
        let restarted = try await kestrel.restart()
        restarted.host.server.setGoalsEnabled(true)
        let again = try await restarted.respawn(thread.agent)
        let back = try await again.snapshot("the goal back") { $0.goal != nil }
        #expect(back.goal?.id == met.goal?.id && back.goal?.state == .met && back.goal?.summary == "all done")
    }

    /// Exercise the peer socket as agent_spawn does, not just a call to the namer.
    /// The fixture only returns this title for an exact objective in the task field.
    @MainActor @Test func aSpawnedGoalIsTitledFromItsObjective() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        server.setGoalsEnabled(true)
        server.serveThreads(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "kestrel:fixture/fixture", thinking: .off, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false, threadsStartThreads: true)
        }, launch: {
            var launch = AgentLaunchSettings()
            launch.goals = true
            return launch
        }, shell: { fatalError("A goal needs no terminal") }))
        let lead = try await kestrel.startThread()
        let caller = try ExtensionClient(path: kestrel.host.socketPath)
        try caller.send(.helloAgent(agentID: lead.agent.id))
        try caller.send(.spawnAgent(id: 1, agentID: lead.agent.id, cwd: kestrel.project.path,
                                    prompt: "/goal Verify sidebar totals", model: nil, thinking: nil))
        guard case .agents(1, let peers, _) = try await caller.reply(), let child = peers.first else {
            Issue.record("agent_spawn failed"); return
        }
        #expect(!child.name.hasPrefix("/goal"))
        let thread = try kestrel.thread(child.id)
        _ = try await thread.settled("the spawned goal") { @Sendable snapshot in snapshot.goal?.state == .met }
        try await eventuallyOnMain("the final objective title") {
            let agent = server.state.agents.first { $0.id == child.id }
            return agent?.nameIsFinal == true && agent?.name == "Verify sidebar totals on CI"
        }
    }

    /// Settings ▸ Hooks on a Kestrel thread: a PreToolUse hook denies Kestrel's own shell, a PostToolUse hook sends feedback
    /// with a read inside a Codemode script, UserPromptSubmit adds context, and a Stop hook sends the agent back once. Each shows as a hook row.
    @Test func hooksRunOnEveryToolAndTheThreadsLifecycle() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let hooks: [String: Any] = ["hooks": [
            "PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "echo 'no shell here' >&2; exit 2"]]]],
            "PostToolUse": [["matcher": "Read", "hooks": [["type": "command", "command": "echo 'checked by a hook' >&2; exit 2"]]]],
            "UserPromptSubmit": [["hooks": [["type": "command", "command": #"echo '{"hookSpecificOutput":{"additionalContext":"remember the fixture"}}'"#]]]],
            "Stop": [["hooks": [["type": "command", "command": "[ -f .stopped ] || { touch .stopped; echo 'run the tests' >&2; exit 2; }"]]]],
        ]]
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
        try Data("fixture\n".utf8).write(to: kestrel.project.appendingPathComponent("README.md"))
        let thread = try await kestrel.startThread()

        _ = try await thread.send(#"call shell {"command":"echo hi"}"#, from: try await thread.ready())
        var settled = try await thread.settled("the denied shell") { $0.messages.contains { $0.hook?.kind == "sentBack" && $0.hook?.event == "Stop" } }
        #expect(settled.messages.contains { $0.hook?.kind == "denied" && $0.hook?.event == "PreToolUse" })
        #expect(settled.messages.contains { $0.role == "toolResult" && $0.blocks.first?.text == "no shell here" })
        #expect(settled.messages.contains { $0.hook?.kind == "context" && $0.hook?.event == "UserPromptSubmit" })
        #expect(FileManager.default.fileExists(atPath: kestrel.project.appendingPathComponent(".stopped").path))
        let sentBack = try #require(settled.messages.lastIndex { $0.hook?.kind == "sentBack" })
        #expect(settled.messages[sentBack...].contains { $0.role == "assistant" }, "the agent went back to work after the Stop hook")

        // Kestrel reads files from a Codemode script: the script's own call to read is asked about like any other.
        _ = try await thread.send(#"call codemode {"script":"return await tools.read({path: 'README.md'})"}"#, from: settled)
        settled = try await thread.settled("the read with the hook's feedback") {
            $0.messages.last { $0.role == "assistant" }?.blocks.last?.text.contains("PostToolUse hook echo: checked by a hook") == true
        }
        #expect(settled.messages.contains { $0.hook?.kind == "sentBack" && $0.hook?.event == "PostToolUse" })
    }

    /// /btw on a Kestrel thread: a side chat on Kestrel and the same model, carrying the thread's conversation so far, that
    /// reads and searches and changes nothing.
    @Test func aSideChatCarriesTheConversationAndOnlyReads() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("hello", from: try await thread.ready())
        _ = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }
        let hosting = ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        let id = try await kestrel.host.server.startSideChat(of: thread.agent.id, question: "call shell {}", hosting: hosting)
        let side = try kestrel.thread(id)
        #expect(side.agent.engine == .kestrel && side.agent.sideChatOf == thread.agent.id)
        let answered = try await side.settled("the side chat's answer") { $0.messages.last?.blocks.last?.text.hasPrefix("Not offered:") == true }
        let offered = answered.messages.last?.blocks.last?.text.dropFirst("Not offered: ".count).split(separator: ",").map(String.init) ?? []
        // A skill is something to read too.
        #expect(Set(offered).subtracting(["skill"]) == ["read", "search", "read_output"], "only tools that read: \(offered)")
        #expect(answered.messages.first?.blocks.first?.text == "hello", "the thread's conversation came with it")
    }

    /// Load rarely used tools on demand: the other-thread tools are in no request, and a Codemode script calls them, after
    /// reading one's arguments with describe_tool.
    @Test func deferredToolsAreCalledFromScripts() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        var launch = AgentLaunchSettings()
        launch.deferTools = true
        let thread = try await kestrel.startThread(launch: launch)
        _ = try await thread.send("call agent_list {}", from: try await thread.ready())
        var settled = try await thread.settled("the tools offered") { $0.messages.last?.blocks.last?.text.hasPrefix("Not offered:") == true }
        let offered = settled.messages.last?.blocks.last?.text ?? ""
        #expect(!offered.contains("agent_list") && !offered.contains("describe_tool") && offered.contains("codemode"), "\(offered)")
        _ = try await thread.send(#"call codemode {"script":"const d = await tools.describe_tool({name: 'agent_list'}); let r; try { r = await tools.agent_list({}) } catch (e) { r = String(e) } return d + ' | ' + r"}"#, from: settled)
        settled = try await thread.settled("the script's answer") { $0.messages.last { $0.role == "assistant" }?.blocks.last?.text.contains("Arguments (JSON Schema)") == true }
        let answer = settled.messages.last { $0.role == "assistant" }?.blocks.last?.text ?? ""
        #expect(answer.contains("agent_list: ") && answer.contains("Arguments (JSON Schema)"), "\(answer)")
        // The scratch host has no other threads: Shepherd answering for them is the call having reached it.
        #expect(answer.contains("agent peers unavailable"), "\(answer)")
    }

    @Test(.enabled(if: EngineSmoke.engine != nil, "set SHEPHERD_ENGINE_SMOKE to a staged engine"))
    func aPiThreadUsesTheExplicitKestrelImageReader() async throws {
        let host = try await HandOff.hostWithPi(listedModels: #"{"version":1,"models":[{"provider":"fixture","id":"reader","images":true}]}"#)
        defer { host.stop() }
        var launch = AgentLaunchSettings()
        launch.visionModel = "kestrel:fixture/reader"
        let thread = try await host.startThread(model: "fixture/fixture", launch: launch)
        let image = ThreadImagesTests.nativeImage(ThreadImagesTests.png(side: 24))
        _ = try await thread.send("vision probe", images: [image], from: try await thread.ready())
        let settled = try await thread.settled("the image description") { $0.messages.last?.blocks.last?.text.hasPrefix("reader:") == true }
        let answer = try #require(settled.messages.last?.blocks.last?.text)
        #expect(answer.contains("reader saw a picture"))
    }

    @Test func aKestrelThreadUsesTheExplicitPiImageReader() async throws {
        let engine = try #require(StagedPiEngine.found)
        let scratch = try makeScratchDirectory("pi-reader")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let pi = PiSetup(engine: PiEngine(command: ["/usr/bin/false"], packageDirectory: engine.package.path, version: "test",
                                          node: .executable(engine.node.path)), home: scratch.appendingPathComponent("pi"), userHome: scratch.path)
        let kestrel = try await KestrelHost.launch(pi: pi, catalog: ModelListing(models: ["fixture/fixture", "pi-fixture/reader"],
            defaultModel: "fixture/fixture", withoutImages: ["fixture/fixture"]), listedModels: #"{"models":[]}"#)
        defer { kestrel.stop() }
        let url = try #require(kestrel.engine.environment["HARNESS_BASE_URL"])
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        try """
            {"providers":{"pi-fixture":{"api":"openai-completions","baseUrl":"\(url)","apiKey":"fixture",
              "models":[{"id":"reader","name":"Reader","input":["text","image"],"contextWindow":64000,"maxTokens":2048}]}}}
            """.write(to: pi.home.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        var launch = AgentLaunchSettings()
        launch.visionModel = "pi:pi-fixture/reader"
        let thread = try await kestrel.startThread(launch: launch)
        let image = ThreadImagesTests.nativeImage(ThreadImagesTests.png(side: 24))
        _ = try await thread.send("vision probe", images: [image], from: try await thread.ready())
        let settled = try await thread.settled("the image description") { $0.messages.last?.blocks.last?.text.hasPrefix("reader:") == true }
        let answer = try #require(settled.messages.last?.blocks.last?.text)
        #expect(answer.contains("reader saw a picture"))
    }

    /// Image reading model: for a model the catalog says can't view pictures, Kestrel sends a description another model
    /// wrote instead of the picture, and the thread keeps the picture.
    @Test func aBlindModelIsSentADescriptionOfThePicture() async throws {
        let kestrel = try await KestrelHost.launch(catalog: ModelListing(models: ["fixture/fixture", "fixture/seeing"], defaultModel: "fixture/fixture",
                                                                         withoutImages: ["fixture/fixture"]), listedModels: #"{"models":[]}"#)
        defer { kestrel.stop() }
        var launch = AgentLaunchSettings()
        launch.visionModel = "fixture/seeing"
        let thread = try await kestrel.startThread(launch: launch)
        let image = ThreadImagesTests.nativeImage(ThreadImagesTests.png(side: 24))
        _ = try await thread.send("composer probe", images: [image], from: try await thread.ready())
        let settled = try await thread.settled("the answer") { $0.messages.last?.blocks.last?.text.hasPrefix("received") == true }
        #expect(settled.messages.last?.blocks.last?.text == "received 0 images on fixture", "the model got words, not the picture")
        #expect(settled.messages.first { $0.role == "user" }?.blocks.contains { $0.kind != .text } == true, "the thread keeps the picture")
    }

    /// Trim old tool output and Compact at reach a running Kestrel thread, which goes on answering.
    @Test func trimmingAndCompactAtReachKestrel() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        var launch = AgentLaunchSettings()
        launch.trimToolOutput = true
        let thread = try await kestrel.startThread(launch: launch)
        var settled = try await thread.ready()
        _ = try await thread.send("hello", from: settled)
        settled = try await thread.settled("the first reply") { $0.messages.last?.blocks.last?.text == "ok" }
        kestrel.host.server.setCompactionThreshold(60)
        _ = try await thread.send("hello", from: settled)
        _ = try await thread.settled("the reply after Compact at changed") { $0.messages.filter { $0.blocks.last?.text == "ok" }.count == 2 }
    }

    /// A thread started empty is named from its first message at once, then again once the agent has worked, by the
    /// thread's own model through Kestrel.
    @Test func aThreadIsTitledFromItsWork() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("tool run", from: try await thread.ready())
        _ = try await thread.settled("the run") { $0.messages.last?.blocks.last?.text == "tool done" }
        try await eventually("the worked title") {
            let agent = kestrel.host.server.state.agents.first { $0.id == thread.agent.id }
            return agent?.name == "Worked fixture title" && agent?.nameIsFinal == true
        }
    }
}
