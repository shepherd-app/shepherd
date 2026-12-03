import Foundation
import ShepherdProtocol

/// Dictation's vocabulary on this host (Settings ▸ Experiments ▸ Dictation ▸ Vocabulary): `dictation-vocabulary.json` in the
/// support folder, shared with every client connected to the host (`RemoteRequest.dictation`). A lock makes each read or
/// write whole; the file is small. A missing or damaged file reads as an empty list.
public final class DictationVocabularyStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url
    }

    public func vocabulary() -> DictationVocabulary {
        lock.withLock { read() }
    }

    /// Replaces the list with `words` (normalized); the revision moves on only when the list changed.
    public func setWords(_ words: [String]) throws -> DictationVocabulary {
        try lock.withLock {
            var current = read()
            let normalized = DictationVocabulary.normalized(words)
            guard normalized != current.words else { return current }
            current.words = normalized
            current.revision += 1
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(current).write(to: url, options: .atomic)
            return current
        }
    }

    private func read() -> DictationVocabulary {
        guard let data = try? Data(contentsOf: url) else { return DictationVocabulary() }
        return (try? JSONDecoder().decode(DictationVocabulary.self, from: data)) ?? DictationVocabulary()
    }
}
