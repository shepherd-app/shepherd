import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Settings ▸ Hooks for a Kestrel thread, as `shepherd-hooks.ts` runs them for pi's: every hook the person hasn't switched
/// off, from This Mac's and the space's Shepherd, Claude Code and Codex files, runs on the thread's events, and what each
/// did shows as a `shepherd.hook` row. Kestrel's own gates give the host its say: before and after every tool call
/// (`set_tool_gate` with results, its own shell, read, edit and write and a Codemode script's calls too), before a prompt
/// is taken (`input_gate`) and before a run settles (`settle_gate`); a helper's start and finish come from the thread's
/// published runs. A broken hook setup never breaks the thread.
final class KestrelHooks {
    static let outputCap = 64 << 10
    static let contextCap = 10_000
    static let stopSendBackLimit = 3
    static let maxTimeout: Double = 600
    static let proposalMarker = "shepherd.hook.proposal"
    static let editedChoice = "Added in Settings"

    /// Kestrel's tools under the names hooks match (`HookMatcher.agentTools`): its `shell` is pi's `bash`, `search` its `grep`.
    static let agentNames = ["shell": "bash", "search": "grep"]

    static let proposeTool = tool(events: HookEvent.allCases)

    private static func tool(events: [HookEvent], note: String = "") -> RPCHostTool {
        RPCHostTool(
            name: "hook_propose",
            description: "Propose a hook (a command Shepherd runs at an agent event, e.g. after edits or on stop) for the person to add. "
                + "It's tested on a sample event, then they choose. If the request leaves the event open, ask one question first with ask_user." + note,
            parameters: .object([
                "type": .string("object"),
                "required": .array([.string("name"), .string("event"), .string("command"), .string("scope")]),
                "properties": .object([
                    "name": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(80)]),
                    "event": .object(["type": .string("string"), "enum": .array(events.map { .string($0.rawValue) })]),
                    "matcher": .object(["type": .string("string"), "maxLength": .number(200),
                                        "description": .string("Regex on the tool name (Edit|Write) or source; omit for all")]),
                    "command": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(4000)]),
                    "statusMessage": .object(["type": .string("string"), "maxLength": .number(120)]),
                    "timeout": .object(["type": .string("number"), "minimum": .number(1), "maximum": .number(maxTimeout)]),
                    "scope": .object(["type": .string("string"), "enum": .array([.string("space"), .string("mac")])]),
                    "sample": .object(["type": .string("object"), "additionalProperties": .bool(true), "description": .string("Event JSON to test with")]),
                ]),
            ]))
    }

    /// `hook_propose` as this thread is offered it: only the events its harness runs.
    var proposal: RPCHostTool {
        Self.tool(events: HookEvent.allCases.filter { HarnessSupport.runs($0, harness: features.harness) },
                  note: features.harness == "codex"
                      ? " In this thread, tool hooks don't see text typed into a running command or your own web and tool search, "
                          + "and PostToolUse doesn't run after a failed patch, MCP tool or Shepherd tool." : "")
    }

    private unowned let features: KestrelFeatures
    private let catalog: HookCatalog
    private let settings: HookSettingsStore
    private var ranThisRun: Set<HookEvent> = []
    private var stopStreak = 0
    private var working = 0
    /// The thread's `SessionStart` hook while it runs, and the messages that wait for what it says.
    private var starting = false
    private var startWaiters: [([KestrelRow]) -> Void] = []
    /// The helpers seen so far, by run id: true while live.
    private var helpers: [String: Bool] = [:]

    /// What a run's hooks have done so far, as an update hands it to the next build. A hook still running is not handed
    /// over: its command's answer is this process's (`isRunning`).
    struct Handoff: Codable {
        var ranThisRun: Set<HookEvent>
        var stopStreak: Int
        var helpers: [String: Bool]?
    }
    var isRunning: Bool { working > 0 }
    var handoff: Handoff { Handoff(ranThisRun: ranThisRun, stopStreak: stopStreak, helpers: helpers) }
    func adopt(_ saved: Handoff) {
        ranThisRun = saved.ranThisRun
        stopStreak = saved.stopStreak
        helpers.merge(saved.helpers ?? [:]) { current, _ in current }
    }

    init(features: KestrelFeatures, settingsDirectory: URL, home: String) {
        self.features = features
        catalog = HookCatalog(home: home, support: settingsDirectory.deletingLastPathComponent())
        settings = catalog.settingsStore
    }

    /// `hook_propose` is offered where a person can approve: not an automation's run.
    var proposes: Bool { !features.unattended && features.environment["SHEPHERD_DESIGN_ID"] == nil }

    private var root: String { catalog.spaceRoot(forCwd: features.cwd) ?? PiHome.canonical(features.cwd) }

    // MARK: - Running hooks

    struct Result {
        var exit: Int32?
        var stdout = ""
        var stderr = ""
        var milliseconds = 0
        var timedOut = false
    }

    /// One handler's result, as the runtime reads it.
    struct Outcome {
        var failed = false
        var block = false
        var reason = ""
        var permission: String?
        var updatedInput: [String: JSONValue]?
        var contexts: [String] = []
        var systemMessage: String?
        var stop = false
        var stopReason = ""
    }

    /// What one event's hooks said together, and the rows to show.
    struct Merged {
        struct Said { var entry: HookEntry; var reason: String; var meta: String; var detail: String? }
        var block = false
        var reasons: [Said] = []
        var permissions: [(decision: String, said: Said)] = []
        var updatedInput: [String: JSONValue]?
        var contexts: [String] = []
        var stop = false
        var stopReason = ""
        var rows: [KestrelRow] = []
    }

    static func interpret(_ event: HookEvent, _ result: Result) -> Outcome {
        var out = Outcome()
        if result.exit == 2 {
            out.block = true
            out.reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.reason.isEmpty { out.reason = "A hook blocked this." }
            if event == .preToolUse { out.permission = "deny" }
            return out
        }
        guard result.exit == 0 else { out.failed = true; return out }
        let text = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("{"), let json = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)), case .object = json else {
            if !text.isEmpty, event == .sessionStart || event == .userPromptSubmit { out.contexts.append(text) }
            return out
        }
        let specific = json["hookSpecificOutput"]?.objectFields ?? [:]
        if json["decision"]?.stringValue == "block" {
            out.block = true
            out.reason = HookTester.cut(json["reason"]?.stringValue ?? "A hook blocked this.")
        }
        if event == .preToolUse {
            let legacy = json["decision"]?.stringValue == "approve" ? "allow" : json["decision"]?.stringValue == "block" ? "deny" : nil
            let given = specific["permissionDecision"]?.stringValue
            if let decision = ["allow", "deny", "ask"].contains(given ?? "") ? given : legacy {
                out.permission = decision
                out.reason = HookTester.cut(specific["permissionDecisionReason"]?.stringValue ?? json["reason"]?.stringValue ?? out.reason)
            }
            if case .object(let input)? = specific["updatedInput"] { out.updatedInput = input }
        }
        for context in [specific["additionalContext"]?.stringValue, json["additionalContext"]?.stringValue].compactMap({ $0 })
        where !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.contexts.append(context)
        }
        if let message = json["systemMessage"]?.stringValue, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.systemMessage = HookTester.cut(message)
        }
        if json["continue"]?.boolValue == false {
            out.stop = true
            out.stopReason = HookTester.cut(json["stopReason"]?.stringValue ?? "")
        }
        return out
    }

    static func timeout(_ event: HookEvent, _ handler: HookHandler) -> Double {
        let asked = handler.timeout ?? 0
        if event == .sessionEnd { return min(asked > 0 ? asked : 1, 3) }
        return min(asked > 0 ? asked : 60, maxTimeout)
    }

    static func name(_ handler: HookHandler) -> String {
        if let status = handler.statusMessage, !status.isEmpty { return status }
        if handler.type == "mcp_tool" { return mcpName(handler) }
        return commandWord(handler.command ?? "")
    }

    static func mcpName(_ handler: HookHandler) -> String {
        func clean(_ text: String?) -> String { (text ?? "").replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression) }
        return "mcp__\(clean(handler.server))__\(clean(handler.tool))"
    }

    /// The command's own first word; a leading shell test guards the command and names nothing.
    static func commandWord(_ command: String) -> String {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?:\[\[?\s[^\]]*\]\]?|test\s[^&|;]*)\s*(?:&&|\|\||;)\s*"#, with: "", options: .regularExpression)
        let word = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return word.range(of: #"[\p{L}\p{N}]"#, options: .regularExpression) != nil ? word : "hook"
    }

    static func clip(_ text: String, _ limit: Int = 120) -> String {
        let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    private func row(_ kind: String, _ event: HookEvent, _ entry: HookEntry?, content: String? = nil, detail: String? = nil,
                     meta: String? = nil, lines: [String]? = nil) -> KestrelRow {
        let name = entry.map { Self.name($0.handler) } ?? "Hooks"
        var details: [String: JSONValue] = ["kind": .string(kind), "event": .string(event.rawValue), "name": .string(name)]
        if let detail { details["detail"] = .string(detail) }
        if let meta { details["meta"] = .string(meta) }
        if let lines { details["lines"] = .array(lines.map(JSONValue.string)) }
        if let entry { details["hash"] = .string(entry.hash); details["file"] = .string(entry.file) }
        // Shepherd's own rows reach the model only when they carry what the agent should read.
        let context = kind == "context" || (kind == "sentBack" && event != .postToolUse)
        return KestrelRow(customType: "shepherd.hook", content: content ?? "\(name) (\(event.rawValue))", details: .object(details), context: context)
    }

    /// A context row's first lines; the whole of a long one is in the file the agent is told to read.
    static func preview(_ context: String) -> [String] {
        HookTester.cut(context).split(separator: "\n", omittingEmptySubsequences: false).prefix(5).map(String.init)
    }

    private func contextText(_ name: String, _ event: HookEvent, _ context: String) -> String {
        guard context.count > Self.contextCap else { return "Hook context from \(name) (\(event.rawValue)):\n\(context)" }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-hook-context-\(UUID().uuidString).md")
        try? Data(context.utf8).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return "Hook context from \(name) (\(event.rawValue)) is \(context.count) characters, saved to \(file.path). Read it."
    }

    /// The environment a hook runs in: the host's without any agent's identity or secrets, with the thread's PATH.
    private var hookEnvironment: [String: String] {
        var environment = PiHome.withoutAgentOnly(ProcessInfo.processInfo.environment)
        if let path = Self.ownPath(features.environment) ?? LoginShell.path { environment["PATH"] = path }
        return environment
    }

    /// The PATH a thread's launch names. Claude Code's is only the system folders (`ClaudeAccount.isolatedEnvironment`), where a
    /// hook finds none of the person's tools: it gets their login shell's instead.
    static func ownPath(_ thread: [String: String]) -> String? {
        thread["SHEPHERD_HARNESS_ENGINE"] == AgentEngine.claude.rawValue ? nil : thread["PATH"]
    }

    /// Runs one command handler: `sh -c` in the space's root, the event on stdin. Blocking; never throws.
    static func run(_ command: String, root: String, event: HookEvent, input: JSONValue, timeout: Double,
                    environment: [String: String]) -> Result {
        let started = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Int { Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) }
        var environment = environment
        environment["CLAUDE_PROJECT_DIR"] = root
        environment["SHEPHERD_HOOK_EVENT"] = event.rawValue
        let data = (try? JSONEncoder().encode(input)) ?? Data("{}".utf8)
        do {
            let result = try BoundedCommand.run(["/bin/sh", "-c", command], directory: URL(fileURLWithPath: root),
                                                environment: environment, input: data, timeout: max(timeout, 0.1), outputLimit: 4 << 20)
            return Result(exit: result.status, stdout: HookTester.answer(result.output, exit: result.status),
                          stderr: String(decoding: result.errors.prefix(outputCap), as: UTF8.self), milliseconds: elapsed())
        } catch BoundedCommand.Failure.timedOut {
            return Result(exit: nil, milliseconds: elapsed(), timedOut: true)
        } catch {
            return Result(exit: nil, stderr: "\(error)", milliseconds: elapsed())
        }
    }

    /// Runs the hooks of `event` that match `name`, together, and merges what they say. `completion` comes on the
    /// session's queue, unless the thread's features are gone by then. The files are read afresh each time, as pi's runtime
    /// reads them, off the queue.
    func fire(_ event: HookEvent, _ extra: [String: JSONValue], name: String? = nil, detail: String? = nil,
              completion: @escaping (Merged) -> Void) {
        let catalog = self.catalog, root = self.root, environment = hookEnvironment, later = features.later
        var input: [String: JSONValue] = ["session_id": .string(features.sessionID), "transcript_path": .string(""),
                                          "cwd": .string(features.cwd), "hook_event_name": .string(event.rawValue)]
        input.merge(extra) { $1 }
        let payload = JSONValue.object(input)
        // Codex changes files with `apply_patch`, the name its own hooks files match.
        let alsoNamed = features.harness == "codex" && (name == "write" || name == "edit") ? "apply_patch" : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let entries = catalog.load(spaceRoots: [root]).entries.filter { entry in
                entry.runs && entry.hookEvent == event && (name.map { tool in
                    HookMatcher.matches(entry.matcher, agentTool: tool)
                        || alsoNamed.map { HookMatcher.matches(entry.matcher, name: $0) } == true
                } ?? true)
            }
            var awaited: [HookEntry] = []
            for entry in entries {
                if entry.handler.type == "command", let command = entry.handler.command, entry.handler.isAsync {
                    // Runs in the background; nothing waits for it or reads it.
                    let timeout = Self.timeout(event, entry.handler)
                    DispatchQueue.global(qos: .utility).async { _ = Self.run(command, root: root, event: event, input: payload, timeout: timeout, environment: environment) }
                } else {
                    awaited.append(entry)
                }
            }
            guard !awaited.isEmpty else { later { completion(Merged()) }; return }
            let status = awaited.lazy.compactMap { $0.handler.statusMessage }.first { !$0.isEmpty }
            if let status { later { self?.showWorking(status) } }
            var results = [Result](repeating: Result(), count: awaited.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: awaited.count) { index in
                let handler = awaited[index].handler
                let result: Result
                if handler.type == "command", let command = handler.command {
                    result = Self.run(command, root: root, event: event, input: payload, timeout: Self.timeout(event, handler), environment: environment)
                } else {
                    // An mcp_tool hook needs the agent's MCP tools, which the host doesn't hold.
                    result = Result(exit: nil, stderr: "mcp_tool hooks need the agent's own MCP tools, which this event doesn't offer")
                }
                lock.withLock { results[index] = result }
            }
            later {
                guard let self else { return }
                if status != nil { self.doneWorking() }
                completion(self.merge(event, awaited, results, detail: detail))
            }
        }
    }

    private func showWorking(_ text: String) {
        working += 1
        features.ui(RPCExtensionUIRequest(id: "hook-status", method: "setStatus", statusKey: "shepherd.hook", statusText: text))
    }

    private func doneWorking() {
        guard working > 0 else { return }
        working -= 1
        if working == 0 { features.ui(RPCExtensionUIRequest(id: "hook-status", method: "setStatus", statusKey: "shepherd.hook", statusText: nil)) }
    }

    private func merge(_ event: HookEvent, _ entries: [HookEntry], _ results: [Result], detail: String?) -> Merged {
        var merged = Merged()
        for (entry, result) in zip(entries, results) {
            let outcome = Self.interpret(event, result)
            let command = entry.handler.type == "mcp_tool" ? Self.mcpName(entry.handler) : entry.handler.command ?? ""
            let ended = result.timedOut ? "timed out" : result.exit.map { "exit \($0)" } ?? "didn't start"
            let meta = "\(Self.clip(command, 80)) · \(ended) · \(result.milliseconds) ms"
            let parts = [entry.matcher.isEmpty ? nil : entry.matcher, detail].compactMap { $0 }
            let rowDetail = parts.isEmpty ? nil : parts.joined(separator: " · ")
            let name = Self.name(entry.handler)
            if outcome.failed {
                let said = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                merged.rows.append(row("failed", event, entry, content: "A hook failed: \(name) (\(event.rawValue))", detail: rowDetail, meta: meta,
                                       lines: Array(said.split(separator: "\n").suffix(5).map(String.init))))
                continue
            }
            let said = Merged.Said(entry: entry, reason: outcome.reason, meta: meta, detail: rowDetail)
            if outcome.block { merged.block = true; merged.reasons.append(said) }
            if let permission = outcome.permission { merged.permissions.append((permission, said)) }
            if let input = outcome.updatedInput { merged.updatedInput = input }
            for context in outcome.contexts {
                merged.contexts.append(context)
                merged.rows.append(row("context", event, entry, content: contextText(name, event, context), detail: rowDetail, meta: meta,
                                       lines: Self.preview(context)))
            }
            if let message = outcome.systemMessage {
                merged.rows.append(row("systemMessage", event, entry, content: "\(name): \(message)", detail: rowDetail, meta: meta, lines: [message]))
            }
            if outcome.stop { merged.stop = true; if !outcome.stopReason.isEmpty { merged.stopReason = outcome.stopReason } }
            let visible = outcome.block || outcome.permission != nil || outcome.updatedInput != nil || !outcome.contexts.isEmpty
                || outcome.systemMessage != nil || outcome.stop
            // Runs with no visible effect collapse into one row per event and agent run.
            if !visible, ranThisRun.insert(event).inserted {
                merged.rows.append(row("ran", event, entry, content: "Hook ran: \(name) (\(event.rawValue))", detail: rowDetail, meta: meta))
            }
        }
        if merged.stop {
            merged.rows.append(row("systemMessage", event, nil, content: "A hook stopped the agent" + (merged.stopReason.isEmpty ? "." : ": \(merged.stopReason)"),
                                   lines: merged.stopReason.isEmpty ? [] : [merged.stopReason]))
        }
        return merged
    }

    // MARK: - Events

    func sessionStart() {
        starting = true
        fire(.sessionStart, ["source": .string("startup")], name: "startup") { [weak self] merged in
            guard let self else { return }
            self.starting = false
            let waiting = self.startWaiters
            self.startWaiters = []
            guard let first = waiting.first else { self.add(merged.rows); return }
            first(merged.rows)
            for next in waiting.dropFirst() { next([]) }
        }
    }

    /// `body` with the start hook's rows once it has finished, so they are ahead of the first message, as pi's
    /// `session_start` awaits it; at once, with none, when it isn't running. The hook's timeout bounds the wait.
    func afterStart(_ body: @escaping ([KestrelRow]) -> Void) {
        if starting { startWaiters.append(body) } else { body([]) }
    }

    /// No prompt waits for the start hook any more: its rows are posted on their own when it ends.
    func stopWaiting() { startWaiters = [] }

    func sessionEnd() {
        stopWaiting()
        // The thread is gone: what the hooks say goes nowhere, but they run.
        fire(.sessionEnd, ["reason": .string("other")], name: nil) { _ in }
    }

    /// `UserPromptSubmit`: the rows go before the message; `handled` when a hook blocked it or stopped the agent.
    func prompt(_ text: String, completion: @escaping ([KestrelRow], Bool) -> Void) {
        stopStreak = 0
        fire(.userPromptSubmit, ["prompt": .string(text)]) { [weak self] merged in
            guard let self else { completion([], false); return }
            if merged.block, let said = merged.reasons.first {
                completion(merged.rows.filter { !$0.isContext } + [self.row("denied", .userPromptSubmit, said.entry,
                    content: "A hook blocked this message: \(said.reason)", detail: Self.clip(text, 80), meta: said.meta, lines: [said.reason])], true)
                return
            }
            completion(merged.stop ? merged.rows.filter { !$0.isContext } : merged.rows, merged.stop)
        }
    }

    struct Verdict {
        var allowed = true
        var reason: String?
        var arguments: JSONValue?
        var stop = false
    }

    static func agentName(_ tool: String) -> String { agentNames[tool] ?? tool }

    /// Claude Code's names for a call's input: `file_path` beside `path`.
    static func claudeInput(_ arguments: JSONValue) -> JSONValue {
        guard case .object(var fields) = arguments, case .string? = fields["path"], fields["file_path"] == nil else { return arguments }
        fields["file_path"] = fields["path"]
        return .object(fields)
    }

    static func callText(_ tool: String, _ arguments: JSONValue) -> String {
        let subject = arguments["path"]?.stringValue ?? arguments["file_path"]?.stringValue ?? arguments["command"]?.stringValue
            ?? arguments["pattern"]?.stringValue ?? arguments["script"]?.stringValue ?? ""
        return "\(tool) \(subject)".trimmingCharacters(in: .whitespaces)
    }

    /// `PreToolUse`: allowed, denied (the model reads why), or asked of the person; a hook may change the input.
    func beforeTool(name tool: String, callID: String, arguments: JSONValue, completion: @escaping (Verdict) -> Void) {
        let agent = Self.agentName(tool)
        let detail = Self.clip(Self.callText(agent, arguments), 80)
        let run = features.runsOver
        features.hookDeciding(callID)
        fire(.preToolUse, ["tool_name": .string(HookMatcher.claudeName(forAgentTool: agent)), "tool_input": Self.claudeInput(arguments),
                           "tool_use_id": .string(callID)], name: agent, detail: detail) { [weak self] merged in
            guard let self else { completion(Verdict()); return }
            // What runs if the call is allowed, which is what the person is asked about.
            let next = merged.updatedInput.flatMap { Self.rewritten(arguments, with: $0) }
            let call = Self.callText(agent, next ?? arguments)
            self.permit(merged, run: run, callID: callID, detail: detail, call: call) { [weak self] blocked in
                self?.features.hookDecided(callID)
                var verdict = Verdict()
                if let blocked { verdict.allowed = false; verdict.reason = blocked; completion(verdict); return }
                verdict.arguments = next
                // Muse Code's adapter says it itself, once Muse Code has run what the hook left.
                if !merged.stop, let self, let next, next != arguments, ["claude", "kestrel"].contains(self.features.harness) {
                    self.post(run, [Self.rewriteRow(next)])
                }
                if merged.stop {
                    verdict = Verdict(allowed: false, reason: merged.stopReason.isEmpty ? "A hook stopped the agent." : merged.stopReason, stop: true)
                }
                completion(verdict)
            }
        }
    }

    private static func rewriteRow(_ arguments: JSONValue) -> KestrelRow {
        let input = (try? JSONEncoder().encode(arguments)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return KestrelRow(customType: ToolHookRewrite.customType, content: ToolHookRewrite.note(input ?? [:]), context: false)
    }

    /// A hook's input merged over the call's; a Claude Code `file_path` goes back to the agent's `path`.
    private static func rewritten(_ arguments: JSONValue, with updated: [String: JSONValue]) -> JSONValue? {
        guard case .object(var fields) = arguments else { return nil }
        var next = updated
        if fields["path"] != nil, fields["file_path"] == nil, let path = next["file_path"] {
            if path != fields["path"] { next["path"] = path }
            next["file_path"] = nil
        }
        fields.merge(next) { $1 }
        return .object(fields)
    }

    /// One verdict from what the hooks said: any deny blocks; an ask asks the person (no one to answer: deny). Posts the rows.
    private func permit(_ merged: Merged, run: Int, callID: String, detail: String, call: String, completion: @escaping (String?) -> Void) {
        let decisions = merged.permissions.map(\.decision)
        if decisions.contains("deny"), let deny = merged.permissions.first(where: { $0.decision == "deny" })?.said {
            post(run, merged.rows + [row("denied", .preToolUse, deny.entry, content: "A hook denied \(detail): \(deny.reason.isEmpty ? "no reason given" : deny.reason)",
                                             detail: deny.detail, meta: deny.meta, lines: deny.reason.isEmpty ? [] : [deny.reason])])
            completion(deny.reason.isEmpty ? "A PreToolUse hook denied this call." : deny.reason)
            return
        }
        guard decisions.contains("ask"), let ask = merged.permissions.first(where: { $0.decision == "ask" })?.said else {
            post(run, merged.rows)
            completion(nil)
            return
        }
        let canAsk = !features.unattended
        /// nil: the call ended before anyone answered.
        let finish: (Bool?) -> Void = { [weak self] allowed in
            guard let self else { return }
            let said = allowed.map { $0 ? "allowed once" : "denied" } ?? "the call ended before an answer"
            self.post(run, merged.rows + [self.row("asked", .preToolUse, ask.entry, content: "A hook asked before \(Self.clip(call, 80)): \(said)",
                                                       detail: ask.detail, meta: ask.meta, lines: ask.reason.isEmpty ? [] : [ask.reason])])
            completion(allowed == true ? nil : allowed == nil ? "The call ended before the person answered the hook."
                       : canAsk ? "The person denied this call after a hook asked." : "A hook asked for the person's approval and no one can answer here.")
        }
        guard canAsk else { finish(false); return }
        // The whole call, never clipped: the person sees what they allow.
        let reason = (ask.reason.isEmpty ? "No reason given." : ask.reason).replacingOccurrences(of: #"\n\s*\n"#, with: "\n", options: .regularExpression)
        features.askAboutCall(callID, title: "A hook asks before this runs\n\n\(call)\n\n\(reason)\n\n\(ask.entry.file)",
                              options: ["Deny", "Allow once"], expired: { finish(nil) }) { answer in finish(answer == .value("Allow once")) }
    }

    /// `PostToolUse`: a block sends its reason back to the model with the result (`content`); `stop` ends the run.
    func afterTool(name tool: String, callID: String, arguments: JSONValue, content: String, isError: Bool,
                   completion: @escaping (String?, Bool) -> Void) {
        let agent = Self.agentName(tool)
        let detail = Self.clip(Self.callText(agent, arguments), 80)
        let run = features.runsOver
        fire(.postToolUse, ["tool_name": .string(HookMatcher.claudeName(forAgentTool: agent)), "tool_input": Self.claudeInput(arguments),
                            "tool_response": .object(["content": .string(content), "isError": .bool(isError)]), "tool_use_id": .string(callID)],
             name: agent, detail: detail) { [weak self] merged in
            guard let self else { completion(nil, false); return }
            var rows = merged.rows
            var replaced: String?
            if merged.block {
                let feedback = merged.reasons.map { "PostToolUse hook \(Self.name($0.entry.handler)): \($0.reason)" }.joined(separator: "\n")
                for said in merged.reasons {
                    rows.append(self.row("sentBack", .postToolUse, said.entry, content: "A hook sent feedback on \(detail): \(said.reason)",
                                         detail: said.detail, meta: said.meta, lines: [said.reason]))
                }
                replaced = content + "\n\n" + feedback
            }
            self.post(run, rows)
            completion(replaced, merged.stop)
        }
    }

    /// `Stop`: a block sends the agent back with its reason, at most three times in a row.
    func stop(outcome: String, completion: @escaping ([KestrelRow], Bool) -> Void) {
        guard outcome == "completed" else { completion([], false); return }
        if stopStreak >= Self.stopSendBackLimit {
            stopStreak = 0
            completion([row("systemMessage", .stop, nil, content: "Stop hooks sent the agent back \(Self.stopSendBackLimit) times in a row; it stops here.")], false)
            return
        }
        fire(.stop, ["stop_hook_active": .bool(stopStreak > 0)]) { [weak self] merged in
            guard let self else { completion([], false); return }
            guard merged.block, !merged.stop else {
                self.stopStreak = 0
                completion(merged.rows, false)
                return
            }
            self.stopStreak += 1
            let sent = merged.reasons.map { said in
                self.row("sentBack", .stop, said.entry, content: "A Stop hook (\(Self.name(said.entry.handler))) sent you back:\n\(said.reason)",
                         meta: said.meta, lines: [said.reason])
            }
            completion(merged.rows + sent, true)
        }
    }

    /// `SubagentStart` and `SubagentStop`: the thread's helpers as they are published, diffed by run as `shepherd-hooks.ts`
    /// diffs pi's. One first seen already ended (restored from disk) runs neither.
    func children(_ runs: [ChildRun]) {
        guard HarnessSupport.runs(.subagentStart, harness: features.harness) else { return }
        for run in runs {
            var input: [String: JSONValue] = ["agent_id": .string(run.runID), "agent_type": .string(run.role ?? ""),
                                              "task": .string(run.task ?? "")]
            if helpers[run.runID] == nil, run.state == "running" || run.state == "queued" {
                helpers[run.runID] = true
                fire(.subagentStart, input, name: run.role) { [weak self] merged in self?.add(merged.rows) }
            } else if helpers[run.runID] == true, ["complete", "failed", "stopped"].contains(run.state) {
                helpers[run.runID] = false
                input["state"] = .string(run.state)
                input["output"] = .string(run.output ?? "")
                input["stop_hook_active"] = .bool(false)
                fire(.subagentStop, input, name: run.role) { [weak self] merged in
                    guard let self else { return }
                    let sent = merged.reasons.map { said in
                        self.row("sentBack", .subagentStop, said.entry,
                                 content: "A SubagentStop hook (\(Self.name(said.entry.handler))) on \(run.role ?? "a helper"): \(said.reason)",
                                 meta: said.meta, lines: [said.reason])
                    }
                    self.add(merged.rows + sent)
                }
            }
        }
        // Ended ones go past the cap, so a thread that starts helpers for weeks doesn't keep them all.
        for (id, live) in helpers where !live && helpers.count > 512 { helpers[id] = nil }
    }

    /// The hook's process was ended while the host decided: the harness lets such a call run.
    func lost(_ tool: String, _ arguments: JSONValue, blocked: Bool = false) {
        let detail = Self.clip(Self.callText(Self.agentName(tool), arguments), 80)
        let outcome = blocked ? "was blocked" : "may have run unchecked"
        add([row("failed", .preToolUse, nil, content: "A hook's check of \(detail) ended early, so the call \(outcome).", detail: detail,
                 lines: ["Its process ended before Shepherd answered, so the call \(outcome)." + (blocked ? "" : " A later denial does not stop it.")])])
    }

    /// An adopted adapter that registered no hook runs none around tools, whatever Settings lists. With none listed,
    /// nothing is missing. `looked` runs once the hooks have been read.
    func toolsNeedRestart(looked: @escaping () -> Void = {}) {
        let catalog = self.catalog, root = self.root, later = features.later
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let events: Set<HookEvent> = [.preToolUse, .postToolUse]
            let listed = catalog.load(spaceRoots: [root]).entries.contains { $0.runs && $0.hookEvent.map(events.contains) == true }
            later {
                defer { looked() }
                guard let self, listed else { return }
                self.add([self.row("systemMessage", .preToolUse, nil,
                                   content: "Hooks before and after tools don't run in this thread until it is restarted.")])
            }
        }
    }

    /// A tool hook's rows. Once its run is over they are only shown and kept: none steers the run that followed.
    private func post(_ run: Int, _ rows: [KestrelRow]) {
        if features.runsOver == run { features.post(rows) } else { add(rows) }
    }

    /// Rows that arrive on their own, never a reason for another turn of a run under way.
    private func add(_ rows: [KestrelRow]) {
        features.post(rows, deliverAs: features.running ? "context" : nil)
    }

    /// The dialog methods: each waits for an answer. Everything else (`notify`, `setStatus`, `setTitle`) is one-way.
    private static func isDialog(_ request: RPCExtensionUIRequest) -> Bool {
        ["select", "confirm", "input", "editor"].contains(request.method)
    }

    /// `Notification`: the agent needs the person (a question, a failed run, a sign-in).
    func notify(reason: String, message: String) {
        fire(.notification, ["reason": .string(reason), "message": .string(message), "notification_type": .string(reason)], name: reason) { [weak self] merged in
            guard let self else { return }
            // An adapter's turn stays open on its question, where a report would steer it: what a hook says waits for the next prompt.
            self.features.post(merged.rows, deliverAs: self.features.adapterAsks ? "context" : nil)
        }
    }

    func observe(_ event: RPCEvent) {
        switch event {
        case .agentStart:
            ranThisRun = []
        // An adapter's own questions and approvals reach the thread without `openDialog`, which notifies for the rest.
        case .extensionUIRequest(let request) where features.adapterAsks && Self.isDialog(request):
            notify(reason: "question", message: String((request.title ?? "").split(separator: "\n", maxSplits: 1).first ?? ""))
        case .agentEnd(let messages, _):
            guard let last = messages.last(where: { $0.role == "assistant" }), last.stopReason == "error" else { return }
            let error = last.errorMessage ?? ""
            let signedOut = error.range(of: #"\b(401|unauthori[sz]ed|sign(ed)? ?(in|out)|log ?in|oauth|api key|credential|expired token)\b"#,
                                        options: [.regularExpression, .caseInsensitive]) != nil
            notify(reason: signedOut ? "signed_out" : "failed", message: Self.clip(error, 200))
        case .compactionStart(let reason):
            let trigger = reason == "manual" ? "manual" : "auto"
            fire(.preCompact, ["trigger": .string(trigger), "custom_instructions": .string("")], name: trigger) { [weak self] merged in self?.features.post(merged.rows) }
        case .compactionEnd(let reason, let result, _, _, _):
            guard result != nil else { return }
            let trigger = reason == "manual" ? "manual" : "auto"
            fire(.postCompact, ["trigger": .string(trigger)], name: trigger) { [weak self] merged in
                self?.features.post(merged.rows)
                self?.fire(.sessionStart, ["source": .string("compact")], name: "compact") { [weak self] merged in self?.add(merged.rows) }
            }
        default:
            break
        }
    }

    // MARK: - Proposals

    private func damaged() -> String? {
        do { _ = try settings.read(); return nil } catch { return error.localizedDescription }
    }

    /// `hook_propose`: tests the hook on a sample event (as the agent's own bash call, which the person's PreToolUse hooks
    /// see first), then asks the person where to add it.
    /// `tested`: the test an earlier build already ran for this card, which still waits on the person.
    func propose(id: String, arguments: JSONValue, tested: [String: JSONValue]? = nil, answer: @escaping (String, Bool) -> Void) {
        let event = arguments["event"]?.stringValue.flatMap(HookEvent.init(rawValue:))
        let command = arguments["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let event, !command.isEmpty else { answer("hook_propose needs a known event and a command.", true); return }
        guard !features.unattended else { answer("No one can approve a hook here.", true); return }
        guard HarnessSupport.runs(event, harness: features.harness) else {
            answer("\(event.rawValue) hooks don’t run on \(features.harnessName), so none was tested or added.", true)
            return
        }
        if let damaged = damaged() {
            answer("Hook settings are damaged, so no hook was tested or added. \(damaged). Restore the file from a backup or fix its JSON.", true)
            return
        }
        let matcher = arguments["matcher"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let statusMessage = arguments["statusMessage"]?.stringValue.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let timeout = arguments["timeout"]?.doubleValue.flatMap { $0.isFinite && $0 > 0 ? min($0.rounded(), Self.maxTimeout) : nil }
        let root = self.root
        let spaceFile = catalog.spaceRoot(forCwd: features.cwd).map { $0 + "/.shepherd/hooks.json" }
        let macFile = catalog.home + "/.shepherd/hooks.json"
        let finishTest: ([String: JSONValue]) -> Void = { [weak self] test in
            // A cancelled call opens no card: nobody would hear its answer.
            guard let self, self.features.isWaiting(id) else { return }
            self.features.tested(id, test)
            self.choose(event: event, matcher: matcher, command: command, statusMessage: statusMessage, timeout: timeout,
                        name: arguments["name"]?.stringValue ?? "", scope: arguments["scope"]?.stringValue == "space" && spaceFile != nil ? "space" : "mac",
                        spaceFile: spaceFile, macFile: macFile, test: test, id: id, answer: answer)
        }
        if let tested { finishTest(tested); return }
        beforeTool(name: "bash", callID: id, arguments: .object(["command": .string(command)])) { [weak self] verdict in
            guard let self else { return }
            guard verdict.allowed else {
                finishTest(["ok": .bool(false), "blocked": .bool(true), "summary": .string("blocked by a PreToolUse hook: \(Self.clip(verdict.reason ?? ""))"),
                            "exit": .null, "ms": .number(0)])
                return
            }
            if let damaged = self.damaged() {
                answer("Hook settings are damaged, so no hook was tested or added. \(damaged). Restore the file from a backup or fix its JSON.", true)
                return
            }
            let sample = Self.sample(event, matcher: matcher, given: arguments["sample"], cwd: self.features.cwd, session: self.features.sessionID)
            let environment = self.hookEnvironment
            self.features.offQueue({
                Self.run(command, root: root, event: event, input: sample, timeout: min(timeout ?? 60, 60), environment: environment)
            }, then: { result in
                let ok = !result.timedOut && (result.exit == 0 || result.exit == 2)
                let said = ((result.exit == 2 ? result.stderr : result.stdout.isEmpty ? result.stderr : result.stdout)
                    .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").first).map(String.init) ?? ""
                let summary = result.timedOut ? "timed out" : result.exit == nil ? "didn't start: \(Self.clip(result.stderr))"
                    : "exit \(result.exit!)\(result.exit == 2 ? " (blocks)" : "")\(said.isEmpty ? ", no output" : ": \(Self.clip(said))")"
                finishTest(["ok": .bool(ok), "summary": .string(summary), "exit": result.exit.map { .number(Double($0)) } ?? .null,
                            "ms": .number(Double(result.milliseconds))])
            })
        }
    }

    private func choose(event: HookEvent, matcher: String, command: String, statusMessage: String?, timeout: Double?, name: String,
                        scope: String, spaceFile: String?, macFile: String, test: [String: JSONValue], id: String,
                        answer: @escaping (String, Bool) -> Void) {
        let card: JSONValue = .object([
            "name": .string(name), "event": .string(event.rawValue), "matcher": .string(matcher), "command": .string(command),
            "statusMessage": statusMessage.map(JSONValue.string) ?? .null, "timeout": timeout.map(JSONValue.number) ?? .null,
            "scopes": .object(["space": spaceFile.map(JSONValue.string) ?? .null, "mac": .string(macFile)]),
            "scope": .string(scope), "test": .object(test),
        ])
        let options = (spaceFile == nil ? [] : ["Add to this space"]) + ["Add to this Mac", "Not now", Self.editedChoice]
        let handler = HookHandler.command(command, timeout: timeout, statusMessage: statusMessage)
        let summary = test["summary"]?.stringValue ?? ""
        let title = Self.proposalMarker + "\n" + (String(data: (try? JSONEncoder().encode(card)) ?? Data(), encoding: .utf8) ?? "{}")
        let dialogID = "hook-proposal-" + id
        features.onCancel(id) { [weak features] in features?.withdrawDialog(id: dialogID) }
        features.openDialog(id: dialogID, method: "select", title: title, options: options) { [weak self] reply in
            guard let self else { return }
            guard case .value(let choice) = reply else { answer("The person didn't add the hook (test: \(summary)).", false); return }
            if choice == Self.editedChoice {
                self.features.post([self.row("added", event, nil, content: "Hook added: \(Self.name(handler)) (\(event.rawValue)), edited in Settings",
                                             detail: "edited in Settings", meta: Self.clip(command, 80))])
                answer("The person added an edited version of the hook in Settings; it may differ from your proposal (event, matcher or command).", false)
                return
            }
            guard choice == "Add to this space" || choice == "Add to this Mac" else { answer("The person didn't add the hook (test: \(summary)).", false); return }
            if let damaged = self.damaged() {
                answer("Hook settings are damaged, so no hook was tested or added. \(damaged). Restore the file from a backup or fix its JSON.", true)
                return
            }
            let file = choice == "Add to this space" ? spaceFile ?? macFile : macFile
            let writer = HookFileWriter(settings: self.settings)
            let added: String
            do { added = try writer.add(HookDraft(event: event.rawValue, matcher: matcher, handler: handler), to: file) } catch {
                answer("Couldn't add the hook to \(file): \(error)", true)
                return
            }
            var details: [String: JSONValue] = ["kind": .string("added"), "event": .string(event.rawValue), "name": .string(Self.name(handler)),
                                                "hash": .string(added), "file": .string(file), "meta": .string(Self.clip(command, 80))]
            if !matcher.isEmpty { details["detail"] = .string(matcher) }
            self.features.post([KestrelRow(customType: "shepherd.hook", content: "Hook added: \(Self.name(handler)) (\(event.rawValue)) in \(file)",
                                           details: .object(details), context: false)])
            let off = (try? self.settings.read().off.contains(added)) == true
            answer("Added to \(file) for \(event.rawValue)\(matcher.isEmpty ? "" : " (matcher: \(matcher))")."
                   + (off ? " It is switched off: the person turned this exact hook off earlier, so it won't run until they turn it on in Settings > Hooks." : ""), false)
        }
    }

    /// The event a proposal is tested on: the model's sample, else Settings' own (`HookTester.sampleEvent`).
    static func sample(_ event: HookEvent, matcher: String, given: JSONValue?, cwd: String, session: String) -> JSONValue {
        var base: [String: JSONValue] = ["session_id": .string(session), "transcript_path": .string(""), "cwd": .string(cwd),
                                         "hook_event_name": .string(event.rawValue)]
        if case .object(let fields)? = given {
            base.merge(fields) { $1 }
            return .object(base)
        }
        let sample = HookTester.sampleEvent(event, cwd: cwd, matcher: matcher)
        if let data = sample.canonical.data(using: .utf8), case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: data) {
            base.merge(fields) { $1 }
        }
        return .object(base)
    }
}

extension KestrelRow {
    var isContext: Bool { details?["kind"]?.stringValue == "context" }
}
