import AppKit
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// Screen capture on this Mac (docs/plans/screen-capture.md, P1): the shortcut, the permissions
/// sheet, the overlay and its capsule while recording, the one screenshot with the ink drawn on,
/// and the review that hands it to a thread. Nothing is sent without Send now.
@MainActor
@Observable
final class CaptureController {
    enum Phase: Equatable {
        case idle
        /// The first press without Screen Recording: the sheet says what it needs; nothing records.
        case permissions
        case recording
        /// The screenshot is being taken and written.
        case finishing
        case review
    }

    private(set) var phase: Phase = .idle
    /// Recording: when it started (for the capsule's timer), and the marks so far.
    private(set) var startedAt = Date()
    private(set) var marks = CaptureMarks()
    /// The stroke being drawn right now, in the overlay's points.
    private(set) var drawing: [CGPoint] = []
    /// ⇧ is down: the overlay takes the pointer.
    private(set) var shiftHeld = false
    /// The capsule shows its mode picker for the first seconds, or while the pointer is on it.
    private(set) var showsModes = true
    var capsuleHovered = false { didSet { updateModes() } }
    /// Esc and ⌘Z work while recording (Accessibility lets Shepherd tap the keys).
    private(set) var keysAvailable = false
    /// Why the last finish failed, shown in the capsule's place until the next capture.
    private(set) var failure: String?
    private(set) var review: CaptureReviewModel?

    let permissions = ComputerUsePermissions()

    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored let keys: KeybindingsStore
    @ObservationIgnored weak var vm: ShepherdViewModel?
    @ObservationIgnored private let hotkey = CaptureHotkey()
    @ObservationIgnored private let keyTap = CaptureKeyTap()
    @ObservationIgnored private lazy var panels = CapturePanels(controller: self)
    @ObservationIgnored private var screen: NSScreen?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var gestureStart: TimeInterval = 0
    @ObservationIgnored private var started = false
    /// Bumped whenever a capture starts or everything closes: a finish still writing when that
    /// happens drops its result instead of opening a panel nobody asked for.
    @ObservationIgnored private var generation = 0
    /// The thread the last capture went to, and when (Send to: "The thread I last sent a capture to").
    @ObservationIgnored var lastSent: (id: AgentID, at: Date)?

    /// How long the mode picker shows after recording starts.
    static let modesSeconds: TimeInterval = 3.5
    /// A finish within this of the start is a double press, not a capture.
    static let minimumSeconds: TimeInterval = BothCommandDetector.debounce

    init(settings: AppSettings, keys: KeybindingsStore? = nil, vm: ShepherdViewModel? = nil) {
        self.settings = settings
        self.keys = keys ?? .shared
        self.vm = vm
        hotkey.onFire = { [weak self] in self?.shortcut() }
        keyTap.onEscape = { [weak self] in self?.cancel() }
        keyTap.onUndo = { [weak self] in self?.undo() }
    }

    /// Follows the experiment's switch and the shortcut's binding from now on (the live app only).
    func start() {
        guard !started else { return }
        started = true
        settings.onScreenCaptureChange = { [weak self] _ in self?.apply() }
        apply()
        followShortcut()
    }

    /// Watches the shortcut while the experiment is on, nothing while it is off.
    func apply() {
        if settings.screenCaptureEnabled {
            hotkey.register(keys.chord(for: .screenCapture))
        } else {
            hotkey.register(nil)
            // Unconditionally: a failure panel shows while the phase is already idle.
            closeAll()
        }
    }

    private func followShortcut() {
        withObservationTracking { _ = keys.chord(for: .screenCapture) } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.apply()
                self?.followShortcut()
            }
        }
    }

    /// The shortcut's text, as the capsule and Settings show it ("⌘ ⌘").
    var shortcutDisplay: String { keys.display(.screenCapture) }

    // MARK: The shortcut

    func shortcut() {
        // Settings ▸ Keyboard is recording a new shortcut: the press is for it.
        guard !keys.isRecording else { return }
        switch phase {
        case .idle:
            permissions.refresh()
            permissions.screenRecording ? begin() : showPermissions()
        case .permissions:
            // Granted since the sheet opened: close it and record (never left on screen, nor in the shot).
            permissions.refresh()
            if permissions.screenRecording { startFromPermissions() }
        case .recording:
            guard Date().timeIntervalSince(startedAt) >= Self.minimumSeconds else { return }
            finish()
        case .finishing:
            break
        case .review:
            panels.focusReview()
        }
    }

    // MARK: Permissions

    private func showPermissions() {
        phase = .permissions
        panels.showPermissions(on: Self.screenUnderPointer())
    }

    /// The sheet's Start capture: records once Screen Recording is on; until then asks macOS.
    func startFromPermissions() {
        permissions.refresh()
        if permissions.screenRecording {
            panels.closePermissions()
            phase = .idle
            begin()
        } else {
            permissions.requestScreenRecording()
        }
    }

    func dismissPermissions() {
        panels.closePermissions()
        phase = .idle
    }

    // MARK: Recording

    private func begin() {
        generation += 1
        panels.closeFailure()
        let screen = Self.screenUnderPointer()
        self.screen = screen
        marks = CaptureMarks()
        drawing = []
        failure = nil
        startedAt = Date()
        showsModes = true
        keysAvailable = CaptureKeyTap.available
        if keysAvailable { keyTap.start() }
        phase = .recording
        panels.showRecording(on: screen)
        startTicker()
    }

    /// Reads ⇧ (no permission needed) and ends the mode picker's time.
    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: CaptureHotkey.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        let shift = NSEvent.modifierFlags.contains(.shift)
        if shift != shiftHeld { shiftHeld = shift }
        panels.overlayTakesPointer(shiftHeld || !drawing.isEmpty)
        updateModes()
    }

    private func updateModes() {
        let shows = capsuleHovered || Date().timeIntervalSince(startedAt) < Self.modesSeconds
        if shows != showsModes { showsModes = shows }
    }

    /// A ⇧-press on the overlay began, moved, or ended (overlay points, top-left origin).
    func pointerDown(_ point: CGPoint) {
        guard phase == .recording else { return }
        gestureStart = ProcessInfo.processInfo.systemUptime
        drawing = [point]
    }

    func pointerDragged(_ point: CGPoint) {
        guard phase == .recording, !drawing.isEmpty else { return }
        drawing.append(point)
    }

    func pointerUp(_ point: CGPoint) {
        guard phase == .recording, !drawing.isEmpty else { return }
        var points = drawing
        if points.last != point { points.append(point) }
        drawing = []
        let duration = ProcessInfo.processInfo.systemUptime - gestureStart
        if let gesture = CaptureGesture.classify(points, duration: duration) {
            marks.add(gesture, at: Date().timeIntervalSince(startedAt))
        }
    }

    func undo() {
        guard phase == .recording else { return }
        marks.undo()
    }

    /// × or Esc: nothing is kept.
    func cancel() {
        guard phase == .recording else { return }
        closeAll()
    }

    // MARK: Finishing

    func finish() {
        guard phase == .recording, let screen else { return }
        let duration = Date().timeIntervalSince(startedAt)
        let marks = marks
        stopRecording()
        phase = .finishing
        let hiding = panels.recordingWindows
        panels.closeRecording()
        let front = CaptureShot.frontmost()
        let ink = Self.ink()
        let chip = Self.sheetChip()
        let screenSize = screen.frame.size
        let displayName = screen.localizedName
        let display = CaptureShot.Display(screen)
        let captures = ShepherdPaths.capturesDirectory()
        let generation = generation
        Task {
            do {
                guard let display else { throw CaptureShotError.noDisplay }
                let shot = try await CaptureShot.screenshot(of: display, hiding: hiding)
                let id = Self.newID()
                let result = try await Task.detached(priority: .userInitiated) {
                    let frame = CaptureShot.draw(marks, on: shot, screen: screenSize, ink: ink)
                    let sheet = CaptureShot.contactSheet(frame, chip: chip)
                    let target = CaptureManifest.Target(app: front.app, bundleID: front.bundleID, window: front.window, display: displayName,
                                                        screenWidth: screenSize.width, screenHeight: screenSize.height,
                                                        pixelWidth: shot.width, pixelHeight: shot.height)
                    let manifest = CaptureManifest(id: id, createdAt: Date(), duration: duration, target: target,
                                                   frames: [.init(number: 1, at: duration, file: "frames/frame-01.png")],
                                                   strokes: marks.strokes, pins: marks.pins)
                    let (folder, image) = try CaptureShot.write(frame: frame, sheet: sheet, manifest: manifest, into: captures)
                    return CaptureResult(id: id, folder: folder, manifest: manifest, frame: frame, sheet: image)
                }.value
                // Cancelled, turned off or restarted meanwhile: keep nothing.
                guard generation == self.generation else {
                    try? FileManager.default.removeItem(at: result.folder)
                    return
                }
                showReview(result)
            } catch {
                guard generation == self.generation else { return }
                phase = .idle
                failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                panels.showFailure(on: screen)
            }
        }
    }

    func dismissFailure() {
        failure = nil
        panels.closeFailure()
    }

    private func showReview(_ result: CaptureResult) {
        let model = CaptureReviewModel(result: result)
        if let vm {
            model.fill(threads: vm.captureThreads(), spaces: vm.captureSpaces(),
                       suggested: CaptureRouting.suggestion(rule: settings.captureSendTo, focused: vm.selectedAgentID,
                                                            lastSent: lastSent, recent: vm.captureThreads().map(\.id), now: Date()))
        }
        review = model
        phase = .review
        panels.showReview(model, on: screen ?? Self.screenUnderPointer())
    }

    // MARK: Review

    /// Discard (esc, ×): nothing goes to a thread, and the capture's folder goes too.
    func discard() {
        if let folder = review?.result.folder { try? FileManager.default.removeItem(at: folder) }
        closeAll()
    }

    /// ↩ Add to draft: the capture waits in that thread's composer, and Shepherd comes forward to it.
    func addToDraft() {
        guard let review, let destination = review.destination, !review.sending, let vm else { return }
        review.sending = true
        review.error = nil
        Task {
            defer { review.sending = false }
            do {
                let id = try await vm.addCaptureToDraft(review.result, note: review.note, to: destination)
                lastSent = (id, Date())
                closeAll()
            } catch {
                review.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    /// ⌘↩ Send now: through the thread's ordinary send, queued if the agent is busy.
    func sendNow() {
        guard let review, let destination = review.destination, !review.sending, let vm else { return }
        review.sending = true
        review.error = nil
        Task {
            defer { review.sending = false }
            do {
                let id = try await vm.sendCapture(review.result, note: review.note, to: destination)
                lastSent = (id, Date())
                closeAll()
            } catch {
                review.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    // MARK: Closing

    private func stopRecording() {
        ticker?.invalidate()
        ticker = nil
        keyTap.stop()
        drawing = []
        shiftHeld = false
    }

    private func closeAll() {
        generation += 1
        failure = nil
        stopRecording()
        panels.closeAll()
        review = nil
        phase = .idle
    }

    // MARK: Helpers

    static func screenUnderPointer() -> NSScreen {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// "7f3a2c1e", short and unique enough for a folder name.
    static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    /// The ink as the light appearance draws it (CaptureRecording's deep orange, `lantern`),
    /// whatever the Mac's appearance, so the frame matches what was drawn on screen.
    static func ink() -> CaptureShot.Ink {
        resolvedLight {
            CaptureShot.Ink(color: NSColor(Color.sh.lantern).cgColor, pinText: NSColor(Color.sh.textOnLantern),
                            pinRing: NSColor(Color.sh.bgRaised).cgColor, lineWidth: AppLayout.captureInkWidth,
                            pinDiameter: AppLayout.capturePinDiameter, fontSize: AppLayout.capturePinText)
        }
    }

    static func sheetChip() -> CaptureSheetChip {
        resolvedLight {
            CaptureSheetChip(fill: NSColor(Color.sh.bgRaised).cgColor, text: NSColor(Color.sh.textPrimary),
                             inset: AppLayout.captureSheetChipInset, width: AppLayout.captureSheetChipWidth,
                             height: AppLayout.captureSheetChipHeight, radius: SH.Radius.s, fontSize: AppLayout.captureSheetChipText)
        }
    }

    private static func resolvedLight<T>(_ body: () -> T) -> T {
        var value: T?
        (NSAppearance(named: .aqua) ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance { value = body() }
        return value!
    }
}

/// The review panel's state (CaptureReview, CaptureDestination): the capture, the note, and the
/// thread it goes to.
@MainActor
@Observable
final class CaptureReviewModel {
    struct Thread: Identifiable, Equatable {
        var id: AgentID
        var name: String
        /// "payments, running", "docs, 12m".
        var detail: String
        var spaceID: SpaceID
    }

    struct Space: Identifiable, Equatable {
        var id: SpaceID
        var name: String
    }

    enum Destination: Equatable {
        case thread(AgentID)
        case newThread(SpaceID)
    }

    let result: CaptureResult
    var note = ""
    var destination: Destination?
    private(set) var suggested: AgentID?
    private(set) var threads: [Thread] = []
    private(set) var spaces: [Space] = []
    var sending = false
    var error: String?

    init(result: CaptureResult) {
        self.result = result
    }

    func fill(threads: [Thread], spaces: [Space], suggested: AgentID?) {
        self.threads = threads
        self.spaces = spaces
        self.suggested = suggested
        if let suggested {
            destination = .thread(suggested)
        } else if let first = threads.first {
            destination = .thread(first.id)
        } else if let space = spaces.first {
            destination = .newThread(space.id)
        }
    }

    /// "Capture", "0:14 · 1 frame · 2 marks".
    var meta: String {
        let manifest = result.manifest
        let marks = manifest.strokes.count + manifest.pins.count
        return NativeCaptureCard(duration: CaptureSummary.clock(manifest.duration), frames: manifest.frames.count, marks: marks, note: "")
            .metaWithDuration
    }

    /// "Safari, “Checkout · acme-web”", or the display when no app was in front.
    var source: String {
        let target = result.manifest.target
        guard let app = target.app else { return target.display ?? "Screen" }
        return target.window.map { "\(app), “\($0)”" } ?? app
    }

    /// The frame's one line: "1 mark, 1 pin", or what to do when there are none.
    var frameLine: String {
        CaptureMarks.summary(strokes: result.manifest.strokes.count, pins: result.manifest.pins.count)
            .map { "Drew \($0)." } ?? "No marks. Say what to look at in the note."
    }

    var frameTime: String { CaptureSummary.clock(result.manifest.frames.first?.at ?? result.manifest.duration) }

    /// The thread the capture is going to, as the To field shows it.
    var destinationTitle: String {
        switch destination {
        case .thread(let id)?: threads.first { $0.id == id }?.name ?? "That thread"
        case .newThread(let id)?: "New thread in " + (spaces.first { $0.id == id }?.name ?? "the space")
        case nil: "Choose a thread"
        }
    }

    var destinationDetail: String? {
        switch destination {
        case .thread(let id)?: threads.first { $0.id == id }?.detail
        case .newThread?: "The capture is its first message"
        case nil: nil
        }
    }

    var destinationIsSuggested: Bool {
        if case .thread(let id)? = destination { return id == suggested }
        return false
    }

    var suggestedThread: Thread? { suggested.flatMap { id in threads.first { $0.id == id } } }
    var recentThreads: [Thread] { threads.filter { $0.id != suggested } }

    /// The space "New thread in <space>" starts in: the suggested thread's, else the first.
    var homeSpace: Space? {
        let id = suggestedThread?.spaceID ?? threads.first?.spaceID
        return spaces.first { $0.id == id } ?? spaces.first
    }

    var canSend: Bool { destination != nil && !sending }
}

extension NativeCaptureCard {
    /// "0:14 · 1 frame · 2 marks": the review's header.
    var metaWithDuration: String { duration + " · " + meta }
}
