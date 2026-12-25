import Foundation

/// What Muse Code's own tools answer is written for its model: JSON, XML and advice naming its tools. The thread says it
/// in words. An answer of a shape nobody knows stays as it came.
enum MuseToolOutput {
    /// On a saved result that is already in words, which may itself look like an answer.
    static let read = "toolRead"

    /// Nil when `text` isn't an answer of `tool` that is known. `args` are the call's own.
    static func text(_ tool: String, _ text: String, args: MuseFrame) -> String? {
        if tool == "read_skill" { return skill(text) }
        guard text.hasPrefix("{"), let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? MuseFrame else { return nil }
        let status = fields["status"] as? String
        switch tool {
        case "write_todos":
            guard fields["ok"] as? Bool == true else { return nil }
            return todos(args) ?? (fields["items"] as? Int).map { $0 == 1 ? "1 item" : "\($0) items" }
        case "add_memory", "edit_memory":
            guard fields["success"] as? Bool == true, let message = fields["message"] as? String else { return nil }
            return capitalized(message)
        case "read_memory":
            guard fields["success"] as? Bool == true, let content = fields["content"] as? String else { return nil }
            return fields["truncated"] as? Bool == true ? content + "\n\n(truncated)" : content
        case "get_goal", "create_goal", "update_goal", "report_progress":
            if status == "superseded_by_newer_user_goal" { return "Superseded by a newer goal" }
            return goal(fields)
        case "cron_list": return jobs(fields)
        case "work_list": return work(fields)
        case "work_stop":
            return switch status {
            case "accepted": "Stop requested"
            case "invalid_work_id": "No background work has that ID"
            default: nil
            }
        case "subagent_spawn", "subagent_status", "subagent_send_message", "subagent_wait", "subagent_read_result", "subagent_cancel":
            return subagent(fields)
        // A watch's answer is Muse Code's receipt for starting it.
        case "watch", "monitor": return fields["work_id"] is String && fields["message"] is String ? "" : nil
        default: return nil
        }
    }

    /// Why a call failed, without Muse Code's own preamble, its second copy of the reason or its list of tool names.
    static func failure(_ tool: String, _ text: String, reason: String? = nil) -> String {
        func bare(_ text: String) -> String {
            var text = text
            for preamble in ["tool failed: ", "tool unavailable: "] where text.hasPrefix(preamble) { text.removeFirst(preamble.count) }
            if let names = text.range(of: " Session tool ids:") { text = String(text[..<names.lowerBound]) }
            return text
        }
        var said = bare(text)
        if let reason = reason.map(bare), !reason.isEmpty, !said.contains(reason) {
            said = said.isEmpty ? reason : said + "\n" + reason
        }
        // A transcript saved with both copies, one after the other.
        let half = said.prefix(said.count / 2)
        if said == half + "\n" + half { said = String(half) }
        if said.hasPrefix(tool + " failed: ") { said.removeFirst(tool.count + " failed: ".count) }
        if tool.contains("_"), said.hasPrefix(tool + " ") { said = tool.replacingOccurrences(of: "_", with: " ") + said.dropFirst(tool.count) }
        return said
    }

    /// The name a skill's answer carries, for a call that didn't say which.
    static func skillName(_ text: String) -> String? {
        text.firstMatch(of: #/^<read-skill-result\s+name="([^"]+)"/#).map { String($0.1) }
    }

    /// A transcript saved before these were read this way.
    static func readable(_ messages: [MuseFrame]) -> [MuseFrame] {
        var args = [String: MuseFrame](), skills = [String: String]()
        for message in messages {
            for block in message["content"] as? [MuseFrame] ?? [] where block["type"] as? String == "toolCall" {
                if let id = block["id"] as? String { args[id] = block["arguments"] as? MuseFrame }
            }
        }
        var read = messages.map { message -> MuseFrame in
            guard message["role"] as? String == "toolResult", message[Self.read] == nil, let tool = message["toolName"] as? String,
                  var content = message["content"] as? [MuseFrame], let saved = content.first?["text"] as? String else { return message }
            let id = message["toolCallId"] as? String ?? ""
            if tool == "read_skill", let name = skillName(saved) { skills[id] = name }
            var said = Self.text(tool, saved, args: args[id] ?? [:])
            if said == nil, message["isError"] as? Bool == true { said = failure(tool, saved) }
            guard let said else { return message }
            content[0]["text"] = said
            var message = message
            message["content"] = content
            return message
        }
        guard !skills.isEmpty else { return read }
        read = read.map { message in
            guard message["role"] as? String == "assistant", let blocks = message["content"] as? [MuseFrame] else { return message }
            var message = message
            message["content"] = blocks.map { block -> MuseFrame in
                guard let id = block["id"] as? String, let name = skills[id] else { return block }
                var block = block
                var args = block["arguments"] as? MuseFrame ?? [:]
                if args["name"] == nil { args["name"] = name }
                block["arguments"] = args
                return block
            }
            return message
        }
        return read
    }

    private static func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
    private static func words(_ value: String) -> String { value.replacingOccurrences(of: "_", with: " ") }

    private static func todos(_ args: MuseFrame) -> String? {
        guard let todos = args["todos"] as? [MuseFrame], !todos.isEmpty else { return nil }
        let lines = todos.compactMap { todo -> String? in
            guard let text = todo["content"] as? String ?? todo["text"] as? String else { return nil }
            return (todo["status"] as? String).map { capitalized(words($0)) + ": " + text } ?? text
        }
        return lines.count == todos.count ? lines.joined(separator: "\n") : nil
    }

    private static func goal(_ fields: MuseFrame) -> String? {
        if fields["goal"] is NSNull { return "No goal is set" }
        guard let goal = fields["goal"] as? MuseFrame, let objective = goal["objective"] as? String,
              let status = goal["status"] as? String else { return nil }
        var state = capitalized(words(status))
        if let percent = goal["percent_complete"] as? Int { state += " · \(percent)% complete" }
        var lines = [objective, state]
        if let now = goal["current_work"] as? String { lines.append("Now: " + now) }
        if let next = goal["next_work"] as? String { lines.append("Next: " + next) }
        let used = goal["tokens_used"] as? Int ?? 0
        if let budget = goal["token_budget"] as? Int { lines.append("Tokens: \(used) of \(budget)") }
        else if used > 0 { lines.append("Tokens: \(used)") }
        if let minutes = (fields["snooze"] as? MuseFrame)?["minutes"] as? Int { lines.append("Snoozed for \(minutes) min") }
        return lines.joined(separator: "\n")
    }

    private static func jobs(_ fields: MuseFrame) -> String? {
        guard let jobs = fields["jobs"] as? [MuseFrame] else { return nil }
        let lines = jobs.compactMap { job -> String? in
            guard let id = job["id"] as? String, let prompt = job["prompt"] as? String,
                  let schedule = job["schedule"] as? String ?? job["cron"] as? String else { return nil }
            return "\(schedule) · \(prompt)" + (job["recurring"] as? Bool == false ? " · once" : "") + " (\(id))"
        }
        guard lines.count == jobs.count else { return nil }
        return lines.isEmpty ? "No scheduled prompts" : lines.joined(separator: "\n")
    }

    private static func work(_ fields: MuseFrame) -> String? {
        guard let items = fields["items"] as? [MuseFrame] else { return nil }
        var lines = items.compactMap { item -> String? in
            guard let label = item["display_label"] as? String, let status = item["status"] as? String else { return nil }
            return "\(label) · \(words(status))"
        }
        guard lines.count == items.count else { return nil }
        if lines.isEmpty { return "No background work" }
        if fields["next_after_work_id"] is String { lines.append("More not listed") }
        return lines.joined(separator: "\n")
    }

    private static func subagent(_ fields: MuseFrame) -> String? {
        switch fields["status"] as? String {
        case "accepted": return (fields["agent_path"] as? String).map { "Started \($0)" } ?? "Accepted"
        case "rejected":
            guard let reason = fields["reason"] as? String else { return "Rejected" }
            return "Rejected: " + (reason == "terminal" ? "the subagent has already finished" : words(reason))
        case "found":
            guard let roster = fields["roster"] as? [MuseFrame] else { return nil }
            let lines = roster.compactMap { agent -> String? in
                guard let path = agent["agent_path"] as? String, let state = agent["state"] as? String else { return nil }
                return "\(path) · \(words(state))"
            }
            guard lines.count == roster.count else { return nil }
            return lines.isEmpty ? "No subagents found" : lines.joined(separator: "\n")
        case "not_found": return "No subagents found"
        case "ready": return fields["summary"] as? String
        // Its summary is advice to the model.
        case "timeout": return "Still working when the wait ended"
        case "already_terminal": return "Already finished"
        default: return nil
        }
    }

    /// The skill's own words, or why it couldn't be read and what it could have been.
    private static func skill(_ text: String) -> String? {
        guard text.hasPrefix("<read-skill-result ") else { return nil }
        let opening = text.prefix { $0 != "\n" }
        if opening.contains(#"status="ok""#) {
            guard let start = text.range(of: "<skill-body "), let line = text[start.upperBound...].firstIndex(of: "\n") else { return "" }
            let body = text[text.index(after: line)...]
            let end = body.range(of: "\n</skill-body>", options: .backwards)?.lowerBound ?? body.endIndex
            return String(body[..<end])
        }
        guard opening.contains(#"status="error""#),
              let message = text.firstMatch(of: #/\nmessage: ([^\n]+)/#).map({ String($0.1) }) else { return nil }
        let matching = text.matches(of: #/<skill id="([^"]+)"/#).map { String($0.1) }
        return matching.isEmpty ? message : message + "\nMatching skills: " + matching.joined(separator: ", ")
    }
}
