import Foundation
import ShepherdRemote

extension MuseBridge {
    func event(_ method: String, _ params: MuseFrame) throws {
        switch method {
        case "session/closed", "view/gap":
            // Never keep accepting prompts against a stale view. Shepherd can reopen the binding.
            throw MuseFailure("Muse Code session disconnected. Retry to reopen it.")
        case "session/modelChanged":
            if let id = params["modelId"] as? String { try changeContextModel(id) }
        case "session/reasoningEffortChanged":
            let level = params["reasoningEffort"] as? String
            thinking = level == "none" ? "off" : level
        case "usage/changed" where configuration.subscription:
            try? MuseUsage.record(params, home: configuration.home)
        case "session/contextUsage":
            context(params)
            try host(["type": "session_stats_changed"])
        case "session/tokenUsage":
            if let cumulative = params["cumulative"] as? MuseFrame { usage(cumulative) }
        case "approval/requested", "userInput/requested": try present(params)
        case "approval/updated":
            // While Muse Code's reviewer looks, nobody is asked yet; it asks with `approval/requested` if it hands this on.
            let review = ((params["change"] as? MuseFrame)?["kind"] as? String)?.hasPrefix("review") == true
            if !review || dialogs[params["approvalId"] as? String ?? ""] != nil { try present(params) }
        case "approval/resolved":
            // Its reviewer can finish after the person answered, and then speaks of the approval once more.
            if let id = params["approvalId"] as? String {
                settledDialogs.insert(id)
                try settled(id, timedOut: params["decision"] as? String == "timedOut" ? "The approval" : nil)
            }
        case "userInput/settled":
            if let id = params["userInputId"] as? String {
                settledDialogs.insert(id)
                try settled(id, timedOut: params["outcome"] as? String == "timedOut" ? "The question" : nil)
            }
        case "turn/unqueued":
            if let id = params["turnId"] as? String { queued.removeAll { $0.turn == id } }
        case "turn/started":
            guard let id = params["turnId"] as? String else { return }
            queued.removeAll { $0.turn == id }
            // Muse Code runs the model about work a Stop ended, unasked, even while a Stop hook still holds the run's end.
            if let stoppedUntil, stoppedUntil > Date(), turn == nil, !started || settling != nil, submissions.isEmpty {
                ignoredTurn = id
                try command("turn/interrupt", ["turnId": id]) { _, _, _ in }
                return
            }
            turn = id
            _ = try stopWaiting()
            if !started {
                started = true
                try host(["type": "agent_start"])
                try host(["type": "turn_start"])
            }
        case "turn/completed":
            guard let id = params["turnId"] as? String, id == turn else { return }
            let terminal = params["terminal"] as? String
            // A second turn ended while the first one's gate was still out: the run asks once more, at its real end.
            if let waiting = settling {
                _ = gates.take(waiting.gate)
                settling = nil
            }
            var ending: MuseFrame = ["type": "agent_end"]
            if terminal != "completed" {
                var message = assistant([], stop: terminal == "cancelled" ? "aborted" : "error")
                if terminal != "cancelled" {
                    let error = params["error"] as? MuseFrame
                    switch error?["kind"] as? String {
                    case "authRequired": message["errorMessage"] = sendAuthenticationFailure
                    case "mcpLinkError": message["errorMessage"] = "Muse Code could not connect to an MCP server."
                    case "contextOverflow": message["errorMessage"] = "Muse Code ran out of context. Compact the conversation, then send your message again."
                    default:
                        message["errorMessage"] = "Muse Code could not finish the turn. Send your message again, or check your account in Settings."
                        // The kind only, and only as a plain identifier: the server's prose can hold anything.
                        if let kind = error?["kind"] as? String, MuseHarness.validID(kind) {
                            ShepherdLog.warning("Muse Code turn failed: \(kind)")
                        }
                    }
                    // Failed-run and sign-in Notification hooks read it from here.
                    ending["messages"] = [message]
                }
                try finish(message)
            }
            turn = nil
            turnEnded(completed: terminal == "completed", cancelled: terminal == "cancelled")
            // A subagent asks under its own turn, and still waits after this one.
            for key in dialogs.filter({ $0.value["turnId"] as? String ?? id == id }).keys { try settled(key, timedOut: nil) }
            if started, !stopSent, terminal != "cancelled", backgroundNames != nil {
                // A queued message Muse Code runs next carries the run on by itself.
                if queued.isEmpty { try wait(ending) }
                return
            }
            guard gates.settle, started else { return try endRun(ending) }
            // A queued message Muse Code runs next carries the same run on.
            if terminal == "completed", !queued.isEmpty { return }
            try askSettle(stop: terminal == "completed" ? "stop" : terminal == "cancelled" ? "aborted" : "error", ending: ending)
        case "item/started", "item/updated", "item/completed":
            guard let item = params["item"] as? MuseFrame, let id = item["itemId"] as? String else { return }
            if let ignoredTurn, item["turnId"] as? String == ignoredTurn { return }
            if item["kind"] as? String == "subagent" { return try subagent(item, id: id) }
            if let target = item["turnId"] as? String, let turn, turn != target, items[id] == nil { return }
            // Muse Code updates a call once more after completing it (a rejected, denied or stopped one): not a new call.
            guard !completedItems.contains(id) else { return }
            if method == "item/completed" { completedItems.insert(id) }
            let first = items[id] == nil
            var merged = items[id] ?? [:]
            merged.merge(item) { _, new in new }
            if method == "item/completed" { items.removeValue(forKey: id) } else { items[id] = merged }
            try project(merged, first: first, complete: method == "item/completed")
            if method == "item/completed", outlived.remove(id) != nil { try backgroundChanged() }
        case "item/delta": if params["turnId"] as? String != ignoredTurn || ignoredTurn == nil { try delta(params) }
        case "monitor/inboxItemAdmitted": try monitored(params)
        default: break
        }
    }

    func changeContextModel(_ id: String) throws {
        guard model != id else { return }
        model = id
        stats.removeValue(forKey: "contextUsage")
        try host(["type": "session_stats_changed"])
    }

    func context(_ params: MuseFrame) {
        guard let used = params["usedTokens"] as? Int else { return }
        var usage: MuseFrame = ["tokens": used]
        usage["pressure"] = params["pressure"] as? String
        if let window = params["windowTokens"] as? Int, window > 0 {
            usage["contextWindow"] = window
            usage["percent"] = Double(used) * 100 / Double(window)
        }
        stats["contextUsage"] = usage
    }

    func usage(_ cumulative: MuseFrame) {
        if let total = cumulative["totalTokens"] as? Int { stats["tokens"] = ["total": total] }
        stats["cost"] = (cumulative["cost"] as? MuseFrame)?["usd"]
    }

    func assistant(_ blocks: [MuseFrame], stop: String = "stop", at time: Double? = nil) -> MuseFrame {
        ["role": "assistant", "content": blocks, "provider": "meta", "model": model, "api": "muse:msp",
         "stopReason": stop, "timestamp": time ?? Date().timeIntervalSince1970 * 1000]
    }

    func finish(_ message: MuseFrame) throws {
        try history.append(message)
        try host(["type": "message_end", "message": message])
    }

    private func project(_ item: MuseFrame, first: Bool, complete: Bool) throws {
        switch item["kind"] as? String {
        case "userMessage" where complete:
            let submission = (item["commandId"] as? String).flatMap { submissions.removeValue(forKey: $0) }
            // Already projected as a custom message, never as a person's words.
            if submission?["type"] as? String == "custom_message" { return }
            let text = submission?["message"] as? String ?? item["displayText"] as? String ?? item["text"] as? String ?? ""
            var blocks: [MuseFrame] = [["type": "text", "text": text]]
            blocks += submission?["images"] as? [MuseFrame] ?? []
            let message: MuseFrame = ["role": "user", "content": blocks, "timestamp": Date().timeIntervalSince1970 * 1000]
            try host(["type": "message_start", "message": message])
            try finish(message)
        case "agentMessage", "reasoning":
            if first { try host(["type": "message_start", "message": assistant([])]) }
            guard complete else { return }
            let reasoning = item["kind"] as? String == "reasoning"
            let key = reasoning ? "thinking" : "text"
            let summary = (item["summary"] as? [String])?.joined(separator: "\n")
            let value = summary ?? item["text"] as? String ?? ""
            try finish(assistant([["type": key, key: value]]))
        case "toolCall":
            guard let id = item["callId"] as? String, let tool = Self.toolName(item) else { return }
            let raw = item["tool"] as? String ?? ""
            var args = MuseCall.arguments(raw, Self.decodedArguments(item))
            if raw == "read_skill", args["name"] == nil,
               let name = (item["visibleOutput"] as? String).flatMap(MuseToolOutput.skillName) { args["name"] = name }
            if first, !complete {
                callStarts[id] = (args, Date().timeIntervalSince1970 * 1000)
                // Its message is saved when it ends below: what is said meanwhile is saved above it, and the
                // thread shows running calls last meanwhile. A resume replays the call's end, so nothing is
                // written for one still open when the adapter goes.
                try host(["type": "tool_execution_start", "toolName": tool, "toolCallId": id, "args": args])
            }
            guard complete else { return }
            // Saved now, as it started (or as seen, for a call that ended in its first sighting).
            let start = callStarts.removeValue(forKey: id)
            let block: MuseFrame = ["type": "toolCall", "name": tool, "id": id, "arguments": start?.args ?? args]
            try finish(assistant([block], stop: "toolUse", at: start?.at))
            // Muse Code gives a call it lost with its process back as failed: a restart stopped it, as a Stop would.
            let lost = item["reason"] as? String == "crash_inferred"
            let failed = item["status"] as? String != "completed"
            var shown = (item["visibleOutput"] as? String ?? item["streamed"] as? String).map { MuseCall.result(raw, $0) }
            // A watch's own answer is Muse Code's receipt for starting it: the row shows what it printed.
            let printed = watched.removeValue(forKey: item["itemId"] as? String ?? "")
            if raw == "monitor", shown?.hasPrefix(#"{"work_id":"#) != false { shown = printed ?? (lost ? "Stopped." : "") }
            let shell = MuseShellOutput.tools.contains(tool) ? shown.flatMap { MuseShellOutput.text($0, cutOff: lost) } : nil
            let answered = item["tool"] as? String == "request_user_input"
                ? shown.flatMap { MuseQuestionOutput.text($0, args: item["args"] as? String) } : nil
            let said = answered ?? shown.flatMap { MuseToolOutput.text(tool, $0, args: args) }
            let reason = item["failureReason"] as? String
            let result = shell ?? said.map { [$0, reason ?? ""].filter { !$0.isEmpty }.joined(separator: "\n") }
                ?? (failed ? MuseToolOutput.failure(raw, shown ?? "", reason: reason)
                    : [shown, reason].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n"))
            let content = [["type": "text", "text": result]]
            // A call stopped by `work_stop` was not a failure: its saved result alone ends the row, as stopped.
            let cancelled = item["status"] as? String == "cancelled" || lost
            if !cancelled {
                try host(["type": "tool_execution_end", "toolName": tool, "toolCallId": id,
                          "result": ["content": content], "isError": failed])
            }
            // Execution ends the live row. Like Pi, also announce the saved result so the
            // history fold replaces that row in place instead of trailing the final reply.
            var saved: MuseFrame = ["role": "toolResult", "toolName": tool, "toolCallId": id, "isError": failed,
                                    "content": content, "timestamp": Date().timeIntervalSince1970 * 1000, MuseShellOutput.read: true,
                                    MuseToolOutput.read: true]
            if cancelled { saved["stopReason"] = "aborted" }
            try finish(saved)
            // Muse Code's item keeps the model's arguments, and so does the row above: the thread says what replaced them.
            if let input = rewritten[id] {
                try finish(["role": "custom", "customType": ToolHookRewrite.customType, "context": false, "display": true,
                            "content": ToolHookRewrite.note(input),
                            "timestamp": Date().timeIntervalSince1970 * 1000])
            }
        case "compaction":
            let reason: String = switch item["trigger"] as? String {
            case "manual": "manual"
            case "auto": "threshold"
            default: "unknown"
            }
            if first { try host(["type": "compaction_start", "reason": reason]) }
            if complete {
                var result: MuseFrame = ["role": "compactionSummary", "timestamp": Date().timeIntervalSince1970 * 1000]
                result["summary"] = item["text"]
                result["tokensBefore"] = item["tokensBefore"]
                result["estimatedTokensAfter"] = item["tokensAfter"]
                let aborted = item["status"] as? String != "completed" || item["outcome"] as? String != "compacted"
                if !aborted {
                    // The summary may have dropped them.
                    sentInstructions.removeAll()
                    // Never carry pre-compaction pressure into the smaller context. A newer
                    // session/contextUsage may already have superseded the before count.
                    let prior = stats["contextUsage"] as? MuseFrame
                    if prior?["tokens"] as? Int == item["tokensBefore"] as? Int || item["tokensBefore"] == nil {
                        stats.removeValue(forKey: "contextUsage")
                        if let after = item["tokensAfter"] as? Int {
                            var measured: MuseFrame = ["usedTokens": after]
                            measured["windowTokens"] = prior?["contextWindow"]
                            context(measured)
                        }
                    }
                    try history.append(result)
                }
                try host(["type": "compaction_end", "reason": reason, "aborted": aborted, "result": result])
            }
        default: break
        }
    }

    private func delta(_ params: MuseFrame) throws {
        guard let id = params["itemId"] as? String, let text = params["delta"] as? String,
              let kind = items[id]?["kind"] as? String else { return }
        let field = params["field"] as? String ?? "text"
        if kind == "toolCall", field == "output", let call = items[id]?["callId"] as? String {
            // The final item carries the bounded visibleOutput. Keep only a tail while streaming.
            let tail = String(((items[id]?["streamed"] as? String ?? "") + text).suffix(8192))
            items[id]?["streamed"] = tail
            try host(["type": "tool_execution_update", "toolName": items[id].flatMap(Self.toolName) ?? "",
                      "toolCallId": call, "partialResult": ["content": [["type": "text", "text": tail]]]])
        } else if (kind == "agentMessage" && field == "text") || (kind == "reasoning" && field.hasPrefix("summary.")) {
            let type = kind == "reasoning" ? "thinking_delta" : "text_delta"
            // The completed item carries the authoritative text, including corrections.
            let event: MuseFrame = ["type": type, "contentIndex": 0, "delta": text]
            try host(["type": "message_update", "assistantMessageEvent": event])
        }
    }
}
