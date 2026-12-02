import AppKit
import AVFoundation
import AVKit
import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The capture viewer (CaptureViewer): the recording with the ink drawn over it as it was at each
// moment, a timeline with a tick per key frame, and "Said and done": the key frames, the marks and
// the rest of the timeline. Opened from the review's ▶ and from a capture card in a thread.

/// One row of the viewer's side column: a moment and what happened.
struct CaptureViewerRow: Identifiable, Equatable {
    /// Unique across the column's sections ("mark-3", "event-7"): they share one lazy stack.
    var id: String
    var at: TimeInterval
    var label: String
    var text: String
}

@MainActor
@Observable
final class CaptureViewerModel {
    let folder: URL
    let manifest: CaptureManifest
    let lines: [CaptureFrameLine]
    let marks: [CaptureViewerRow]
    let events: [CaptureViewerRow]
    /// The recording; nil when there is none (`unavailable` says why).
    let player: AVPlayer?
    let unavailable: String?
    let duration: TimeInterval
    /// Capture time shown now.
    private(set) var time: TimeInterval = 0
    private(set) var playing = false
    /// Without a video, the key frames as written (ink and crop included).
    private(set) var stills: [Int: NSImage] = [:]
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ended: NSObjectProtocol?

    static let tick: TimeInterval = 1.0 / 30

    init(folder: URL) throws {
        self.folder = folder
        let manifest = try CaptureStore.read(folder)
        self.manifest = manifest
        lines = manifest.frameLines()
        let timeline = manifest.timeline
        let frames = manifest.frames
        func frameNumber(_ at: TimeInterval) -> Int? { (frames.first { $0.at >= at - 0.01 } ?? frames.last)?.number }
        marks = timeline.enumerated().filter { [.stroke, .pin].contains($0.element.kind) }.map { index, event in
            let words = event.kind == .stroke ? "Drew ✎" + CaptureSummary.circled(event.mark ?? 1) : "Pin \(event.mark ?? 1)"
            return CaptureViewerRow(id: "mark-\(index)", at: event.at, label: CaptureSummary.clock(event.at),
                                    text: words + (frameNumber(event.at).map { " on #\($0)" } ?? ""))
        }
        events = timeline.enumerated().filter { ![.stroke, .pin].contains($0.element.kind) }.map { index, event in
            let words = event.describe()
            return CaptureViewerRow(id: "event-\(index)", at: event.at, label: CaptureSummary.clock(event.at),
                                    text: words.prefix(1).uppercased() + words.dropFirst())
        }
        do {
            let asset = try CaptureVideo.asset(folder: folder, manifest: manifest)
            player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            unavailable = nil
        } catch {
            player = nil
            unavailable = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        duration = max(manifest.duration, frames.last?.at ?? 0)
        if player == nil {
            for frame in frames {
                // The manifest's name for it, checked like any capture path: inside the folder, no symlink.
                if let file = try? CapturePaths.file(frame.file.split(separator: "/").map(String.init), in: folder) {
                    stills[frame.number] = NSImage(contentsOf: file)
                }
            }
        }
        start()
    }

    private func start() {
        guard let player else { return }
        player.actionAtItemEnd = .pause
        let offset = manifest.videoOffset
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: Self.tick, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.time = min(self.duration, time.seconds + offset)
            }
        }
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem,
                                                       queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.playing = false
                self?.time = self?.duration ?? 0
            }
        }
        seek(0)
    }

    func stop() {
        player?.pause()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = nil
        playing = false
    }

    func toggle() {
        guard let player else { return }
        if playing {
            player.pause()
            playing = false
        } else {
            if time >= duration - Self.tick { seek(0) }
            player.play()
            playing = true
        }
    }

    /// To `at` (capture time). Without a video, to the key frame showing then.
    func seek(_ at: TimeInterval) {
        let target = min(max(0, at), duration)
        time = target
        guard let player else { return }
        let video = CMTime(seconds: max(0, target - manifest.videoOffset), preferredTimescale: 600)
        player.seek(to: video, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// The key frame on screen now: the last one at or before `time`.
    var currentFrame: CaptureFrameLine? {
        lines.last { $0.at <= time + Self.tick } ?? lines.first
    }

    var marksDrawn: CaptureMarks { manifest.ink(at: time) }

    /// "0:33 · 6 frames · 2 marks".
    var meta: String {
        NativeCaptureCard(duration: CaptureSummary.clock(manifest.duration), frames: manifest.frames.count,
                          marks: manifest.strokes.count + manifest.pins.count, note: "").metaWithDuration
    }

    /// "Browser, “Checkout · acme-web”, Today at 3:14 PM".
    var source: String {
        let target = manifest.target
        var parts: [String] = []
        if let app = target.app { parts.append(target.window.map { "\(app), “\($0)”" } ?? app) } else if let display = target.display {
            parts.append(display)
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        parts.append(formatter.string(from: manifest.createdAt))
        return parts.joined(separator: ", ")
    }

    var videoURL: URL? { try? CapturePaths.file(CaptureManifest.videoFile, in: folder) }
}

// MARK: The window

/// The viewer's window: one at a time, most of the screen, Esc or × closes it. Over the review
/// (a floating panel above other apps) it floats above that too.
@MainActor
enum CaptureViewerWindow {
    private static var window: NSWindow?
    /// The capture the viewer shows (canonical), which clean-up leaves alone while it is open.
    private(set) static var openFolder: URL?

    /// Only finished captures in this Mac's captures folder open: a card's path comes from a message.
    static func canOpen(_ path: String, captures: URL = ShepherdPaths.capturesDirectory()) -> Bool {
        (try? CapturePaths.folder(URL(fileURLWithPath: path), root: captures)) != nil
    }

    static func open(folder: URL, overPanels: Bool) {
        guard let checked = try? CapturePaths.folder(folder, root: ShepherdPaths.capturesDirectory()),
              let model = try? CaptureViewerModel(folder: checked) else { return }
        close()
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let share = AppLayout.captureViewerScreenShare
        let size = CGSize(width: max(AppLayout.captureViewerMinimum.width, visible.width * share),
                          height: max(AppLayout.captureViewerMinimum.height, visible.height * share))
        let window = NSWindow(contentRect: NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                                                  width: size.width, height: size.height),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
        window.isReleasedWhenClosed = false
        window.minSize = AppLayout.captureViewerMinimum
        window.title = "Capture"
        if overPanels {
            window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
        window.contentView = NSHostingView(rootView: CaptureViewer(model: model, close: { close() }))
        window.makeKeyAndOrderFront(nil)
        if !overPanels { NSApp.activate() }
        self.window = window
        openFolder = checked
    }

    static func close() {
        guard let window else { return }
        (window.contentView as? NSHostingView<CaptureViewer>)?.rootView.model.stop()
        window.orderOut(nil)
        self.window = nil
        openFolder = nil
    }

    /// Export video…: a copy of the recording where the person chooses.
    static func export(_ model: CaptureViewerModel) {
        guard let source = model.videoURL, let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Capture \(model.manifest.id).mov"
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.copyItem(at: source, to: url)
        }
    }
}

// MARK: The view

struct CaptureViewer: View {
    let model: CaptureViewerModel
    var close: () -> Void = {}

    var body: some View {
        let sh = Color.sh
        VStack(spacing: 0) {
            header
            SHHairline()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    stage
                    SHHairline()
                    CaptureViewerBar(model: model)
                }
                SHHairline(.vertical)
                CaptureSaidAndDone(model: model)
                    .frame(width: AppLayout.captureViewerSideWidth)
            }
        }
        .background(sh.bgWindow)
        .foregroundStyle(sh.textPrimary)
    }

    private var header: some View {
        let sh = Color.sh
        return HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
            Text("Capture").font(.sh(.title))
            Text(model.meta).font(.sh(.ui)).foregroundStyle(sh.textSecondary)
            Text(model.source).font(.sh(.ui)).foregroundStyle(sh.textTertiary).lineLimit(1)
            Spacer(minLength: SH.Space.l)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.folder]) }
                .buttonStyle(.sh(.ghost))
            if model.videoURL != nil {
                Button("Export video…") { CaptureViewerWindow.export(model) }
                    .buttonStyle(.sh(.ghost))
            }
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(.shIcon)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close the viewer")
                .help("Close")
        }
        .padding(.horizontal, SH.Space.xxl)
        .padding(.vertical, SH.Space.l)
    }

    /// The picture: the video with the ink over it, or the key frame when there is no video.
    private var stage: some View {
        let sh = Color.sh
        return ZStack {
            sh.bgSunken
            if let player = model.player {
                let target = model.manifest.target
                let pixels = CGSize(width: max(1, target.pixelWidth), height: max(1, target.pixelHeight))
                GeometryReader { proxy in
                    let fitted = CaptureVideo.fit(pixels, in: CGRect(origin: .zero, size: proxy.size))
                    ZStack(alignment: .topLeading) {
                        CapturePlayerView(player: player)
                            .frame(width: fitted.width, height: fitted.height)
                        CaptureInkCanvas(marks: model.marksDrawn, scale: target.screenWidth > 0 ? fitted.width / target.screenWidth : 1)
                            .frame(width: fitted.width, height: fitted.height)
                    }
                    .shBorder(sh.lineSubtle, radius: 0)
                    .offset(x: fitted.minX, y: fitted.minY)
                }
                .padding(SH.Space.xxxl)
                .accessibilityElement()
                .accessibilityLabel("The recording at \(CaptureSummary.clock(model.time))")
            } else if let frame = model.currentFrame, let image = model.stills[frame.number] {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .shBorder(sh.lineSubtle, radius: 0)
                    .padding(SH.Space.xxxl)
                    .accessibilityLabel("Frame \(frame.number) at \(CaptureSummary.clock(frame.at)). \(frame.text)")
            } else {
                Text(model.unavailable ?? "Nothing to show.").font(.sh(.ui)).foregroundStyle(sh.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The video, through AVKit's player view without its own controls (the bar below is the viewer's).
struct CapturePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// Strokes and pins in the screen's points, drawn at `scale` (the view's points per screen point).
struct CaptureInkCanvas: View {
    let marks: CaptureMarks
    var drawing: [CGPoint] = []
    var scale: CGFloat = 1

    var body: some View {
        Canvas { context, _ in
            let ink = Color.sh.lantern
            let style = StrokeStyle(lineWidth: AppLayout.captureInkWidth * scale, lineCap: .round, lineJoin: .round)
            func path(_ points: [CGPoint]) -> Path { CaptureInkLayer.path(points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }) }
            for stroke in marks.strokes { context.stroke(path(stroke.points), with: .color(ink), style: style) }
            if drawing.count > 1, CaptureGesture.movedFar(drawing) { context.stroke(path(drawing), with: .color(ink), style: style) }
            for pin in marks.pins {
                let d = AppLayout.capturePinDiameter * scale
                let center = CGPoint(x: pin.point.x * scale, y: pin.point.y * scale)
                let rect = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
                context.fill(Path(ellipseIn: rect), with: .color(ink))
                context.stroke(Path(ellipseIn: rect), with: .color(Color.sh.bgRaised), lineWidth: d / 12)
                context.draw(Text("\(pin.number)").font(.shSans(AppLayout.capturePinText * scale, .semibold))
                    .foregroundStyle(Color.sh.textOnLantern), at: center)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // The ink is the light appearance's deep orange, as the frames draw it.
        .environment(\.colorScheme, .light)
    }
}

/// Play, the time, and the scrubber with a tick per key frame (ink-colored where marks first show).
struct CaptureViewerBar: View {
    let model: CaptureViewerModel

    var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.l) {
            Button(action: model.toggle) {
                ZStack {
                    Image(systemName: "play.fill").opacity(model.playing ? 0 : 1)
                    Image(systemName: "pause.fill").opacity(model.playing ? 1 : 0)
                }
                .frame(width: AppLayout.captureViewerPlay, height: AppLayout.captureViewerPlay)
                .background(sh.bgRaised, in: Circle())
                .overlay(Circle().strokeBorder(sh.lineStrong))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(model.player == nil)
            .help(model.player == nil ? (model.unavailable ?? "No video") : (model.playing ? "Pause" : "Play"))
            .accessibilityLabel(model.playing ? "Pause" : "Play")
            Text(CaptureSummary.clock(model.time) + " / " + CaptureSummary.clock(model.duration))
                .font(.sh(.ui))
                .monospacedDigit()
                .foregroundStyle(sh.textSecondary)
            CaptureScrubber(time: model.time, duration: model.duration, ticks: model.lines, seek: model.seek)
        }
        .padding(.horizontal, SH.Space.xxl)
        .frame(height: AppLayout.captureViewerBarHeight)
        .background(sh.bgWindow)
    }
}

struct CaptureScrubber: View {
    let time: TimeInterval
    let duration: TimeInterval
    let ticks: [CaptureFrameLine]
    let seek: (TimeInterval) -> Void

    var body: some View {
        let sh = Color.sh
        GeometryReader { proxy in
            let width = proxy.size.width
            let share = duration > 0 ? min(1, max(0, time / duration)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(sh.bgSunken).frame(height: AppLayout.captureViewerTrack)
                    .overlay(Capsule().strokeBorder(sh.lineSubtle))
                Capsule().fill(sh.lineStrong).frame(width: width * share, height: AppLayout.captureViewerTrack)
                ForEach(ticks) { tick in
                    Rectangle()
                        .fill(tick.marked ? sh.lantern : sh.textTertiary)
                        .frame(width: AppLayout.captureViewerTickWidth, height: AppLayout.captureViewerTick)
                        .offset(x: duration > 0 ? width * tick.at / duration - AppLayout.captureViewerTickWidth / 2 : 0)
                }
                Circle()
                    .fill(sh.bgRaised)
                    .overlay(Circle().strokeBorder(sh.lineStrong))
                    .frame(width: AppLayout.captureViewerKnob, height: AppLayout.captureViewerKnob)
                    .offset(x: width * share - AppLayout.captureViewerKnob / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard width > 0 else { return }
                seek(duration * min(1, max(0, value.location.x / width)))
            })
        }
        .frame(height: SH.Height.touch)
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .accessibilityValue("\(CaptureSummary.clock(time)) of \(CaptureSummary.clock(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: seek(time + 1)
            case .decrement: seek(time - 1)
            @unknown default: break
            }
        }
    }
}

/// The side column: the key frames ("Said and done"), the marks, and the rest of the timeline. A row seeks there.
struct CaptureSaidAndDone: View {
    let model: CaptureViewerModel

    var body: some View {
        let current = model.currentFrame?.number
        ScrollView {
            LazyVStack(alignment: .leading, spacing: SH.Space.xxs) {
                section("Said and done")
                ForEach(model.lines, id: \.rowID) { line in
                    row(label: line.label, text: line.text, selected: line.number == current) { model.seek(line.at) }
                }
                if !model.marks.isEmpty {
                    section("Marks")
                    ForEach(model.marks) { mark in
                        row(label: mark.label, text: mark.text, selected: false) { model.seek(mark.at) }
                    }
                }
                if !model.events.isEmpty {
                    section("Timeline")
                    ForEach(model.events) { event in
                        row(label: event.label, text: event.text, selected: false) { model.seek(event.at) }
                    }
                }
            }
            .padding(SH.Space.l)
        }
        .background(Color.sh.bgWindow)
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(.sh(.ui))
            .foregroundStyle(Color.sh.textTertiary)
            .padding(.horizontal, SH.Space.m)
            .padding(.top, SH.Space.l)
            .padding(.bottom, SH.Space.xs)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(label: String, text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        let sh = Color.sh
        return Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                Text(label)
                    .font(.sh(.ui))
                    .monospacedDigit()
                    .foregroundStyle(sh.textTertiary)
                    .frame(width: AppLayout.captureLineLabelWidth, alignment: .leading)
                Text(text)
                    .font(.sh(.ui))
                    .foregroundStyle(sh.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SH.Space.m)
            .padding(.vertical, SH.Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: selected))
        .accessibilityLabel("\(label), \(text)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
