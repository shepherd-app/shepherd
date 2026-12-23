import Foundation
import Observation
import SwiftUI

/// One composer dictation can talk into: how to read and write its draft, where its caret is, how to give it the
/// keyboard, how it sends, and the words its thread adds to the vocabulary.
@MainActor
public struct DictationComposer {
    /// Which composer: a thread's or New thread's.
    public let id: String
    public let read: () -> String
    public let write: (String) -> Void
    /// The selection in UTF-16 offsets of the draft, while the field has one.
    public let selection: () -> NSRange?
    public let focus: () -> Void
    public let send: () -> Void
    /// The host the composer's thread runs on (its shared vocabulary); nil for this device's own list.
    public let host: String?
    /// The names its thread has touched, worked out off the main actor from bounded input; nil where there is no thread.
    public let threadNames: (@Sendable () async -> [String])?

    public init(id: String, read: @escaping () -> String, write: @escaping (String) -> Void, selection: @escaping () -> NSRange?,
                focus: @escaping () -> Void = {}, send: @escaping () -> Void, host: String? = nil,
                threadNames: (@Sendable () async -> [String])? = nil) {
        self.id = id
        self.read = read
        self.write = write
        self.selection = selection
        self.focus = focus
        self.send = send
        self.host = host
        self.threadNames = threadNames
    }
}

/// A composer's `id` where a device has several windows (iPad): two windows showing one thread are two composers, so only the
/// window that started a run can end it by leaving.
public enum DictationWindowKey {
    public static func composer(_ name: String, window: UUID) -> String { "\(window.uuidString)/\(name)" }
    /// Whether `key` is a composer of `window`.
    public static func belongs(_ key: String?, to window: UUID) -> Bool { key?.hasPrefix("\(window.uuidString)/") == true }
}

/// Dictation on one device, the same on the Mac, iPhone and iPad: which composer listens and its run, the hold-to-talk
/// key's gesture, and what ends a run from outside (the experiment turned off, the composer going away, the app going to
/// the back). The platform feeds it key events and tells it when a composer leaves; the composers read `live(for:)`.
///
/// A microphone that stops and can't go on ends it too, and the composer says so.
///
/// Anything that ends a run from outside keeps the words heard so far and never sends them (`interrupt`).
@MainActor @Observable
public final class DictationDriver {
    /// The composer listening, and what it draws.
    public private(set) var listening: String?
    public private(set) var live: DictationLive?
    /// Why the last try in a composer didn't listen, until its next one.
    public private(set) var problems: [String: String] = [:]

    @ObservationIgnored public let preferences: DictationPreferences
    /// The model's state (the app's `ParakeetDownload.shared`, which a fixture may replace).
    @ObservationIgnored public var parakeet: () -> ParakeetDownload
    /// Apple Speech's model state (the app's `AppleSpeechModel.shared`).
    @ObservationIgnored public var appleModel: () -> AppleSpeechModel = { .shared }
    /// Opens Settings ▸ Experiments ▸ Dictation.
    @ObservationIgnored public var openSettings: () -> Void = {}
    /// The composer the hold-to-talk key talks into now, if any.
    @ObservationIgnored public var keyTarget: () -> DictationComposer? = { nil }
    /// Whether something covers the composers (Settings, a sheet): the key starts nothing.
    @ObservationIgnored public var covered: () -> Bool = { false }
    @ObservationIgnored public var makeEngine: (DictationEngineChoice) -> any SpeechToTextEngine = { DictationEngines.engine(for: $0) }
    /// The microphone a run records from; nil for the device's.
    @ObservationIgnored public var makeMicrophone: () -> (any DictationMicrophone)? = { nil }
    /// Watches the draft for the person's edits (off in tests that write drafts without observation).
    @ObservationIgnored public var watchesDrafts = true

    @ObservationIgnored private var run: DictationRun?
    @ObservationIgnored private var composer: DictationComposer?
    @ObservationIgnored public private(set) var gesture = DictationKeyGesture()
    @ObservationIgnored private var holdTimer: Task<Void, Never>?

    public init(preferences: DictationPreferences? = nil, parakeet: (() -> ParakeetDownload)? = nil) {
        self.preferences = preferences ?? .shared
        self.parakeet = parakeet ?? { .shared }
    }

    public var enabled: Bool { preferences.settings.enabled }

    public func live(for id: String) -> DictationLive? { listening == id ? live : nil }

    // MARK: Listening

    /// The mic: listens hands-free, or stops and keeps the words.
    public func toggle(_ composer: DictationComposer) {
        if listening == composer.id { stop(); return }
        if begin(composer, mode: nil) { gesture.listeningHandsFree() }
    }

    /// Starts `composer` listening; false when it didn't (Settings opened instead, or dictation is off).
    @discardableResult
    public func begin(_ composer: DictationComposer, mode: DictationKeyGesture.Mode?) -> Bool {
        let settings = preferences.settings
        switch DictationStart.decide(settings, parakeetInstalled: parakeet().isInstalled,
                                     appleReady: appleModel().ready(for: settings.language)) {
        case .ignore: return false
        case .openSettings:
            openSettings()
            return false
        case .listen: break
        }
        if let previous = run {
            // Another composer was listening: it keeps its words; the key's gesture belongs to this start.
            self.run = nil
            previous.stop(sends: false) {}
        }
        problems[composer.id] = nil
        let run = DictationRun(draft: composer.read(), selection: composer.selection(), engine: makeEngine(settings.engine),
                               microphone: makeMicrophone(), start: mode, watch: watchesDrafts,
                               read: composer.read, write: composer.write)
        run.onEdited = { [weak self, weak run] in
            guard let self, let run, self.run === run else { return }
            self.end()
        }
        run.onLost = { [weak self, weak run] in
            guard let self, let run, self.run === run else { return }
            self.interrupt()
            self.problems[composer.id] = "The microphone stopped. Start again to keep dictating."
        }
        self.run = run
        self.composer = composer
        listening = composer.id
        live = run.live
        composer.focus()
        watchExperiment()
        AccessibilityNotification.Announcement("Listening").post()
        let listed = settings.vocabulary(forHost: composer.host)
        let names = settings.threadNames ? composer.threadNames : nil
        Task {
            do {
                // The names are worked out while the microphone already records: the start never waits on them.
                try await run.start(locale: settings.locale) { listed + (await names?() ?? []) }
            } catch is CancellationError {
            } catch DictationSession.Problem.modelMissing {
                // The model went missing (or wasn't known yet): the draft goes back and Settings offers the download.
                guard self.run === run else { return }
                self.cancel()
                if settings.engine == .apple { await self.appleModel().refresh(settings.language) }
                self.openSettings()
            } catch {
                guard self.run === run else { return }
                self.cancel()
                self.problems[composer.id] = (error as? DictationSession.Problem)?.message ?? error.localizedDescription
            }
        }
        return true
    }

    /// ✓, letting go, the mic again: stops and keeps the words (and sends them, when Settings says so).
    public func stop() {
        guard let run, let composer else { return }
        end()
        run.stop(sends: preferences.settings.whenStopped == .insertAndSend, send: composer.send)
        AccessibilityNotification.Announcement("Inserted").post()
    }

    /// Esc, ×: stops and puts the draft back exactly as it was.
    public func cancel() {
        guard let run else { return }
        end()
        run.cancel()
        AccessibilityNotification.Announcement("Dictation canceled").post()
    }

    /// Something outside ended it (the app went to the back, the window lost the keyboard, Settings or a sheet opened, the
    /// composer left the screen, the experiment went off): the words heard so far stay, and nothing is sent.
    public func interrupt() {
        guard let run else { return }
        end()
        run.stop(sends: false) {}
    }

    /// Draws `id` listening as `live` says, with no microphone or engine: the simulator fixtures' renders.
    public func showListening(_ id: String, live: DictationLive) {
        listening = id
        self.live = live
    }

    /// `id`'s composer left the screen or can't take dictation now.
    public func leave(_ id: String) {
        if listening == id { interrupt() }
    }

    /// `id`'s composer is gone for good: it leaves, and why it last didn't listen goes with it, so a later composer under
    /// the same id starts clean. A composer that can come back to show the line only leaves.
    public func forget(_ id: String) {
        leave(id)
        problems[id] = nil
    }

    private func end() {
        run = nil
        composer = nil
        listening = nil
        live = nil
        gesture.ended()
        holdTimer?.cancel()
    }

    /// Turning the experiment off, on any window or device page, ends a run.
    private func watchExperiment() {
        withObservationTracking { _ = preferences.settings.enabled } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.run != nil else { return }
                if self.enabled { self.watchExperiment() } else { self.interrupt() }
            }
        }
    }

    @ObservationIgnored private var followingLanguage = false

    /// Keeps Apple Speech's model state read for the chosen language while dictation uses Apple Speech: now, and each time
    /// the engine, language or switch changes. Off the main actor's way: the read is async.
    public func followLanguage() {
        guard !followingLanguage else { return }
        followingLanguage = true
        readAppleModel()
    }

    private func readAppleModel() {
        let settings = withObservationTracking { preferences.settings } onChange: { [weak self] in
            Task { @MainActor in self?.readAppleModel() }
        }
        guard settings.enabled, settings.engine == .apple else { return }
        let model = appleModel()
        guard model.language != settings.language || model.state == nil else { return }
        Task { await model.refresh(settings.language) }
    }

    // MARK: The hold-to-talk key

    /// The modifier keys changed: whether the hold key is down, and whether any other modifier is.
    public func modifiers(held: Bool, others: Bool, at time: TimeInterval) {
        guard enabled else { return }
        perform(gesture.modifiers(held: held, others: others, at: time))
        scheduleHold()
    }

    /// A key that isn't a modifier went down: a shortcut typed with the hold key cancels; typing while hands-free keeps
    /// the words.
    public func key() {
        guard enabled else { return }
        perform(gesture.key())
    }

    /// A click, drag or scroll: spoils a press of the hold key (⌘-click a link never starts the microphone).
    public func pointer() {
        guard enabled else { return }
        perform(gesture.pointer())
    }

    /// Esc: true when dictation took it (it was listening).
    public func escape() -> Bool {
        guard enabled else { return false }
        let action = gesture.escape()
        if action != .none { perform(action); return true }
        guard run != nil else { return false }
        cancel()
        return true
    }

    /// The hold delay passed (`DictationKeyGesture.deadline`).
    public func elapsed(at time: TimeInterval) {
        perform(gesture.elapsed(at: time))
    }

    private func scheduleHold() {
        holdTimer?.cancel()
        guard let deadline = gesture.deadline else { return }
        holdTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline - ProcessInfo.processInfo.systemUptime)))
            guard !Task.isCancelled, let self else { return }
            self.elapsed(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func perform(_ action: DictationKeyGesture.Action) {
        switch action {
        case .none: break
        case .start(let mode):
            guard !covered(), let target = keyTarget(), begin(target, mode: mode) else { gesture.ended(); return }
        case .stop: stop()
        case .cancel: cancel()
        }
    }
}
