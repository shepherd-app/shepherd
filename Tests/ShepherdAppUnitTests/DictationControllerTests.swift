import AppKit
import AVFoundation
import Foundation
import Testing
import ShepherdTestKit
import ShepherdSpeech
@testable import ShepherdApp

/// The Mac's dictation around the shared driver: the hold-to-talk key in Keyboard, pressing it before Parakeet is on this
/// Mac opening Settings ▸ Experiments ▸ Dictation instead of listening, and the app going to the back interrupting a run.
@Suite("Dictation on the Mac")
@MainActor
struct DictationControllerTests {
    @MainActor final class Microphone: DictationMicrophone {
        private(set) var stops = 0
        func requestPermission() async -> Bool { true }
        func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws {}
        func stop() { stops += 1 }
    }

    final class Engine: SpeechToTextEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var heard: (@Sendable (SpeechTranscript) -> Void)?
        var started: Bool { lock.withLock { heard != nil } }
        func say(_ words: String) { lock.withLock { heard }?(SpeechTranscript(settled: words)) }
        func languages() async -> [SpeechLanguage] { [] }
        func modelState(for locale: Locale) async -> SpeechModelState { .installed }
        func downloadModel(for locale: Locale) async throws {}
        func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {
            lock.withLock { self.heard = heard }
        }
        func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {}
        func finish(timed: Bool) async throws -> SpeechResult { SpeechResult(text: "", words: []) }
        func cancel() async {}
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<5_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    @Test func theHoldKeyIsRightCommandAndOnlyHoldKeysTakeIt() {
        let keys = KeybindingsStore(store: ScratchDefaults())
        #expect(keys.display(.dictate) == "right ⌘")
        #expect(keys.chord(for: .dictate).holdKey == .rightCommand)
        #expect(keys.validate(KeyChord(key: "d", command: true, shift: true), for: .dictate) == .reservedChord)
        #expect(keys.validate(KeyChord(holdKey: .rightOption), for: .newAgent) == .reservedChord)
        #expect(keys.assign(KeyChord(holdKey: .rightOption), to: .dictate) == nil)
        #expect(keys.display(.dictate) == "right ⌥")
        #expect(!keys.customGhosttyUnbinds.contains { $0.contains("right") })
        #expect(keys.reset(.dictate) == nil)
        #expect(keys.isDefault(.dictate))
    }

    @Test func pressingBeforeParakeetIsDownloadedOpensSettingsAndNeverListens() throws {
        let preferences = DictationPreferences(store: ScratchDefaults())
        let parakeet = ParakeetDownload(root: try makeScratchDirectory("parakeet"), state: .notDownloaded)
        let controller = DictationController(driver: DictationDriver(preferences: preferences, parakeet: { parakeet }))
        var opened = 0
        controller.openSettings = { opened += 1 }
        let target = DictationTarget()
        target.draft = { "Keep this" }
        var written: [String] = []
        target.setDraft = { written.append($0) }

        // Off: nothing at all.
        #expect(!controller.driver.begin(target.composer, mode: .hold))
        #expect(opened == 0)

        preferences.settings.enabled = true
        #expect(!controller.driver.begin(target.composer, mode: .hold))
        #expect(opened == 1)
        #expect(controller.live(for: target) == nil)
        #expect(written.isEmpty)
        // The mic does the same.
        controller.toggle(target)
        #expect(opened == 2)
        #expect(controller.live(for: target) == nil)
    }

    @Test func theAppGoingToTheBackInterruptsKeepingTheWords() async throws {
        let preferences = DictationPreferences(store: ScratchDefaults())
        preferences.settings = DictationSettings(enabled: true, engine: .apple, whenStopped: .insertAndSend)
        let driver = DictationDriver(preferences: preferences, parakeet: { ParakeetDownload(root: URL(fileURLWithPath: "/none"), state: .notDownloaded) })
        let microphone = Microphone(), engine = Engine()
        driver.makeEngine = { _ in engine }
        driver.makeMicrophone = { microphone }
        driver.watchesDrafts = false
        let controller = DictationController(driver: driver)
        let center = NotificationCenter()
        controller.observeInterruptions(center: center)
        let target = DictationTarget()
        var draft = ""
        var sent = 0
        target.draft = { draft }
        target.setDraft = { draft = $0 }
        target.send = { sent += 1 }

        #expect(controller.driver.begin(target.composer, mode: nil))
        await settle { engine.started }
        engine.say("Cap it at five")
        await settle { draft == "Cap it at five" }
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        await settle { controller.live(for: target) == nil }
        await settle { microphone.stops == 1 }
        for _ in 0..<200 { await Task.yield() }
        #expect(draft == "Cap it at five")
        #expect(sent == 0)
    }

    @Test func aComposerBehindTheFrontPageNeverTakesTheKey() {
        let controller = DictationController(driver: DictationDriver(preferences: DictationPreferences(store: ScratchDefaults())))
        let thread = DictationTarget(), newThread = DictationTarget(kind: .newThread)
        for target in [thread, newThread] {
            target.active = true
            target.inKeyWindow = { true }
            controller.register(target)
        }
        newThread.lastActive = Date()
        // New thread is behind the thread (kept mounted, still "active"): the thread takes the key.
        var showsNewThread = false
        controller.showsNewThread = { showsNewThread }
        #expect(controller.keyTarget === thread)
        #expect(!controller.isAvailable(newThread))
        // New thread in front: the thread's composer behind it is not a target.
        showsNewThread = true
        #expect(controller.keyTarget === newThread)
        #expect(!controller.isAvailable(thread))
        // Not the key window: nothing.
        newThread.inKeyWindow = { false }
        #expect(controller.keyTarget == nil)
    }
}
