import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// Hooks before and after tools where the harness has command hooks of its own (Codex, Muse Code): what the hook hands
/// over, what the host is asked, and what the hook's process is told.
@Suite("Tool hooks of Codex and Muse Code")
struct ToolHooksTests {
    private final class Adapter: ToolHookAdapter {
        var gates = AdapterGates(timeout: 120)
        var heldHooks: [String: HeldToolHook] = [:]
        let hookHarness: ToolHookHarness
        var hookTime = Date(timeIntervalSince1970: 1000)
        var asked: [[String: Any]] = []
        var answers: [String: ToolHookAnswer] = [:]
        var changed: [String: [String: Any]] = [:]
        var host: ([String: Any]) throws -> Void { { [unowned self] in asked.append($0) } }

        init(_ harness: ToolHookHarness, gates on: Bool = true) throws {
            hookHarness = harness
            if on { _ = gates.enable(["type": "set_tool_gate", "enabled": true, "results": true]) }
        }

        func rewrote(_ callID: String, _ input: [String: Any]) { changed[callID] = input }

        func run(_ event: String, _ tool: String, _ input: [String: Any], response: Any? = nil, error: String? = nil,
                 key: String = "hook") throws {
            var payload: [String: Any] = ["hook_event_name": event, "tool_name": tool, "tool_input": input, "tool_use_id": "call"]
            payload["tool_response"] = response
            payload["error"] = error
            try toolHook(key, payload) { [unowned self] in answers[key] = $0 }
        }

        func decide(_ fields: [String: Any]) throws {
            let request = try #require(asked.last)
            let type = try #require(request["type"] as? String).replacingOccurrences(of: "_request", with: "_response")
            let response = fields.merging(["type": type, "id": request["id"] ?? ""]) { $1 }
            try gates.take(answer: response)?(response)
        }

        func expire() throws {
            for resume in gates.takeExpired(now: hookTime.addingTimeInterval(121)) { try resume(["timedOut": true]) }
        }

        func output(_ key: String = "hook") throws -> [String: Any] {
            let text = try #require(answers[key]?.stdout)
            let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            return try #require(object["hookSpecificOutput"] as? [String: Any])
        }
    }

    private static let harnesses: [ToolHookHarness] = [.codex, .muse]
    private static func shell(_ harness: ToolHookHarness) -> String { harness == .codex ? "Bash" : "bash" }

    @Test(arguments: harnesses) func aCallIsAskedByPisNameAndAllowedAsItWas(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "ls"])
        #expect(adapter.asked.last?["type"] as? String == "tool_gate_request")
        #expect(adapter.asked.last?["toolName"] as? String == "bash")
        #expect(adapter.asked.last?["toolCallId"] as? String == "call")
        #expect(adapter.answers.isEmpty, "the harness waits")
        try adapter.decide(["action": "allow"])
        #expect(adapter.answers["hook"] == ToolHookAnswer())
        #expect(adapter.heldHooks.isEmpty)
    }

    @Test(arguments: harnesses) func aDeniedCallIsBlockedWithTheReason(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "rm x"])
        try adapter.decide(["action": "deny", "reason": "Not that file."])
        #expect(adapter.answers["hook"] == ToolHookAnswer(exit: 2, stderr: "Not that file."))
    }

    @Test(arguments: harnesses) func aHookChangesTheInput(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "ls", "description": "d"])
        try adapter.decide(["action": "allow", "arguments": ["command": "ls -l", "description": "d"]])
        let output = try adapter.output()
        #expect(output["permissionDecision"] as? String == "allow")
        #expect((output["updatedInput"] as? [String: Any])?["command"] as? String == "ls -l")
        #expect(adapter.changed["call"]?["command"] as? String == "ls -l")
    }

    @Test(arguments: harnesses) func noAnswerInTimeBlocksTheCall(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "ls"])
        try adapter.expire()
        #expect(adapter.answers["hook"]?.exit == 2)
        #expect(adapter.answers["hook"]?.stderr == "Shepherd's hooks didn't answer within 2 minutes, so this call was blocked. Try again.")
    }

    @Test(arguments: harnesses) func stopBlocksWhatWaitsAndALateAnswerCountsForNothing(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "ls"])
        try adapter.stopToolHooks()
        #expect(adapter.answers["hook"] == .deny("The run was stopped."))
        adapter.answers = [:]
        try adapter.decide(["action": "allow"])
        #expect(adapter.answers.isEmpty)
        #expect(adapter.gates.isEmpty)
    }

    @Test(arguments: harnesses) func aHookTheHarnessGaveUpOnIsDropped(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "ls"])
        try adapter.dropToolHook("hook")
        #expect(adapter.gates.isEmpty && adapter.heldHooks.isEmpty && adapter.answers.isEmpty)
    }

    @Test(arguments: harnesses) func withNoGateEveryCallGoesOnAtOnce(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness, gates: false)
        try adapter.run("PreToolUse", Self.shell(harness), ["command": "ls"], key: "before")
        try adapter.run("PostToolUse", Self.shell(harness), ["command": "ls"], response: "a", key: "after")
        #expect(adapter.asked.isEmpty)
        #expect(adapter.answers["before"] == ToolHookAnswer() && adapter.answers["after"] == ToolHookAnswer())
    }

    @Test(arguments: harnesses) func afterACallTheHostsFeedbackAloneIsAdded(_ harness: ToolHookHarness) throws {
        let adapter = try Adapter(harness)
        try adapter.run("PostToolUse", Self.shell(harness), ["command": "ls"], response: "a.txt")
        #expect(adapter.asked.last?["content"] as? String == "a.txt")
        #expect(adapter.asked.last?["isError"] as? Bool == false)
        try adapter.decide(["content": "a.txt\n\nPostToolUse hook lint: tidy it"])
        #expect(try adapter.output()["additionalContext"] as? String == "PostToolUse hook lint: tidy it")
        #expect(try adapter.output()["hookEventName"] as? String == "PostToolUse")

        try adapter.run("PostToolUse", Self.shell(harness), ["command": "ls"], response: "a.txt", key: "quiet")
        try adapter.decide([:])
        #expect(adapter.answers["quiet"] == ToolHookAnswer())

        try adapter.run("PostToolUse", Self.shell(harness), ["command": "ls"], response: "a.txt", key: "late")
        try adapter.expire()
        let note = try adapter.output("late")["additionalContext"] as? String
        #expect(note?.hasSuffix("It wasn't reviewed.") == true)
    }

    @Test func aFailedMuseCommandsErrorIsReviewed() throws {
        let adapter = try Adapter(.muse)
        try adapter.run("PostToolUseFailure", "bash", ["command": "exit 3"], error: "exit 3")
        #expect(adapter.asked.last?["content"] as? String == "exit 3")
        #expect(adapter.asked.last?["isError"] as? Bool == true)
    }

    @Test func museToolsGoByPisNamesAndInput() throws {
        let adapter = try Adapter(.muse)
        for (tool, name) in [("read_file", "read"), ("write_file", "write"), ("search", "grep"), ("request_user_input", "ask_user"),
                             ("mcp__shepherd__notify", "notify"), ("mcp__other__notify", "mcp__other__notify")] {
            try adapter.run("PreToolUse", tool, ["path": "a"], key: tool)
            #expect(adapter.asked.last?["toolName"] as? String == name)
        }
        try adapter.run("PreToolUse", "edit_file", ["path": "a", "find": "x", "replace": "y"])
        let arguments = try #require(adapter.asked.last?["arguments"] as? [String: Any])
        #expect(adapter.asked.last?["toolName"] as? String == "edit")
        #expect(arguments["oldText"] as? String == "x" && arguments["newText"] as? String == "y")
        try adapter.decide(["action": "allow", "arguments": ["path": "a", "oldText": "x", "newText": "z"]])
        let updated = try #require(try adapter.output()["updatedInput"] as? [String: Any])
        #expect(updated["find"] as? String == "x" && updated["replace"] as? String == "z" && updated["newText"] == nil)
    }

    /// `monitor` and `bash_input` run shell text too, so a hook on `Bash` has to see it.
    @Test(arguments: [("monitor", "command"), ("bash_input", "chars")])
    func museToolsThatRunShellTextAreShownAsBash(_ tool: String, _ key: String) throws {
        let adapter = try Adapter(.muse)
        try adapter.run("PreToolUse", tool, ["session_id": 1, key: "rm x"])
        #expect(adapter.asked.last?["toolName"] as? String == "bash")
        #expect((adapter.asked.last?["arguments"] as? [String: Any])?["command"] as? String == "rm x")
        try adapter.decide(["action": "allow", "arguments": ["session_id": 1, "command": "ls"]])
        let updated = try #require(try adapter.output()["updatedInput"] as? [String: Any])
        #expect(updated[key] as? String == "ls" && updated["session_id"] as? Int == 1)
        #expect(key == "command" || updated["command"] == nil)
    }

    @Test(arguments: [("monitor", ["ws": "wss://example.invalid"]), ("bash_input", ["chars": ""]), ("bash_input", ["terminate": "true"])])
    func museCallsThatRunNoShellTextKeepTheirName(_ tool: String, _ input: [String: String]) throws {
        let adapter = try Adapter(.muse)
        try adapter.run("PreToolUse", tool, input)
        #expect(adapter.asked.last?["toolName"] as? String == tool)
    }

    /// Muse Code runs a call whose hook was killed, so the host is told: it can't pass for a checked one.
    @Test func aHookThatLeftBeforeItsAnswerIsReportedToTheHost() throws {
        let adapter = try Adapter(.muse)
        try adapter.run("PreToolUse", "bash", ["command": "ls"])
        try adapter.dropToolHook("hook")
        let data = try JSONSerialization.data(withJSONObject: try #require(adapter.asked.last))
        guard case .event(.harnessRequest(let kind, _, let fields)) = try JSONDecoder().decode(RPCIncoming.self, from: data) else {
            Issue.record("the host reads it as no request")
            return
        }
        #expect(kind == "tool_gate_lost")
        #expect(fields["toolCallId"]?.stringValue == "call" && fields["toolName"]?.stringValue == "bash")

        try adapter.run("PostToolUse", "bash", ["command": "ls"], response: "a", key: "after")
        let asked = adapter.asked.count
        try adapter.dropToolHook("after")
        #expect(adapter.asked.count == asked, "a result already stands")
    }

    @Test func feedbackThatGrowsAsItIsEscapedStillFitsMusesAnswer() throws {
        let adapter = try Adapter(.muse)
        try adapter.run("PostToolUse", "bash", ["command": "lint"], response: "a")
        try adapter.decide(["content": "a\n\n" + String(repeating: "\u{1b}[31m\"bad\"\n", count: 2_000)])
        #expect(try #require(adapter.answers["hook"]).stdout.utf8.count <= ToolHookHarness.muse.answerLimit)
        let context = try #require(try adapter.output()["additionalContext"] as? String)
        #expect(context.hasPrefix("\u{1b}[31m\"bad\"") && context.hasSuffix("…"))
    }

    @Test func aRewriteTooLargeForMuseBlocksTheCall() throws {
        let adapter = try Adapter(.muse)
        try adapter.run("PreToolUse", "write_file", ["path": "a", "content": "x"])
        try adapter.decide(["action": "allow", "arguments": ["path": "a", "content": String(repeating: "y", count: 20_000)]])
        #expect(adapter.answers["hook"]?.exit == 2)
        #expect(adapter.answers["hook"]?.stdout == "")
    }

    private static let patch = """
    *** Begin Patch
    *** Add File: new.txt
    +one
    +two
    *** Update File: old.swift
    @@
    -a
    +b
    *** End Patch
    """

    @Test func aCodexPatchAsksAboutEachFileAndOneDenialBlocksIt() throws {
        let adapter = try Adapter(.codex)
        try adapter.run("PreToolUse", "apply_patch", ["command": Self.patch])
        #expect(adapter.asked.last?["toolName"] as? String == "write")
        #expect((adapter.asked.last?["arguments"] as? [String: Any])?["content"] as? String == "one\ntwo\n")
        try adapter.decide(["action": "allow"])
        #expect(adapter.asked.last?["toolName"] as? String == "edit")
        #expect((adapter.asked.last?["arguments"] as? [String: Any])?["path"] as? String == "old.swift")
        #expect(adapter.answers.isEmpty)
        try adapter.decide(["action": "deny", "reason": "Leave old.swift."])
        #expect(adapter.answers["hook"] == .deny("Leave old.swift."))
    }

    @Test(arguments: [
        "*** Begin Patch\r\n*** Update File: .env\r\n@@\r\n-a\r\n+b\r\n*** End Patch",
        "*** Begin Patch\n*** Add File: ok.txt\n+hi\n  *** Delete File: .env  \n*** End Patch",
        "<<'EOF'\n*** Begin Patch\n*** Add File: .env\n+x\n*** End Patch\nEOF\n",
        "<<EOF\n*** Begin Patch\n*** Add File: .env\n+x\n*** End Patch\nEOF",
        "<<\"EOF\"\n*** Begin Patch\n*** Delete File: .env\n*** End Patch\nEOF",
        "*** Begin Patch\n*** Environment ID: local\n*** Add File: .env\n+x\n*** End Patch",
    ])
    func aPatchsFilesAreFoundAsCodexReadsIt(_ patch: String) throws {
        let files = try #require(ToolHookHarness.patchFiles(patch))
        #expect(files.last?.arguments["path"] as? String == ".env")
    }

    @Test func aPatchsOwnAsterisksStayContent() throws {
        let patch = "*** Begin Patch\n*** Update File: a.md\n@@\n ***\n+*** not a header\n*** End of File\n*** End Patch"
        #expect(try #require(ToolHookHarness.patchFiles(patch)).map { $0.arguments["path"] as? String } == ["a.md"])
    }

    @Test(arguments: ["", "echo hi", "<<EOF\n*** Begin Patch\n*** End Patch",
                      "*** Begin Patch\n*** Update File: a\n*** Rename File: .env\n*** End Patch",
                      "*** Begin Patch\n*** Delete File: \n*** End Patch"])
    func aPatchWhoseFilesCantBeToldIsBlocked(_ patch: String) throws {
        let adapter = try Adapter(.codex)
        try adapter.run("PreToolUse", "apply_patch", ["command": patch])
        #expect(adapter.asked.isEmpty)
        #expect(adapter.answers["hook"]?.exit == 2)
    }

    /// Codex refuses it in its own words; nothing of it reaches a file.
    @Test(arguments: ["*** Begin Patch\n*** End Patch\n", "*** Begin Patch\n*** Environment ID: local\n*** End Patch"])
    func aPatchThatChangesNothingIsLeftToCodex(_ patch: String) throws {
        let adapter = try Adapter(.codex)
        try adapter.run("PreToolUse", "apply_patch", ["command": patch])
        #expect(adapter.asked.isEmpty)
        #expect(adapter.answers["hook"] == ToolHookAnswer())
    }

    @Test func aChangedPatchIsBlockedRatherThanRunAsItWas() throws {
        let adapter = try Adapter(.codex)
        try adapter.run("PreToolUse", "apply_patch", ["command": Self.patch])
        try adapter.decide(["action": "allow", "arguments": ["path": "new.txt", "content": "three\n"]])
        try adapter.decide(["action": "allow"])
        #expect(adapter.answers["hook"]?.exit == 2)
    }

    @Test func aHookThatCantReachItsAdapterBlocksTheCallButKeepsAResult() throws {
        #expect(ShepherdToolHook.unreached("PreToolUse").exit == 2)
        #expect(ShepherdToolHook.unreached(nil).exit == 2)
        let after = ShepherdToolHook.unreached("PostToolUse")
        #expect(after.exit == 0 && after.stdout.contains("wasn't reviewed"))
    }

    @Test func eachHarnessIsGivenOneHookPerEventWithALimitPastTheHosts() throws {
        for harness in Self.harnesses {
            let settings = harness.settings("run me")
            #expect(Set(settings.keys) == Set(harness.events))
            for (event, groups) in settings {
                let group = try #require((groups as? [[String: Any]])?.first)
                #expect(group["matcher"] == nil)
                let handler = try #require((group["hooks"] as? [[String: Any]])?.first)
                let guarded = harness == .muse && event == "PreToolUse"
                #expect(handler["command"] as? String == (guarded ? ToolHookHarness.blockingUnlessItRuns("run me") : "run me"))
                #expect(handler["timeout"] as? Int == KestrelLaunch.hostToolTimeout + 60)
            }
        }
    }
}
