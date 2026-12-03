import AVFoundation
import Foundation

// Speech to text on this device, behind one small protocol so any part of Shepherd can use it and an
// engine can be swapped: Apple's `SpeechAnalyzer` (`AppleSpeechEngine`) or Parakeet (`ParakeetEngine`). Audio is
// pushed in with its time; words come back with theirs. Nothing leaves the device.

/// One recognized word and when it was said, in the session's own seconds.
public struct SpeechWord: Codable, Equatable, Sendable {
    public var text: String
    public var start: TimeInterval
    public var end: TimeInterval

    public init(text: String, start: TimeInterval, end: TimeInterval) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// What an engine has heard so far: the words it has settled on, then the last few it may still change.
public struct SpeechTranscript: Equatable, Sendable {
    public var settled: String
    public var settling: String

    public init(settled: String = "", settling: String = "") {
        self.settled = settled
        self.settling = settling
    }

    /// Both, as one line.
    public var text: String { SpeechTranscript.join(settled, settling) }

    /// `a` and `b` with one space between them where both have words.
    public static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }
}

/// What a finished session heard: its words as one text and, where the engine times them, each word.
public struct SpeechResult: Equatable, Sendable {
    public var text: String
    public var words: [SpeechWord]

    public init(text: String, words: [SpeechWord]) {
        self.text = text
        self.words = words
    }
}

/// Where an engine's model for a language stands.
public enum SpeechModelState: Equatable, Sendable {
    /// On this device: transcription works now.
    case installed
    /// Supported, not downloaded yet.
    case downloadable
    case downloading
    /// This engine can't transcribe the language.
    case unsupported
}

public enum SpeechToTextError: LocalizedError, Equatable {
    case unsupportedLanguage(String)
    case modelMissing(SpeechModelState, String)
    case noAudioFormat
    case notStarted

    #if os(macOS)
    static let device = "this Mac"
    #else
    static let device = "this device"
    #endif

    public var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let name): "Speech recognition on \(Self.device) doesn't support \(name)."
        case .modelMissing(.downloading, let name): "The speech model for \(name) is still downloading, so this capture has no words."
        case .modelMissing(_, let name): "The speech model for \(name) isn't on \(Self.device) yet, so this capture has no words. It is downloading now."
        case .noAudioFormat: "Speech recognition couldn't take this microphone's audio."
        case .notStarted: "Speech recognition didn't start."
        }
    }
}

/// A language the engines know, and what it is called.
public struct SpeechLanguage: Equatable, Hashable, Sendable, Identifiable {
    public var identifier: String
    public var name: String
    public var id: String { identifier }

    public init(_ locale: Locale, in display: Locale = .current) {
        identifier = locale.identifier(.bcp47)
        name = display.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}

/// What a speech-to-text engine does. One instance is one session: `start`, `append` from any
/// thread while audio comes in, then `finish` (or `cancel`).
public protocol SpeechToTextEngine: AnyObject, Sendable {
    /// The languages it can transcribe.
    func languages() async -> [SpeechLanguage]
    /// Whether its model for `locale` is ready, and how to get it.
    func modelState(for locale: Locale) async -> SpeechModelState
    /// Downloads the model for `locale` when it isn't on this device.
    func downloadModel(for locale: Locale) async throws
    /// Begins listening in `locale` (nil: the engine's own choice), listening harder for `vocabulary`; `heard` gets what it
    /// has heard so far each time that changes, on any thread.
    func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws
    /// Audio from any thread, its first sample `at` seconds on the session's clock.
    func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval)
    /// Stops listening and returns what it heard; `timed` asks for each word with its time (a screen capture's words).
    func finish(timed: Bool) async throws -> SpeechResult
    func cancel() async
}

extension SpeechToTextEngine {
    /// A session in the locale with no vocabulary, whose `heard` takes the words as one line.
    public func start(locale: Locale, heard: @escaping @Sendable (String) -> Void) async throws {
        try await start(locale: locale, vocabulary: []) { heard($0.text) }
    }

    /// Every word with its time.
    public func finish() async throws -> [SpeechWord] { try await finish(timed: true).words }
}
