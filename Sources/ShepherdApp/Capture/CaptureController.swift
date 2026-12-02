import AppKit
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// Screen capture on this Mac (docs/plans/screen-capture.md): the shortcut, the permissions sheet,
/// the overlay and its capsule while the screen records to video with its timeline, the key frames
/// and contact sheet made from it, and the review that hands it to a thread. Nothing is sent
/// without Send now. Also keeps the captures folder within Settings' Keep times.
@MainActor
@Observable
final class CaptureController {
    enum Phase: Equatable {
        case idle
        /// The first press without Screen Recording: the sheet says what it needs; nothing records.
        case permissions
        case recording
        /// The recording is being finished and its key frames made.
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
    @ObservationIgnored private var strokeStart: TimeInterval = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private let log = CaptureEventLog()
    /// The recorder starting or running, the capture's folder, and when it began (`CaptureClock`).
    @ObservationIgnored private var recorder: Task<CaptureRecorder, Error>?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var startHost: TimeInterval = 0
    @ObservationIgnored private var startFront: (app: String?, bundleID: String?, window: String?) = (nil, nil, nil)
    @ObservationIgnored private var cleanup: Timer?
    /// Bumped whenever a capture starts or everything closes: a finish still writing when that
    /// happens drops its result instead of opening a panel nobody asked for.
    @ObservationIgnored private var generation = 0
    /// The thread the last capture went to, and when (Send to: "The thread I last sent a capture to").
    @ObservationIgnored var lastSent: (id: AgentID, at: Date)?

    /// The live app's controller, for quitting (`applicationWillTerminate`).
    static weak var live: CaptureController?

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
        keyTap.onShortcut = { [weak self] name in self?.log.shortcut(name) }
    }

    /// Follows the experiment's switch and the shortcut's binding from now on (the live app only).
    func start() {
        guard !started else { return }
        started = true
        settings.onScreenCaptureChange = { [weak self] _ in self?.apply() }
        apply()
        followShortcut()
    }

    /// Watches the shortcut and keeps the folder tidy while the experiment is on; nothing while it is off.
    func apply() {
        if settings.screenCaptureEnabled {
            hotkey.register(keys.chord(for: .screenCapture))
            startCleanup()
        } else {
            hotkey.register(nil)
            cleanup?.invalidate()
            cleanup = nil
            // Unconditionally: a failure panel shows while the phase is already idle.
            closeAll()
        }
    }

    // MARK: Keep

    /// At once, then once a day, at background priority.
    private func startCleanup() {
        guard cleanup == nil else { return }
        runCleanup()
        let timer = Timer(timeInterval: CaptureRetention.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.runCleanup() }
        }
        timer.tolerance = CaptureRetention.interval / 10
        RunLoop.main.add(timer, forMode: .common)
        cleanup = timer
    }

    private func runCleanup() {
        let keep = settings.captureKeepVideo, root = ShepherdPaths.capturesDirectory()
        let busy = busyFolders
        Task.detached(priority: .background) { CaptureCleaner.run(root: root, keep: keep, now: Date(), excluding: busy) }
    }

    /// Captures clean-up must leave alone: the one being recorded, finished or reviewed, and the
    /// one open in the viewer.
    var busyFolders: Set<String> {
        Set([folder, review?.result.folder, CaptureViewerWindow.openFolder].compactMap { $0?.path })
    }

    // MARK: Quitting

    /// How long quitting waits for the recorder to stop before deleting what it wrote.
    static let terminateWait: TimeInterval = 1.5

    /// The app is quitting: a recording in progress is discarded, its video and folder deleted,
    /// waiting at most `terminateWait` for the stream to stop. Nothing half-written is left.
    func terminate() {
        guard phase == .recording || phase == .finishing, let folder else { return }
        let recorder = recorder
        stopRecording()
        panels.closeAll()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            if let recorder { await (try? recorder.value)?.discard() }
            done.signal()
        }
        _ = done.wait(timeout: .now() + Self.terminateWait)
        try? FileManager.default.removeItem(at: folder)
        self.recorder = nil
        self.folder = nil
        phase = .idle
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
        startHost = CaptureClock.now()
        startFront = CaptureShot.frontmost()
        showsModes = true
        keysAvailable = CaptureKeyTap.available
        if keysAvailable { keyTap.start() }
        phase = .recording
        panels.showRecording(on: screen)
        let display = CaptureShot.Display(screen)
        log.begin(screen: screen, display: display?.id, startedAt: startHost)
        log.hide(panels.recordingWindows)
        startTicker()
        // The video starts with the panels already up, so the stream leaves them out.
        let folder = ShepherdPaths.capturesDirectory().appendingPathComponent("\(Self.newID()).capture", isDirectory: true)
        self.folder = folder
        let hiding = panels.recordingWindows
        let generation = generation
        let task = Task { () throws -> CaptureRecorder in
            guard let display else { throw CaptureShotError.noDisplay }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await CaptureRecorder.start(display, hiding: hiding, to: folder.appendingPathComponent(CaptureManifest.videoFile))
        }
        recorder = task
        Task {
            do {
                _ = try await task.value
            } catch {
                guard generation == self.generation, phase == .recording else { return }
                fail(error, on: screen)
            }
        }
    }

    /// The recording couldn't start or finish: nothing is kept, and the failure note says why.
    private func fail(_ error: Error, on screen: NSScreen) {
        let folder = folder
        closeAll()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        panels.showFailure(on: screen)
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
        strokeStart = log.elapsed()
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
            // The window under the mark's middle, for the crop.
            let middle: CGPoint
            switch gesture {
            case .pin(let point): middle = point
            case .stroke(let points):
                let bounds = CaptureMarks.Stroke(points: points, at: 0).bounds
                middle = CGPoint(x: bounds.midX, y: bounds.midY)
            }
            marks.add(gesture, at: log.elapsed(), start: strokeStart, window: log.window(at: middle)?.rect)
        }
    }

    func undo() {
        guard phase == .recording else { return }
        marks.undo()
    }

    /// × or Esc: nothing is kept, the video included.
    func cancel() {
        guard phase == .recording else { return }
        closeAll()
    }

    // MARK: Finishing

    func finish() {
        guard phase == .recording, let screen, let recorder, let folder else { return }
        let end = CaptureClock.now()
        let duration = max(0, end - startHost)
        let marks = marks
        let events = log.events
        let startHost = startHost
        let front = startFront
        stopRecording()
        phase = .finishing
        panels.closeRecording()
        panels.showFinishing(on: screen)
        let ink = Self.ink()
        let chip = Self.sheetChip()
        let screenSize = screen.frame.size
        let displayName = screen.localizedName
        let executable = Bundle.main.executablePath
        let generation = generation
        let id = folder.deletingPathExtension().lastPathComponent
        Task {
            do {
                let first = try await recorder.value.stop(at: end)
                let target = CaptureManifest.Target(app: front.app, bundleID: front.bundleID, window: front.window, display: displayName,
                                                    screenWidth: screenSize.width, screenHeight: screenSize.height)
                let manifest = CaptureManifest(id: id, createdAt: Date(), duration: duration, target: target, frames: [],
                                               strokes: marks.strokes, pins: marks.pins, video: CaptureManifest.videoFile,
                                               videoOffset: max(0, first - startHost), fps: Double(CaptureRecorder.fps), events: events)
                let result = try await Task.detached(priority: .userInitiated) {
                    let output = try await CaptureBuilder.build(folder: folder, manifest: manifest, ink: ink, chip: chip, executable: executable)
                    let marked = output.manifest.frames.filter { $0.reasons.contains(.mark) }
                        .compactMap { frame in output.framePNGs[frame.number].map { (number: frame.number, png: $0) } }
                    let images = try CaptureResult.images(sheet: output.sheetPNG, frames: marked)
                    return CaptureResult(id: id, folder: folder, manifest: output.manifest, thumbnails: output.thumbnails,
                                         sheetImage: CaptureVideo.scaled(output.sheet, longest: CaptureBuilder.thumbnailPixels * 2),
                                         images: images, commands: output.commands)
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
                try? FileManager.default.removeItem(at: folder)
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
        log.stop()
        drawing = []
        shiftHeld = false
    }

    private func closeAll() {
        // Closed while recording (cancel, the switch turned off): the video and its folder go.
        if phase == .recording, let recorder {
            let folder = folder
            Task {
                await (try? recorder.value)?.discard()
                if let folder { try? FileManager.default.removeItem(at: folder) }
            }
        }
        recorder = nil
        folder = nil
        generation += 1
        failure = nil
        stopRecording()
        panels.closeAll()
        review = nil
        phase = .idle
    }

    // MARK: Viewer

    /// ▶ in the review: the recording in the viewer, over the review.
    func openViewer() {
        guard let review else { return }
        CaptureViewerWindow.open(folder: review.result.folder, overPanels: true)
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
            CaptureShot.Ink(color: NSColor(Color.sh.lantern).cgColor, pinText: fixed(Color.sh.textOnLantern),
                            pinRing: NSColor(Color.sh.bgRaised).cgColor, lineWidth: AppLayout.captureInkWidth,
                            pinDiameter: AppLayout.capturePinDiameter, fontSize: AppLayout.capturePinText)
        }
    }

    static func sheetChip() -> CaptureSheetChip {
        resolvedLight {
            CaptureSheetChip(fill: NSColor(Color.sh.bgRaised).cgColor, background: NSColor(Color.sh.bgSunken).cgColor,
                             border: NSColor(Color.sh.lineSubtle).cgColor, text: fixed(Color.sh.textPrimary),
                             inset: AppLayout.captureSheetChipInset, height: AppLayout.captureSheetChipHeight, radius: SH.Radius.s, fontSize: AppLayout.captureSheetChipText)
        }
    }

    /// `color` as the appearance being drawn now resolves it, no longer following the Mac's: text is
    /// drawn later, off the main actor, where a dynamic color would turn white in Dark Mode.
    private static func fixed(_ color: Color) -> NSColor {
        NSColor(cgColor: NSColor(color).cgColor) ?? .black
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

    /// "0:33 · 6 frames · 2 marks".
    var meta: String {
        let manifest = result.manifest
        let marks = manifest.strokes.count + manifest.pins.count
        return NativeCaptureCard(duration: CaptureSummary.clock(manifest.duration), frames: manifest.frames.count, marks: marks, note: "")
            .metaWithDuration
    }

    /// "Safari, “Checkout · acme-web”, cropped to where you clicked and drew", or the display when no app was in front.
    var source: String {
        let target = result.manifest.target
        let place = target.app.map { app in target.window.map { "\(app), “\($0)”" } ?? app } ?? target.display ?? "Screen"
        return place + (result.manifest.frames.contains { $0.crop != nil } ? ", cropped to where you clicked and drew" : "")
    }

    /// One line per key frame: "#2 0:07  Clicked “Apply”."
    var frameLines: [CaptureFrameLine] { result.manifest.frameLines() }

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
