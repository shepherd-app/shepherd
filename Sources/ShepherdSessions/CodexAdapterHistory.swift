import CryptoKit
import Foundation

/// What binds a thread to Codex's own, saved beside its transcript as `<session>.codex.json`.
struct CodexBinding: Codable, Equatable {
    var threadID: String?
    /// Codex has been given something: a turn, or the earlier conversation.
    var written: Bool?
    /// Conversation from elsewhere that Codex's thread doesn't hold yet.
    var pending: String?
    /// The newest message `pending` was built from, so the same handover is never added twice.
    var seeded: Double?
    /// The thread was being given `pending` when the adapter last saved: whether it arrived is unknown.
    var injecting: Bool?
    /// A digest of the launch instructions Codex's thread holds.
    var instructions: String?
    /// The person's messages Codex took and never recorded, oldest first, until one that carries them is read.
    var unread: [Message]?

    var fallbackContextBytes: Int?
    var canResume: Bool { HarnessHistory.nativeID(threadID) != nil && injecting != true }

    /// The exact same serialized input is measured by the host and injected by the bridge.
    var unreadRows: [CodexFrame] {
        var picture = 0
        return (unread ?? []).map { message in
            var content: [CodexFrame] = [["type": "text", "text": message.text]]
            for _ in message.images {
                picture += 1
                content.append(["type": "text", "text": "[attached image \(picture)]"])
            }
            return ["role": "user", "content": content]
        }
    }

    var unreadQuote: String {
        get throws {
            guard let unread, !unread.isEmpty else { return "" }
            return try AdapterTranscript.quoted(unreadRows)
        }
    }

    var attachments: [CodexFrame] {
        (unread ?? []).flatMap { message in
            message.images.map { ["type": "input_image", "image_url": "data:\($0.mimeType);base64,\($0.data)"] }
        }
    }

    var attachmentBytes: Int {
        get throws {
            let images = attachments
            return images.isEmpty ? 0 : try JSONSerialization.data(withJSONObject: images, options: .withoutEscapingSlashes).count
        }
    }

    struct Message: Codable, Equatable {
        struct Image: Codable, Equatable {
            let mimeType: String
            let data: String
        }

        /// The id it was sent with.
        let id: String
        let text: String
        let images: [Image]
        /// First possible archive row, so a later identical prompt cannot be mistaken for this one.
        var archiveStart: Int?
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// One thread's conversation as the Codex adapter keeps it: the portable transcript and the binding.
final class CodexConversation {
    let transcript: AdapterTranscript
    private(set) var binding = CodexBinding()
    private let file: URL

    init(home: URL, session: String, seed: URL?) throws {
        transcript = try AdapterTranscript(home: home, session: session)
        file = transcript.directory.appendingPathComponent(session + ".codex.json")
        if FileManager.default.fileExists(atPath: file.path) {
            guard let saved = try? JSONDecoder().decode(CodexBinding.self, from: Data(contentsOf: file)) else {
                throw CodexFailure("Invalid Codex session binding.")
            }
            binding = saved
            binding.threadID = HarnessHistory.nativeID(saved.threadID)
            transcript.fallbackBudget = saved.fallbackContextBytes
        }
        if let seed {
            let addition: AdapterTranscript.Addition?
            do { addition = try transcript.addition(from: seed, canResume: binding.canResume) }
            catch is AdapterTranscript.InvalidSeed { throw CodexFailure("Invalid Codex handoff.") }
            let saved = binding
            binding.fallbackContextBytes = transcript.fallbackBudget
            if let addition {
                transcript.adopt(addition)
                if addition.whole {
                    // Preflight before replacing anything on disk. Never store a clipped opening as pending.
                    let quote = binding.unread?.isEmpty == false ? try protectedQuote() : addition.quoted
                    binding = CodexBinding(pending: quote, seeded: addition.newest ?? binding.seeded,
                                           unread: binding.unread, fallbackContextBytes: binding.fallbackContextBytes)
                } else if binding.seeded != addition.newest {
                    binding.pending = (binding.pending ?? "") + addition.quoted
                    binding.seeded = addition.newest
                }
            }
            // The binding first: a crash between the two adds the messages again but not the text.
            if binding != saved { try save() }
            if addition != nil { try transcript.save() }
        }
        if !transcript.exists { try transcript.save() }
    }

    /// Whole handoffs and retries cannot use an ordinary digest when an opening was never read:
    /// it could clip the opening, or repeat it alongside the intact copy. Partition effective
    /// history at those rows and compress only the surrounding runs.
    func protectedQuote(smallerThan rejected: Int? = nil) throws -> String {
        let failure = CodexFailure("Codex couldn't fit the earlier unread messages. They are saved. Retry with a larger context window.")
        let limit = (binding.fallbackContextBytes ?? (HarnessHistory.handoverLimit(window: nil) - 256)) + 256
        let available = try min(limit - binding.attachmentBytes, (rejected ?? Int.max) - 1)
        let unread = binding.unread ?? []
        let openings = binding.unreadRows
        let exact = try AdapterTranscript.quoted(openings)
        guard exact.utf8.count <= available else { throw failure }
        var rows = try transcript.lines.map { line -> CodexFrame in
            guard let row = try JSONSerialization.jsonObject(with: line) as? CodexFrame else { throw failure }
            var clean = row
            clean.removeValue(forKey: "unreadOpening")
            return clean
        }
        // Older bindings lack offsets. Match their most recent occurrences in order.
        var end = rows.count
        var indices = [Int]()
        for message in unread.reversed() {
            let matches: (Int) -> Bool = { index in
                let row = rows[index]
                guard row["role"] as? String == "user" else { return false }
                let blocks = row["content"] as? [CodexFrame]
                return (blocks?.first?["text"] as? String ?? row["content"] as? String) == message.text
            }
            let index: Int?
            if let start = message.archiveStart {
                guard start >= 0, start < end else { throw failure }
                index = (start..<end).first(where: matches)
            } else {
                index = (0..<end).last(where: matches)
            }
            guard let index else { throw failure }
            indices.append(index)
            end = index
        }
        for index in indices { rows[index]["unreadOpening"] = true }
        rows.removeAll { HarnessHistory.isNote($0) || HarnessHistory.isPrivateSummary($0) }
        guard let context = HarnessHistory.handover(["messages": rows], after: nil)?.context else { throw failure }
        // Compaction drops a prefix of the marked user rows, never their durable
        // binding entries. Restore that prefix before the summary. Retained markers
        // still separate history runs but are never themselves quoted or digested.
        let retained = context.filter { $0["unreadOpening"] as? Bool == true }.count
        var runs = Array(repeating: [CodexFrame](), count: unread.count + 1)
        var runIndex = unread.count - retained
        for row in context {
            if row["unreadOpening"] as? Bool == true { runIndex += 1 }
            else { runs[runIndex].append(row) }
        }
        var remaining = available - exact.utf8.count
        var result = [CodexFrame]()
        if rejected != nil { remaining = min(remaining, 24_000, max(1024, remaining / 3)) }
        var left = runs.filter { !$0.isEmpty }.count
        for (index, run) in runs.enumerated() {
            if !run.isEmpty {
                let budget = remaining / left
                let size = try JSONSerialization.data(withJSONObject: run, options: .withoutEscapingSlashes).count
                if size <= budget {
                    result += run
                    remaining -= size
                } else {
                    result += try HarnessHistory.digestContext(run, budget: budget)
                    remaining -= budget
                }
                left -= 1
            }
            if index < unread.count { result.append(openings[index]) }
        }
        let quote = try AdapterTranscript.quoted(result)
        guard quote.utf8.count <= available else { throw failure }
        return quote
    }

    func update(_ change: (inout CodexBinding) -> Void) throws {
        var next = binding
        change(&next)
        guard next != binding else { return }
        binding = next
        try save()
    }

    private func save() throws {
        try AdapterTranscript.save(JSONEncoder().encode(binding), at: file)
    }
}
