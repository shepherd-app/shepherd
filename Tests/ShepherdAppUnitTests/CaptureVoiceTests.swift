import AVFoundation
import CoreGraphics
import ScreenCaptureKit
import ShepherdSpeech
import Foundation
import Testing
import ShepherdRemote
@testable import ShepherdApp

/// Screen capture's voice: words into sentences, flag words, each sentence on the key frame on
/// screen when it started, the agent's text with speech, the microphone a capture uses, and the
/// Voice settings' defaults.
@Suite("Screen capture voice")
struct CaptureVoiceTests {
    static func words(_ text: String, from start: TimeInterval, step: TimeInterval = 0.3) -> [SpeechWord] {
        text.split(separator: " ").enumerated().map { index, word in
            SpeechWord(text: String(word), start: start + Double(index) * step, end: start + Double(index) * step + step * 0.8)
        }
    }

    @Test func wordsBecomeSentences() {
        let words = Self.words("So this is checkout. Promo works", from: 1) + [SpeechWord(text: "!", start: 3, end: 3.1)]
        let sentences = CaptureSpeech.sentences(words)
        #expect(sentences.map(\.text) == ["So this is checkout.", "Promo works!"])
        #expect(sentences[0].start == 1 && sentences[1].start == 2.2)
        #expect(CaptureSpeech.sentences([]).isEmpty)
    }

    @Test(arguments: [("Look.", true), ("here!", true), ("Now…", true), ("look here.", false), ("Look at the total.", false), ("Nowhere.", false)])
    func flagWordsAreSentencesOfTheirOwn(_ sentence: String, _ flag: Bool) {
        #expect(CaptureSpeech.isFlag(sentence) == flag)
    }

    @Test func eachSentenceGoesToTheFrameOnScreenWhenItStarted() {
        let frames = [CaptureManifest.Frame(number: 1, at: 0, file: "a"), .init(number: 2, at: 7, file: "b"), .init(number: 3, at: 10, file: "c")]
        let sentences = [CaptureSentence(text: "Start.", start: 0.5, end: 2), CaptureSentence(text: "Before the click.", start: 6.98, end: 8),
                         CaptureSentence(text: "Promo works.", start: 7.2, end: 8.5), CaptureSentence(text: "Here, the button.", start: 12, end: 13)]
        let said = CaptureSpeech.assign(sentences, to: frames)
        // 6.98 is within a frame's rounding of 7: it belongs to #2, as the screen showed it.
        #expect(said[1]?.map(\.text) == ["Start."])
        #expect(said[2]?.map(\.text) == ["Before the click.", "Promo works."])
        #expect(said[3]?.map(\.text) == ["Here, the button."])
        #expect(CaptureSpeech.flagTimes([CaptureSentence(text: "Look.", start: 20, end: 20.4), sentences[2]]) == [20.4])
        // A flag goes with the frame it made (at its end), not the one before it.
        let flagged = frames + [.init(number: 4, at: 20.4, file: "d", reasons: [.flag])]
        #expect(CaptureSpeech.assign([CaptureSentence(text: "Look.", start: 20, end: 20.4)], to: flagged)[4]?.map(\.text) == ["Look."])
    }

    /// A flag word is a key frame, ranked after marks and before clicks.
    @Test func aFlagMakesAKeyFrame() {
        let picks = CaptureKeyframes.select([.init(at: 5, reason: .flag), .init(at: 9, reason: .click)], duration: 20, limit: 3)
        #expect(picks.map(\.at) == [0, 5, 20])
        #expect(CaptureKeyframes.Reason.mark < .flag && CaptureKeyframes.Reason.flag < .click)
    }

    /// The agent's text from a manifest with a transcript, byte for byte.
    @Test func theAgentReadsWhatWasSaidOnEachFrame() {
        var marks = CaptureMarks()
        marks.add(.stroke([.zero, CGPoint(x: 40, y: 0)]), at: 10, start: 9)
        let words = Self.words("So this is checkout with the window narrow.", from: 0.5, step: 0.2)
            + Self.words("Promo works.", from: 7.2) + Self.words("Look.", from: 18) + Self.words("The total wraps too.", from: 19)
        let manifest = CaptureManifest(
            id: "a", createdAt: Date(timeIntervalSince1970: 0), duration: 24, target: .init(app: "Browser", window: "Checkout"),
            frames: [.init(number: 1, at: 0, file: "frames/frame-01.png", reasons: [.start]),
                     .init(number: 2, at: 7, file: "frames/frame-02.png", reasons: [.click]),
                     .init(number: 3, at: 10, file: "frames/frame-03.png", reasons: [.mark]),
                     .init(number: 4, at: 18.24, file: "frames/frame-04.png", reasons: [.flag]),
                     .init(number: 5, at: 24, file: "frames/frame-05.png", reasons: [.end])],
            strokes: marks.strokes, pins: [],
            events: [.init(at: 7, kind: .click, x: 1, y: 1, text: "Apply", app: "Browser")],
            transcript: CaptureTranscript(locale: "en-US", words: words))
        #expect(manifest.summary(folder: "~/c/a.capture", note: "").text == """
            [capture 0:24 · Browser “Checkout” · ~/c/a.capture]
            Look at the contact sheet first: the marks and clicks only make sense on the images.
            The words are speech recognition and mishear code terms: where they and the screen disagree, trust the screen.
            - #1 (0:00) “So this is checkout with the window narrow.”
            - #2 (0:07) [clicked “Apply”] “Promo works.”
            - #3 (0:10) ✎①
            - #4 (0:18) ⚑ “Look. The total wraps too.”
            - #5 (0:24)
            Timeline:
            0:07 clicked “Apply”
            0:10 drew ✎①
            """)
        #expect(manifest.happened == "Clicked “Apply”, drew 1 mark, said “The total wraps too.”")
        // zoom --at "a phrase" finds the moment it was said first.
        #expect(CaptureCommand.find("total wraps", in: manifest) == 19)
        #expect(CaptureTimelineText.detailed([], frames: [], sentences: manifest.sentences).contains("0:18.00  ⚑ said “Look.”"))
    }

    @Test func anOlderManifestHasNoTranscriptAndAMissingOneHasItsNote() throws {
        let old = try JSONDecoder().decode(CaptureManifest.self, from: Data(#"{"id":"a"}"#.utf8))
        #expect(old.transcript == nil && old.sentences.isEmpty)
        let silent = try JSONDecoder().decode(CaptureManifest.self, from: Data(#"{"id":"a","transcript":{"note":"No model."}}"#.utf8))
        #expect(silent.transcript?.words == [] && silent.happened == "No model.")
    }

    // MARK: The microphone

    @Test func theChosenMicrophoneElseTheDefaultWithANote() {
        let mics = [CaptureMicrophone(uid: "usb-1", name: "Studio Mic"), CaptureMicrophone(uid: "built-in", name: "MacBook Pro Microphone")]
        #expect(CaptureMicrophone.choose(saved: nil, available: mics, defaultName: "MacBook Pro Microphone")
                == .init(uid: nil, name: "System default (MacBook Pro Microphone)", fellBack: false))
        #expect(CaptureMicrophone.choose(saved: "usb-1", available: mics, defaultName: nil) == .init(uid: "usb-1", name: "Studio Mic", fellBack: false))
        // Unplugged: the default, and Settings says so.
        #expect(CaptureMicrophone.choose(saved: "usb-2", available: mics, defaultName: nil) == .init(uid: nil, name: "System default", fellBack: true))
    }

    @Test func theLevelMeter() {
        #expect(CaptureAudioLevel.level(rms: 0) == 0)
        #expect(CaptureAudioLevel.level(rms: 1) == 1)
        #expect(abs(CaptureAudioLevel.level(rms: pow(10, -25.0 / 20)) - 0.5) < 0.001)
        #expect(CaptureAudioLevel.lit(0.5, bars: 5) == 3 && CaptureAudioLevel.lit(2, bars: 5) == 5)
        #expect(CaptureVoiceRelay.tail("so this is checkout with the window narrow and the pay button sticks out")
                == "…window narrow and the pay button sticks out")
    }

    @MainActor
    @Test func aRecordingMacOSStopsSaysSoUnlessThePersonStoppedIt() {
        let gone = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.systemStoppedStream.rawValue,
                           userInfo: [NSLocalizedDescriptionKey: "The display went away."])
        #expect(CaptureController.earlyStopNote(gone) == "The recording stopped early: The display went away.")
        #expect(CaptureController.earlyStopNote(SCStreamError(.userStopped)) == nil)
    }

    @MainActor
    @Test func aStreamStoppingOutsideARecordingIsNotAnEarlyStop() {
        let controller = CaptureController(settings: AppSettings(store: Fixture.defaults()),
                                           keys: KeybindingsStore(store: Fixture.defaults()))
        controller.recordingStopped(SCStreamError(.systemStoppedStream), generation: 0)
        #expect(controller.stoppedEarly == nil)
    }

    @MainActor
    @Test func aStoppedCapturesPanelsStayOffADisplayThatIsGone() {
        let id: (Int) -> CGDirectDisplayID? = { CGDirectDisplayID($0) }
        #expect(CaptureController.connected(2, among: [1, 2], id: id) == 2)
        #expect(CaptureController.connected(2, among: [1], id: id) == nil)
    }

    /// An engine whose start waits for the test, noting the times of the audio it gets.
    final class HeldEngine: SpeechToTextEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var times: [TimeInterval] = []
        private let gate: AsyncStream<Void>
        let open: AsyncStream<Void>.Continuation
        let fails: Bool

        init(fails: Bool = false) {
            (gate, open) = AsyncStream<Void>.makeStream()
            self.fails = fails
        }

        var appended: [TimeInterval] { lock.withLock { times } }
        func languages() async -> [SpeechLanguage] { [] }
        func modelState(for locale: Locale) async -> SpeechModelState { .installed }
        func downloadModel(for locale: Locale) async throws {}
        func start(locale: Locale?, vocabulary: [String], heard: @escaping @Sendable (SpeechTranscript) -> Void) async throws {
            for await _ in gate {}
            if fails { throw SpeechToTextError.noAudioFormat }
        }
        func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) { lock.withLock { times.append(time) } }
        func finish(timed: Bool) async throws -> SpeechResult { SpeechResult(text: "", words: []) }
        func cancel() async {}
    }

    private static func buffer() throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        return buffer
    }

    @Test func wordsSpokenWhileTheSpeechModelLoadsReachIt() async throws {
        let engine = HeldEngine(), audio = AudioRelay()
        let started = CaptureController.startSpeech(engine, locale: Locale(identifier: "en-US"), audio: audio) { _ in }
        audio.heard(try Self.buffer(), at: 0)
        audio.heard(try Self.buffer(), at: 0.5)
        #expect(engine.appended.isEmpty)
        engine.open.finish()
        try await started.value
        audio.heard(try Self.buffer(), at: 1)
        #expect(engine.appended == [0, 0.5, 1])
    }

    @Test func noAudioIsHeldOnceTheSpeechModelFailedToStart() async throws {
        let engine = HeldEngine(fails: true), audio = AudioRelay()
        let started = CaptureController.startSpeech(engine, locale: Locale(identifier: "en-US"), audio: audio) { _ in }
        audio.heard(try Self.buffer(), at: 0)
        engine.open.finish()
        await #expect(throws: SpeechToTextError.noAudioFormat) { try await started.value }
        audio.heard(try Self.buffer(), at: 1)
        let next = HeldEngine()
        audio.attach(next)
        #expect(next.appended.isEmpty)
    }

    @MainActor
    @Test func voiceSettingsDecodeWithDefaults() {
        let store = Fixture.defaults()
        let settings = AppSettings(store: store)
        #expect(settings.captureMicrophone == nil && settings.captureLanguage == nil && settings.captureLocale == .current)
        settings.captureMicrophone = "usb-1"
        settings.captureLanguage = "de-DE"
        let reloaded = AppSettings(store: store)
        #expect(reloaded.captureMicrophone == "usb-1" && reloaded.captureLocale.identifier == "de-DE")
        store.set("", forKey: AppSettings.Key.captureMicrophone)
        #expect(AppSettings(store: store).captureMicrophone == nil)
    }
}
