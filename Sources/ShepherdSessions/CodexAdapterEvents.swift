import Foundation

extension CodexBridge {
    var timestamp: Double { now().timeIntervalSince1970 * 1000 }

    func event(_ method: String, _ params: CodexFrame) throws {
        // Said while the thread is still opening, before it has an id here.
        if method == "mcpServer/startupStatus/updated" { return try serverStatus(params) }
        // Another thread's (a subagent's, a previous session's) is not this one's.
        guard let thread = params["threadId"] as? String, thread == threadID else { return }
        switch method {
        case "serverRequest/resolved":
            if let request = params["requestId"] { try resolved(request) }
        case "turn/started":
            guard let id = (params["turn"] as? CodexFrame)?["id"] as? String else { return }
            try turnStarted(id)
        case "turn/completed":
            guard let turn = params["turn"] as? CodexFrame else { return }
            try turnCompleted(turn)
        case "item/started", "item/completed":
            guard let item = params["item"] as? CodexFrame, try accepts(params["turnId"] as? String) else { return }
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
            // One Codex will retry keeps the turn running.
            guard params["willRetry"] as? Bool != true, params["turnId"] as? String == turn,
                  let error = params["error"] as? CodexFrame else { return }
            turnProblem = CodexProblem.of(info: error["codexErrorInfo"])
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
        }
        if problem != nil, compactionTurn == nil { try begin() }
        // A compaction that failed before its item still says so.
        if problem != nil, compactionTurn == id { try beginCompaction() }
        if status != "completed" { try endCommands() }
        let stop = status == "completed" ? nil : status == "interrupted" ? "aborted" : "error"
        let compacted = compactionTurn == id
        try closeTurn(stop: stop, error: problem?.message)
        // A compaction's tokens are no pass of the goal's.
        if compacted { spent = 0 }
        // The gate is asked before the run ends; a signed-out process is going, so nothing can carry on.
        let asks = gates.settle && started && !compacted && problem != .signedOut
        if !asks { try endRun(stop: stop, error: problem?.message) }
        // It can finish before the interrupt reaches it.
        let stopped = id == stoppedTurn || !stops.isEmpty
        try answerStops()
        // Codex keeps its sign-in in the process, so a retry needs a new one.
        if problem == .signedOut { throw CodexFailure(.signedOut) }
        if asks { return try askSettle(stop: stop, error: problem?.message, stopped: stopped) }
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
        if problem == .signedOut {
            try endRun(stop: stop, error: problem?.message)
            throw CodexFailure(.signedOut)
        }
        try askSettle(stop: stop, error: problem?.message, stopped: stopped)
    }

    /// The process or the adapter is going: whatever runs ends as failed.
    func disconnected(_ message: String) throws {
        _ = gates.takeAll()
        try closeTurn(stop: "error", error: message)
        try endRun(stop: "error", error: message)
    }

    /// What Codex's turn leaves open. `stop` is nil for a turn that completed.
    private func closeTurn(stop: String?, error: String?) throws {
        try closeStream(stop: stop ?? "stop")
        for call in calls {
            if stop == nil, commands[call.id] != nil {
                try endCall(call.id, text: "Still running in the background.", failed: false)
            } else {
                try endCall(call.id, text: stop == "aborted" ? "Stopped." : "The call did not finish.", failed: true)
            }
        }
        try endCompaction(aborted: true, error: error)
        try withdrawQuestions()
        // The host dropped the message that opened the turn when Codex took it, so it is said here when Codex never said it.
        if let turn, let opening = try unread(by: turn) { try sayUser(opening) }
        turn = nil
        compactionTurn = nil
        turnProblem = nil
        tails.removeAll()
        itemCalls.removeAll()
        commands.removeAll()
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

    private func assistant(_ blocks: [CodexFrame], stop: String = "stop") -> CodexFrame {
        ["role": "assistant", "content": blocks, "provider": "openai", "model": model ?? "default",
         "api": "codex:app-server", "stopReason": stop, "timestamp": timestamp]
    }

    func finish(_ message: CodexFrame) throws {
        try conversation.transcript.append(message)
        try host(["type": "message_end", "message": message])
    }

    /// Shepherd's own row in the thread, saved with it.
    func notice(_ text: String) throws {
        try finish(["role": "custom", "customType": "shepherd.codex", "content": text, "display": true,
                    "timestamp": timestamp])
    }

    /// The person's message, saved and announced where Codex has it.
    func sayUser(_ submission: Submission) throws {
        guard !submission.isReport else { return }
        var blocks: [CodexFrame] = [["type": "text", "text": submission.text]]
        blocks += submission.frame["images"] as? [CodexFrame] ?? []
        let message: CodexFrame = ["role": "user", "content": blocks, "timestamp": timestamp]
        try closeStream(stop: "stop")
        try host(["type": "message_start", "message": message])
        try finish(message)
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
        calls.append((id, name))
        let block: CodexFrame = ["type": "toolCall", "name": name, "id": id, "arguments": arguments]
        try finish(assistant([block], stop: "toolUse"))
        try host(["type": "tool_execution_start", "toolName": name, "toolCallId": id, "args": arguments])
    }

    private func endCall(_ id: String, text: String, failed: Bool, content: [CodexFrame]? = nil) throws {
        guard let index = calls.firstIndex(where: { $0.id == id }) else { return }
        let name = calls.remove(at: index).name
        tails.removeValue(forKey: id)
        let content = content ?? [["type": "text", "text": text]]
        try host(["type": "tool_execution_end", "toolName": name, "toolCallId": id,
                  "result": ["content": content], "isError": failed])
        // Like Pi, also announce the saved result, so the history replaces the live row in place.
        try finish(["role": "toolResult", "toolName": name, "toolCallId": id, "isError": failed,
                    "content": content, "timestamp": timestamp])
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
            guard complete, let client = item["clientId"] as? String, let submission = try read(client) else { return }
            try sayUser(submission)
        case "agentMessage", "plan":
            guard complete else { return }
            try completeMessage(id, text: item["text"] as? String ?? "", reasoning: false)
        case "reasoning":
            guard complete else { return }
            let summary = item["summary"] as? [String] ?? []
            let parts = summary.isEmpty ? item["content"] as? [String] ?? [] : summary
            try completeMessage(id, text: parts.joined(separator: "\n\n"), reasoning: true)
        case "commandExecution":
            if !complete { commandStarted() }
            try startCall(id, "bash", ["command": item["command"] as? String ?? ""])
            if let process = item["processId"] as? String { commands[id] = process }
            guard complete else { return }
            commands.removeValue(forKey: id)
            var output = String((item["aggregatedOutput"] as? String ?? tails[id] ?? "").suffix(65536))
            let code = item["exitCode"] as? Int ?? 0
            // The thread reads the exit code from these words, as Pi's shell says them.
            if code != 0 { output += "\nCommand exited with code \(code)" }
            if status == "declined" { output = "The command was declined." }
            try endCall(id, text: output, failed: status != "completed" || code != 0)
        case "fileChange":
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
            seen.append(call)
            if !(itemCalls[id] ?? []).contains(call) {
                itemCalls[id, default: []].append(call)
                switch (change["kind"] as? CodexFrame)?["type"] as? String {
                case "add": try startCall(call, "write", ["path": path, "content": diff])
                case "delete": try startCall(call, "edit", ["path": path, "edits": [["oldText": diff, "newText": ""]]])
                default: try startCall(call, "edit", ["path": path, "edits": Self.edits(diff)])
                }
            }
        }
        guard complete else { return }
        for call in itemCalls.removeValue(forKey: id) ?? [] {
            let applied = status == "completed" && seen.contains(call)
            try endCall(call, text: applied ? "" : status == "declined" ? "The change was declined." : "The change was not applied.",
                        failed: !applied)
        }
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
            try conversation.transcript.append(result)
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
