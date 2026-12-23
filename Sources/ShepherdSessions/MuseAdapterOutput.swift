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
    static func text(_ text: String) -> String? {
        guard text.hasPrefix(marker) else { return nil }
        let line = String(text.prefix { $0 != "\n" })
        var fields = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? MuseFrame ?? cut(line)
        guard fields["command"] is String, var printed = fields.removeValue(forKey: "output") as? String else { return nil }
        if fields["truncated"] as? Bool != false, printed.hasPrefix("<persisted-output>\n") {
            printed = String(printed.dropFirst("<persisted-output>\n".count))
            if printed.hasSuffix("\n</persisted-output>") { printed = String(printed.dropLast("\n</persisted-output>".count)) }
        }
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
        guard message["role"] as? String == "toolResult", tools.contains(message["toolName"] as? String ?? ""),
              message[read] == nil,
              var content = message["content"] as? [MuseFrame], let saved = content.first?["text"] as? String,
              let text = text(saved) else { return message }
        content[0]["text"] = text
        var message = message
        message["content"] = content
        return message
    }
}
