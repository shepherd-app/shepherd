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
