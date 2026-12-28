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

    /// A stopping engine pauses an active goal for good, so a replaced key waits while one rests, and restarts the thread
    /// once it is paused, which settles no run.
    @Test func aReplacedKeyLeavesARestingGoalsThreadUntilTheGoalStops() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        server.setGoalsEnabled(true)
        var launch = AgentLaunchSettings()
        launch.goals = true
        let thread = try await kestrel.startThread(launch: launch)
        let agentID = thread.agent.id, tabID = thread.agent.tabID, paneID = try #require(thread.agent.paneID)
        func engine() -> SessionID? { server.state.tabs.first { $0.id == tabID }?.layout.leaf(withID: paneID)?.sessionID }
        let ready = try await thread.snapshot("goal commands") { $0.commands?.contains { $0.name == "goal" } == true }
        _ = try await thread.send("/goal", from: ready)
        let on = try await thread.snapshot("Goal on") { $0.goal?.state == .ready }
        _ = try await thread.send(#"call goal_rest {"minutes":30,"waitingFor":"CI"}"#, from: on)
        let resting = try await thread.settled("the resting goal") { $0.goal?.restingUntil != nil }

        let first = engine()
        await server.kestrelKeyChanged(provider: "fixture")
        let waiting = try await server.enqueue { server.harnessSwitches[agentID] == nil && server.staleKeyEngines[agentID] != nil }
        #expect(waiting && engine() == first)
        let kept = try await thread.settled("the goal still resting") { $0.goal != nil }
        #expect(kept.goal?.state == .working && kept.goal?.restingUntil == resting.goal?.restingUntil)

        _ = try await thread.send("/goal pause", from: kept)
        try await eventually("the engine to start again", timeout: .seconds(60)) { engine() != first }
        try await eventually("the restart to finish", timeout: .seconds(60)) {
            try await server.enqueue { server.harnessSwitches[agentID] == nil }
        }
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

    /// A hook's ask goes with its call: a Codemode script that runs out of time ends the write it asked about, so the card
    /// goes and the message queued behind it is sent.
    @Test func aHooksAskGoesWhenItsCallEnds() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let ask = #"echo '{"hookSpecificOutput":{"permissionDecision":"ask"}}'"#
        let hooks: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Edit|Write", "hooks": [["type": "command", "command": ask]]]]]]
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
        let thread = try await kestrel.startThread()

        _ = try await thread.send(#"call codemode {"script":"return await tools.write({path: 'a.txt', content: 'x'})","timeout_ms":5000}"#,
                                  from: try await thread.ready())
        let asking = try await thread.snapshot("the hook's ask") { !$0.dialogs.isEmpty }
        _ = try await thread.send("hello", from: asking)
        let settled = try await thread.settled("the card gone and the queued message answered") {
            $0.dialogs.isEmpty && $0.messages.last?.blocks.last?.text == "ok"
        }
        #expect(settled.messages.contains { $0.hook?.kind == "asked" && $0.hook?.event == "PreToolUse" })
        #expect(!FileManager.default.fileExists(atPath: kestrel.project.appendingPathComponent("a.txt").path))
    }

    /// "When a subagent starts" and "When a subagent finishes" run for a Kestrel thread's helpers, matched on the profile.
    @Test func hooksRunWhenAHelperStartsAndFinishes() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let started = [["matcher": "scout", "hooks": [["type": "command", "command": "cat >> started"]]]]
        let finished = [["hooks": [["type": "command", "command": "cat >> finished; echo 'check its work' >&2; exit 2"]]]]
        let hooks: [String: Any] = ["hooks": ["SubagentStart": started, "SubagentStop": finished]]
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
        var launch = AgentLaunchSettings()
        launch.nativeSubagents = true
        let thread = try await kestrel.startThread(launch: launch)

        _ = try await thread.send(#"call shepherd_child_start {"agent":"scout","delivery":"report","model":"kestrel:fixture/fixture","task":"slow work"}"#,
                                  from: try await thread.ready())
        let settled = try await thread.settled("the finished helper's hook") {
            $0.messages.contains { $0.hook?.kind == "sentBack" && $0.hook?.event == "SubagentStop" }
        }
        let run = try #require(settled.subagents?.first)
        for name in ["started", "finished"] {
            let heard = try String(contentsOf: kestrel.project.appendingPathComponent(name), encoding: .utf8)
            #expect(heard.contains(run.runID) && heard.contains("scout"), "\(name): \(heard)")
        }
    }

    /// What a slow "When a thread starts" hook adds is in the first request, and the message is answered once.
    @Test func theFirstMessageWaitsForTheThreadsStartHook() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let hooks: [String: Any] = ["hooks": ["SessionStart": [["matcher": "startup", "hooks": [["type": "command",
            "command": "while [ ! -f go ]; do sleep 0.1; done; echo 'the fixture context'"]]]]]]
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
        let thread = try await kestrel.startThread()

        let ready = try await thread.ready()
        async let sent = thread.send("recall it", from: ready)
        try await Self.messageHeld(thread, on: kestrel)
        try Data().write(to: kestrel.project.appendingPathComponent("go"))
        #expect(try await sent.failureCode == nil)
        let settled = try await thread.settled("the start hook and the reply") {
            $0.messages.contains { $0.hook?.event == "SessionStart" } && $0.messages.last { $0.role == "assistant" } != nil
        }
        let replies = settled.messages.filter { $0.role == "assistant" }
        #expect(replies.count == 1)
        #expect(replies.first?.blocks.last?.text.contains("the fixture context") == true, "\(replies.first?.blocks.last?.text ?? "")")
    }

    @Test(arguments: ["stop", "head", "checks", "closed"])
    func continuationRechecksAfterPromptHook(_ change: String) async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command",
            "command": "touch entered; while [ ! -f go ]; do sleep 0.1; done"]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
        let thread = try await kestrel.startThread()
        let ready = try await thread.ready()
        let server = kestrel.host.server, id = thread.agent.id
        let reader = try #require(server.state.agents.first { $0.id == id })
        let (owner, target) = try await Fixture.interruptedReviewer(reader, on: server)
        let row = try #require(server.state.agents.first { $0.id == owner }?.orchestrator?[2])
        var attempt = try #require(InterruptedWork(leadID: owner, item: row, state: server.state))
        attempt.generation = ready.generation
        let wake = try #require(OrchestratorWake.continuation(attempt))
        async let result = server.pushMessage(toAgent: id, text: OrchestratorText.interrupted, wake: wake)
        try await eventually("UserPromptSubmit is running") {
            FileManager.default.fileExists(atPath: kestrel.project.appendingPathComponent("entered").path)
        }
        try await Fixture.changeReview(change, owner: owner, target: target, on: server)
        try Data().write(to: kestrel.project.appendingPathComponent("go"))
        let accepted = await result
        if change == "checks" {
            _ = try await thread.settled("the authorized prompt") { $0.messages.contains { $0.role == "assistant" } }
        } else {
            #expect(!accepted)
            #expect(attempt.cancellation.isCancelled)
            let idle = try await thread.settled("no stale input") { _ in true }
            #expect(!idle.messages.contains { $0.role == "user" || $0.role == "assistant" })
            #expect(idle.queue?.items.isEmpty != false)
            #expect(try await thread.send("explicit input", from: idle).failureCode == nil)
            _ = try await thread.settled("the person's input") { $0.messages.contains { $0.role == "assistant" } }
        }
    }

    /// Stop while the first message is held for the start hook: the message doesn't run, it waits in the paused queue, and
    /// what the hook adds is still there when it is sent.
    @Test func stopWhileTheStartHookRunsKeepsTheMessageAndTheContext() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let hooks: [String: Any] = ["hooks": ["SessionStart": [["matcher": "startup", "hooks": [["type": "command",
            "command": "while [ ! -f go ]; do sleep 0.1; done; echo 'the fixture context'"]]]]]]
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
        let thread = try await kestrel.startThread()
        let ready = try await thread.ready()

        async let sent = thread.send("recall it", from: ready)
        try await eventually("the message held for the start hook") {
            await kestrel.host.server.enqueueValue {
                kestrel.host.server.rpcThread(forAgent: thread.agent.id)?.kestrelFeatures?.held.isEmpty == false
            }
        }
        let stop = try await thread.request(.abort(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID()))
        #expect(stop.failureCode == nil)
        let accepted = try await sent
        #expect(accepted.failureCode == nil)
        let stopped = try await thread.settled("the message back in the queue") { $0.queue?.items.map(\.text) == ["recall it"] }
        #expect(stopped.queue?.paused == true)
        #expect(!stopped.messages.contains { $0.role == "assistant" })

        try Data().write(to: kestrel.project.appendingPathComponent("go"))
        let heard = try await thread.settled("the start hook's row") { $0.messages.contains { $0.hook?.event == "SessionStart" } }
        let queued = try #require(heard.queue?.items.first?.id)
        _ = try await thread.request(.queue(expectedSessionID: heard.piSessionID, generation: heard.generation, operationID: UUID(),
                                            action: .sendNow(ids: [queued])))
        let settled = try await thread.settled("the reply") {
            $0.messages.last { $0.role == "assistant" }?.blocks.last?.text.contains("the fixture context") == true
        }
        #expect(settled.messages.filter { $0.role == "assistant" }.count == 1)
    }

    /// A start hook that runs until the test removes its files, so the first message stays held.
    private static func holdFirstMessage(in kestrel: KestrelHost) throws {
        let hooks: [String: Any] = ["hooks": ["SessionStart": [["matcher": "startup", "hooks": [["type": "command",
            "command": "while [ -f .shepherd/hooks.json ]; do sleep 0.1; done"]]]]]]
        let folder = kestrel.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: hooks).write(to: folder.appendingPathComponent("hooks.json"))
    }

    private static func messageHeld(_ thread: KestrelThread, on kestrel: KestrelHost) async throws {
        let server = kestrel.host.server, agentID = thread.agent.id
        try await eventually("the message held for the start hook", timeout: .seconds(30)) {
            await server.enqueueValue { server.rpcThread(forAgent: agentID)?.kestrelFeatures?.held.isEmpty == false }
        }
    }

    /// Two messages sent while the engine starts, and Stop while the first is held for a hook: neither runs, and both wait
    /// in the paused queue in the order sent.
    @Test func stopWhileTheFirstOfTwoOpeningMessagesIsHeldQueuesBothInOrder() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        try Self.holdFirstMessage(in: kestrel)
        // The engine starts once `serve` exists, so both messages are sent before the thread serves.
        let serve = kestrel.host.dir.appendingPathComponent("serve"), script = kestrel.host.dir.appendingPathComponent("held-engine")
        try """
            #!/bin/sh
            case "$*" in *--list-models*) ;; *) while [ ! -f '\(serve.path)' ]; do sleep 0.1; done ;; esac
            exec '\(kestrel.engine.command[0])' "$@"

            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        var engine = kestrel.engine
        engine.command = [script.path]
        kestrel.host.server.harnesses[.kestrel] = KestrelHarness(engine)
        let thread = try await kestrel.startThread()
        for text in ["first", "second"] {
            let operation = UUID()
            let held = try await thread.request(.send(expectedSessionID: "", generation: "preview", operationID: operation, text: text, delivery: .followUp))
            #expect(held == .accepted(operationID: operation))
        }

        try Data().write(to: serve)
        let ready = try await thread.ready()
        try await Self.messageHeld(thread, on: kestrel)
        let stop = try await thread.request(.abort(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID()))
        #expect(stop.failureCode == nil)
        let stopped = try await thread.settled("both messages in the queue") { $0.queue?.items.count == 2 }
        #expect(stopped.queue?.items.map(\.text) == ["first", "second"])
        #expect(stopped.queue?.paused == true)
        #expect(!stopped.messages.contains { $0.role == "assistant" })
    }

    /// A message Stop takes back from a hook is the one that was sent: with its page elements, and never joined with the next.
    @Test func aMessageStopTakesBackKeepsItsPageElementsAndStillGoesAlone() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        try Self.holdFirstMessage(in: kestrel)
        let thread = try await kestrel.startThread()
        let ready = try await thread.ready()
        let element = BrowserElement(page: "http://localhost:5173/checkout", selector: "button.pay", label: "Pay", width: 240, height: 44,
                                     html: "<button>Pay</button>")

        async let sent = thread.request(.send(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(),
                                              text: "wider", delivery: .followUp, browserElements: [element]))
        try await Self.messageHeld(thread, on: kestrel)
        let queued = try await thread.send("then the tests", from: ready)
        #expect(queued.failureCode == nil)
        let stop = try await thread.request(.abort(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID()))
        #expect(stop.failureCode == nil)
        let accepted = try await sent
        #expect(accepted.failureCode == nil)

        let stopped = try await thread.settled("both messages in the queue") { $0.queue?.items.count == 2 }
        #expect(stopped.queue?.items.map(\.text) == ["wider", "then the tests"])
        #expect(stopped.queue?.items.first?.elements == [element.withoutHTML])
        let together = try await thread.pi.thread { NativeQueueRules.batchCount($0.items, mode: .all) }
        #expect(together == 1)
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

    /// Kestrel takes its own Compact at and Trim old tool output, never Pi's, and only its own threads take either.
    @Test @MainActor func kestrelsContextSettingsAreItsOwn() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let harness = try #require(server.harnesses[.kestrel])
        var launch = AgentLaunchSettings()
        launch.trimToolOutput = false
        let plain = await server.kestrelContext(model: "fixture/fixture", harness: harness, settings: launch)
        #expect(plain.trimToolOutput, "Kestrel's own default is on")
        #expect(plain.compactAtPercent == nil)
        launch.harnessOptions = ["kestrel": ["compactAt": "70", "trimToolOutput": "off"], "pi": ["compactAt": "90"]]
        let chosen = await server.kestrelContext(model: "fixture/fixture", harness: harness, settings: launch)
        #expect(!chosen.trimToolOutput && chosen.compactAtPercent == 70)

        // With Ask before acting on, what a thread of that harness starts asks too.
        var lead = Agent(name: "Lead", spaceID: SpaceID(), tabID: TabID())
        lead.engine = .codex
        #expect(!server.startsAskingThreads(lead, in: ShepherdState()))
        server.setHarnessOptions(["codex": ["askFirst": "on"]])
        #expect(server.startsAskingThreads(lead, in: ShepherdState()))
        lead.engine = .pi
        #expect(!server.startsAskingThreads(lead, in: ShepherdState()))
    }

    /// Compact at reaches a running Kestrel thread, which goes on answering, and no other harness's thread.
    @Test func compactAtReachesARunningKestrelThreadAlone() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        var recording = try RecordingKestrel(kestrel)
        server.harnesses[.kestrel] = recording
        let thread = try await kestrel.startThread()
        // A thread the host runs the same features for, as another harness's: here Muse Code's, on the same engine.
        recording.standsFor = .muse
        server.harnesses[.kestrel] = recording
        let other = try await kestrel.startThread()
        var settled: [NativeThreadSnapshot] = []
        for each in [thread, other] {
            _ = try await each.send("hello", from: try await each.ready())
            settled.append(try await each.settled("the first reply") { $0.messages.last?.blocks.last?.text == "ok" })
        }
        server.setHarnessOptions(["kestrel": ["compactAt": "60"]])
        try await eventually("Kestrel to be sent its share") { recording.sent(.kestrel).contains { $0.contains("set_compaction") && $0.contains(":60") } }
        for (each, before) in zip([thread, other], settled) {
            _ = try await each.send("hello", from: before)
            _ = try await each.settled("the reply after Compact at changed") { $0.messages.filter { $0.blocks.last?.text == "ok" }.count == 2 }
        }
        #expect(!recording.sent(.muse).isEmpty)
        #expect(!recording.sent(.muse).contains { $0.contains("set_compaction") })
    }

    /// A thread asks what it starts to ask only while its latest launch does: a restart with full access ends that.
    @Test func aThreadRestartedWithFullAccessNoLongerMakesWhatItStartsAsk() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let thread = try await kestrel.startThread()
        _ = try await thread.ready()
        var agent = try #require(server.state.agents.first { $0.id == thread.agent.id })
        #expect(!server.startsAskingThreads(agent, in: server.state))
        func restart(automation: Bool) async throws {
            let paneID = try #require(agent.paneID)
            let pane = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: paneID))
            let session = try #require(pane.sessionID)
            server.killSession(session)
            try await eventually("the engine to stop") { await server.sessionInfo(sessionID: session)?.isAlive != true }
            agent = try #require(server.state.agents.first { $0.id == agent.id })
            var spawn = AgentSpawn(agent: agent, cwd: kestrel.project.path, settings: AgentLaunchSettings())
            spawn.isAutomation = automation
            _ = try #require(try await server.respawnAgent(spawn))
        }
        try await restart(automation: true)
        #expect(server.startsAskingThreads(agent, in: server.state), "launched asking")
        try await restart(automation: false)
        #expect(!server.startsAskingThreads(agent, in: server.state))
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

/// Kestrel with every line the host sends its engine kept, by the harness each thread's launch says it is.
private struct RecordingKestrel: AgentHarness {
    let engine: KestrelEngine
    let logs: URL
    var standsFor = AgentEngine.kestrel

    init(_ kestrel: KestrelHost) throws {
        logs = kestrel.host.dir.appendingPathComponent("sent", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let script = kestrel.host.dir.appendingPathComponent("recording-engine")
        try """
            #!/bin/sh
            tee -a '\(logs.path)'/"${SHEPHERD_HARNESS_ENGINE:-kestrel}" | '\(kestrel.engine.command[0])' "$@"

            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        var engine = kestrel.engine
        engine.command = [script.path]
        self.engine = engine
    }

    func sent(_ harness: AgentEngine) -> [String] {
        let log = try? String(contentsOf: logs.appendingPathComponent(harness.rawValue), encoding: .utf8)
        return (log ?? "").split(separator: "\n").map(String.init)
    }

    var id: AgentEngine { .kestrel }
    var name: String { "Kestrel" }
    var note: String { "" }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing { ModelListing(models: ["fixture/fixture"], defaultModel: "fixture/fixture") }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        var command = try KestrelHarness(engine).command(for: agent, cwd: cwd, launch: launch)
        if standsFor != .kestrel { command.env["SHEPHERD_HARNESS_ENGINE"] = standsFor.rawValue }
        return command
    }
}
