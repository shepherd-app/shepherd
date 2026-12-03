import Foundation

// Settings ▸ Experiments ▸ Dictation ▸ Vocabulary: the words dictation listens harder for, held by the host and shared with
// every Mac, iPhone and iPad connected to it (`RemoteRequest.dictation`, `RemoteProtocol.dictationVocabularyCapability`).
// Each client keeps its last copy so dictation works offline. The speech model and each device's engine and language are
// the device's own and never travel.

/// The host's vocabulary, and how many times it has been changed (`revision`), so a client knows a newer one.
public struct DictationVocabulary: Codable, Hashable, Sendable {
    /// At most this many words, each at most `wordLimit` characters.
    public static let countLimit = 500
    public static let wordLimit = 64

    public var words: [String]
    public var revision: Int

    public init(words: [String] = [], revision: Int = 0) {
        self.words = words
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey { case words, revision }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        words = (try? c.decodeIfPresent([String].self, forKey: .words)) ?? []
        revision = (try? c.decodeIfPresent(Int.self, forKey: .revision)) ?? 0
    }

    /// `words` as the host keeps them: trimmed, blanks and repeats (ignoring case) dropped, too-long words cut, at most
    /// `countLimit`, in the order given.
    public static func normalized(_ words: [String]) -> [String] {
        var seen = Set<String>()
        var kept: [String] = []
        for word in words {
            let trimmed = String(word.trimmingCharacters(in: .whitespacesAndNewlines).prefix(wordLimit))
            guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline), seen.insert(trimmed.lowercased()).inserted else { continue }
            kept.append(trimmed)
            if kept.count == countLimit { break }
        }
        return kept
    }
}

/// What a client asks of the host's vocabulary (`RemoteRequest.dictation`).
public enum RemoteDictationRequest: Codable, Hashable, Sendable {
    /// The vocabulary as it is.
    case fetch
    /// Replace the whole list; the host normalizes it and answers with what it kept.
    case setWords([String])
}
