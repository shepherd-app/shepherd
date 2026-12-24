import Foundation

/// Muse Code's shell answers with a JSON envelope around what the command printed. The thread shows that output, and how
/// the command ended in the words Pi's shell uses, which the rows read.
enum MuseShellOutput {
    static let tools: Set<String> = ["bash", "bash_input"]
    /// On a saved result that is already what the command printed, which may itself look like an envelope.
    static let read = "shellRead"
    private static let marker = #"{"chunk_id":""#, output = #","output":""#

    /// Nil when `text` isn't the envelope. Muse cuts a long one short, and an older transcript has its failure reason on a
    /// line after it.
    static func text(_ text: String, cutOff: Bool = false) -> String? {
        guard text.hasPrefix(marker) else { return nil }
        let line = String(text.prefix { $0 != "\n" })
        var fields = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? MuseFrame ?? cut(line)
        guard fields["command"] is String, var printed = fields.removeValue(forKey: "output") as? String else { return nil }
        if fields["truncated"] as? Bool != false, printed.hasPrefix("<persisted-output>\n") {
            printed = String(printed.dropFirst("<persisted-output>\n".count))
            if printed.hasSuffix("\n</persisted-output>") { printed = String(printed.dropLast("\n</persisted-output>".count)) }
        }
        // A call Muse Code lost with its process: the envelope is its last word from before, and nothing runs on.
        if cutOff { return printed.isEmpty ? "Stopped." : printed }
        let code = fields["exit_code"] as? Int ?? 0
        let ending: String? = switch fields["terminal_status"] as? String {
        case "timed_out": "Command timed out"
        case "cancelled": "Command aborted"
        case _ where code != 0: "Command exited with code \(code)"
        case "failed": fields["terminal_reason"] as? String ?? "Command failed"
        default: fields["execution_state"] as? String == "background_running" ? "Command is still running in the background" : nil
        }
        guard let ending else { return printed.isEmpty ? "(no output)" : printed }
        while printed.last?.isNewline == true { printed.removeLast() }
        return printed.isEmpty ? ending : printed + "\n\n" + ending
    }

    /// What can still be read of an envelope that stops partway through.
    private static func cut(_ line: String) -> MuseFrame {
        guard let start = line.range(of: output) else { return [:] }
        // Only what comes before the output: a quote inside a JSON string is escaped, so these can't match the command's words.
        let head = String(line[..<start.lowerBound]) + "}"
        guard var fields = (try? JSONSerialization.jsonObject(with: Data(head.utf8))) as? MuseFrame else { return [:] }
        var body = line[start.upperBound...]
        var escaped = false
        for index in body.indices {
            if !escaped, body[index] == "\"" {
                body = body[..<index]
                break
            }
            escaped = !escaped && body[index] == "\\"
        }
        // The cut can fall inside an escape, six characters at the most.
        for drop in 0...min(6, body.count) {
            let quoted = Data(("\"" + body.dropLast(drop) + "\"").utf8)
            if let value = try? JSONSerialization.jsonObject(with: quoted, options: .fragmentsAllowed) as? String {
                fields["output"] = value
                break
            }
        }
        return fields
    }

    /// A transcript saved before the envelope was read.
    static func readable(_ message: MuseFrame) -> MuseFrame {
        let tool = message["toolName"] as? String ?? "", asked = tool == KestrelAsk.tool.name
        // A question's result was saved as Muse Code gave it, marked or not; Pi's own words never read as its JSON.
        guard message["role"] as? String == "toolResult", asked || tools.contains(tool) && message[read] == nil,
              var content = message["content"] as? [MuseFrame], let saved = content.first?["text"] as? String,
              let text = asked ? MuseQuestionOutput.text(saved) : text(saved) else { return message }
        content[0]["text"] = text
        var message = message
        message["content"] = content
        return message
    }
}

/// Muse Code's question tool answers in JSON. The thread says it in the words Pi's `ask_user` uses.
enum MuseQuestionOutput {
    /// `args`, the call's own, names the questions when it asked more than one. Nil when `text` isn't such an answer.
    static func text(_ text: String, args: String? = nil) -> String? {
        // An older transcript can hold a failure reason on a line after it.
        guard text.hasPrefix(#"{"status":"#),
              let fields = (try? JSONSerialization.jsonObject(with: Data(text.prefix { $0 != "\n" }.utf8))) as? MuseFrame,
              let status = fields["status"] as? String, let answers = fields["answers"] as? [MuseFrame] ?? (status == "clarified" ? [] : nil)
        else { return nil }
        let call = args.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? MuseFrame
        let questions = call?["questions"] as? [MuseFrame] ?? []
        var lines: [String] = []
        for answer in answers {
            let picked = answer["selected_label"] as? String ?? (answer["selected_labels"] as? [String])?.joined(separator: ", ")
            guard var value = picked ?? answer["free_text"] as? String else { return nil }
            if let note = answer["note"] as? String, !note.isEmpty { value += " (\(note))" }
            if questions.count > 1, let asked = questions.first(where: { $0["id"] as? String == answer["id"] as? String }),
               let question = asked["question"] as? String {
                lines.append(question)
            }
            lines.append("The person answered: \(value)")
        }
        let why: String
        switch status {
        case "answered": return lines.isEmpty ? nil : lines.joined(separator: "\n")
        case "clarified":
            guard let words = fields["clarification"] as? String else { return nil }
            return (lines + ["The person answered: \(words)"]).joined(separator: "\n")
        case "cancelled": why = "the question was dismissed"
        case "timed_out": why = "the question timed out"
        case "interrupted", "aborted": why = "the question was interrupted"
        default: return nil
        }
        return (lines + ["The person did not answer (\(why)). Do not treat this as an answer."]).joined(separator: "\n")
    }
}

/// Muse Code's tools in the words and arguments Pi's carry, which the thread's rows read. A tool Pi has none like keeps
/// its own name, and `NativeToolWords` says what it did.
enum MuseCall {
    static func name(_ tool: String, _ args: MuseFrame) -> String {
        let server = "mcp__shepherd__"
        if tool.hasPrefix(server) { return String(tool.dropFirst(server.count)) }
        // Claude Code has a `monitor` of its own, whose call ends as the watch starts. This one lasts as long as the watch.
        if tool == "monitor" { return "watch" }
        if tool == "search", args["output_mode"] as? String == "files_with_matches" { return "find" }
        return ToolHookHarness.museTools[tool] ?? tool
    }

    static func arguments(_ tool: String, _ args: MuseFrame) -> MuseFrame {
        var args = args
        if tool == "edit_file" {
            func words(_ edit: MuseFrame) -> MuseFrame? {
                guard let old = edit["find"] as? String, let new = edit["replace"] as? String else { return nil }
                return ["oldText": old, "newText": new]
            }
            if let edits = args["edits"] as? [MuseFrame] {
                args["edits"] = edits.compactMap(words)
            } else if let edit = words(args) {
                args.removeValue(forKey: "find")
                args.removeValue(forKey: "replace")
                args.merge(edit) { _, new in new }
            }
        } else if tool == "search", let paths = args.removeValue(forKey: "paths") as? [String], !paths.isEmpty {
            args["path"] = paths.joined(separator: ", ")
        }
        return args
    }

    /// What Muse Code puts around a file and a search that found nothing would be counted as lines of it.
    static func result(_ tool: String, _ text: String) -> String {
        if tool == "search", text.hasPrefix("[search: no matches") { return "No matches found" }
        if tool == "read_file", text.hasPrefix("Read text file `"), let line = text.firstIndex(of: "\n") {
            return String(text[text.index(after: line)...])
        }
        return text
    }

    /// A transcript saved before its calls were read this way.
    static func readable(_ message: MuseFrame) -> MuseFrame {
        var message = message
        func arguments(_ value: Any?) -> MuseFrame { value as? MuseFrame ?? [:] }
        if message["role"] as? String == "toolResult", let tool = message["toolName"] as? String, saved.contains(tool) {
            message["toolName"] = name(tool, [:])
        } else if message["role"] as? String == "assistant", let blocks = message["content"] as? [MuseFrame] {
            message["content"] = blocks.map { block -> MuseFrame in
                guard block["type"] as? String == "toolCall", let tool = block["name"] as? String, saved.contains(tool) else { return block }
                var block = block
                let args = arguments(block["arguments"])
                block["name"] = name(tool, args)
                block["arguments"] = self.arguments(tool, args)
                return block
            }
        }
        return message
    }

    private static let saved: Set<String> = ["read_file", "write_file", "edit_file", "search", "monitor"]
}
