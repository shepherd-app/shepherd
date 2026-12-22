import SwiftUI
import UIKit
import ShepherdUI
import ShepherdSpeech
import ShepherdRemote

// Dictation on iPhone and iPad (Settings ▸ Experiments ▸ Dictation; DictationAPhone boards): the mic in the composer
// listens, the words come in as they are heard (the settling ones lighter), × puts the draft back and ✓ keeps the words.
// On iPad a hardware keyboard's hold-to-talk key (right ⌘) works too, while the composer's field has the keyboard. With the
// experiment off nothing here is drawn or listening.

/// Where a field's caret is, in UTF-16 offsets of the draft; the field writes it as it moves, nothing observes it.
final class DictationCaret {
    var range: NSRange?
}

/// The device's dictation around the shared driver (`DictationDriver`): the composers, a hardware keyboard's hold-to-talk
/// key (iPad), and the host's shared vocabulary. Anything that ends a run from outside (the thread leaving the screen, the
/// experiment off, the app going to the background) keeps the words heard so far and sends nothing.
@MainActor
final class MobileDictation {
    static let shared = MobileDictation()

    let driver = DictationDriver()
    private var heldModifiers: Set<UIKeyboardHIDUsage> = []

    var enabled: Bool { driver.enabled }
    var openSettings: () -> Void {
        get { driver.openSettings }
        set { driver.openSettings = newValue }
    }
    var problems: [String: String] { driver.problems }
    var listening: String? { driver.listening }

    /// A thread's composer in one window, and New thread's.
    static func key(_ thread: AgentRef, window: UUID) -> String {
        DictationWindowKey.composer("\(thread.host.uuidString)/\(thread.agent.rawValue)", window: window)
    }
    static func newThreadKey(window: UUID) -> String { DictationWindowKey.composer("newThread", window: window) }

    func live(for key: String) -> DictationLive? { driver.live(for: key) }
    func toggle(_ composer: DictationComposer) { driver.toggle(composer) }
    func stop() { driver.stop() }
    func cancel() { driver.cancel() }
    func interrupt() { driver.interrupt() }
    /// `key`'s composer left the screen (another thread shown, the view gone): it stops, keeping its words.
    func leave(_ key: String) { driver.leave(key) }
    /// `key`'s composer is gone for good: it leaves, and its problem is forgotten.
    func forget(_ key: String) { driver.forget(key) }

    /// Draws `key` listening as `live` says, without a microphone (the simulator fixtures' renders).
    func showListening(_ key: String, live: DictationLive) { driver.showListening(key, live: live) }

    // MARK: The shared vocabulary

    /// Brings each connected host's vocabulary here, and an edit made here to each of them.
    func syncVocabulary(_ hosts: [MobileHost]) async {
        for host in hosts {
            guard let client = host.connectedClient, client.supports(.dictationVocabulary) else { continue }
            await driver.preferences.syncVocabulary(host: host.id.uuidString) { try await client.dictationVocabulary($0) }
        }
    }

    /// The person saved the vocabulary here: used at once, and sent to every connected host.
    func saveVocabulary(_ words: [String], hosts: [MobileHost]) {
        driver.preferences.editVocabulary(words)
        Task { await syncVocabulary(hosts) }
    }

    // MARK: A hardware keyboard (iPad)

    /// A key went down or up in `composer`'s field; true when dictation took it (Esc or Return while listening).
    func press(_ key: UIKeyboardHIDUsage, down: Bool, in composer: DictationComposer) -> Bool {
        guard enabled else { return false }
        driver.keyTarget = { composer }
        let hold = UIKeyboardHIDUsage.keyboardRightGUI
        let modifiers: [UIKeyboardHIDUsage] = [.keyboardLeftGUI, .keyboardRightGUI, .keyboardLeftAlt, .keyboardRightAlt,
                                               .keyboardLeftControl, .keyboardRightControl, .keyboardLeftShift, .keyboardRightShift]
        if modifiers.contains(key) {
            if down { heldModifiers.insert(key) } else { heldModifiers.remove(key) }
            driver.modifiers(held: heldModifiers.contains(hold), others: !heldModifiers.subtracting([hold]).isEmpty,
                             at: ProcessInfo.processInfo.systemUptime)
            return false
        }
        guard down else { return false }
        if key == .keyboardEscape { return driver.escape() }
        // Return alone while listening is ✓: it keeps the words and goes no further, so it never sends them. Read before
        // `key()` ends the run.
        let keepsWords = (key == .keyboardReturnOrEnter || key == .keypadEnter) && heldModifiers.isEmpty
            && driver.live(for: composer.id) != nil
        driver.key()
        return keepsWords
    }
}

// MARK: The composer's parts

/// The listening pill's line under the words (DictationAPhone): the recording dot, the waveform filling the row, and
/// how long it has listened.
struct DictationListeningRow: View {
    let live: DictationLive

    var body: some View {
        HStack(spacing: SH.Space.m) {
            SHRecordingDot()
            DictationRowWaveform(meter: live.meter)
            TimelineView(.periodic(from: live.startedAt, by: 1)) { context in
                Text(DictationText.elapsed(context.date.timeIntervalSince(live.startedAt)))
                    .font(.sh(.ui))
                    .monospacedDigit()
                    .foregroundStyle(Color.sh.textTertiary)
                    .accessibilityLabel("Listening for \(Int(context.date.timeIntervalSince(live.startedAt))) seconds")
            }
        }
    }
}

/// The waveform on its own, so a level redraws it alone.
private struct DictationRowWaveform: View {
    let meter: DictationMeter

    var body: some View { SHDictationWaveform(levels: meter.levels) }
}

/// × above ✓ (DictationAPhone): × puts the draft back, ✓ keeps the words.
struct DictationTouchControls: View {
    let cancel: () -> Void
    let insert: () -> Void

    var body: some View {
        let sh = Color.sh
        VStack(spacing: SH.Space.s) {
            Button(action: cancel) {
                Image(systemName: "xmark").font(.sh(.ui, weight: .semibold)).foregroundStyle(sh.textSecondary)
            }
            .buttonStyle(.shIcon(bordered: true, size: SHComposerMetrics.actionSize, round: true, exact: true))
            .accessibilityLabel("Cancel dictation")
            Button(action: insert) {
                Image(systemName: "checkmark").font(.sh(.ui, weight: .semibold)).foregroundStyle(sh.textOnPrimary)
                    .frame(width: SHComposerMetrics.actionSize, height: SHComposerMetrics.actionSize)
                    .background(sh.primary, in: Circle())
            }
            .buttonStyle(.plain)
            .shTouchTarget(height: SHComposerMetrics.actionSize, width: SHComposerMetrics.actionSize)
            .accessibilityLabel("Insert the words")
        }
    }
}
