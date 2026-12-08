import AppKit
import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdSpeech
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// Dictation on the Mac (DictationAIdle, DictationA, DictationAInserted; DictationSettings, -Needed, -Downloading): the
/// thread's composer at rest, listening and after letting go, and Settings ▸ Experiments ▸ Dictation in its three states.
@Suite("Dictation previews", .serialized, .enabled(if: Preview.enabled))
@MainActor
struct DictationPreviewTests {
    static let heard = "Yes, cap it at five attempts and log each retry with the event ID"
    static let settling = "so we can find it in"

    static var thread: NativeThreadSnapshot {
        let now = Date().timeIntervalSince1970 * 1000
        return ActivityThreads.snapshot([
            ActivityThreads.user("u1", "Webhook deliveries that fail should retry instead of being dropped.", at: now - 120_000),
            ActivityThreads.assistant("a1", "Failed deliveries now go back on the queue and retry with exponential backoff, starting at 2 seconds. "
                                      + "The tests in `webhook_retry_test.go` pass.\n\nRight now there's no limit on attempts. "
                                      + "Want me to cap them, and should each retry be logged?", at: now - 100_000),
        ])
    }

    /// Dictation on for the render, and back as it was after.
    static func withDictation(_ render: () async throws -> Void) async rethrows {
        let preferences = DictationPreferences.shared
        let saved = preferences.settings
        preferences.settings.enabled = true
        defer { preferences.settings = saved }
        try await render()
    }

    private func composer(_ state: String, draft: String, live: DictationLive?) async throws {
        let fixture = ThreadFixture(Self.thread)
        defer { fixture.store.stop() }
        let store = fixture.store
        store.draft = draft
        let size = CGSize(width: 1100, height: 420)
        try await Self.withDictation {
            try await Preview.render("dictation-\(state)", size: size, ready: { store.ready && !store.rows.isEmpty }) {
                DictationThread(store: store, live: live)
                    .frame(width: size.width, height: size.height)
                    .task { await store.run(request: fixture.request) }
            }
        }
    }

    func idle() async throws {
        try await composer("idle", draft: "", live: nil)
    }

    func listening() async throws {
        let draft = Self.heard + " " + Self.settling
        let settling = NSRange(location: (Self.heard as NSString).length + 1, length: (Self.settling as NSString).length)
        // Typed in steps: as one expression it is past a hosted CI runner's type-checking time.
        let levels = (0..<DictationMeter.bars).map { bar -> Float in
            let x = Double(bar)
            let swell: Double = 0.6 + 0.4 * abs(cos(x * 0.4))
            let wave: Double = abs(sin(x * 1.3)) * swell
            return Float(0.25 + 0.75 * wave)
        }
        let live = DictationLive(start: .hold, startedAt: Date().addingTimeInterval(-7.4), meter: DictationMeter(levels: levels),
                                 display: DictationDisplay(settling: settling, caret: (draft as NSString).length))
        try await composer("listening", draft: draft, live: live)
    }

    func inserted() async throws {
        try await composer("inserted", draft: Self.heard + " so we can find it in Sentry.", live: nil)
    }

    // MARK: Settings

    private func settings(_ state: String, _ parakeet: ParakeetDownload.State) async throws {
        let preferences = DictationPreferences(store: ScratchDefaults())
        preferences.settings.enabled = true
        preferences.settings.vocabulary = ["Shepherd", "pi", "SwiftUI", "Sentry", "webhook_retry", "RetryPolicy", "Parakeet", "FluidAudio",
                                           "payments-api", "Stripe", "idempotency", "backoff"]
        let download = ParakeetDownload(root: try makeScratchDirectory("parakeet"), state: parakeet)
        let keys = KeybindingsStore(store: ScratchDefaults())
        let size = CGSize(width: 760, height: 1020)
        try await Preview.render("dictation-settings-\(state)", size: size) {
            ScrollView {
                DictationSettingsPage(preferences: preferences, parakeet: download, keys: keys)
                    .frame(width: AppLayout.settingsColumnWidth)
                    .padding(.vertical, SH.Space.xxl)
                    .frame(maxWidth: .infinity)
            }
            .frame(width: size.width, height: size.height)
            .background(Color.sh.bgWindow)
        }
    }

    func settingsReady() async throws {
        try await settings("ready", .installed(bytes: ParakeetModel.downloadBytes))
    }

    func settingsNeeded() async throws {
        try await settings("needed", .notDownloaded)
    }

    func settingsDownloading() async throws {
        try await settings("downloading", .downloading(done: 240_000_000, total: ParakeetModel.downloadBytes, secondsLeft: 70))
    }
}

/// The board's thread: its two turns over the real composer.
private struct DictationThread: View {
    let store: NativeThreadStore
    let live: DictationLive?

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: AppLayout.turnSpacing) {
                ForEach(store.rows) { row in
                    if row.isUser {
                        UserTurn(messages: row.turn.messages, caption: nil)
                    } else if let presentation = row.presentation {
                        AgentTurn(presentation: presentation, live: row.live, startedAt: row.startedAt, retry: {}, review: { _ in },
                                  hover: MessageHover(hovering: false))
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: AppLayout.threadMaxWidth)
            .padding(.horizontal, AppLayout.gutter)
            .padding(.top, SH.Space.xxl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Composer(store: store, input: ThreadInput(), active: true, isFocused: live != nil, agentName: "Retry failed webhooks", hasTurns: true,
                     gutter: AppLayout.gutter, dictationPreview: live)
        }
        .background(Color.sh.bgWindow)
    }
}
