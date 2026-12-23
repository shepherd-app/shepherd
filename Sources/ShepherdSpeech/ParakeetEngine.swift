import AVFoundation
import Foundation
import FluidAudio

/// Speech to text with Parakeet v3 (FluidAudio), on this device. It hears which of its 25 European languages is
/// spoken; a chosen language narrows its script. Live words come from FluidAudio's sliding window (what it has
/// confirmed, then what it may still change). A vocabulary is boosted through the CTC keyword spotter. A session that
/// asks for timed words (a screen capture's) is transcribed again whole when it finishes, which also times each word.
public final class ParakeetEngine: SpeechToTextEngine, @unchecked Sendable {
    /// The languages Parakeet v3 transcribes.
    public static let languageCodes = ["bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv",
                                       "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk"]

    private let root: URL
    /// Guarded by `lock`: `append` comes from the recorder's queue.
    private let lock = NSLock()
    private var manager: SlidingWindowAsrManager?
    /// Audio for the manager, in the order it came.
    private var feed: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var feeder: Task<Void, Never>?
    private var updates: Task<Void, Never>?
    private var language: Language?
    /// The whole session at 16 kHz, kept only for timed words.
    private var timedSamples: [Float]?
    private var firstSampleTime: TimeInterval?
    private let converter = AudioConverter()

    /// `timedWords`: keep the session's audio, so `finish(timed: true)` can time each word.
    public init(root: URL = ParakeetModel.directory(), timedWords: Bool = false) {
        _ = ParakeetModel.quietLogs
        self.root = root
        timedSamples = timedWords ? [] : nil
    }

    public func languages() async -> [SpeechLanguage] {
        Self.languageCodes.map { SpeechLanguage(Locale(identifier: $0)) }.sorted { $0.name < $1.name }
    }

    public func modelState(for locale: Locale) async -> SpeechModelState {
        guard Self.language(for: locale) != nil || locale.language.languageCode == nil else { return .unsupported }
        return ParakeetModel.isInstalled(in: root) ? .installed : .downloadable
    }

    public func downloadModel(for locale: Locale) async throws {
        try await ParakeetModel.download(into: root)
    }

    /// Lets the loaded models go (the app went to the background); the next session loads them again.
    public static func unloadModels() async { await ParakeetRuntime.shared.unload() }

    /// Whether Parakeet transcribes `locale`'s language.
    public static func supports(_ locale: Locale) -> Bool { language(for: locale) != nil }

    /// The script hint for `locale`, when it is one Parakeet knows.
    static func language(for locale: Locale) -> Language? {
        guard let code = locale.language.languageCode?.identifier, languageCodes.contains(code) else { return nil }
        return Language(rawValue: code)
    }

    public func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {
        guard ParakeetModel.isInstalled(in: root) else {
            throw SpeechToTextError.modelMissing(.downloadable, "Parakeet")
        }
        let language = locale.flatMap(Self.language(for:))
        if let locale, language == nil { throw SpeechToTextError.unsupportedLanguage(SpeechLanguage(locale).name) }
        let models = try await ParakeetRuntime.shared.models(in: root)
        let manager = SlidingWindowAsrManager(config: SlidingWindowAsrConfig.streaming.applying(language: language))
        try await manager.loadModels(models.speech)
        let terms = vocabulary.filter { $0.count >= 3 }
        if !terms.isEmpty, let ctc = models.vocabulary {
            // A vocabulary the spotter can't take costs the boost, never the session.
            try? await manager.configureVocabularyBoosting(
                vocabulary: CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) }), ctcModels: ctc)
        }
        let stream = await manager.transcriptionUpdates
        try await manager.startStreaming(source: .microphone)
        let updates = Task {
            for await update in stream {
                heard(SpeechTranscript(settled: update.confirmedTranscript, settling: update.volatileTranscript))
            }
        }
        let (audio, feed) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        let feeder = Task {
            for await buffer in audio { await manager.streamAudio(buffer) }
        }
        lock.withLock {
            self.manager = manager
            self.feed = feed
            self.feeder = feeder
            self.updates = updates
            self.language = language
        }
    }

    public func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {
        // The recorder reuses its buffers: the manager gets its own copy.
        guard let copy = buffer.ownedCopy() else { return }
        lock.withLock {
            if firstSampleTime == nil { firstSampleTime = time }
            if timedSamples != nil, let samples = try? converter.resampleBuffer(copy) { timedSamples?.append(contentsOf: samples) }
            _ = feed?.yield(copy)
        }
    }

    public func finish(timed: Bool) async throws -> SpeechResult {
        let (manager, feed, feeder, updates, samples, offset, language) = lock.withLock {
            (self.manager, self.feed, self.feeder, self.updates, self.timedSamples, self.firstSampleTime ?? 0, self.language)
        }
        guard let manager else { throw SpeechToTextError.notStarted }
        feed?.finish()
        await feeder?.value
        let text = try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        updates?.cancel()
        guard timed, let samples, !samples.isEmpty else { return SpeechResult(text: text, words: []) }
        let models = try await ParakeetRuntime.shared.models(in: root)
        let whole = AsrManager(config: .default)
        try await whole.loadModels(models.speech)
        var state = TdtDecoderState.make(decoderLayers: await whole.decoderLayerCount)
        let result = try await whole.transcribe(samples, decoderState: &state, language: language)
        return SpeechResult(text: result.text, words: Self.words(result.tokenTimings ?? [], offset: offset))
    }

    public func cancel() async {
        let (manager, feed, feeder, updates) = lock.withLock { (self.manager, self.feed, self.feeder, self.updates) }
        feed?.finish()
        feeder?.cancel()
        updates?.cancel()
        await manager?.cancel()
    }

    /// Tokens into words: a token that starts with SentencePiece's "▁" (or a space) begins one.
    static func words(_ tokens: [TokenTiming], offset: TimeInterval) -> [SpeechWord] {
        var words: [SpeechWord] = []
        for token in tokens {
            let piece = token.token
            let starts = piece.hasPrefix("▁") || piece.hasPrefix(" ")
            let text = piece.trimmingCharacters(in: CharacterSet(charactersIn: "▁ "))
            if starts || words.isEmpty {
                guard !text.isEmpty else { continue }
                words.append(SpeechWord(text: text, start: offset + token.startTime, end: offset + token.endTime))
            } else {
                words[words.count - 1].text += text
                words[words.count - 1].end = offset + token.endTime
            }
        }
        return words
    }
}

extension AVAudioPCMBuffer {
    /// Its own samples, for a buffer whose producer reuses it.
    func ownedCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let channels = Int(format.channelCount), frames = Int(frameLength)
        if let from = floatChannelData, let to = copy.floatChannelData {
            for channel in 0..<channels { to[channel].update(from: from[channel], count: frames) }
        } else if let from = int16ChannelData, let to = copy.int16ChannelData {
            for channel in 0..<channels { to[channel].update(from: from[channel], count: frames) }
        } else {
            return nil
        }
        return copy
    }
}
