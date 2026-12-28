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
        /// Unlike host command IDs, this never repeats across adapter launches.
        var archiveID: String?

        /// Replacing a row with an opening is lossless only for exactly one
        /// text block followed by the same ordered images (or legacy plain text).
        func matches(_ row: CodexFrame) -> Bool {
            guard row["role"] as? String == "user",
                  row["codexOpeningID"] as? String == archiveID,
                  archiveID != nil || row["codexOpeningID"] == nil else { return false }
            if let plain = row["content"] as? String {
                return images.isEmpty && plain.utf8.elementsEqual(text.utf8)
            }
            guard let blocks = row["content"] as? [CodexFrame], blocks.count == images.count + 1,
                  blocks[0]["type"] as? String == "text",
                  let first = blocks[0]["text"] as? String, first.utf8.elementsEqual(text.utf8) else { return false }
            return zip(blocks.dropFirst(), images).allSatisfy { block, image in
                block["type"] as? String == "image" && block["mimeType"] as? String == image.mimeType
                    && block["data"] as? String == image.data
            }
        }
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Independent of the disposable native thread. Write first, even on consumption
/// (an empty queue is a receipt). A torn pair must never resurrect a stale copy.
private struct CodexUnreadQueue: Codable, Equatable {
    let messages: [CodexBinding.Message]
    let injecting: Bool
    /// Present only between journaling a known-unread opening and committing its archive row.
    var appending: Data?

    init(_ binding: CodexBinding) {
        messages = binding.unread ?? []
        injecting = !messages.isEmpty && binding.injecting == true
    }

    static func file(for binding: URL) -> URL {
        binding.deletingPathExtension().appendingPathExtension("unread.json")
    }
}

final class CodexConversation {
    let transcript: AdapterTranscript
    private(set) var binding = CodexBinding()
    private let file: URL
    private var stagedAppend: Data?

    init(home: URL, session: String, seed: URL?) throws {
        transcript = try AdapterTranscript(home: home, session: session)
        file = transcript.directory.appendingPathComponent(session + ".codex.json")
        let saved = try Self.read(file)
        binding = saved.binding
        if let appending = saved.appending {
            stagedAppend = appending
            try finishAppend(appending)
        }
        transcript.fallbackBudget = binding.fallbackContextBytes
        if binding.unread?.isEmpty == false {
            // Validate before adopting new rows: a later identical message is
            // not proof that the original opening was archived.
            _ = try unreadIndices(in: transcript.lines)
            if !FileManager.default.fileExists(atPath: CodexUnreadQueue.file(for: file).path) {
                try saveQueue() // Legacy binding, before it can be discarded.
            }
            if seed != nil && binding.injecting == true { throw Self.invalid }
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
        if !transcript.exists || transcript.needsTailRepair { try transcript.save() }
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
        let indices = try unreadIndices(in: transcript.lines)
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

    private static var invalid: CodexFailure {
        CodexFailure("Codex couldn't verify the saved conversation. The original files were retained.")
    }

    static func load(_ file: URL) throws -> CodexBinding {
        try read(file).binding
    }

    private static func read(_ file: URL) throws -> (binding: CodexBinding, appending: Data?) {
        let exists = FileManager.default.fileExists(atPath: file.path)
        let queue = CodexUnreadQueue.file(for: file)
        var binding = CodexBinding()
        if exists {
            guard let saved = try? JSONDecoder().decode(CodexBinding.self, from: Data(contentsOf: file)) else {
                throw invalid
            }
            binding = saved
            binding.threadID = HarnessHistory.nativeID(saved.threadID)
        }
        if FileManager.default.fileExists(atPath: queue.path) {
            guard let saved = try? JSONDecoder().decode(CodexUnreadQueue.self, from: Data(contentsOf: queue)) else {
                throw invalid
            }
            guard !saved.messages.isEmpty || (!saved.injecting && saved.appending == nil),
                  saved.appending == nil || !saved.injecting else {
                throw invalid
            }
            var expected = CodexUnreadQueue(binding)
            expected.appending = saved.appending
            if exists, expected != saved {
                // The journal can lead the binding by exactly one staged append.
                guard saved.appending != nil, !saved.injecting, binding.injecting != true,
                      !saved.messages.isEmpty, saved.messages.dropLast().elementsEqual(expected.messages) else {
                    throw invalid
                }
            }
            if !saved.messages.isEmpty {
                binding.unread = saved.messages
                binding.injecting = saved.injecting ? true : nil
            }
            return (binding, saved.appending)
        }
        return (binding, nil)
    }

    private func unreadIndices(in lines: [Data]) throws -> [Int] {
        var end = lines.count
        var indices = [Int]()
        for message in (binding.unread ?? []).reversed() {
            let start = message.archiveStart ?? 0
            guard start >= 0, start < end else { throw Self.invalid }
            var found: Int?
            for index in start..<end {
                guard let row = try JSONSerialization.jsonObject(with: lines[index]) as? CodexFrame else { throw Self.invalid }
                guard row["role"] as? String == "user" else { continue }
                if message.matches(row) {
                    guard found == nil else { throw Self.invalid }
                    found = index
                }
                // Offsets point at the next user row. Older data without
                // offsets must have a unique match, never a text-only guess.
                if message.archiveStart != nil { break }
            }
            guard let found else { throw Self.invalid }
            indices.append(found)
            end = found
        }
        return indices
    }

    func appendTranscript(_ message: CodexFrame) throws {
        guard stagedAppend == nil else { throw Self.invalid }
        try transcript.append(message)
    }

    /// The image a native thread asked to inspect, found in Codex's existing transcript. No image copy is kept here; the
    /// caller gets the original MCP/user result only after its bounded raster data hashes to the requested identity.
    func image(sha256: String) -> (mimeType: String, data: String)? {
        guard sha256.utf8.count == ThreadImages.hashLength, sha256.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        for line in transcript.lines.reversed() {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? CodexFrame,
                  let blocks = row["content"] as? [CodexFrame] else { continue }
            for block in blocks where block["type"] as? String == "image" {
                guard let mimeType = block["mimeType"] as? String, let data = block["data"] as? String,
                      let inspected = ThreadImages.inspect(mimeType: mimeType, base64: data), inspected.meta.hash == sha256 else { continue }
                return (mimeType, data)
            }
        }
        return nil
    }

    func archiveUnread(id: String, text: String, images: [CodexBinding.Message.Image],
                       row: CodexFrame, announce: () throws -> Void) throws {
        guard stagedAppend == nil, binding.injecting != true else { throw Self.invalid }
        if transcript.needsTailRepair { try transcript.repairTail() }
        let identity = UUID().uuidString
        let opening = CodexBinding.Message(id: id, text: text, images: images,
                                           archiveStart: transcript.lines.count, archiveID: identity)
        var archived = row
        archived["codexOpeningID"] = identity
        guard opening.matches(archived) else { throw Self.invalid }
        let data = try JSONSerialization.data(withJSONObject: archived, options: [.sortedKeys, .withoutEscapingSlashes])
        guard !data.contains(10) else { throw Self.invalid }
        var next = binding
        next.unread = (next.unread ?? []) + [opening]
        try saveQueue(for: next, appending: data)
        binding = next
        stagedAppend = data
        try announce()
        try finishAppend(data)
    }

    /// A crash before append leaves the recorded offset at EOF (or a strict prefix of the staged
    /// bytes); after append there must be exactly that row, terminated by a newline. Never guess
    /// across other writes or send anything to Codex while repairing the local journal.
    private func finishAppend(_ data: Data) throws {
        guard binding.injecting != true, !data.contains(10), let opening = binding.unread?.last,
              let identity = opening.archiveID, !identity.isEmpty, let start = opening.archiveStart,
              start >= 0, start <= transcript.lines.count,
              let row = try JSONSerialization.jsonObject(with: data) as? CodexFrame,
              opening.matches(row) else { throw Self.invalid }
        if start == transcript.lines.count {
            if let torn = transcript.tornTail {
                guard data.starts(with: torn) else { throw Self.invalid }
            }
            _ = try unreadIndices(in: transcript.lines + [data])
            try transcript.appendLine(data)
        } else {
            guard start == transcript.lines.count - 1, transcript.tornTail == nil,
                  let existing = try JSONSerialization.jsonObject(with: transcript.lines[start]) as? NSDictionary,
                  existing.isEqual(to: row) else { throw Self.invalid }
            _ = try unreadIndices(in: transcript.lines)
            if transcript.missingTrailingNewline { try transcript.repairTail() }
        }
        // Commit the binding before retiring the append intent.
        try AdapterTranscript.save(JSONEncoder().encode(binding), at: file)
        try saveQueue()
        stagedAppend = nil
    }

    func update(_ change: (inout CodexBinding) -> Void) throws {
        guard stagedAppend == nil else { throw Self.invalid }
        var next = binding
        change(&next)
        guard next != binding else { return }
        binding = next
        try save()
    }

    private func saveQueue(for target: CodexBinding? = nil, appending: Data? = nil) throws {
        let target = target ?? binding
        let queue = CodexUnreadQueue.file(for: file)
        if target.unread?.isEmpty == false || FileManager.default.fileExists(atPath: queue.path) {
            var saved = CodexUnreadQueue(target)
            saved.appending = appending
            try AdapterTranscript.save(JSONEncoder().encode(saved), at: queue)
        }
    }

    private func save() throws {
        try saveQueue()
        try AdapterTranscript.save(JSONEncoder().encode(binding), at: file)
    }
}
