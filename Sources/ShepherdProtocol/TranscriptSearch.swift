import Foundation

/// What a search of a conversation matches, for ⌘K's "Found in conversations" (`PaletteContentSearch`, over pi's session
/// files) and ⌘F's find in one thread (`ThreadFind`, over the rows a thread holds): only what was said, the text of user and
/// assistant messages, case-insensitively. Thinking, tool calls and their results never match, or every thread would match
/// "read" or "new".
public enum TranscriptSearch {
    /// The texts of a message a search reads: none for a role other than user or assistant. A user's first text loses the
    /// design view record or browser elements fenced ahead of it, which are the agent's to read, not the person's words.
    public static func said(role: String?, texts: [String]) -> [String] {
        guard role == "user" || role == "assistant" else { return [] }
        guard role == "user", let first = texts.first else { return texts }
        return [DesignViewRecord.strippingFence(from: first)] + texts.dropFirst()
    }

    /// Where `query` first appears in `text`, ignoring case.
    public static func range(of query: String, in text: String) -> Range<String.Index>? {
        guard !query.isEmpty else { return nil }
        return text.range(of: query, options: .caseInsensitive)
    }

    /// Whether a text holds a query, as `range(of:in:)` finds it, for a search that asks it of a whole conversation at each
    /// keystroke. Plain ASCII is looked up as bytes; `range` answers wherever Unicode could make a difference.
    public struct Needle {
        private let query: String
        /// The query's bytes in lower case; nil when only `range` can look for it.
        private let bytes: [UInt8]?

        public init(_ query: String) {
            self.query = query
            let plain = !query.isEmpty && query.utf8.allSatisfy { (0x20...0x7E).contains($0) }
            bytes = plain ? query.utf8.map(TranscriptSearch.lowercased) : nil
        }

        public func isIn(_ text: String) -> Bool {
            var text = text
            return bytes.flatMap { bytes in text.withUTF8 { TranscriptSearch.holds(bytes, in: $0) } }
                ?? (TranscriptSearch.range(of: query, in: text) != nil)
        }
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }

    /// Nil when the bytes can't tell: the only matches touch a character that may join them (a combining mark), or there are
    /// none and the text has a character that may equal an ASCII letter in another case (the Kelvin sign).
    private static func holds(_ needle: [UInt8], in text: UnsafeBufferPointer<UInt8>) -> Bool? {
        guard let base = text.baseAddress else { return false }
        var unsure = false
        let first = needle[0], upper = (0x61...0x7A).contains(first) ? first & ~0x20 : first
        for start in first == upper ? [first] : [first, upper] {
            var at = 0
            while at + needle.count <= text.count, let hit = memchr(base + at, Int32(start), text.count - needle.count - at + 1) {
                at = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
                let end = at + needle.count
                var next = 1
                while next < needle.count, lowercased(text[at + next]) == needle[next] { next += 1 }
                if next == needle.count {
                    if (at == 0 || text[at - 1] < 0x80) && (end == text.count || text[end] < 0x80) { return true }
                    unsure = true
                }
                at += 1
            }
        }
        return unsure || !hasOnlyPlainCharacters(text) ? nil : false
    }

    /// Whether every character is ASCII or in `plainScalars`.
    private static func hasOnlyPlainCharacters(_ text: UnsafeBufferPointer<UInt8>) -> Bool {
        var at = 0
        while at < text.count {
            let lead = text[at]
            if lead < 0x80 { at += 1; continue }
            // `String` holds valid UTF-8, so the bytes that follow a lead are there.
            let length = lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4
            var scalar = UInt32(lead & (0xFF >> (UInt8(length) + 1)))
            for next in 1..<length { scalar = scalar << 6 | UInt32(text[at + next] & 0x3F) }
            guard plainScalars.contains(where: { $0.contains(scalar) }) else { return false }
            at += length
        }
        return true
    }

    /// Characters common in replies that never match ASCII and never disappear from between two letters: dashes, quotes,
    /// bullets, arrows, symbols, box drawing and emoji. `TranscriptSearchTests` tries each one.
    static let plainScalars: [ClosedRange<UInt32>] = [0x2010...0x2027, 0x2030...0x205E, 0x2190...0x2BFF, 0x1F300...0x1FAFF]
}
