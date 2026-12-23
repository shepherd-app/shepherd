import Foundation
import Observation

/// Where the heard words are in the draft while listening, in UTF-16 offsets: the settling ones (drawn lighter) and the
/// caret after them.
public struct DictationDisplay: Equatable, Sendable {
    public var settling: NSRange?
    public var caret: Int

    public init(settling: NSRange?, caret: Int) {
        self.settling = settling
        self.caret = caret
    }
}

/// A composer listening, as it draws it: how it started (so the hint says how to stop), when, the level, and where the
/// words are. Its own object, so only the composer listening redraws as the words come.
@MainActor @Observable
public final class DictationLive {
    /// The hold-to-talk key's way (`hold` or `handsFree`); nil for the mic button.
    public let start: DictationKeyGesture.Mode?
    public let startedAt: Date
    public let meter: DictationMeter
    public internal(set) var display: DictationDisplay

    public init(start: DictationKeyGesture.Mode?, startedAt: Date = Date(), meter: DictationMeter? = nil,
                display: DictationDisplay = DictationDisplay(settling: nil, caret: 0)) {
        self.start = start
        self.startedAt = startedAt
        self.meter = meter ?? DictationMeter()
        self.display = display
    }
}

/// One composer listening, the same on every device: the session, the words in the draft as they come, and what stopping
/// (keep them, and send when Settings says so) or cancelling (the draft as it was) does. The composer gives it its
/// draft to read and write.
///
/// The draft belongs to the person: any change to it that this run didn't write (typing, a paste, the software keyboard,
/// a selection edit, a send) ends the run at once, keeping the draft as it stands with what had been heard by then, and
/// nothing is written or sent after it.
@MainActor
public final class DictationRun {
    public enum Ending: Equatable, Sendable {
        /// Stopped: the words kept (and sent, when asked).
        case stopped
        /// Cancelled: the draft as it was.
        case cancelled
        /// The person changed the draft: it stays as they left it.
        case edited
    }

    public let live: DictationLive
    /// How it ended, once it has.
    public private(set) var ending: Ending?
    /// Called once when it ends by itself (an edit); `stop` and `cancel` are the caller's own.
    public var onEdited: (() -> Void)?
    /// Called when the microphone stops by itself and can't go on.
    public var onLost: (() -> Void)?
    private let session: DictationSession
    private var insertion: DictationInsertion
    private let read: () -> String
    private let write: (String) -> Void
    /// The draft as this run last wrote it; anything else is the person's.
    private var written: String
    /// Arms a watch on the draft (`read` under observation tracking), so an edit ends the run as it happens.
    private let watches: Bool

    /// `draft` and `selection` are the composer's as listening begins. `watch` observes the draft for the person's edits
    /// (off in tests that drive `heard` alone).
    public init(draft: String, selection: NSRange?, engine: any SpeechToTextEngine, microphone: (any DictationMicrophone)? = nil,
                start: DictationKeyGesture.Mode?, watch: Bool = true,
                read: @escaping () -> String, write: @escaping (String) -> Void) {
        insertion = DictationInsertion(draft: draft, selection: selection)
        session = DictationSession(engine: engine, microphone: microphone)
        self.read = read
        self.write = write
        written = draft
        watches = watch
        live = DictationLive(start: start, startedAt: session.startedAt, meter: session.meter,
                             display: DictationDisplay(settling: nil, caret: insertion.caret))
        session.heard = { [weak self] heard in self?.heard(heard) }
        session.lost = { [weak self] in
            guard let self, self.ending == nil else { return }
            self.onLost?()
        }
        armWatch()
    }

    /// Whether the person changed the draft since this run last wrote it.
    private var edited: Bool { read() != written }

    private func put(_ draft: String) {
        written = draft
        write(draft)
    }

    func heard(_ heard: SpeechTranscript) {
        guard ending == nil else { return }
        if edited { return endForEdit() }
        insertion.update(heard)
        put(insertion.draft)
        live.display = DictationDisplay(settling: insertion.settlingRange, caret: insertion.caret)
    }

    private func armWatch() {
        guard watches else { return }
        withObservationTracking { _ = read() } onChange: { [weak self] in
            Task { @MainActor in self?.draftChanged() }
        }
    }

    /// The draft changed: this run's own write re-arms the watch; anything else is the person's.
    func draftChanged() {
        guard ending == nil else { return }
        if edited { endForEdit() } else { armWatch() }
    }

    private func endForEdit() {
        ending = .edited
        session.cancel()
        onEdited?()
    }

    /// Opens the microphone and starts the engine; throws `DictationSession.Problem`, or `CancellationError` when the run
    /// ended while it started.
    public func start(locale: Locale?, vocabulary: @escaping @Sendable () async -> [String]) async throws {
        try await session.start(locale: locale, vocabulary: vocabulary)
    }

    /// Stops recording at once and keeps the words. The engine's own last word on them replaces them once it has heard
    /// everything recorded, unless the draft changed since; then `send` runs when `sends`, only if the draft is still
    /// exactly what this run wrote (not edited, not sent) and has words.
    public func stop(sends: Bool, send: @escaping () -> Void) {
        guard ending == nil else { return }
        ending = .stopped
        if edited { session.cancel(); return }
        session.stopRecording()
        let committed = insertion.committed()
        put(committed)
        let (session, insertion) = (session, insertion)
        Task {
            let final = await session.finish()
            guard !self.edited else { return }
            if let final { self.put(insertion.committed(final: final)) }
            if sends, !self.edited, !self.written.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { send() }
        }
    }

    /// Stops and puts the draft back exactly as it was (unless the person already changed it).
    public func cancel() {
        guard ending == nil else { return }
        ending = .cancelled
        session.cancel()
        if !edited { put(insertion.restored) }
    }
}
