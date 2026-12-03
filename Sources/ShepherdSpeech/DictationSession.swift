import AVFoundation
import Foundation
import Observation

/// The microphone's last levels, newest last, for the composer's waveform. Its own object, so a level arriving redraws
/// the waveform alone and nothing else in the composer.
@MainActor @Observable
public final class DictationMeter {
    /// Bars the waveform draws.
    public static let bars = 36
    public private(set) var levels: [Float]

    public init(levels: [Float]? = nil) {
        self.levels = levels ?? Array(repeating: 0, count: Self.bars)
    }

    func push(_ level: Float) {
        levels.removeFirst()
        levels.append(level)
    }

    /// 0…1 from a buffer's loudness: −50 dB and quieter is 0, −10 dB and louder is 1.
    nonisolated static func level(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let frames = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<frames { sum += data[0][index] * data[0][index] }
        let rms = (sum / Float(frames)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 50) / 40))
    }
}

/// Where a session's audio comes from: the device's microphone, or a test's.
@MainActor
public protocol DictationMicrophone: AnyObject {
    /// Asks for the microphone the first time; false when it isn't allowed.
    func requestPermission() async -> Bool
    /// Starts delivering buffers, each with its first sample's time in seconds, on any thread.
    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws
    /// Stops at once; no buffer comes after it returns.
    func stop()
}

/// The device's microphone through `AVAudioEngine`.
@MainActor
public final class SystemMicrophone: DictationMicrophone {
    private let audio = AVAudioEngine()
    private var running = false

    public init() {}

    public func requestPermission() async -> Bool { await AVAudioApplication.requestRecordPermission() }

    public func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: [])
        try session.setActive(true)
        #endif
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationSession.Problem.engine("No microphone is available.") }
        let rate = format.sampleRate
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, when in
            deliver(buffer, Double(when.sampleTime) / rate)
        }
        audio.prepare()
        try audio.start()
        running = true
    }

    public func stop() {
        guard running else { return }
        running = false
        audio.inputNode.removeTap(onBus: 0)
        audio.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// One stretch of listening: the microphone into an engine, what it has heard so far, the level and how long. It goes
/// `idle → starting → listening → finishing → ended` (or straight to `ended` when cancelled), and never back:
/// - Starting asks for the microphone the first time and loads the engine. Audio heard meanwhile is kept and given to
///   the engine once it is ready, so the first words are never lost.
/// - Cancelled during starting, nothing more opens: a microphone opened or an engine started after the cancel is closed
///   at once.
/// - Finished during starting (the key let go before the model loaded), the microphone stops at once and the engine still
///   hears what was recorded, then finishes.
@MainActor @Observable
public final class DictationSession {
    public enum Problem: Error, Equatable {
        /// The person hasn't allowed the microphone.
        case microphoneDenied
        /// The engine couldn't start: why.
        case engine(String)
        /// The chosen engine's model for the language isn't on this device: Settings offers it.
        case modelMissing

        public var message: String {
            switch self {
            #if os(macOS)
            case .microphoneDenied: "Shepherd can't use the microphone. Allow it in System Settings ▸ Privacy & Security ▸ Microphone."
            #else
            case .microphoneDenied: "Shepherd can't use the microphone. Allow it in Settings ▸ Privacy & Security ▸ Microphone."
            #endif
            case .engine(let reason): reason
            case .modelMissing: "The speech model isn't on this device yet. Download it in Settings › Experiments › Dictation."
            }
        }
    }

    public enum Phase: Equatable, Sendable { case idle, starting, listening, finishing, ended }

    public private(set) var phase: Phase = .idle
    public private(set) var transcript = SpeechTranscript() {
        didSet { if transcript != oldValue { heard?(transcript) } }
    }
    /// Called on the main actor each time what it heard changes, until the session ends.
    @ObservationIgnored public var heard: ((SpeechTranscript) -> Void)?
    public let startedAt: Date
    public let meter = DictationMeter()

    @ObservationIgnored private let engine: any SpeechToTextEngine
    @ObservationIgnored private let microphone: any DictationMicrophone
    @ObservationIgnored private let relay = AudioRelay()
    @ObservationIgnored private var recording = false
    /// Whether the engine took its `start`; only a started engine is finished or cancelled.
    @ObservationIgnored private var engineStarted = false
    /// A finish that came while starting waits here for the start to settle.
    @ObservationIgnored private var settled: [CheckedContinuation<Void, Never>] = []

    public init(engine: any SpeechToTextEngine, microphone: (any DictationMicrophone)? = nil, startedAt: Date = Date()) {
        self.engine = engine
        self.microphone = microphone ?? SystemMicrophone()
        self.startedAt = startedAt
    }

    /// Opens the microphone and starts the engine in `locale` (nil: its own choice) with the words `vocabulary` gives, which
    /// it may work out meanwhile (the microphone is already recording). Throws `Problem`, or `CancellationError` when the
    /// session was cancelled while it started.
    public func start(locale: Locale?, vocabulary: @escaping @Sendable () async -> [String]) async throws {
        guard phase == .idle else { throw CancellationError() }
        phase = .starting
        defer { settle() }
        guard await microphone.requestPermission() else {
            if phase == .starting { phase = .ended }
            throw Problem.microphoneDenied
        }
        // Let go or cancelled while asked: nothing was recorded, and nothing opens now.
        guard phase == .starting else { throw CancellationError() }
        let relay = relay
        relay.level = { [weak self] level in Task { @MainActor in self?.meter.push(level) } }
        do {
            try microphone.start { buffer, time in relay.heard(buffer, at: time) }
            recording = true
        } catch {
            phase = .ended
            throw (error as? Problem) ?? Problem.engine(error.localizedDescription)
        }
        let words = await vocabulary()
        guard phase != .ended else { throw CancellationError() }
        do {
            let engine = engine
            try await engine.start(locale: locale, vocabulary: words) { [weak self] heard in
                Task { @MainActor in
                    guard let self, self.phase == .listening || self.phase == .starting else { return }
                    self.transcript = heard
                }
            }
            engineStarted = true
        } catch {
            stopRecording()
            relay.detach()
            if phase == .ended { throw CancellationError() }
            phase = .ended
            if case SpeechToTextError.modelMissing = error { throw Problem.modelMissing }
            throw Problem.engine((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        guard phase != .ended else {
            // Cancelled while the engine loaded: it never hears anything.
            let engine = engine
            await engine.cancel()
            throw CancellationError()
        }
        // What was recorded so far reaches the engine before anything newer.
        relay.attach(engine)
        if phase == .starting { phase = .listening }
    }

    private func settle() {
        let waiting = settled
        settled = []
        for continuation in waiting { continuation.resume() }
    }

    /// Stops recording at once and answers the engine's own final words once it has heard everything recorded (nil when
    /// it had none, or never started).
    public func finish() async -> String? {
        switch phase {
        case .idle, .ended, .finishing: phase = .ended; stopRecording(); return nil
        case .listening: phase = .finishing
        case .starting:
            phase = .finishing
            stopRecording()
            await withCheckedContinuation { settled.append($0) }
        }
        stopRecording()
        guard engineStarted else { phase = .ended; return nil }
        let engine = engine
        let result = try? await engine.finish(timed: false)
        phase = .ended
        let text = result?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// Stops listening and drops what was heard. A start still under way closes what it opens.
    public func cancel() {
        guard phase != .ended else { return }
        phase = .ended
        stopRecording()
        relay.detach()
        if engineStarted {
            let engine = engine
            Task { await engine.cancel() }
        }
    }

    /// Stops the microphone at once (letting go of the key); `finish` then waits for the engine.
    public func stopRecording() {
        guard recording else { return }
        recording = false
        microphone.stop()
    }
}

/// Carries the microphone's buffers from its own thread to the engine, holding them until the engine is ready.
private final class AudioRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: (any SpeechToTextEngine)?
    private var held: [(AVAudioPCMBuffer, TimeInterval)] = []
    private var lastLevel = Date.distantPast
    var level: ((Float) -> Void)?

    func heard(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {
        let now = Date()
        let report: Float? = lock.withLock {
            guard now.timeIntervalSince(lastLevel) >= 1.0 / 16 else { return nil }
            lastLevel = now
            return DictationMeter.level(buffer)
        }
        if let report { level?(report) }
        // Under the lock, so the held buffers reach the engine before any that came after them.
        lock.withLock {
            if let engine {
                engine.append(buffer, at: time)
            } else if let copy = Self.copy(buffer) {
                // The microphone reuses its buffers: keep a copy.
                held.append((copy, time))
            }
        }
    }

    func attach(_ engine: any SpeechToTextEngine) {
        lock.withLock {
            for (buffer, time) in held { engine.append(buffer, at: time) }
            held = []
            self.engine = engine
        }
    }

    func detach() { lock.withLock { engine = nil; held = [] } }

    static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let from = buffer.floatChannelData, let to = copy.floatChannelData else { return nil }
        copy.frameLength = buffer.frameLength
        for channel in 0..<Int(buffer.format.channelCount) { to[channel].update(from: from[channel], count: Int(buffer.frameLength)) }
        return copy
    }
}

/// The engine a setting names, for one session.
public enum DictationEngines {
    public static func engine(for choice: DictationEngineChoice, timedWords: Bool = false) -> any SpeechToTextEngine {
        switch choice {
        case .parakeet: ParakeetEngine(timedWords: timedWords)
        case .apple: AppleSpeechEngine()
        }
    }
}
