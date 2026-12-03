import AVFoundation
import Foundation
import Observation
import Testing
import ShepherdProtocol
import ShepherdTestKit
import FluidAudio
@testable import ShepherdSpeech

// The review's findings against the shared driver, with a fake microphone and engine whose steps the test lets go one by
// one: no microphone, no model, no sleeps.

/// A draft the run reads and writes, observed as a composer's store is.
@MainActor @Observable
final class DraftBox {
    var text = ""
}

@MainActor
final class FakeMicrophone: DictationMicrophone {
    var allowed = true
    /// When set, the permission question waits until `answer`.
    var asks = false
    private var question: CheckedContinuation<Bool, Never>?
    private(set) var starts = 0
    private(set) var stops = 0
    private var deliver: (@Sendable (AVAudioPCMBuffer, TimeInterval) -> Void)?

    func requestPermission() async -> Bool {
        guard asks else { return allowed }
        return await withCheckedContinuation { question = $0 }
    }

    func answer(_ allowed: Bool) {
        question?.resume(returning: allowed)
        question = nil
    }

    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws {
        starts += 1
        self.deliver = deliver
    }

    func stop() {
        stops += 1
        deliver = nil
    }

    /// A buffer of audio, while recording.
    func emit(at time: TimeInterval) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160)!
        buffer.frameLength = 160
        deliver?(buffer, time)
    }
}

/// An engine whose `start` and `finish` wait for the test when gated.
final class GatedEngine: SpeechToTextEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var startGate: CheckedContinuation<Void, Never>?
    private var finishGate: CheckedContinuation<Void, Never>?
    private var _heard: (@Sendable (SpeechTranscript) -> Void)?
    private var _appended: [TimeInterval] = []
    private var _started = false, _cancelled = false, _finished = false
    let gatesStart: Bool
    let gatesFinish: Bool
    var final = ""

    init(gatesStart: Bool = false, gatesFinish: Bool = false) {
        self.gatesStart = gatesStart
        self.gatesFinish = gatesFinish
    }

    var appended: [TimeInterval] { lock.withLock { _appended } }
    var started: Bool { lock.withLock { _started } }
    var cancelled: Bool { lock.withLock { _cancelled } }
    var finished: Bool { lock.withLock { _finished } }
    var waitingToStart: Bool { lock.withLock { startGate != nil } }
    var waitingToFinish: Bool { lock.withLock { finishGate != nil } }

    func letStart() { lock.withLock { startGate }?.resume(); lock.withLock { startGate = nil } }
    func letFinish() { lock.withLock { finishGate }?.resume(); lock.withLock { finishGate = nil } }
    func say(_ transcript: SpeechTranscript) { lock.withLock { _heard }?(transcript) }

    func languages() async -> [SpeechLanguage] { [] }
    func modelState(for locale: Locale) async -> SpeechModelState { .installed }
    func downloadModel(for locale: Locale) async throws {}
    func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {
        lock.withLock { _heard = heard }
        if gatesStart { await withCheckedContinuation { c in lock.withLock { startGate = c } } }
        lock.withLock { _started = true }
    }
    func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) { lock.withLock { _appended.append(time) } }
    func finish(timed: Bool) async throws -> SpeechResult {
        if gatesFinish { await withCheckedContinuation { c in lock.withLock { finishGate = c } } }
        lock.withLock { _finished = true }
        return SpeechResult(text: final, words: [])
    }
    func cancel() async { lock.withLock { _cancelled = true } }
}

/// Yields until `condition` holds (no fixed sleeps).
@MainActor
func settle(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<5_000 where !condition() { await Task.yield() }
    #expect(condition(), "\(what)")
}

@Suite("Dictation driver")
@MainActor
struct DictationDriverTests {
    @MainActor final class Rig {
        let draft = DraftBox()
        let mic = FakeMicrophone()
        let engine: GatedEngine
        let driver: DictationDriver
        let preferences = DictationPreferences(store: ScratchDefaults())
        var sent = 0
        var composer: DictationComposer!

        init(engine: GatedEngine = GatedEngine(), sends: Bool = false) {
            self.engine = engine
            preferences.settings = DictationSettings(enabled: true, engine: .apple, whenStopped: sends ? .insertAndSend : .insert)
            driver = DictationDriver(preferences: preferences, parakeet: { ParakeetDownload(root: URL(fileURLWithPath: "/nonexistent"), state: .notDownloaded) })
            driver.makeEngine = { [engine] _ in engine }
            driver.makeMicrophone = { [mic] in mic }
            composer = DictationComposer(id: "thread", read: { [draft] in draft.text }, write: { [draft] in draft.text = $0 },
                                         selection: { nil }, send: { [weak self] in self?.sent += 1 })
        }
    }

    // 1. Cancelling while it starts stops the start.

    @Test func cancellingDuringThePermissionQuestionOpensNothing() async {
        let rig = Rig()
        rig.mic.asks = true
        #expect(rig.driver.begin(rig.composer, mode: .hold))
        await Task.yield()
        rig.driver.cancel()
        rig.mic.answer(true)
        for _ in 0..<200 { await Task.yield() }
        #expect(rig.mic.starts == 0)
        #expect(!rig.engine.started)
        #expect(rig.driver.listening == nil)
    }

    @Test func cancellingWhileTheModelLoadsCancelsTheEngineAndClosesTheMicrophone() async {
        let rig = Rig(engine: GatedEngine(gatesStart: true))
        rig.draft.text = "Keep"
        #expect(rig.driver.begin(rig.composer, mode: .hold))
        await settle("the engine to be starting") { rig.engine.waitingToStart }
        #expect(rig.mic.starts == 1)
        rig.driver.cancel()
        #expect(rig.mic.stops == 1)
        rig.engine.letStart()
        await settle("the engine to be cancelled") { rig.engine.cancelled }
        #expect(rig.engine.appended.isEmpty)
        #expect(rig.draft.text == "Keep")
    }

    // 6. Letting go before the model loads keeps the words.

    @Test func lettingGoBeforeStartupEndsFinishesWithWhatWasRecorded() async {
        let engine = GatedEngine(gatesStart: true)
        engine.final = "Ship it."
        let rig = Rig(engine: engine)
        #expect(rig.driver.begin(rig.composer, mode: .hold))
        await settle("the engine to be starting") { engine.waitingToStart }
        rig.mic.emit(at: 0)
        rig.mic.emit(at: 0.01)
        rig.driver.stop()
        // Recording stops at once.
        #expect(rig.mic.stops == 1)
        rig.mic.emit(at: 0.02)
        engine.letStart()
        await settle("the engine to finish") { engine.finished }
        #expect(engine.appended == [0, 0.01])
        await settle("the final words in the draft") { rig.draft.text == "Ship it." }
    }

    // 4. The person's edit ends the run and keeps their draft.

    @Test func anEditWhileListeningEndsItAndKeepsTheDraftAsLeft() async {
        let rig = Rig()
        #expect(rig.driver.begin(rig.composer, mode: .hold))
        await settle("the engine to start") { rig.engine.started }
        rig.engine.say(SpeechTranscript(settled: "Cap it at five", settling: "attempts"))
        await settle("the words in the draft") { rig.draft.text == "Cap it at five attempts" }
        rig.draft.text = "Cap it at five attempts, please"
        await settle("the run to end") { rig.driver.listening == nil }
        rig.engine.say(SpeechTranscript(settled: "Cap it at five attempts and log"))
        for _ in 0..<200 { await Task.yield() }
        #expect(rig.draft.text == "Cap it at five attempts, please")
        #expect(rig.sent == 0)
    }

    // 5. Insert and send sends only this run's draft.

    @Test func insertAndSendSkipsADraftEditedBeforeItWent() async {
        let rig = Rig(engine: GatedEngine(gatesFinish: true), sends: true)
        #expect(rig.driver.begin(rig.composer, mode: .hold))
        await settle("the engine to start") { rig.engine.started }
        rig.engine.say(SpeechTranscript(settled: "Ship it"))
        await settle("the words") { rig.draft.text == "Ship it" }
        rig.driver.stop()
        await settle("the engine to be finishing") { rig.engine.waitingToFinish }
        rig.draft.text = ""   // sent by hand, or cleared
        rig.engine.letFinish()
        await settle("the engine to finish") { rig.engine.finished }
        for _ in 0..<200 { await Task.yield() }
        #expect(rig.sent == 0)
        #expect(rig.draft.text.isEmpty)
    }

    @Test func insertAndSendSendsOnceWhenUntouched() async {
        let rig = Rig(sends: true)
        #expect(rig.driver.begin(rig.composer, mode: .hold))
        await settle("the engine to start") { rig.engine.started }
        rig.engine.say(SpeechTranscript(settled: "Ship it"))
        await settle("the words") { rig.draft.text == "Ship it" }
        rig.driver.stop()
        await settle("the send") { rig.sent == 1 }
    }

    // 3. What ends a run from outside keeps the words and sends nothing.

    @Test func turningTheExperimentOffOrLeavingInterruptsKeepingTheWords() async {
        let rig = Rig(sends: true)
        #expect(rig.driver.begin(rig.composer, mode: nil))
        await settle("the engine to start") { rig.engine.started }
        rig.engine.say(SpeechTranscript(settled: "Half a thought"))
        await settle("the words") { rig.draft.text == "Half a thought" }
        rig.preferences.settings.enabled = false
        await settle("the run to end") { rig.driver.listening == nil }
        await settle("the engine to finish") { rig.engine.finished }
        #expect(rig.mic.stops == 1)
        #expect(rig.draft.text == "Half a thought")
        #expect(rig.sent == 0)

        let again = Rig()
        #expect(again.driver.begin(again.composer, mode: nil))
        again.driver.leave("another composer")
        #expect(again.driver.listening == "thread")
        again.driver.leave("thread")
        #expect(again.driver.listening == nil)
    }

    // 11. Pressing before the model's state is read doesn't walk the folder twice; a cached state answers.

    @Test func theInstallStateIsCached() {
        let download = ParakeetDownload(root: URL(fileURLWithPath: "/nonexistent"), state: .installed(bytes: 1))
        #expect(download.known)
        #expect(download.isInstalled)
    }
}

@Suite("Dictation fixes")
struct DictationFixTests {
    // 7. A cancel that comes while the key is down keeps the gesture spoiled until every key is up.

    @Test func anEndedRunKeepsTheGestureSpoiledWhileTheKeyIsDown() {
        var gesture = DictationKeyGesture()
        _ = gesture.modifiers(held: true, others: false, at: 0)
        #expect(gesture.elapsed(at: 0.3) == .start(.hold))
        gesture.ended()
        #expect(gesture.phase == .spoiled)
        // Still held, with left ⌘ joining for screen capture: nothing starts.
        #expect(gesture.modifiers(held: true, others: true, at: 0.5) == .none)
        #expect(gesture.modifiers(held: true, others: false, at: 0.6) == .none)
        #expect(gesture.elapsed(at: 2) == .none)
        #expect(gesture.modifiers(held: false, others: false, at: 2.1) == .none)
        #expect(gesture.phase == .idle)

        var handsFree = DictationKeyGesture()
        handsFree.listeningHandsFree()
        handsFree.ended()
        #expect(handsFree.phase == .idle)
    }

    // 8. Cancel then Download again: the first download's end changes nothing.

    @Test @MainActor func aCancelledDownloadsEndDoesNotTouchTheNextOne() async throws {
        let gates = FetchGates()
        let root = try makeScratchDirectory("parakeet")
        let download = ParakeetDownload(root: root, fetch: { _ in try await gates.wait() }, pace: .seconds(3600))
        await settle("the first disk read") { download.known }
        download.download()
        await settle("the first fetch") { gates.count == 1 }
        download.cancel()
        #expect(download.state == .notDownloaded)
        download.download()
        await settle("the second fetch") { gates.count == 2 }
        gates.open(0, failing: true)
        for _ in 0..<200 { await Task.yield() }
        #expect(download.downloading)
        gates.open(1, failing: false)
        await settle("the second download to land") { download.installed }
    }

    // 9. FluidAudio writes nothing a person said or listed.

    @Test func fluidAudiosLogsAreQuietBeforeAnyUse() {
        _ = ParakeetEngine(root: URL(fileURLWithPath: "/nonexistent"))
        #expect(AppLogger.minimumLevel == .fault)
        #expect(!AppLogger.mirrorsToConsole)
    }

    // 11. Names from the thread read only the newest messages, each cut short.

    @Test func threadNamesReadABoundedTail() {
        let long = String(repeating: "x", count: DictationThreadNames.textLimit * 3)
        let messages: [(arguments: String?, prose: [String])] = (0..<1_000).map { index in
            index == 0 ? (nil, ["Newest `RetryPolicy` \(long)"]) : (#"{"path":"Sources/Old\#(index).swift"}"#, [])
        }
        let input = DictationThreadNames.bounded(newestFirst: messages)
        #expect(input.toolArguments.count == DictationThreadNames.messageLimit - 1)
        #expect(input.prose.allSatisfy { $0.count <= DictationThreadNames.textLimit })
        #expect(input.toolArguments.first == #"{"path":"Sources/Old199.swift"}"#)
        #expect(input.words.contains("RetryPolicy"))
        #expect(!input.words.contains("Old500"))
    }

    // The shared vocabulary on this device.

    @Test @MainActor func anEditGoesToEachHostOnceAndHostsAreTheTruthAfter() async {
        let preferences = DictationPreferences(store: ScratchDefaults())
        var requests: [RemoteDictationRequest] = []
        var hostWords = ["Old"]
        let call: (RemoteDictationRequest) async throws -> DictationVocabulary = { request in
            requests.append(request)
            if case .setWords(let words) = request { hostWords = words }
            return DictationVocabulary(words: hostWords, revision: requests.count)
        }
        await preferences.syncVocabulary(host: "studio", call: call)
        #expect(requests == [.fetch])
        #expect(preferences.settings.vocabulary == ["Old"])

        preferences.editVocabulary(["Shepherd", "shepherd", "pi"])
        #expect(preferences.settings.vocabulary == ["Shepherd", "pi"])
        await preferences.syncVocabulary(host: "studio", call: call)
        #expect(requests.last == .setWords(["Shepherd", "pi"]))
        // Another client changes it on the host: this device follows.
        hostWords = ["Shepherd", "pi", "Sentry"]
        await preferences.syncVocabulary(host: "studio", call: call)
        #expect(requests.last == .fetch)
        #expect(preferences.settings.vocabulary == ["Shepherd", "pi", "Sentry"])
        #expect(preferences.settings.vocabulary(forHost: "studio") == ["Shepherd", "pi", "Sentry"])

        // Offline: nothing changes; the last list stays.
        await preferences.syncVocabulary(host: "studio") { _ in throw CancellationError() }
        #expect(preferences.settings.vocabulary(forHost: "studio") == ["Shepherd", "pi", "Sentry"])
        #expect(preferences.settings.vocabulary(forHost: "unknown") == ["Shepherd", "pi", "Sentry"])
    }
}

/// Fetches that wait until the test opens them, in order.
final class FetchGates: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [CheckedContinuation<Bool, Never>?] = []
    var count: Int { lock.withLock { gates.count } }

    func wait() async throws {
        let fails = await withCheckedContinuation { c in lock.withLock { gates.append(c) } }
        if fails { throw CancellationError() }
    }

    func open(_ index: Int, failing: Bool) {
        let gate = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { gates[index] = nil }
            return gates[index]
        }
        gate?.resume(returning: failing)
    }
}
