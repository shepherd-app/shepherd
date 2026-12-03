import AppKit
import SwiftUI
import ShepherdUI
import ShepherdSpeech
import ShepherdRemote

// Dictation on the Mac (Settings ▸ Experiments ▸ Dictation; DictationA boards): hold the hold-to-talk key (right ⌘) and
// talk into the composer, let go to stop; double-press it to keep listening hands-free; or click the mic beside Send.
// Only while Shepherd is in front, into the composer that has the keyboard (else the one on screen). The words come in
// at the caret as they are heard, the settling ones lighter; Esc puts the draft back as it was. With the experiment
// off nothing here is installed, drawn or listening.

/// One composer that can take dictation: the thread's, or New thread's. The composer fills in how to read and write its
/// draft and whether it is on screen; `DictationController.live(for:)` says what it draws while it listens.
@MainActor
final class DictationTarget {
    /// Where the composer is: a thread's (or another page's conversation), or the New thread page's.
    enum Kind { case thread, newThread }

    let id = UUID().uuidString
    let kind: Kind

    init(kind: Kind = .thread) {
        self.kind = kind
    }
    var draft: () -> String = { "" }
    var setDraft: (String) -> Void = { _ in }
    /// The selection in UTF-16 offsets of the draft, while the field has one.
    var selection: () -> NSRange? = { nil }
    var focus: () -> Void = {}
    var send: () -> Void = {}
    /// The names this composer's thread has touched, worked out off the main actor (Names from the thread); nil for none.
    var threadNames: (@Sendable () async -> [String])?
    /// The composer's layout is the one on screen.
    var active = false
    /// Its window, so the key talks only into the window in front.
    var window: () -> NSWindow? = { nil }
    /// Its window is the key window (a test stands in for the window).
    lazy var inKeyWindow: () -> Bool = { [weak self] in self?.window()?.isKeyWindow == true }
    /// Its field has the keyboard.
    var focused = false
    /// When it was last focused or shown, to choose among several on screen.
    var lastActive = Date.distantPast

    /// As the shared driver takes it. The Mac's own host's vocabulary is the device's (`DictationSettings.vocabulary`).
    var composer: DictationComposer {
        DictationComposer(id: id, read: { [weak self] in self?.draft() ?? "" }, write: { [weak self] in self?.setDraft($0) },
                          selection: { [weak self] in self?.selection() }, focus: { [weak self] in self?.focus() },
                          send: { [weak self] in self?.send() }, threadNames: threadNames)
    }
}

/// The Mac's dictation around the shared driver: the hold-to-talk key from this app's own key events, which composer it
/// talks into, and what interrupts a run on the Mac (the app going to the back, the listening window losing the keyboard,
/// Settings or a sheet opening). An interruption keeps the words heard so far and never sends them.
@MainActor
final class DictationController {
    static let shared = DictationController()

    let driver: DictationDriver
    var keys: KeybindingsStore = .shared
    var preferences: DictationPreferences { driver.preferences }

    /// Saves an edited vocabulary: to this Mac's host, which shares it (the view model's; the device's list alone until set).
    var saveVocabulary: ([String]) -> Void = { DictationPreferences.shared.editVocabulary($0) }

    /// The page the main column shows (the view model's): New thread's composer is on screen only while New thread is shown,
    /// and a thread's composer is behind it then.
    var showsNewThread: () -> Bool = { false }

    private var targets: [WeakTarget] = []
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    private struct WeakTarget { weak var target: DictationTarget? }

    init(driver: DictationDriver? = nil) {
        self.driver = driver ?? DictationDriver()
        self.driver.keyTarget = { [weak self] in self?.keyTarget?.composer }
    }

    var enabled: Bool { driver.enabled }
    var openSettings: () -> Void {
        get { driver.openSettings }
        set { driver.openSettings = newValue }
    }
    var covered: () -> Bool {
        get { driver.covered }
        set { driver.covered = newValue }
    }

    func live(for target: DictationTarget) -> DictationLive? { driver.live(for: target.id) }
    func problem(for target: DictationTarget) -> String? { driver.problems[target.id] }

    /// Watches the hold-to-talk key while Shepherd is in front (a local monitor sees only this app's events), and what
    /// interrupts a run.
    func install(center: NotificationCenter = .default) {
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                                  .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]) { [weak self] event in
                let taken = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return taken ? nil : event
            }
        }
        observeInterruptions(center: center)
    }

    /// The app going to the back, or the listening composer's window losing the keyboard (another window, a sheet).
    func observeInterruptions(center: NotificationCenter = .default) {
        guard observers.isEmpty else { return }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.driver.interrupt() }
        })
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let listening = self.driver.listening,
                      let target = self.targets.compactMap(\.target).first(where: { $0.id == listening }),
                      let window = note.object as? NSWindow, target.window() === window else { return }
                self.driver.interrupt()
            }
        })
    }

    // MARK: Composers

    func register(_ target: DictationTarget) {
        targets.removeAll { $0.target == nil || $0.target === target }
        targets.append(WeakTarget(target: target))
    }

    func unregister(_ target: DictationTarget) {
        driver.leave(target.id)
        targets.removeAll { $0.target == nil || $0.target === target }
    }

    /// Whether `target` is on screen to talk into: its layout shown, its page the one in front, its window the key one. A
    /// page kept mounted behind another never is.
    func isAvailable(_ target: DictationTarget) -> Bool {
        let pageShown = (target.kind == .newThread) == showsNewThread()
        return target.active && pageShown && target.inKeyWindow()
    }

    /// The composer the key talks into: the one with the keyboard, else the one on screen last active.
    var keyTarget: DictationTarget? {
        let live = targets.compactMap(\.target).filter(isAvailable)
        return live.first(where: \.focused) ?? live.max { $0.lastActive < $1.lastActive }
    }

    /// The page in front changed: a composer listening behind it stops (its words stay).
    func pageChanged() {
        guard let listening = driver.listening,
              let target = targets.compactMap(\.target).first(where: { $0.id == listening }), !isAvailable(target) else { return }
        driver.interrupt()
    }

    func toggle(_ target: DictationTarget) { driver.toggle(target.composer) }

    @discardableResult
    func begin(_ target: DictationTarget, mode: DictationKeyGesture.Mode?) -> Bool { driver.begin(target.composer, mode: mode) }

    // MARK: The key

    /// Takes Esc while listening; everything else goes on (a ⌘-shortcut proceeds as typed).
    private func handle(_ event: NSEvent) -> Bool {
        guard driver.enabled, !keys.isRecording, let holdKey = keys.chord(for: .dictate).holdKey else { return false }
        switch event.type {
        case .flagsChanged:
            let reading = holdKey.reading(deviceFlags: UInt64(event.modifierFlags.rawValue))
            driver.modifiers(held: reading.held, others: reading.others, at: event.timestamp)
            return false
        case .keyDown:
            if event.keyCode == 53 { return driver.escape() }
            driver.key()
            return false
        default:
            // A click, drag or scroll with the key down is a ⌘-click, not talking.
            driver.pointer()
            return false
        }
    }
}

// MARK: The composer's parts

/// What sits after the attach plus on a dictating composer's line (DictationAIdle, DictationA): "Hold right ⌘ to talk"
/// while the draft is empty; while listening the recording dot, the waveform, how long, and how to stop or cancel.
struct ComposerDictationStrip: View {
    let live: DictationLive?
    /// The idle hint shows (an empty draft, nothing else on the line).
    let hint: Bool
    var keys: KeybindingsStore = .shared

    var body: some View {
        if let live {
            HStack(spacing: SH.Space.m) {
                SHRecordingDot()
                ComposerDictationWaveform(meter: live.meter)
                TimelineView(.periodic(from: live.startedAt, by: 1)) { context in
                    Text(DictationText.elapsed(context.date.timeIntervalSince(live.startedAt)))
                        .font(.sh(.ui))
                        .monospacedDigit()
                        .foregroundStyle(Color.sh.textSecondary)
                        .accessibilityLabel("Listening for \(Int(context.date.timeIntervalSince(live.startedAt))) seconds")
                }
                // The words go first when the line is short.
                ViewThatFits(in: .horizontal) {
                    stopHint(live)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            // Ahead of the line's spacer, behind its controls: the words drop only when the controls need the room.
            .layoutPriority(0.5)
            .shTransition(.content)
        } else if hint {
            Self.words([.text("Hold"), .key(keys.display(.dictate)), .text("to talk")])
                .shTransition(.content)
        }
    }

    private func stopHint(_ live: DictationLive) -> some View {
        let key = keys.display(.dictate)
        return Self.words([.text(live.start == .hold ? "Release" : "Press"), .key(key), .text("to insert ·"), .key("esc"), .text("cancels")])
    }

    enum Part: Hashable { case text(String), key(String) }

    /// Words and keycaps in one quiet line.
    static func words(_ parts: [Part]) -> some View {
        HStack(spacing: SH.Space.xs) {
            ForEach(parts, id: \.self) { part in
                switch part {
                case .text(let text): Text(text).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                case .key(let key): SHKeycap(keys: [key])
                }
            }
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// The waveform on its own, so a level redraws it alone.
private struct ComposerDictationWaveform: View {
    let meter: DictationMeter

    var body: some View {
        SHDictationWaveform(levels: meter.levels, bars: SHDictationMetrics.macBars)
    }
}

extension DictationTarget {
    /// The names `store`'s thread has touched: its newest messages read now (bounded, so the cost doesn't grow with the
    /// thread), the names worked out off the main actor when listening starts.
    static func threadNames(_ store: NativeThreadStore) -> @Sendable () async -> [String] {
        { @MainActor in
            let input = DictationThreadNames.bounded(newestFirst: store.rows.reversed().lazy.flatMap { row in
                row.turn.messages.reversed().map { message -> (arguments: String?, prose: [String]) in
                    (message.argumentsText, row.turn.isUser ? [] : message.blocks.filter { $0.kind == .text }.map(\.text))
                }
            })
            return await Task.detached(priority: .userInitiated) { input.words }.value
        }
    }
}

extension ShepherdViewModel {
    /// Settings ▸ Experiments ▸ Dictation: where pressing the key or the mic leads while Parakeet isn't on this Mac.
    func openDictationSettings() {
        settingsSection = .experiments
        experimentsPage = .dictation
        showSettings = true
    }

    /// Dictation's key and composers, from launch; the monitor does nothing while the experiment is off.
    func installDictation() {
        let controller = DictationController.shared
        controller.openSettings = { [weak self] in self?.openDictationSettings() }
        controller.covered = { [weak self] in self?.showSettings ?? false }
        controller.saveVocabulary = { [weak self] words in self?.saveDictationVocabulary(words) }
        controller.showsNewThread = { [weak self] in self?.shownDestination == .newThread }
        watchPageForDictation()
        controller.install()
        controller.driver.followLanguage()
        watchSettingsForDictation()
    }

    /// Another page coming to the front stops a composer listening behind it.
    private func watchPageForDictation() {
        withObservationTracking { _ = shownDestination } onChange: { [weak self] in
            Task { @MainActor in
                DictationController.shared.pageChanged()
                self?.watchPageForDictation()
            }
        }
    }

    /// Settings opening over the composers interrupts a run (the words stay, nothing is sent).
    private func watchSettingsForDictation() {
        withObservationTracking { _ = showSettings } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.showSettings { DictationController.shared.driver.interrupt() }
                self.watchSettingsForDictation()
            }
        }
    }

    /// Dictation's vocabulary, from this Mac's host (on connecting, and when another client changed it).
    func syncDictationVocabulary() async {
        guard let host = try? remoteHosts.thisMacHost(), host.supports(.dictationVocabulary) else { return }
        await DictationPreferences.shared.syncVocabulary(host: "local") { try await host.dictationVocabulary($0) }
    }

    /// The person saved the vocabulary in Settings: it is used at once and goes to this Mac's host (then every client).
    func saveDictationVocabulary(_ words: [String]) {
        DictationPreferences.shared.editVocabulary(words)
        Task { await syncDictationVocabulary() }
    }
}
