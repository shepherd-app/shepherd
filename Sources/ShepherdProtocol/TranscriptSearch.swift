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
}
