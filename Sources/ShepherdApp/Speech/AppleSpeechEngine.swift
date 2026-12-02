import AVFoundation
import Foundation
import Speech

/// Speech to text with Apple's `SpeechAnalyzer` and `SpeechTranscriber` (macOS 26), on this Mac.
/// Audio is converted to the analyzer's format and fed with its start time, so the words come back
/// on the caller's clock. The model for a language is an asset (`AssetInventory`) that may need
/// downloading first.
final class AppleSpeechEngine: SpeechToTextEngine, @unchecked Sendable {
    /// Everything below is guarded by `lock`: `append` comes from the recorder's queue.
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var analyzer: SpeechAnalyzer?
    private var collector: Task<[SpeechWord], Error>?

    private static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
    }

    func languages() async -> [SpeechLanguage] {
        await SpeechTranscriber.supportedLocales.map { SpeechLanguage($0) }.sorted { $0.name < $1.name }
    }

    func modelState(for locale: Locale) async -> SpeechModelState {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return .unsupported }
        switch await AssetInventory.status(forModules: [Self.transcriber(supported)]) {
        case .installed: return .installed
        case .downloading: return .downloading
        case .supported: return .downloadable
        default: return .unsupported
        }
    }

    func downloadModel(for locale: Locale) async throws {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechToTextError.unsupportedLanguage(SpeechLanguage(locale).name)
        }
        try await AssetInventory.assetInstallationRequest(supporting: [Self.transcriber(supported)])?.downloadAndInstall()
    }

    func start(locale: Locale, heard: @escaping @Sendable (String) -> Void) async throws {
        let name = SpeechLanguage(locale).name
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechToTextError.unsupportedLanguage(name)
        }
        let state = await modelState(for: supported)
        guard state == .installed else {
            // Not on this Mac: ask for it now, so the next capture has words.
            if state == .downloadable { Task.detached(priority: .utility) { try? await self.downloadModel(for: supported) } }
            throw SpeechToTextError.modelMissing(state, name)
        }
        let transcriber = Self.transcriber(supported)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechToTextError.noAudioFormat
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: format)
        let collector = Task<[SpeechWord], Error> {
            var words: [SpeechWord] = []
            for try await result in transcriber.results {
                heard(String(result.text.characters))
                if result.isFinal { words += Self.words(result.text) }
            }
            return words
        }
        lock.withLock {
            self.format = format
            self.continuation = continuation
            self.analyzer = analyzer
            self.collector = collector
        }
        try await analyzer.start(inputSequence: stream)
    }

    func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {
        lock.withLock {
            guard let continuation, let format, let converted = convert(buffer, to: format) else { return }
            continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: CMTime(seconds: time, preferredTimescale: 48_000)))
        }
    }

    func finish() async throws -> [SpeechWord] {
        let (continuation, analyzer, collector) = lock.withLock { (self.continuation, self.analyzer, self.collector) }
        guard let analyzer, let collector else { throw SpeechToTextError.notStarted }
        continuation?.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await collector.value
    }

    func cancel() async {
        let (continuation, analyzer, collector) = lock.withLock { (self.continuation, self.analyzer, self.collector) }
        continuation?.finish()
        await analyzer?.cancelAndFinishNow()
        collector?.cancel()
    }

    /// Each run with a time is a word.
    static func words(_ text: AttributedString) -> [SpeechWord] {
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
