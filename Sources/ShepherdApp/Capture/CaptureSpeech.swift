import Foundation
import ShepherdSpeech

// What was said during a capture, as the key frames, the agent's text and the viewer use it
// (docs/plans/screen-capture.md › Transcription). Pure: the words come from `SpeechToTextEngine`.

/// `capture.json`'s `transcript`: the words with their times (capture time), the language, and why
/// there are none when there are none.
struct CaptureTranscript: Codable, Equatable, Sendable {
    var locale: String
    var words: [SpeechWord]
    /// Why there are no words ("The speech model for English (US) is still downloading…"); nil otherwise.
    var note: String?

    init(locale: String, words: [SpeechWord], note: String? = nil) {
        self.locale = locale
        self.words = words
        self.note = note
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        locale = try c.decodeIfPresent(String.self, forKey: .locale) ?? ""
        words = (try? c.decodeIfPresent([SpeechWord].self, forKey: .words)) ?? []
        note = try c.decodeIfPresent(String.self, forKey: .note)
    }
}

/// One sentence, from its first word's start to its last word's end.
struct CaptureSentence: Equatable, Sendable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

enum CaptureSpeech {
    /// A sentence that is only one of these (any case, any punctuation) flags the moment: ⚑.
    static let flagWords: Set<String> = ["look", "now", "here"]

    /// The words joined into sentences: a word ending in `.`, `?`, `!` or `…` ends one; the last
    /// words end one too. Punctuation that came as its own token joins the word before it.
    static func sentences(_ words: [SpeechWord]) -> [CaptureSentence] {
        var sentences: [CaptureSentence] = []
        var current: CaptureSentence?
        for word in words {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            if var sentence = current {
                let attaches = token.first.map { ",.;:!?…)”".contains($0) } ?? false
                sentence.text += (attaches ? "" : " ") + token
                sentence.end = max(sentence.end, word.end)
                current = sentence
            } else {
                current = CaptureSentence(text: token, start: word.start, end: word.end)
            }
            if let last = token.last, ".?!…".contains(last), let sentence = current {
                sentences.append(sentence)
                current = nil
            }
        }
        if let current { sentences.append(current) }
        return sentences
    }

    /// Whether a sentence is a flag word on its own: "Look.", "here!", "Now…".
    static func isFlag(_ sentence: String) -> Bool {
        let letters = sentence.lowercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces)
        return flagWords.contains(letters)
    }

    /// The key frame on screen when a sentence started: the last frame at or before it, else the first.
    static func frameNumber(startingAt start: TimeInterval, frames: [CaptureManifest.Frame]) -> Int? {
        (frames.last { $0.at <= start + 0.05 } ?? frames.first)?.number
    }

    /// Each key frame's sentences, by number. A flag word goes with the frame it made, taken as it ended.
    static func assign(_ sentences: [CaptureSentence], to frames: [CaptureManifest.Frame]) -> [Int: [CaptureSentence]] {
        var said: [Int: [CaptureSentence]] = [:]
        for sentence in sentences {
            let at = isFlag(sentence.text) ? sentence.end : sentence.start
            guard let number = frameNumber(startingAt: at, frames: frames) else { continue }
            said[number, default: []].append(sentence)
        }
        return said
    }

    /// The moments a flag word was said: key-frame candidates, at the flag's end.
    static func flagTimes(_ sentences: [CaptureSentence]) -> [TimeInterval] {
        sentences.filter { isFlag($0.text) }.map(\.end)
    }
}
