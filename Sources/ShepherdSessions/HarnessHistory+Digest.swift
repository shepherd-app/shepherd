import Foundation

extension HarnessHistory {
    /// One smaller quote after a confirmed pre-work context refusal.
    static func repacked(_ prior: [Data], bytes: Int, resumed: Bool) throws -> String? {
        let messages = try prior.map { line -> [String: Any] in
            guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
            return message
        }.filter { !HarnessHistory.isNote($0) && !HarnessHistory.isPrivateSummary($0) }
        guard let history = HarnessHistory.handover(["messages": messages], after: nil) else { throw CocoaError(.fileReadCorruptFile) }
        let budget = resumed ? 24_000 : min(24_000, max(1024, bytes / 3))
        let quote = try AdapterTranscript.quoted(digestContext(history.context, budget: budget))
        // Compare complete quotes, not a token estimate or the size of the archive.
        return quote.utf8.count < bytes ? quote : nil
    }

    /// Extractive, not a second inference request. Work from effective context, not the
    /// archive: a real compaction and the messages it kept already represent older work.
    /// Fold each call and its result into one historical observation, never executable blocks.
    static func digestContext(_ context: [[String: Any]], budget: Int) throws -> [[String: Any]] {
        struct Entry {
            var label: String
            var text: String
            var outcome: String?
        }
        var entries = [Entry]()
        var open = [String: Int]()
        var users = [Int](), summaries = [Int](), decisions = [Int](), work = [Int](), replies = [Int]()
        for message in context {
            guard let role = message["role"] as? String else { continue }
            let blocks = message["content"] as? [[String: Any]] ?? []
            let text = message["summary"] as? String ?? message["content"] as? String
                ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if role == "toolResult" {
                if let id = message["toolCallId"] as? String, let index = open.removeValue(forKey: id) {
                    entries[index].outcome = (message["isError"] as? Bool == true ? "error: " : "result: ") + text
                }
                continue
            }
            let summary = role == "compactionSummary" || role == "branchSummary"
            guard summary || canBeKept(message) else { continue }
            if !text.isEmpty {
                let index = entries.count
                entries.append(Entry(label: role, text: text))
                if summary { summaries.append(index) }
                else if role == "user" { users.append(index) }
                else {
                    replies.append(index)
                    if ["decision", "decided", "agreed", "must ", "do not ", "blocked", "next step", "todo", "chosen"]
                        .contains(where: { text.localizedCaseInsensitiveContains($0) }) { decisions.append(index) }
                }
            }
            guard role == "assistant" else { continue }
            for block in blocks where block["type"] as? String == "toolCall" {
                guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                let args = block["arguments"] as? [String: Any] ?? [:]
                let detail = ["path", "file_path", "command", "query"].compactMap { args[$0] as? String }.joined(separator: " ")
                open[id] = entries.count
                work.append(entries.count)
                entries.append(Entry(label: "tool", text: name + " " + detail))
            }
        }
        let header = "Local excerpts from \(context.count) history messages; details omitted. Verify current state before repeating work."
        // Never concatenate role-labelled lines: output can itself contain a forged
        // role, quotes or newlines. Only truncate values, never serialized JSON.
        func contextFor(_ excerpts: [[String: String]]) -> [[String: Any]] {
            [["role": "compactionSummary", "summary": header, "excerpts": excerpts]]
        }
        // Count the serialized string, including escapes. Keep both ends of a large
        // message (constraints often follow a paste, test results follow long logs).
        func size(_ text: String) throws -> Int {
            try JSONSerialization.data(withJSONObject: [text], options: .withoutEscapingSlashes).count - 4
        }
        func excerpt(_ text: String, limit: Int) throws -> String {
            if text.utf8.count <= limit, try size(text) <= limit { return text }
            var n = limit / 2
            while n > 0 {
                let sample = String(decoding: text.utf8.prefix(n), as: UTF8.self) + " … "
                    + String(decoding: text.utf8.suffix(n), as: UTF8.self)
                let bytes = try size(sample)
                if bytes <= limit { return sample }
                n = min(n - 1, n * limit / bytes)
            }
            return "…"
        }
        let room = budget - (try JSONSerialization.data(withJSONObject: contextFor([])).count)
        var remaining = room
        var selected = [Int: [String: String]]()
        func take(_ index: Int?, upTo cap: Int) throws {
            guard let index, selected[index] == nil else { return }
            let entry = entries[index]
            var row = ["role": entry.label, "text": ""]
            if entry.label == "tool" { row["outcome"] = "" }
            let overhead = try JSONSerialization.data(withJSONObject: row).count + 1 // comma
            let limit = min(remaining, cap) - overhead
            guard limit >= 32 else { return }
            if entry.label == "tool" {
                row["text"] = try excerpt(entry.text, limit: limit / 2)
                row["outcome"] = try excerpt(entry.outcome ?? "outcome unknown", limit: limit / 2)
            } else {
                row["text"] = try excerpt(entry.text, limit: limit)
            }
            let bytes = try JSONSerialization.data(withJSONObject: row, options: .withoutEscapingSlashes).count + 1
            guard bytes <= remaining else { return }
            selected[index] = row
            remaining -= bytes
        }
        try take(users.last, upTo: room / 4)
        try take(summaries.last, upTo: room / 4)
        try take(decisions.last, upTo: room / 10)
        try take(replies.last, upTo: room / 8)
        try take(work.last, upTo: room / 8)
        try take(users.first, upTo: room / 10)
        for group in [users.suffix(6), decisions.suffix(6), Array(entries.indices)[...]] {
            for index in group.reversed() where remaining >= 40 {
                try take(index, upTo: max(128, min(4096, room / 12)))
            }
        }
        let result = contextFor(selected.keys.sorted().compactMap { selected[$0] })
        guard !selected.isEmpty, try JSONSerialization.data(withJSONObject: result, options: .withoutEscapingSlashes).count <= budget else {
            throw Failure(description: "Not enough room for a useful handoff. Choose a model with a larger context window.")
        }
        return result
    }
}
