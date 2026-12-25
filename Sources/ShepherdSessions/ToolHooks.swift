import Foundation

/// Hooks before and after tools in a harness that has command hooks of its own (Codex, Muse Code): the adapter registers
/// one of Shepherd's on each (`ToolHookChannel`), and turns what the harness hands it into the host's tool gates, so the
/// person's hooks run in the host alone, as for every harness, and name tools as pi does.
enum ToolHookHarness {
    case muse, codex

    var events: [String] { self == .muse ? ["PreToolUse", "PostToolUse", "PostToolUseFailure"] : ["PreToolUse", "PostToolUse"] }
    /// Muse Code drops a hook's answer past 16 KB, and lets the call run.
    var answerLimit: Int { self == .muse ? 16_384 : 1 << 20 }
    var name: String { self == .muse ? "Muse Code" : "Codex" }

    /// What Codex calls the hooks a thread's own configuration gives it, so its `hooks.state` can name them.
    var codexKeys: [String] { ["pre_tool_use", "post_tool_use"].map { "/<session-flags>/config.toml:\($0):0:0" } }

    /// Past the host's own limit on a gate, so its decision always arrives first.
    static let timeout = KestrelLaunch.hostToolTimeout + 60

    /// `command`, blocking the call when it can't run or answer: only 0 with nothing or a JSON answer, and 2, are a
    /// hook's own. `/bin/sh` is named, so this holds whether or not the harness runs its hooks through a shell.
    static func blockingUnlessItRuns(_ command: String) -> String {
        let script = "o=$(" + command + #"); s=$?; if [ "$s" -eq 0 ]; then case $o in ''|'{'*'}') printf '%s' "$o"; exit 0;; esac; fi; [ "$s" -eq 2 ] || echo "Shepherd's hook couldn't run, so this call was blocked." >&2; exit 2"#
        return "/bin/sh -c '" + script.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The `hooks` setting that runs `command` on every tool call.
    func settings(_ command: String) -> [String: Any] {
        Dictionary(uniqueKeysWithValues: events.map { event in
            var handler: [String: Any] = ["type": "command", "command": command, "timeout": Self.timeout]
            // Muse Code has no `onFailure`, and lets a call run when its hook fails; Codex's covers only a hook it
            // can't run, not one that says something unreadable and succeeds.
            if event == "PreToolUse" { handler["command"] = Self.blockingUnlessItRuns(command) }
            if self == .codex {
                // Codex 0.174 on: a hook it can't run blocks the call instead of letting it through.
                if event == "PreToolUse" { handler["onFailure"] = "block" }
                // Never spilled to a file the model would have to read.
                handler["additionalContextLimit"] = 0
            }
            return (event, [["hooks": [handler]]] as Any)
        })
    }

    /// A call as the host's hooks know it: pi's name and input.
    struct Call {
        var name: String
        var arguments: [String: Any]
    }

    private static func toolName(_ name: String) -> String {
        let server = "mcp__shepherd__"
        return name.hasPrefix(server) ? String(name.dropFirst(server.count)) : name
    }

    static let museTools = ["read_file": "read", "write_file": "write", "edit_file": "edit", "search": "grep",
                                    "request_user_input": "ask_user"]
    /// Muse Code's other tools that run shell text, and where each carries it: a hook on `Bash` has to see them.
    private static let museShell = ["monitor": "command", "bash_input": "chars"]
    private static let museEdit = ["find": "oldText", "replace": "newText"]

    private static func renamed(_ input: [String: Any], _ keys: [String: String]) -> [String: Any] {
        var result = [String: Any]()
        for (key, value) in input { result[keys[key] ?? key] = value }
        return result
    }

    /// The calls one of the harness's is: one, but for a Codex patch, which may change several files; nil for a patch
    /// whose files can't be told.
    func calls(_ tool: String, _ input: [String: Any]) -> [Call]? {
        switch self {
        case .muse:
            if let key = Self.museShell[tool], let text = input[key] as? String, !text.isEmpty {
                return [Call(name: "bash", arguments: Self.renamed(input, [key: "command"]))]
            }
            let name = Self.museTools[tool] ?? Self.toolName(tool)
            return [Call(name: name, arguments: name == "edit" ? Self.renamed(input, Self.museEdit) : input)]
        case .codex:
            if tool == "Bash" { return [Call(name: "bash", arguments: input)] }
            guard tool == "apply_patch" else { return [Call(name: Self.toolName(tool), arguments: input)] }
            return Self.patchFiles(input["command"] as? String ?? "")
        }
    }

    /// The input the harness is given back for one a hook changed; nil when it can't be put back.
    func harnessInput(_ arguments: [String: Any], tool: String) -> [String: Any]? {
        switch self {
        case .muse:
            if let key = Self.museShell[tool] { return Self.renamed(arguments, ["command": key]) }
            return tool == "edit_file" ? Self.renamed(arguments, ["oldText": "find", "newText": "replace"]) : arguments
        case .codex:
            if tool == "apply_patch" { return nil }
            if tool == "Bash" { return arguments["command"] is String ? arguments : nil }
            return arguments
        }
    }

    /// The files a patch names, as far as they can be told.
    static func patchPaths(_ patch: String) -> [String] {
        let markers = ["*** Add File: ", "*** Update File: ", "*** Delete File: "]
        return patch.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            return markers.first { line.hasPrefix($0) }.map { String(line.dropFirst($0.count)) }
        }
    }

    /// Each file a Codex patch touches: a new one as `write` with its content, the rest as `edit` with its part of the
    /// patch. None for a patch that changes none, which Codex refuses itself; nil when a line can't be placed, so no hook
    /// would see that file. Read as Codex reads it: it takes a patch wrapped in a heredoc, and an environment's name.
    static func patchFiles(_ patch: String) -> [Call]? {
        var files = [(path: String, added: Bool, lines: [String])]()
        // By scalar, as Codex splits it: "\r\n" is one Character, which "\n" doesn't match.
        var lines = patch.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(Substring($0.last == "\r" ? $0.dropLast() : $0)) }
        if lines.count >= 4, ["<<EOF", "<<'EOF'", "<<\"EOF\""].contains(lines[0]), lines[lines.count - 1].hasSuffix("EOF") {
            lines = Array(lines.dropFirst().dropLast())
        }
        var began = false, ended = false
        for line in lines {
            // Codex reads a header through the space around it.
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let header = [("*** Add File: ", true), ("*** Update File: ", false), ("*** Delete File: ", false), ("*** Move to: ", false)]
            if let (marker, added) = header.first(where: { trimmed.hasPrefix($0.0) }) {
                files.append((trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces), added, [trimmed]))
            } else if !files.isEmpty, let first = line.unicodeScalars.first, "+- ".unicodeScalars.contains(first) {
                files[files.count - 1].lines.append(line)
            } else if trimmed.hasPrefix("***") {
                if trimmed == "*** Begin Patch" { began = true }
                else if trimmed == "*** End Patch" { ended = true }
                else if trimmed != "*** End of File", !(files.isEmpty && trimmed.hasPrefix("*** Environment ID: ")) { return nil }
            } else if !files.isEmpty {
                files[files.count - 1].lines.append(line)
            } else if !trimmed.isEmpty {
                return nil
            }
        }
        if files.isEmpty { return began && ended ? [] : nil }
        return files.map { file in
            var arguments: [String: Any] = ["path": file.path]
            if file.added {
                arguments["content"] = file.lines.filter { $0.hasPrefix("+") }.map { $0.dropFirst() + "\n" }.joined()
            } else {
                arguments["patch"] = file.lines.joined(separator: "\n")
            }
            return Call(name: file.added ? "write" : "edit", arguments: arguments)
        }
    }
}

/// The line a thread says where a hook changed a call: the call's own row keeps the model's arguments. A pi thread's is
/// posted by `shepherd-hooks.ts`, in the same words.
enum ToolHookRewrite {
    static let customType = "shepherd.hook.rewrite"

    static func note(_ input: [String: Any]) -> String {
        let text = input["command"] as? String ?? input["chars"] as? String
            ?? (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return "A hook changed this call to: " + ToolHookAnswer.clip(text, 2_000)
    }
}

/// What the hook's process is told, as both harnesses read it: exit 2 and a reason on stderr blocks a call.
struct ToolHookAnswer: Codable, Equatable {
    var exit: Int32 = 0
    var stdout = ""
    var stderr = ""

    static func deny(_ reason: String) -> ToolHookAnswer { ToolHookAnswer(exit: 2, stderr: clip(reason)) }

    static func json(_ event: String, _ fields: [String: Any]) -> ToolHookAnswer {
        let object = ["hookSpecificOutput": fields.merging(["hookEventName": event]) { $1 }]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return ToolHookAnswer(stdout: String(decoding: data, as: UTF8.self))
    }

    /// Well inside what either harness reads of an answer.
    static func clip(_ text: String, _ limit: Int = 12_000) -> String {
        text.utf8.count <= limit ? text : String(decoding: text.utf8.prefix(limit), as: UTF8.self) + "…"
    }

    /// What to add to a call's result. The limit is on the answer as written, where escaping can make it far longer.
    static func context(_ event: String, _ text: String, limit: Int) -> ToolHookAnswer {
        var size = 12_000
        while true {
            let answer = json(event, ["additionalContext": clip(text, size)])
            if answer.stdout.utf8.count <= limit || size == 0 { return answer }
            size = size * 3 / 4
        }
    }
}

/// A hook's process waiting on the host.
struct HeldToolHook {
    var gate: String
    var before: Bool
    /// What the host was asked, told again if the hook leaves before its answer.
    var fields: [String: Any]
    var answer: (ToolHookAnswer) throws -> Void
}

/// The adapter's side of those hooks: one conversation with the host per hook run.
protocol ToolHookAdapter: AnyObject {
    var gates: AdapterGates { get set }
    var heldHooks: [String: HeldToolHook] { get set }
    var hookHarness: ToolHookHarness { get }
    var hookTime: Date { get }
    var host: ([String: Any]) throws -> Void { get }
    /// The harness's call `callID` now runs with `input`.
    func rewrote(_ callID: String, _ input: [String: Any])
    /// How the call `callID` failed, for a harness that hands a failed one to its after-hook as a success.
    func failure(of callID: String) -> String?
    /// The harness blocks a call whose hook left without an answer.
    var blocksFailedHooks: Bool { get }
    /// `answer`, for a harness that needs to know what a hook's call was told.
    func answering(_ input: [String: Any], _ answer: @escaping (ToolHookAnswer) throws -> Void) -> (ToolHookAnswer) throws -> Void
}

extension ToolHookAdapter {
    func rewrote(_ callID: String, _ input: [String: Any]) {}
    func failure(of callID: String) -> String? { nil }
    var blocksFailedHooks: Bool { false }
    func answering(_ input: [String: Any], _ answer: @escaping (ToolHookAnswer) throws -> Void) -> (ToolHookAnswer) throws -> Void { answer }

    /// A hook's process handed over `input`; `answer` is what it prints, now or when the host has decided.
    func toolHook(_ key: String, _ input: [String: Any], answer: @escaping (ToolHookAnswer) throws -> Void) throws {
        let event = input["hook_event_name"] as? String ?? ""
        let tool = input["tool_name"] as? String ?? ""
        let callID = input["tool_use_id"] as? String ?? ""
        let arguments = input["tool_input"] as? [String: Any] ?? [:]
        let answer = answering(input, answer)
        let read = hookHarness.calls(tool, arguments)
        let calls = read ?? []
        switch event {
        case "PreToolUse" where gates.tool && read == nil:
            try answer(.deny("Shepherd's hooks can't tell which files this patch changes, so it did not run. Send it as a plain patch, each file under its own header."))
        case "PostToolUse" where gates.results && read == nil:
            try answer(.json(event, ["additionalContext": "Shepherd's hooks can't tell which files this patch changes, so its result wasn't reviewed."]))
        case "PreToolUse" where gates.tool:
            try askBefore(key, calls[...], tool: tool, callID: callID, original: arguments, changed: nil, answer: answer)
        case "PostToolUse" where gates.results, "PostToolUseFailure" where gates.results:
            let failed = event == "PostToolUseFailure"
            var content = Self.text(input[failed ? "error" : "tool_response"])
            let failure = failure(of: callID)
            if let failure { content += "\n" + failure }
            try askAfter(key, calls[...], callID: callID, event: event, content: content,
                         failed: failed || failure != nil, said: [], answer: answer)
        default:
            try answer(ToolHookAnswer())
        }
    }

    /// The hook's process left before its answer, which now goes nowhere. Before a call, the harness then runs it
    /// (Stop answers its hooks first), so the host is told.
    func dropToolHook(_ key: String) throws {
        guard let hook = heldHooks.removeValue(forKey: key) else { return }
        _ = gates.take(hook.gate)
        guard hook.before else { return }
        var lost = hook.fields.merging(["type": "tool_gate_lost_request", "id": hook.gate]) { $1 }
        if blocksFailedHooks { lost["blocked"] = true }
        try host(lost)
    }

    /// Stop: nothing that waits on a hook runs.
    func stopToolHooks() throws {
        let held = heldHooks
        heldHooks.removeAll()
        for hook in held.values {
            _ = gates.take(hook.gate)
            try hook.answer(hook.before ? .deny("The run was stopped.") : ToolHookAnswer())
        }
    }

    private static func text(_ value: Any?) -> String {
        if let text = value as? String { return text }
        guard let value, let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func hold(_ key: String, before: Bool, _ kind: String, _ fields: [String: Any],
                      answer: @escaping (ToolHookAnswer) throws -> Void,
                      resume: @escaping ([String: Any]) throws -> Void) throws {
        let (id, request) = gates.ask(kind, fields, now: hookTime) { [unowned self] response in
            heldHooks[key] = nil
            try resume(response)
        }
        heldHooks[key] = HeldToolHook(gate: id, before: before, fields: fields, answer: answer)
        try host(request)
    }

    private func askBefore(_ key: String, _ calls: ArraySlice<ToolHookHarness.Call>, tool: String, callID: String,
                           original: [String: Any], changed: [String: Any]?,
                           answer: @escaping (ToolHookAnswer) throws -> Void) throws {
        guard let call = calls.first else {
            guard let changed else { return try answer(ToolHookAnswer()) }
            let rewrite = ToolHookAnswer.json("PreToolUse", ["permissionDecision": "allow", "updatedInput": changed])
            // Never the original in place of what a hook asked for.
            guard rewrite.stdout.utf8.count <= hookHarness.answerLimit else {
                return try answer(.deny("A hook changed this call's input, which is too large to hand back to \(hookHarness.name), so it did not run."))
            }
            rewrote(callID, changed)
            return try answer(rewrite)
        }
        try hold(key, before: true, "tool_gate", ["toolName": call.name, "toolCallId": callID, "arguments": call.arguments],
                 answer: answer) { [unowned self] response in
            if response["timedOut"] as? Bool == true {
                return try answer(.deny("Shepherd's hooks didn't answer within \(gates.limit), so this call was blocked. Try again."))
            }
            if response["action"] as? String == "deny" {
                return try answer(.deny(response["reason"] as? String ?? "A hook denied this call."))
            }
            var changed = changed
            if let next = response["arguments"] as? [String: Any], !(next as NSDictionary).isEqual(to: call.arguments) {
                guard let input = hookHarness.harnessInput(next, tool: tool) else {
                    return try answer(.deny("A hook changed this call's input, which Shepherd can't hand back to \(hookHarness.name), so it did not run."))
                }
                changed = input
            }
            try askBefore(key, calls.dropFirst(), tool: tool, callID: callID, original: original, changed: changed, answer: answer)
        }
    }

    private func askAfter(_ key: String, _ calls: ArraySlice<ToolHookHarness.Call>, callID: String, event: String, content: String,
                          failed: Bool, said: [String], answer: @escaping (ToolHookAnswer) throws -> Void) throws {
        guard let call = calls.first else {
            guard !said.isEmpty else { return try answer(ToolHookAnswer()) }
            return try answer(.context(event, said.joined(separator: "\n\n"), limit: hookHarness.answerLimit))
        }
        try hold(key, before: false, "tool_result",
                 ["toolName": call.name, "toolCallId": callID, "arguments": call.arguments, "content": content, "isError": failed],
                 answer: answer) { [unowned self] response in
            var said = said
            if response["timedOut"] as? Bool == true {
                let note = gates.timeoutNote("about this tool's result")["content"] as? String ?? ""
                said.append(note + " It wasn't reviewed.")
            } else if let reviewed = response["content"] as? String {
                // The harness keeps the result: only what the host added goes to the model.
                let added = reviewed.hasPrefix(content) ? String(reviewed.dropFirst(content.count)) : reviewed
                let text = added.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { said.append(text) }
            }
            try askAfter(key, calls.dropFirst(), callID: callID, event: event, content: content, failed: failed, said: said, answer: answer)
        }
    }
}
