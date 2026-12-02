import AVFoundation
import Foundation

// Speech to text on this Mac, behind one small protocol so any part of Shepherd can use it and an
// engine can be swapped (Apple's `SpeechAnalyzer` today; Parakeet or WhisperKit later). Audio is
// pushed in with its time; words come back with theirs. Nothing leaves the Mac.

/// One recognized word and when it was said, in the session's own seconds.
struct SpeechWord: Codable, Equatable, Sendable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

/// Where an engine's model for a language stands.
enum SpeechModelState: Equatable, Sendable {
    /// On this Mac: transcription works now.
    case installed
    /// Supported, not downloaded yet.
    case downloadable
    case downloading
    /// This engine can't transcribe the language.
    case unsupported

    /// What Settings says next to the language.
    var note: String? {
        switch self {
        case .installed: nil
        case .downloadable: "Its speech model isn't on this Mac yet. Download gets it from Apple"
        case .downloading: "Downloading its speech model. Captures have no words until it's done"
        case .unsupported: "This Mac can't transcribe this language"
        }
    }
}

enum SpeechToTextError: LocalizedError, Equatable {
    case unsupportedLanguage(String)
    case modelMissing(SpeechModelState, String)
    case noAudioFormat
    case notStarted

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let name): "Speech recognition on this Mac doesn't support \(name)."
        case .modelMissing(.downloading, let name): "The speech model for \(name) is still downloading, so this capture has no words."
        case .modelMissing(_, let name): "The speech model for \(name) isn't on this Mac yet, so this capture has no words. It is downloading now."
        case .noAudioFormat: "Speech recognition couldn't take this microphone's audio."
        case .notStarted: "Speech recognition didn't start."
        }
    }
}

/// A language the engines know, and what it is called.
struct SpeechLanguage: Equatable, Hashable, Sendable, Identifiable {
    var identifier: String
    var name: String
    var id: String { identifier }

    init(_ locale: Locale, in display: Locale = .current) {
        identifier = locale.identifier(.bcp47)
        name = display.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}

/// What a speech-to-text engine does. One instance is one session: `start`, `append` from any
/// thread while audio comes in, then `finish` (or `cancel`).
protocol SpeechToTextEngine: AnyObject, Sendable {
    /// The languages it can transcribe.
    func languages() async -> [SpeechLanguage]
    /// Whether its model for `locale` is ready, and how to get it.
    func modelState(for locale: Locale) async -> SpeechModelState
    /// Downloads the model for `locale` when it isn't on this Mac.
    func downloadModel(for locale: Locale) async throws
    /// Begins listening; `heard` gets the latest words as they are recognized, on any thread.
    func start(locale: Locale, heard: @escaping @Sendable (String) -> Void) async throws
    /// Audio from any thread, its first sample `at` seconds on the session's clock.
    func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval)
    /// Stops listening and returns every word with its time.
    func finish() async throws -> [SpeechWord]
    func cancel() async
}

/// The engine Shepherd uses now.
enum SpeechToText {
    static func engine() -> any SpeechToTextEngine { AppleSpeechEngine() }
}
