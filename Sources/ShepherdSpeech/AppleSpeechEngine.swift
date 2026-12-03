import AVFoundation
import Foundation
import Speech

/// Speech to text with Apple's `SpeechAnalyzer` and `SpeechTranscriber`, on this device. Audio is converted to the
/// analyzer's format and fed with its start time, so the words come back on the caller's clock. The model for a
/// language is an asset (`AssetInventory`) that may need downloading first. A vocabulary reaches it as the analysis
/// context's contextual strings.
public final class AppleSpeechEngine: SpeechToTextEngine, @unchecked Sendable {
    /// Everything below is guarded by `lock`: `append` comes from the recorder's queue.
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var analyzer: SpeechAnalyzer?
    private var collector: Task<SpeechResult, Error>?

    /// Whether a session whose model isn't on this device asks Apple for it in the background (a screen capture does, so
    /// the next capture has words). Dictation never downloads from the composer: Settings does.
    private let downloadsMissingModel: Bool

    public init(downloadsMissingModel: Bool = false) {
        self.downloadsMissingModel = downloadsMissingModel
    }

    private static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
    }

    public func languages() async -> [SpeechLanguage] {
        await SpeechTranscriber.supportedLocales.map { SpeechLanguage($0) }.sorted { $0.name < $1.name }
    }

    public func modelState(for locale: Locale) async -> SpeechModelState {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return .unsupported }
        switch await AssetInventory.status(forModules: [Self.transcriber(supported)]) {
        case .installed: return .installed
        case .downloading: return .downloading
        case .supported: return .downloadable
        default: return .unsupported
        }
    }

    public func downloadModel(for locale: Locale) async throws {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechToTextError.unsupportedLanguage(SpeechLanguage(locale).name)
        }
        try await AssetInventory.assetInstallationRequest(supporting: [Self.transcriber(supported)])?.downloadAndInstall()
    }

    public func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {
        let locale = locale ?? .current
        let name = SpeechLanguage(locale).name
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechToTextError.unsupportedLanguage(name)
        }
        let state = await modelState(for: supported)
        guard state == .installed else {
            // Not on this device: ask for it now, so the next session has words.
            if state == .downloadable, downloadsMissingModel {
                Task.detached(priority: .utility) { try? await self.downloadModel(for: supported) }
            }
            throw SpeechToTextError.modelMissing(state, name)
        }
        let transcriber = Self.transcriber(supported)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechToTextError.noAudioFormat
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: format)
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(context)
        }
        let collector = Task<SpeechResult, Error> {
            var words: [SpeechWord] = []
            var settled = ""
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    settled = SpeechTranscript.join(settled, text)
                    words += Self.words(result.text)
                    heard(SpeechTranscript(settled: settled))
                } else {
                    heard(SpeechTranscript(settled: settled, settling: text))
                }
            }
            return SpeechResult(text: settled, words: words)
        }
        lock.withLock {
            self.format = format
            self.continuation = continuation
            self.analyzer = analyzer
            self.collector = collector
        }
        try await analyzer.start(inputSequence: stream)
    }

    public func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {
        lock.withLock {
            guard let continuation, let format, let converted = convert(buffer, to: format) else { return }
            continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: CMTime(seconds: time, preferredTimescale: 48_000)))
        }
    }

    public func finish(timed: Bool) async throws -> SpeechResult {
        let (continuation, analyzer, collector) = lock.withLock { (self.continuation, self.analyzer, self.collector) }
        guard let analyzer, let collector else { throw SpeechToTextError.notStarted }
        continuation?.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await collector.value
    }

    public func cancel() async {
        let (continuation, analyzer, collector) = lock.withLock { (self.continuation, self.analyzer, self.collector) }
        continuation?.finish()
        await analyzer?.cancelAndFinishNow()
        collector?.cancel()
    }

    /// Each run with a time is a word.
    public static func words(_ text: AttributedString) -> [SpeechWord] {
        text.runs.compactMap { run -> SpeechWord? in
            guard let range = run.audioTimeRange else { return nil }
            let word = String(text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { return nil }
            return SpeechWord(text: word, start: range.start.seconds, end: range.end.seconds)
        }
    }

    /// `buffer` in the analyzer's format (called under `lock`).
    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        return status == .error ? nil : output
    }
}
