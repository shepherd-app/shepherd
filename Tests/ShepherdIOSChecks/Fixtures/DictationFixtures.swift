import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSpeech
import ShepherdUI

/// Dictation on iPhone and iPad (DictationAPhoneIdle, DictationAPhone, DictationAPhoneInserted; DictationPhoneSettings,
/// -Needed, -Downloading): the thread's composer at rest, listening and after ✓, and Settings ▸ Experiments ▸ Dictation in
/// its three states. Listening is drawn without a microphone; Parakeet's states are given, not downloaded.
extension FixtureCatalog {
    static var dictation: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        let hosts = ThreadFixtures.hosts(preview: DictationFixture.thread())
        return [
            FixtureScreen(name: "dictation-idle", hosts: hosts, routes: [.thread(thread)], setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
            FixtureScreen(name: "dictation-listening", hosts: hosts, routes: [.thread(thread)], prepare: DictationFixture.listening,
                          setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
            FixtureScreen(name: "dictation-inserted", hosts: hosts, routes: [.thread(thread)], prepare: DictationFixture.inserted,
                          setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
            FixtureScreen(name: "dictation-settings", routes: [.settings(.dictation)], tab: .settings,
                          setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
            FixtureScreen(name: "dictation-settings-needed", routes: [.settings(.dictation)], tab: .settings,
                          setup: { DictationFixture.on(.notDownloaded) }),
            FixtureScreen(name: "dictation-settings-apple-needed", routes: [.settings(.dictation)], tab: .settings,
                          setup: { DictationFixture.appleNeeded() }),
            FixtureScreen(name: "dictation-settings-downloading", routes: [.settings(.dictation)], tab: .settings,
                          setup: { DictationFixture.on(.downloading(done: 240_000_000, total: ParakeetModel.downloadBytes, secondsLeft: 70)) }),
        ]
    }
}

enum DictationFixture {
    static let heard = "Yes, cap it at five attempts and log each retry with the event ID"
    static let settling = "so we can find it"

    /// Dictation on, Parakeet in `state`, and the board's vocabulary.
    @MainActor static func on(_ state: ParakeetDownload.State) {
        ParakeetDownload.shared = ParakeetDownload(root: FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-fixture"),
                                                   state: state)
        let preferences = DictationPreferences.shared
        preferences.settings = DictationSettings(enabled: true, vocabulary: ["Shepherd", "pi", "SwiftUI", "Sentry", "webhook_retry",
                                                                              "RetryPolicy", "Parakeet", "FluidAudio", "payments-api",
                                                                              "Stripe", "idempotency", "backoff"])
    }

    /// Apple Speech chosen, its model for the language not on the device: the Apple row offers Download.
    @MainActor static func appleNeeded() {
        on(.installed(bytes: ParakeetModel.downloadBytes))
        AppleSpeechModel.shared = AppleSpeechModel(status: { _ in .downloadable }, fetch: { _ in })
        DictationPreferences.shared.settings.engine = .apple
    }

    /// The board's thread: the ask and the reply that asks back.
    static func thread() -> NativeThreadSnapshot {
        typealias F = FixtureData
        return ThreadFixtures.rpc(F.snapshot([
            F.user("d1", "Webhook deliveries that fail should retry instead of being dropped."),
            F.assistant("d2", "Failed deliveries now retry with exponential backoff, starting at 2 seconds. The tests pass.\n\n"
                        + "There's no limit on attempts yet. Want me to cap them, and should each retry be logged?", at: 20_000),
        ]))
    }

    @MainActor static func store(_ app: MobileApp) async -> NativeThreadStore {
        let store = app.threads.store(for: FixtureData.ref(FixtureData.preview))
        await FixtureWindows.wait("the thread", seconds: 20) { !store.rows.isEmpty }
        return store
    }

    /// "dictation-listening": the heard words, the last few still settling, 7 seconds in.
    @MainActor static func listening(_ app: MobileApp) async {
        let store = await store(app)
        let draft = heard + " " + settling
        store.draft = draft
        let levels = (0..<DictationMeter.bars).map { Float(0.25 + 0.75 * abs(sin(Double($0) * 1.3)) * (0.6 + 0.4 * abs(cos(Double($0) * 0.4)))) }
        let ref = FixtureData.ref(FixtureData.preview)
        let live = DictationLive(start: nil, startedAt: Date().addingTimeInterval(-7.4), meter: DictationMeter(levels: levels),
                                 display: DictationDisplay(settling: NSRange(location: (heard as NSString).length + 1, length: (settling as NSString).length),
                                                           caret: (draft as NSString).length))
        MobileDictation.shared.showListening(MobileDictation.key(ref, window: MobileWindowSeed.lone.id), live: live)
        try? await Task.sleep(for: .seconds(1))
    }

    /// "dictation-inserted": the words kept after ✓.
    @MainActor static func inserted(_ app: MobileApp) async {
        let store = await store(app)
        store.draft = heard + " so we can find it in Sentry."
        try? await Task.sleep(for: .seconds(1))
    }
}
