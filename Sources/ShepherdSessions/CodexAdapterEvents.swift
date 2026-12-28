import Foundation

extension CodexBridge {
    var timestamp: Double { now().timeIntervalSince1970 * 1000 }

    func event(_ method: String, _ params: CodexFrame) throws {
        // Said while the thread is still opening, before it has an id here.
        if method == "mcpServer/startupStatus/updated" { return try serverStatus(params) }
        // The account's, not a thread's.
        if method == "account/rateLimits/updated" { return limits(params) }
        // Another thread's (a subagent's, a previous session's) is not this one's.
        guard let thread = params["threadId"] as? String, thread == threadID else { return }
        switch method {
        case "hook/completed":
            guard let run = params["run"] as? CodexFrame else { return }
            try hookRan(run)
        case "serverRequest/resolved":
            if let request = params["requestId"] { try resolved(request) }
        case "turn/started":
            guard let id = (params["turn"] as? CodexFrame)?["id"] as? String else { return }
            try turnStarted(id)
        case "turn/completed":
            guard let turn = params["turn"] as? CodexFrame else { return }
            try turnCompleted(turn)
        case "item/started", "item/completed":
            guard let item = params["item"] as? CodexFrame else { return }
            // A command its turn left running ends after it, when the turn's row is already written.
            if method == "item/completed", let id = item["id"] as? String, let command = outlived.removeValue(forKey: id) {
                let code = item["exitCode"] as? Int ?? 0
                return try notice("The background command finished\(code == 0 ? "" : " with exit code \(code)"): \(Self.clip(command, 200))")
            }
            guard try accepts(params["turnId"] as? String) else { return }
            // The model is answering again, so every call it made is over.
            if ["agentMessage", "reasoning"].contains(item["type"] as? String ?? "") { try sayRefusedPatches() }
            try project(item, complete: method == "item/completed")
        case "item/agentMessage/delta", "item/plan/delta":
            try delta(params, reasoning: false, part: nil)
        case "item/reasoning/summaryTextDelta":
            try delta(params, reasoning: true, part: params["summaryIndex"] as? Int)
        case "item/reasoning/textDelta":
            try delta(params, reasoning: true, part: params["contentIndex"] as? Int)
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"] as? String, let text = params["delta"] as? String,
                  calls.contains(where: { $0.id == id }) else { return }
            // The completed item carries the output. Keep only a tail while streaming.
            let tail = String(((tails[id] ?? "") + text).suffix(8192))
            tails[id] = tail
            try host(["type": "tool_execution_update", "toolName": "bash", "toolCallId": id,
                      "partialResult": ["content": [["type": "text", "text": tail]]]])
        case "thread/tokenUsage/updated":
            guard let usage = params["tokenUsage"] as? CodexFrame else { return }
            try measure(usage)
        case "error":
            guard params["turnId"] as? String == turn, let error = params["error"] as? CodexFrame else { return }
            let problem = CodexProblem.of(info: error["codexErrorInfo"])
            // One Codex will retry keeps the turn running; what it was still says more than a failure with no name.
            if params["willRetry"] as? Bool == true {
                if let problem, problem != .other { retriedProblem = problem }
            } else {
                turnProblem = problem
            }
        default: break
        }
    }

    private func turnStarted(_ id: String) throws {
        guard !hasEnded(id) else { return }
        if compactPending {
            compactPending = false
            compactionTurn = id
            turn = id
            try sendStops()
        } else if turn == nil {
            turn = id
            // One Codex began itself may be a compaction: nothing is said until it does something else.
            if starting { try begin() }
        }
    }

    private func accepts(_ id: String?) throws -> Bool {
        guard let id, !hasEnded(id) else { return false }
        if turn == nil, starting || compactPending { try turnStarted(id) }
        return turn == id
    }

    /// `agent_start`, once for a turn that answers.
    func begin() throws {
        guard !started, turn != nil, compactionTurn == nil else { return }
        started = true
        try host(["type": "agent_start"])
        try host(["type": "turn_start"])
    }

    private func turnCompleted(_ completed: CodexFrame) throws {
        guard let id = completed["id"] as? String else { return }
        markEnded(id)
        guard id == turn else {
            if starting { unopened[id] = completed }
            return
        }
        if starting { opened(id) }
        let status = completed["status"] as? String
        var problem: CodexProblem?
        if status == "failed" {
            problem = CodexProblem.of(info: (completed["error"] as? CodexFrame)?["codexErrorInfo"]) ?? turnProblem ?? CodexProblem.other
            if problem == .other { problem = retriedProblem ?? .other }
        }
        if problem != nil, compactionTurn == nil { try begin() }
        // A compaction that failed before its item still says so.
        if problem != nil, compactionTurn == id { try beginCompaction() }
        if status != "completed" { try endCommands() }
        let stop = status == "completed" ? nil : status == "interrupted" ? "aborted" : "error"
        let compacted = compactionTurn == id
        let said = problem.map { describe($0, completed) }
        try closeTurn(stop: stop, error: said)
        // A compaction's tokens are no pass of the goal's.
        if compacted { spent = 0 }
        // The gate is asked before the run ends; a signed-out process is going, so nothing can carry on.
        let asks = gates.settle && started && !compacted && problem != .signedOut
        if !asks { try endRun(stop: stop, error: said) }
        // It can finish before the interrupt reaches it.
        let stopped = id == stoppedTurn || !stops.isEmpty
        try answerStops()
        // Codex keeps its sign-in in the process, so a retry needs a new one.
        if problem == .signedOut { throw CodexFailure(.signedOut) }
        if asks { return try askSettle(stop: stop, error: said, stopped: stopped) }
        try drain()
    }

    /// A turn sent to carry the run on, over before it opened here: the run ends as that turn did.
    func settle(_ completed: CodexFrame, turn id: String) throws {
        let status = completed["status"] as? String
        let stop = status == "completed" ? nil : status == "interrupted" ? "aborted" : "error"
        let problem = status == "failed"
            ? CodexProblem.of(info: (completed["error"] as? CodexFrame)?["codexErrorInfo"]) ?? CodexProblem.other : nil
        let stopped = id == stoppedTurn || !stops.isEmpty
        try answerStops()
        let said = problem.map { describe($0, completed) }
        if problem == .signedOut {
            try endRun(stop: stop, error: said)
            throw CodexFailure(.signedOut)
        }
        try askSettle(stop: stop, error: said, stopped: stopped)
    }

    /// Shepherd's own check that left without reaching the adapter (its program gone, or its socket) blocked the call, and
    /// Codex shows nothing of a blocked call: the thread says so once a turn.
    private func hookRan(_ run: CodexFrame) throws {
        guard run["eventName"] as? String == "preToolUse", run["status"] as? String == "blocked",
              (run["sourcePath"] as? String)?.hasPrefix("/<session-flags>/") == true, let id = run["id"] as? String,
              !toldHookFailed, !hooked.contains(where: { id.hasSuffix(":" + $0) }) else { return }
        toldHookFailed = true
        try notice("Codex couldn't run Shepherd's hook check, so it blocked a tool call and will block the next ones too. "
            + "Quit and reopen Shepherd on the thread's Mac. If tools are still blocked, reinstall it.")
    }

    private func limits(_ params: CodexFrame) {
        let windows = params["rateLimits"] as? CodexFrame ?? [:]
        // The later of the spent ones: both have to open.
        limitResets = ["primary", "secondary"].compactMap { windows[$0] as? CodexFrame }
            .filter { ($0["usedPercent"] as? Double ?? 0) >= 100 }
            .compactMap { ($0["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) } }.max()
    }

    /// The problem's sentence, with when a limit lifts where Codex says: only that part of its own words is kept.
    private func describe(_ problem: CodexProblem, _ completed: CodexFrame) -> String {
        guard problem == .usageLimit || problem == .rateLimit else { return problem.message }
        let words = (completed["error"] as? CodexFrame)?["message"] as? String ?? ""
        var wait: String?
        if let time = words.firstMatch(of: #/try again at ([A-Za-z0-9 ,:]{3,40})\./#) {
            wait = "at \(time.1)"
        } else if let delay = words.firstMatch(of: #/[Tt]ry again in ([0-9]+(?:\.[0-9]+)?) ?(ms|s)\b/#), let number = Double(delay.1) {
            let seconds = max(1, Int((delay.2 == "ms" ? number / 1000 : number).rounded(.up)))
            wait = "in \(seconds) second\(seconds == 1 ? "" : "s")"
        } else if let date = limitResets, date > now() {
            let today = Calendar.current.isDate(date, inSameDayAs: now())
            wait = "at " + date.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
        }
        guard let wait else { return problem.message }
        return problem == .usageLimit ? "Codex reached your usage limit. Try again \(wait)."
            : "Codex is being rate limited. Try again \(wait)."
    }

    /// The process or the adapter is going: whatever runs ends as failed.
    func disconnected(_ message: String) throws {
        _ = gates.takeAll()
        try closeTurn(stop: "error", error: message)
        try endRun(stop: "error", error: message)
    }

    /// The process is ending: the words and calls still under way go to Shepherd's copy alone, as the host may be gone.
    func saveUnfinished() {
        if let open = stream {
            stream = nil
            try? conversation.appendTranscript(assistant([Self.block(open.text, reasoning: open.reasoning)]))
        }
        for call in calls {
            let block: CodexFrame = ["type": "toolCall", "name": call.name, "id": call.id, "arguments": call.arguments]
            try? conversation.appendTranscript(assistant([block], stop: "toolUse", at: call.startedAt))
            try? conversation.appendTranscript(["role": "toolResult", "toolName": call.name, "toolCallId": call.id, "isError": true,
                                                "stopReason": "aborted",
                                                "content": [["type": "text", "text": Self.unfinishedCall]], "timestamp": timestamp])
            if let input = rewritten.removeValue(forKey: call.id) {
                try? conversation.appendTranscript(["role": "custom", "customType": ToolHookRewrite.customType, "context": false,
                                                    "display": true, "content": ToolHookRewrite.note(input), "timestamp": timestamp])
            }
        }
        calls.removeAll()
    }

    /// What Codex's turn leaves open. `stop` is nil for a turn that completed.
    private func closeTurn(stop: String?, error: String?) throws {
        try closeStream(stop: stop ?? "stop")
        try sayRefusedPatches()
        for call in calls {
            if stop == nil, commands[call.id] != nil {
                try endCall(call.id, text: "Still running in the background.", failed: false)
                outlived[call.id] = names[call.id] ?? ""
            } else {
                try endCall(call.id, text: stop == "aborted" ? "Stopped." : "The call did not finish.", failed: true)
            }
        }
        // A call Codex shows no row for still says it was changed.
        for id in rewritten.keys.sorted() { try sayRewrite(id) }
        try endCompaction(aborted: true, error: error)
        try withdrawQuestions(turnOnly: stop != "aborted")
        // The host dropped the message that opened the turn when Codex took it, so it is said here when Codex never said it.
        if let turn { try unread(by: turn) }
        turn = nil
        compactionTurn = nil
        turnProblem = nil
        retriedProblem = nil
        hooked.removeAll()
        toldHookFailed = false
        tails.removeAll()
        itemCalls.removeAll()
        moves.removeAll()
        commands.removeAll()
        names.removeAll()
        exitCodes.removeAll()
    }

    /// The host's end of the run, which can span several of Codex's turns.
    func endRun(stop: String?, error: String?) throws {
        if started {
            var ending: CodexFrame = ["type": "agent_end"]
            if let stop {
                var message = assistant([], stop: stop)
                message["errorMessage"] = error
                // Failed-run and sign-in Notification hooks read it from here.
                if stop == "error" { ending["messages"] = [message] }
                try finish(message)
            }
            try host(["type": "turn_end"])
            try host(ending)
            try host(["type": "agent_settled"])
        }
        started = false
    }

    // MARK: - Messages

    private func assistant(_ blocks: [CodexFrame], stop: String = "stop", at time: Double? = nil) -> CodexFrame {
        ["role": "assistant", "content": blocks, "provider": "openai", "model": model ?? "default",
         "api": "codex:app-server", "stopReason": stop, "timestamp": time ?? timestamp]
    }

    func finish(_ message: CodexFrame) throws {
        try conversation.appendTranscript(message)
        try host(["type": "message_end", "message": message])
    }

    /// Shepherd's own row in the thread, saved with it.
    func notice(_ text: String) throws {
        try finish(["role": "custom", "customType": "shepherd.codex", "content": text, "display": true,
                    "timestamp": timestamp])
    }

    /// The person's message, saved and announced where Codex has it.
    func sayUser(_ submission: Submission, unread: Bool = false) throws {
        guard !submission.isReport else { return }
        var blocks: [CodexFrame] = [["type": "text", "text": submission.text]]
        blocks += submission.frame["images"] as? [CodexFrame] ?? []
        try closeStream(stop: "stop")
        let time = timestamp
        let message: CodexFrame = ["role": "user", "content": blocks, "timestamp": time]
        if unread {
            try conversation.archiveUnread(id: submission.id, text: submission.text, images: submission.images,
                                           row: message) {
                try host(["type": "message_start", "message": message])
            }
            try host(["type": "message_end", "message": message])
        } else {
            try host(["type": "message_start", "message": message])
            try finish(message)
        }
    }

    private static func block(_ text: String, reasoning: Bool) -> CodexFrame {
        reasoning ? ["type": "thinking", "thinking": text] : ["type": "text", "text": text]
    }

    private func delta(_ params: CodexFrame, reasoning: Bool, part: Int?) throws {
        guard let id = params["itemId"] as? String, var text = params["delta"] as? String, !text.isEmpty,
              try accepts(params["turnId"] as? String), compactionTurn == nil else { return }
        try begin()
        if stream?.id != id {
            try closeStream(stop: "stop")
            try host(["type": "message_start", "message": assistant([])])
            stream = (id, reasoning, "", part)
        }
        // A new part of a summary is a new paragraph.
        if let previous = stream?.part, let part, previous != part { text = "\n\n" + text }
        stream?.part = part
        stream?.text += text
        try host(["type": "message_update", "assistantMessageEvent":
            ["type": reasoning ? "thinking_delta" : "text_delta", "contentIndex": 0, "delta": text] as CodexFrame])
    }

    private func closeStream(stop: String) throws {
        guard let open = stream else { return }
        stream = nil
        try finish(assistant([Self.block(open.text, reasoning: open.reasoning)], stop: stop))
    }

    /// The completed item is what the message says.
    private func completeMessage(_ id: String, text: String, reasoning: Bool) throws {
        if let open = stream, open.id == id {
            stream = nil
            try finish(assistant([Self.block(text.isEmpty ? open.text : text, reasoning: reasoning)]))
        } else if !text.isEmpty {
            try closeStream(stop: "stop")
            try host(["type": "message_start", "message": assistant([])])
            try finish(assistant([Self.block(text, reasoning: reasoning)]))
        }
    }

    // MARK: - Calls

    private func startCall(_ id: String, _ name: String, _ arguments: CodexFrame) throws {
        guard !calls.contains(where: { $0.id == id }) else { return }
        try closeStream(stop: "stop")
        calls.append((id, name, arguments, timestamp))
        // Its message is saved when it ends (`endCall`): what is said meanwhile is saved above it, and the thread
        // shows running calls last meanwhile.
        try host(["type": "tool_execution_start", "toolName": name, "toolCallId": id, "args": arguments])
    }

    private func endCall(_ id: String, text: String, failed: Bool, content: [CodexFrame]? = nil) throws {
        guard let index = calls.firstIndex(where: { $0.id == id }) else { return }
        let call = calls.remove(at: index)
        tails.removeValue(forKey: id)
        // Saved now, as it started.
        let block: CodexFrame = ["type": "toolCall", "name": call.name, "id": id, "arguments": call.arguments]
        try finish(assistant([block], stop: "toolUse", at: call.startedAt))
        let content = content ?? [["type": "text", "text": text]]
        try host(["type": "tool_execution_end", "toolName": call.name, "toolCallId": id,
                  "result": ["content": content], "isError": failed])
        // Like Pi, also announce the saved result, so the history replaces the live row in place.
        try finish(["role": "toolResult", "toolName": call.name, "toolCallId": id, "isError": failed,
                    "content": content, "timestamp": timestamp])
        try sayRewrite(id)
    }

    /// A failed edit's row, with why, for each patch that changed nothing.
    private func sayRefusedPatches() throws {
        let refused = patches
        patches.removeAll()
        for patch in refused {
            try begin()
            try startCall(patch.id, "edit", ["path": patch.path])
            try endCall(patch.id, text: patch.refusal ?? "Codex refused this patch, so nothing was changed.", failed: true)
        }
    }

    private func sayRewrite(_ id: String) throws {
        guard let input = rewritten.removeValue(forKey: id) else { return }
        try finish(["role": "custom", "customType": ToolHookRewrite.customType, "context": false, "display": true,
                    "content": ToolHookRewrite.note(input), "timestamp": timestamp])
    }

    private func project(_ item: CodexFrame, complete: Bool) throws {
        guard let id = item["id"] as? String, let type = item["type"] as? String else { return }
        if type == "contextCompaction" {
            try beginCompaction()
            if complete { try endCompaction(aborted: false, error: nil) }
            return
        }
        guard compactionTurn == nil else { return }
        try begin()
        let status = item["status"] as? String
        switch type {
        case "userMessage":
            guard complete, item["status"] == nil || item["status"] as? String == "completed",
                  let client = item["clientId"] as? String, !client.isEmpty,
                  let submission = try read(client) else { return }
            try sayUser(submission)
        case "agentMessage", "plan":
            guard complete else { return }
            try completeMessage(id, text: item["text"] as? String ?? "", reasoning: false)
            if item["delivery"] as? String == "async" { try askLater(id, item["questions"] as? [CodexFrame] ?? []) }
        case "reasoning":
            guard complete else { return }
            let summary = item["summary"] as? [String] ?? []
            let parts = summary.isEmpty ? item["content"] as? [String] ?? [] : summary
            try completeMessage(id, text: parts.joined(separator: "\n\n"), reasoning: true)
        case "commandExecution":
            if !complete { commandStarted() }
            names[id] = Self.script(of: item["command"] as? String ?? "")
            try startCall(id, "bash", ["command": names[id] ?? ""])
            if let process = item["processId"] as? String { commands[id] = process }
            guard complete else { return }
            commands.removeValue(forKey: id)
            var output = String((item["aggregatedOutput"] as? String ?? tails[id] ?? "").suffix(65536))
            let code = item["exitCode"] as? Int ?? 0
            if code != 0 {
                output += "\n" + Self.exitLine(code)
                exitCodes[id] = code
            }
            if status == "declined" { output = "The command was declined." }
            try endCall(id, text: output, failed: status != "completed" || code != 0)
        case "fileChange":
            patches.removeAll { $0.id == id }
            try fileChange(id, item["changes"] as? [CodexFrame] ?? [], status: status, complete: complete)
        case "mcpToolCall":
            guard let tool = item["tool"] as? String else { return }
            let server = item["server"] as? String ?? ""
            let name = server == "shepherd" ? tool : "mcp__\(server)__\(tool)"
            try startCall(id, name, item["arguments"] as? CodexFrame ?? [:])
            guard complete else { return }
            let result = item["result"] as? CodexFrame
            let failure = (item["error"] as? CodexFrame)?["message"] as? String
            let content = (result?["content"] as? [CodexFrame] ?? []).filter { ["text", "image"].contains($0["type"] as? String ?? "") }
            try endCall(id, text: failure ?? "", failed: status != "completed" || failure != nil,
                        content: content.isEmpty ? nil : content)
        case "webSearch":
            let query = item["query"] as? String ?? ""
            if !complete, query.isEmpty { return }
            try startCall(id, "web_search", ["query": query])
            if complete { try endCall(id, text: "", failed: false) }
        case "imageView":
            try startCall(id, "read", ["path": item["path"] as? String ?? ""])
            if complete { try endCall(id, text: "", failed: false) }
        case "imageGeneration":
            guard complete else { return }
            try startCall(id, "image_generation", ["prompt": item["revisedPrompt"] as? String ?? ""])
            let failed = item["failure"] is CodexFrame
            try endCall(id, text: item["savedPath"] as? String ?? (failed ? "The image was not made." : ""), failed: failed)
        // Codex's own hooks are off; what one would add is the model's alone.
        case "hookPrompt": return
        default:
            guard complete else { return }
            let name = item["tool"] as? String ?? type
            try startCall(id, name, item["arguments"] as? CodexFrame ?? [:])
            try endCall(id, text: "", failed: status == "failed" || item["success"] as? Bool == false)
        }
    }

    /// One row a path, as the thread draws an edit or a write.
    private func fileChange(_ id: String, _ changes: [CodexFrame], status: String?, complete: Bool) throws {
        var seen: [String] = []
        for change in changes {
            guard let path = change["path"] as? String else { continue }
            let call = id + ":" + path
            let diff = change["diff"] as? String ?? ""
            let kind = change["kind"] as? CodexFrame
            // A moved file is shown under its new name; the thread says what it was.
            let moved = kind?["move_path"] as? String
            seen.append(call)
            if !(itemCalls[id] ?? []).contains(call) {
                itemCalls[id, default: []].append(call)
                switch kind?["type"] as? String {
                case "add": try startCall(call, "write", ["path": path, "content": diff])
                // The file's last newline ends its last line, rather than starting another.
                case "delete": try startCall(call, "edit", ["path": path, "edits": [["oldText": diff.hasSuffix("\n") ? String(diff.dropLast()) : diff,
                                                                                   "newText": ""]]])
                default: try startCall(call, "edit", ["path": moved ?? path, "edits": Self.edits(diff)])
                }
                if let moved { moves[call] = "Codex moved \(short(path)) to \(short(moved))." }
                if kind?["type"] as? String == "delete" { moves[call] = "Codex deleted \(short(path))." }
            }
        }
        guard complete else { return }
        for call in itemCalls.removeValue(forKey: id) ?? [] {
            let applied = status == "completed" && seen.contains(call)
            try endCall(call, text: applied ? "" : status == "declined" ? "The change was declined." : "The change was not applied.",
                        failed: !applied)
            if let change = moves.removeValue(forKey: call), applied { try notice(change) }
        }
    }

    /// A path inside the thread's folder as the folder spells it.
    private func short(_ path: String) -> String {
        path.hasPrefix(configuration.cwd + "/") ? String(path.dropFirst(configuration.cwd.count + 1)) : path
    }

    /// The command as the model wrote it. Codex names the shell it ran it with, as `/bin/zsh -lc '…'`, quoted as one
    /// shell word; anything else is shown as it came.
    static func script(of command: String) -> String {
        let parts = command.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, ["zsh", "bash", "sh"].contains(parts[0].split(separator: "/").last.map(String.init) ?? ""),
              ["-lc", "-c"].contains(parts[1]), let script = word(parts[2]) else { return command }
        return script
    }

    /// The one shell word `text` spells, or nil when it spells more or ends inside a quote.
    private static func word(_ text: Substring) -> String? {
        var word = "", quote: Character?, escaped = false
        for character in text {
            if escaped {
                // Inside double quotes a backslash stays unless it escapes something.
                if quote == "\"", !"$`\"\\\n".contains(character) { word.append("\\") }
                word.append(character)
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
            } else if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character.isWhitespace {
                return nil
            } else {
                word.append(character)
            }
        }
        return quote == nil && !escaped && !text.isEmpty ? word : nil
    }

    /// A unified diff's hunks as the replacements they make.
    static func edits(_ diff: String) -> [[String: String]] {
        var edits: [[String: String]] = [], old: [Substring] = [], new: [Substring] = [], inHunk = false
        func close() {
            if inHunk { edits.append(["oldText": old.joined(separator: "\n"), "newText": new.joined(separator: "\n")]) }
            old = []
            new = []
        }
        var lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        // Codex adds where a file moved to after the diff.
        if let moved = lines.lastIndex(where: { $0.hasPrefix("Moved to: ") }), moved > 0, lines[moved - 1].isEmpty {
            lines.removeSubrange((moved - 1)...)
        }
        if lines.last?.isEmpty == true { lines.removeLast() }
        for line in lines {
            if line.hasPrefix("@@") {
                close()
                inHunk = true
            } else if inHunk {
                switch line.first {
                case "-": old.append(line.dropFirst())
                case "+": new.append(line.dropFirst())
                case "\\": break
                default:
                    old.append(line.dropFirst())
                    new.append(line.dropFirst())
                }
            }
        }
        close()
        return edits
    }

    // MARK: - Context

    private func beginCompaction() throws {
        guard compaction == nil else { return }
        try closeStream(stop: "stop")
        let reason = compactionTurn != nil ? "manual" : "threshold"
        compaction = (reason, (stats["contextUsage"] as? CodexFrame)?["tokens"] as? Int, false)
        try host(["type": "compaction_start", "reason": reason])
    }

    private func endCompaction(aborted: Bool, error: String?) throws {
        guard let open = compaction else { return }
        compaction = nil
        // Codex keeps its summary to itself: the thread gets the divider, and no other harness a summary to read.
        var result: CodexFrame = ["role": "compactionSummary", "summary": "Codex compacted the conversation.",
                                  "opaque": true, "timestamp": timestamp]
        result["tokensBefore"] = open.tokensBefore
        var ending: CodexFrame = ["type": "compaction_end", "reason": open.reason, "aborted": aborted, "result": result]
        if aborted {
            ending["errorMessage"] = error
        } else {
            // The summary may have dropped them.
            sentInstructions.removeAll()
            if !open.measured { stats.removeValue(forKey: "contextUsage") }
            try conversation.appendTranscript(result)
        }
        try host(ending)
    }

    private func measure(_ usage: CodexFrame) throws {
        if let used = (usage["last"] as? CodexFrame)?["totalTokens"] as? Int {
            var context: CodexFrame = ["tokens": used]
            if let window = usage["modelContextWindow"] as? Int, window > 0 {
                context["contextWindow"] = window
                context["percent"] = Double(used) * 100 / Double(window)
            }
            stats["contextUsage"] = context
            compaction?.measured = true
        }
        if let total = (usage["total"] as? CodexFrame)?["totalTokens"] as? Int { stats["tokens"] = ["total": total] }
        spent += (usage["last"] as? CodexFrame)?["totalTokens"] as? Int ?? 0
        try host(["type": "session_stats_changed"])
    }
}
