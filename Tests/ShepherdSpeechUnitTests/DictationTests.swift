import AVFoundation
import Foundation
import Testing
import ShepherdTestKit
import FluidAudio
@testable import ShepherdSpeech

/// Dictation's rules: the hold-to-talk key, the heard words at the caret (settling ones apart) and Esc putting the draft
/// back, what pressing it does before the model is there, and its settings on disk.
@Suite("Dictation")
struct DictationTests {
    // MARK: The key

    /// Presses the hold key alone at `time`.
    private static func down(_ gesture: inout DictationKeyGesture, at time: TimeInterval, others: Bool = false) -> DictationKeyGesture.Action {
        gesture.modifiers(held: true, others: others, at: time)
    }

    private static func up(_ gesture: inout DictationKeyGesture, at time: TimeInterval) -> DictationKeyGesture.Action {
        gesture.modifiers(held: false, others: false, at: time)
    }

    @Test func holdingTheKeyAloneListensUntilItIsLetGo() {
        var gesture = DictationKeyGesture()
        #expect(Self.down(&gesture, at: 10) == .none)
        #expect(gesture.deadline == 10 + DictationKeyGesture.holdDelay)
        // Too early: a timer that fires before the delay does nothing.
        #expect(gesture.elapsed(at: 10.1) == .none)
        #expect(gesture.elapsed(at: 10.3) == .start(.hold))
        #expect(gesture.listening)
        #expect(Self.up(&gesture, at: 12) == .stop)
        #expect(gesture.phase == .idle)
    }

    @Test func aShortcutTypedWithTheKeyNeverListens() {
        var gesture = DictationKeyGesture()
        _ = Self.down(&gesture, at: 10)
        // ⌘C before the hold delay: the microphone never opens, and C goes on to the app.
        #expect(gesture.key() == .none)
        #expect(gesture.elapsed(at: 10.5) == .none)
        #expect(Self.up(&gesture, at: 10.6) == .none)
        #expect(gesture.phase == .idle)
        // Nor does that release count as the first press of a double-press.
        _ = Self.down(&gesture, at: 10.7)
        #expect(gesture.phase == .pressed(since: 10.7))
    }

    @Test func aKeyJoiningWhileListeningCancels() {
        var gesture = DictationKeyGesture()
        _ = Self.down(&gesture, at: 0)
        #expect(gesture.elapsed(at: 0.3) == .start(.hold))
        // ⌘↩ after a pause: cancel with nothing inserted; letting go then does nothing more.
        #expect(gesture.key() == .cancel)
        #expect(Self.up(&gesture, at: 1) == .none)
        #expect(gesture.phase == .idle)
    }

    @Test func leftCommandJoiningCancelsSoScreenCaptureCanHaveBoth() {
        var gesture = DictationKeyGesture()
        _ = Self.down(&gesture, at: 0)
        #expect(gesture.elapsed(at: 0.3) == .start(.hold))
        #expect(gesture.modifiers(held: true, others: true, at: 0.5) == .cancel)
        #expect(gesture.modifiers(held: false, others: true, at: 0.6) == .none)
        #expect(Self.up(&gesture, at: 0.7) == .none)
        #expect(gesture.phase == .idle)

        // Left ⌘ first, then right: the both-⌘ chord, never dictation.
        #expect(gesture.modifiers(held: true, others: true, at: 2) == .none)
        #expect(gesture.elapsed(at: 3) == .none)
        #expect(gesture.modifiers(held: true, others: false, at: 3.1) == .none)
        #expect(gesture.elapsed(at: 4) == .none)
        #expect(Self.up(&gesture, at: 4.1) == .none)

        // A second modifier joining during the hold delay spoils it too.
        _ = Self.down(&gesture, at: 5)
        #expect(gesture.modifiers(held: true, others: true, at: 5.1) == .none)
        #expect(gesture.elapsed(at: 5.4) == .none)
    }

    @Test func aDoublePressListensHandsFreeUntilTheNextPress() {
        var gesture = DictationKeyGesture()
        _ = Self.down(&gesture, at: 0)
        #expect(Self.up(&gesture, at: 0.1) == .none)
        #expect(gesture.phase == .tapped(at: 0.1))
        #expect(Self.down(&gesture, at: 0.3) == .start(.handsFree))
        // Letting go of the second press keeps listening.
        #expect(Self.up(&gesture, at: 0.4) == .none)
        #expect(gesture.listening)
        #expect(gesture.elapsed(at: 5) == .none)
        // The next press and release stops.
        #expect(Self.down(&gesture, at: 6) == .none)
        #expect(Self.up(&gesture, at: 6.1) == .stop)
        #expect(!gesture.listening)
    }

    @Test func aSlowSecondPressIsAnOrdinaryHold() {
        var gesture = DictationKeyGesture()
        _ = Self.down(&gesture, at: 0)
        _ = Self.up(&gesture, at: 0.1)
        #expect(Self.down(&gesture, at: 0.1 + DictationKeyGesture.doublePressWindow + 0.1) == .none)
        #expect(gesture.deadline != nil)
    }

    @Test func handsFreeShortcutCancelsAndTypingKeepsTheWords() {
        var gesture = DictationKeyGesture()
        gesture.listeningHandsFree()
        // ⇧ for a capital waits for its key; the typed key stops listening and keeps what was heard.
        #expect(gesture.modifiers(held: false, others: true, at: 1) == .none)
        #expect(gesture.key() == .stop)

        gesture.listeningHandsFree()
        // The key and another one together while hands-free: that shortcut goes, the words don't.
        #expect(Self.down(&gesture, at: 2) == .none)
        #expect(gesture.key() == .cancel)
    }

    @Test func escCancelsWhileListeningAndOnlyThen() {
        var gesture = DictationKeyGesture()
        #expect(gesture.escape() == .none)
        _ = Self.down(&gesture, at: 0)
        _ = gesture.elapsed(at: 0.3)
        #expect(gesture.escape() == .cancel)
        // Still held: letting go stops nothing.
        #expect(Self.up(&gesture, at: 1) == .none)
        gesture.listeningHandsFree()
        #expect(gesture.escape() == .cancel)
        #expect(gesture.phase == .idle)
    }

    @Test func holdKeysReadTheirOwnDeviceBit() {
        let rightCommand: UInt64 = 0x10, leftCommand: UInt64 = 0x08, shift: UInt64 = 0x02
        #expect(DictationHoldKey.rightCommand.reading(deviceFlags: rightCommand) == (true, false))
        #expect(DictationHoldKey.rightCommand.reading(deviceFlags: rightCommand | leftCommand) == (true, true))
        #expect(DictationHoldKey.rightCommand.reading(deviceFlags: leftCommand) == (false, true))
        #expect(DictationHoldKey.rightCommand.reading(deviceFlags: rightCommand | shift) == (true, true))
        #expect(DictationHoldKey.alone(deviceFlags: 0x40) == .rightOption)
        #expect(DictationHoldKey.alone(deviceFlags: leftCommand) == nil)
    }

    // MARK: The words in the draft

    @Test func wordsGoInAtTheCaretWithTheSettlingOnesMarked() {
        let draft = "Yes,please"
        var insertion = DictationInsertion(draft: draft, selection: NSRange(location: 4, length: 0))
        #expect(insertion.draft == draft)
        #expect(insertion.settlingRange == nil)
        insertion.update(SpeechTranscript(settled: "cap it at five", settling: "so we"))
        #expect(insertion.draft == "Yes, cap it at five so we please")
        let range = try! #require(insertion.settlingRange)
        #expect((insertion.draft as NSString).substring(with: range) == "so we")
        #expect(insertion.caret == ("Yes, cap it at five so we" as NSString).length)
        insertion.update(SpeechTranscript(settled: "cap it at five so we can", settling: ""))
        #expect(insertion.settlingRange == nil)
        #expect(insertion.committed() == "Yes, cap it at five so we can please")
        #expect(insertion.committed(final: "cap it at 5 so we can.") == "Yes, cap it at 5 so we can. please")
    }

    @Test func escPutsTheDraftBackExactly() {
        let draft = "Line one\n  indented 🐑 "
        var insertion = DictationInsertion(draft: draft, selection: NSRange(location: 9, length: 2))
        insertion.update(SpeechTranscript(settled: "replaced", settling: "words"))
        #expect(insertion.draft != draft)
        #expect(insertion.restored == draft)
    }

    @Test func aSelectionIsReplacedAndNoCaretMeansTheEnd() {
        var replacing = DictationInsertion(draft: "send the old text now", selection: NSRange(location: 9, length: 3))
        replacing.update(SpeechTranscript(settled: "new"))
        #expect(replacing.draft == "send the new text now")

        var appending = DictationInsertion(draft: "Hello", selection: nil)
        appending.update(SpeechTranscript(settled: "there"))
        #expect(appending.draft == "Hello there")

        var empty = DictationInsertion(draft: "", selection: NSRange(location: 0, length: 0))
        empty.update(SpeechTranscript(settled: "", settling: "Yes"))
        #expect(empty.draft == "Yes")
        #expect(empty.settlingRange == NSRange(location: 0, length: 3))

        // A caret past the end of the draft (it changed since) goes to its end.
        let stale = DictationInsertion(draft: "Hi", selection: NSRange(location: 9, length: 0))
        #expect(stale.range == NSRange(location: 2, length: 0))
    }

    // MARK: Starting

    @Test func pressingBeforeParakeetIsThereOpensSettings() {
        var settings = DictationSettings()
        #expect(DictationStart.decide(settings, parakeetInstalled: false) == .ignore)
        settings.enabled = true
        #expect(DictationStart.decide(settings, parakeetInstalled: false) == .openSettings)
        #expect(DictationStart.decide(settings, parakeetInstalled: true) == .listen)
        settings.engine = .apple
        #expect(DictationStart.decide(settings, parakeetInstalled: false) == .listen)
    }

    // MARK: Settings

    @Test @MainActor func settingsPersistAndLoad() {
        let defaults = ScratchDefaults()
        let preferences = DictationPreferences(store: defaults)
        #expect(preferences.settings == DictationSettings())
        #expect(!preferences.settings.enabled)
        preferences.settings.enabled = true
        preferences.settings.engine = .apple
        preferences.settings.whenStopped = .insertAndSend
        preferences.settings.language = "de"
        preferences.settings.vocabulary = ["Shepherd", "webhook_retry"]
        preferences.settings.threadNames = false
        let reloaded = DictationPreferences(store: defaults)
        #expect(reloaded.settings == preferences.settings)
    }

    @Test func settingsDecodeWithDefaults() throws {
        let empty = try JSONDecoder().decode(DictationSettings.self, from: Data("{}".utf8))
        #expect(empty == DictationSettings())
        #expect(empty.engine == .parakeet && empty.whenStopped == .insert && empty.threadNames && empty.language == nil)
        let older = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"enabled":true,"engine":"whisper","vocabulary":["pi"]}"#.utf8))
        #expect(older.enabled)
        #expect(older.engine == .parakeet)
        #expect(older.vocabulary == ["pi"])
    }

    @Test func vocabularyIsOneWordOrPhrasePerLine() {
        #expect(DictationSettings.vocabulary(from: " Shepherd \n\npi\nSwiftUI\nshepherd\nwebhook retry\n") == ["Shepherd", "pi", "SwiftUI", "webhook retry"])
        #expect(DictationSettings.vocabularySummary([]) == nil)
        #expect(DictationSettings.vocabularySummary(["a", "b"]) == "a, b")
        #expect(DictationSettings.vocabularySummary(["Shepherd", "pi", "SwiftUI", "Sentry", "e", "f"]) == "Shepherd, pi, SwiftUI, Sentry and 2 more")
    }

    @Test func wordsForTimeAndSize() {
        #expect(DictationText.elapsed(7.9) == "0:07")
        #expect(DictationText.elapsed(72) == "1:12")
        #expect(DictationText.timeLeft(nil) == nil)
        #expect(DictationText.timeLeft(30) == "less than a minute left")
        #expect(DictationText.timeLeft(70) == "about a minute left")
        #expect(DictationText.timeLeft(300) == "about 5 minutes left")
        #expect(DictationText.size(ParakeetModel.downloadBytes) == "586 MB")
        #expect(DictationText.progress(240_000_000, of: ParakeetModel.downloadBytes) == "240 of 586 MB")
    }

    @Test func parakeetTokensBecomeTimedWords() {
        // Built from FluidAudio's own token type, as a capture's whole transcription returns it.
        let words = ParakeetEngine.words([
            .init(token: "▁Look", tokenId: 1, startTime: 0.5, endTime: 0.7, confidence: 1),
            .init(token: "▁here", tokenId: 2, startTime: 0.8, endTime: 0.9, confidence: 1),
            .init(token: ".", tokenId: 3, startTime: 0.9, endTime: 1.0, confidence: 1),
        ], offset: 2)
        #expect(words == [SpeechWord(text: "Look", start: 2.5, end: 2.7), SpeechWord(text: "here.", start: 2.8, end: 3.0)])
    }
}

@Suite("Dictation names from the thread")
struct DictationThreadNamesTests {
    @Test func filesBranchesAndCodeNamesNewestFirst() {
        let words = DictationThreadNames.words(
            toolArguments: [#"{"path":"Sources/App/WebhookRetry.swift"}"#,
                            #"{"command":"git switch -c agent/webhook-retry && swift test"}"#,
                            #"{"file_path":"/tmp/x/README.md"}"#,
                            "not json"],
            prose: ["Retries now use `RetryPolicy.next` and `webhook_retry_test.go`; run `swift test --filter x` and `ok`."])
        #expect(words == ["webhook_retry_test.go", "RetryPolicy.next", "README", "README.md", "agent/webhook-retry", "WebhookRetry",
                          "WebhookRetry.swift"])
    }

    @Test func repeatsAndTheLimit() {
        let prose = (0..<100).map { "`name\($0)`" } + ["`Name5`"]
        let words = DictationThreadNames.words(toolArguments: [], prose: prose, limit: 3)
        #expect(words == ["Name5", "name99", "name98"])
    }
}

/// A run against a fake engine: no microphone, no model.
@Suite("Dictation run")
@MainActor
struct DictationRunTests {
    final class FakeEngine: SpeechToTextEngine, @unchecked Sendable {
        var final: String?
        var cancelled = false
        func languages() async -> [SpeechLanguage] { [] }
        func modelState(for locale: Locale) async -> SpeechModelState { .installed }
        func downloadModel(for locale: Locale) async throws {}
        func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {}
        func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {}
        func finish(timed: Bool) async throws -> SpeechResult { SpeechResult(text: final ?? "", words: []) }
        func cancel() async { cancelled = true }
    }

    @Test func wordsComeInAndEscPutsTheDraftBack() {
        var draft = "Please  thanks"
        let run = DictationRun(draft: draft, selection: NSRange(location: 7, length: 0), engine: FakeEngine(), start: .hold, watch: false,
                               read: { draft }, write: { draft = $0 })
        run.heard(SpeechTranscript(settled: "cap it at five", settling: "attempts"))
        #expect(draft == "Please cap it at five attempts thanks")
        #expect(run.live.display.settling.map { (draft as NSString).substring(with: $0) } == "attempts")
        run.cancel()
        #expect(draft == "Please  thanks")
        // Words after the end change nothing.
        run.heard(SpeechTranscript(settled: "late"))
        #expect(draft == "Please  thanks")
    }

}

@Suite("Dictation key and pointer")
struct DictationPointerTests {
    @Test func aClickOrScrollWithTheKeyDownNeverStartsTheMicrophone() {
        var gesture = DictationKeyGesture()
        _ = gesture.modifiers(held: true, others: false, at: 0)
        // ⌘-click a link before the hold delay.
        #expect(gesture.pointer() == .none)
        #expect(gesture.elapsed(at: 0.5) == .none)
        #expect(gesture.modifiers(held: false, others: false, at: 0.6) == .none)
        #expect(gesture.phase == .idle)

        // A drag or scroll after listening began: cancelled, and nothing until the key is up.
        _ = gesture.modifiers(held: true, others: false, at: 1)
        #expect(gesture.elapsed(at: 1.3) == .start(.hold))
        #expect(gesture.pointer() == .cancel)
        #expect(gesture.pointer() == .none)
        #expect(gesture.modifiers(held: false, others: false, at: 2) == .none)
        #expect(gesture.phase == .idle)

        // Hands-free with the key up: a click in the composer leaves listening alone.
        gesture.listeningHandsFree()
        #expect(gesture.pointer() == .none)
        #expect(gesture.listening)
    }

    // MARK: Windows

    @Test func twoWindowsOnOneThreadAreTwoComposers() {
        let first = UUID(), second = UUID()
        let key = DictationWindowKey.composer("host/agent", window: first)
        #expect(key != DictationWindowKey.composer("host/agent", window: second))
        #expect(DictationWindowKey.belongs(key, to: first))
        #expect(!DictationWindowKey.belongs(key, to: second))
        #expect(!DictationWindowKey.belongs(nil, to: first))
    }
}
