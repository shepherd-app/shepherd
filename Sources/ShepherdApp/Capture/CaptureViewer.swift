import AppKit
import AVFoundation
import AVKit
import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// A capture as the person sees it: a video. The review plays it inline, the viewer (CaptureViewer)
// plays it with the timeline of what was said and done beside it. The ink is drawn over the video
// as it was at each moment. Key frames and the contact sheet are the agent's alone.

// MARK: Playback

/// One capture's video, its time and whether it plays, shared by the review and the viewer.
@MainActor
@Observable
final class CapturePlayback {
    let folder: URL
    let manifest: CaptureManifest
    /// The recording; nil when there is none (`unavailable` says why).
    let player: AVPlayer?
    let unavailable: String?
    /// The video's first frame (`poster.jpg`), shown until it plays.
    let poster: NSImage?
    let duration: TimeInterval
    /// Capture time shown now.
    private(set) var time: TimeInterval = 0
    private(set) var playing = false
    /// It has played since it opened: the poster gives way to the video.
    private(set) var started = false
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ended: NSObjectProtocol?

    static let tick: TimeInterval = 1.0 / 30

    init(folder: URL, manifest: CaptureManifest, poster: CGImage? = nil) {
        self.folder = folder
        self.manifest = manifest
        do {
            let asset = try CaptureVideo.asset(folder: folder, manifest: manifest)
            player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            unavailable = nil
        } catch {
            player = nil
            unavailable = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        if let poster {
            self.poster = NSImage(cgImage: poster, size: .zero)
        } else {
            self.poster = (try? CapturePaths.file(CaptureBuilder.posterFile, in: folder)).flatMap(NSImage.init(contentsOf:))
        }
        duration = max(manifest.duration, manifest.frames.last?.at ?? 0)
        observe()
    }

    convenience init(folder: URL) throws {
        self.init(folder: folder, manifest: try CaptureStore.read(folder))
    }

    private func observe() {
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
        started = true
        if playing {
            player.pause()
            playing = false
        } else {
            if time >= duration - Self.tick { seek(0) }
            player.play()
            playing = true
        }
    }

    /// To `at` (capture time); the video shows from then on.
    func seek(_ at: TimeInterval) {
        let target = min(max(0, at), duration)
        time = target
        guard let player else { return }
        if target > 0 { started = true }
        let video = CMTime(seconds: max(0, target - manifest.videoOffset), preferredTimescale: 600)
        player.seek(to: video, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    var marksDrawn: CaptureMarks { manifest.ink(at: time) }

    var videoURL: URL? { try? CapturePaths.file(CaptureManifest.videoFile, in: folder) }

    /// "0:33 · 2 marks": what a capture is to the person, never its frames.
    static func meta(_ manifest: CaptureManifest) -> String {
        let duration = CaptureSummary.clock(manifest.duration)
        return CaptureMarks.summary(strokes: manifest.strokes.count, pins: manifest.pins.count)
            .map { duration + " · " + $0.replacingOccurrences(of: ", ", with: " · ") } ?? duration
    }
}

/// The video with its ink: the poster and ▶ until it plays, then the player. Clicking it plays or pauses.
struct CaptureVideoStage: View {
    let playback: CapturePlayback

    var body: some View {
        let sh = Color.sh
        let target = playback.manifest.target
        let pixels = CGSize(width: max(1, target.pixelWidth), height: max(1, target.pixelHeight))
        GeometryReader { proxy in
            let fitted = CaptureVideo.fit(pixels, in: CGRect(origin: .zero, size: proxy.size))
            ZStack(alignment: .topLeading) {
                if let player = playback.player, playback.started {
                    CapturePlayerView(player: player).frame(width: fitted.width, height: fitted.height)
                    CaptureInkCanvas(marks: playback.marksDrawn, scale: target.screenWidth > 0 ? fitted.width / target.screenWidth : 1)
                        .frame(width: fitted.width, height: fitted.height)
                } else if let poster = playback.poster {
                    Image(nsImage: poster).resizable().frame(width: fitted.width, height: fitted.height)
                } else {
                    sh.bgSunken.frame(width: fitted.width, height: fitted.height)
                }
                if playback.player != nil, !playback.playing {
                    playButton.frame(width: fitted.width, height: fitted.height)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: SH.Radius.m))
            .shBorder(sh.lineSubtle, radius: SH.Radius.m)
            .contentShape(Rectangle())
            .onTapGesture { playback.toggle() }
            .offset(x: fitted.minX, y: fitted.minY)
        }
        .accessibilityElement()
        .accessibilityLabel(playback.player == nil ? (playback.unavailable ?? "No video")
                            : "The recording, \(CaptureSummary.clock(playback.time)) of \(CaptureSummary.clock(playback.duration))")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(playback.player == nil ? "" : (playback.playing ? "Pauses it" : "Plays it"))
        .accessibilityAction { playback.toggle() }
    }

    /// The ▶ over the paused video.
    private var playButton: some View {
        Button(action: playback.toggle) {
            SHGlyph.capture.image
                .font(.shSans(AppLayout.captureStagePlayGlyph))
                .foregroundStyle(Color.sh.textPrimary)
                .frame(width: AppLayout.captureStagePlay, height: AppLayout.captureStagePlay)
                .background(Color.sh.bgRaised, in: Circle())
                .shPopover(radius: AppLayout.captureStagePlay / 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play the recording")
    }
}

// MARK: The viewer

/// One row of the viewer's "Said and done": a sentence, or something done, at a moment.
struct CaptureViewerRow: Identifiable, Equatable {
    enum Kind: Equatable { case said, flag, done, mark }
    var id: String
    var at: TimeInterval
    var kind: Kind
    var text: String

    var label: String { CaptureSummary.clock(at) }
}

/// A tick on the viewer's timeline: ink-colored for marks and flags.
struct CaptureViewerTick: Identifiable, Equatable {
    var id: String
    var at: TimeInterval
    var emphasized: Bool
}

@MainActor
@Observable
final class CaptureViewerModel {
    let playback: CapturePlayback
    let rows: [CaptureViewerRow]
    let ticks: [CaptureViewerTick]

    init(folder: URL) throws {
        let playback = try CapturePlayback(folder: folder)
        self.playback = playback
        rows = Self.rows(playback.manifest)
        ticks = Self.ticks(playback.manifest)
    }

    /// What was said and done, in time order: each sentence (⚑ when it is a flag word), each
    /// click, mark, shortcut and window change.
    static func rows(_ manifest: CaptureManifest) -> [CaptureViewerRow] {
        var rows = manifest.sentences.enumerated().map { index, sentence in
            let flag = CaptureSpeech.isFlag(sentence.text)
            return CaptureViewerRow(id: "said-\(index)", at: sentence.start, kind: flag ? .flag : .said, text: "“\(sentence.text)”")
        }
        for (index, event) in manifest.timeline.enumerated() {
            let words = event.describe()
            let kind: CaptureViewerRow.Kind = [.stroke, .pin].contains(event.kind) ? .mark : .done
            rows.append(CaptureViewerRow(id: "done-\(index)", at: event.at, kind: kind, text: words.prefix(1).uppercased() + words.dropFirst()))
        }
        return rows.enumerated().sorted { $0.element.at == $1.element.at ? $0.offset < $1.offset : $0.element.at < $1.element.at }.map(\.element)
    }

    /// Marks and flags (ink-colored), and clicks.
    static func ticks(_ manifest: CaptureManifest) -> [CaptureViewerTick] {
        var ticks = manifest.timeline.enumerated().compactMap { index, event -> CaptureViewerTick? in
            switch event.kind {
            case .stroke, .pin: CaptureViewerTick(id: "mark-\(index)", at: event.at, emphasized: true)
            case .click: CaptureViewerTick(id: "click-\(index)", at: event.at, emphasized: false)
            default: nil
            }
        }
        ticks += manifest.sentences.enumerated().filter { CaptureSpeech.isFlag($0.element.text) }.map {
            CaptureViewerTick(id: "flag-\($0.offset)", at: $0.element.start, emphasized: true)
        }
        return ticks
    }

    /// The sentence being spoken now: started, and the next not yet.
    static func speaking(at time: TimeInterval, rows: [CaptureViewerRow]) -> String? {
        let said = rows.filter { $0.kind == .said || $0.kind == .flag }
        guard let index = said.lastIndex(where: { $0.at <= time + CapturePlayback.tick }) else { return nil }
        return said[index].id
    }

    var speaking: String? { Self.speaking(at: playback.time, rows: rows) }

    var meta: String { CapturePlayback.meta(playback.manifest) }

    /// "Browser, “Checkout · acme-web”, Today at 3:14 PM".
    var source: String {
        let target = playback.manifest.target
        var parts: [String] = []
        if let app = target.app { parts.append(target.window.map { "\(app), “\($0)”" } ?? app) } else if let display = target.display {
            parts.append(display)
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        parts.append(formatter.string(from: playback.manifest.createdAt))
        return parts.joined(separator: ", ")
    }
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
        (window.contentView as? NSHostingView<CaptureViewer>)?.rootView.model.playback.stop()
        window.orderOut(nil)
        self.window = nil
        openFolder = nil
    }

    /// Export video…: a copy of the recording where the person chooses.
    static func export(_ model: CaptureViewerModel) {
        guard let source = model.playback.videoURL, let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Capture \(model.playback.manifest.id).mov"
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
                    ZStack {
                        sh.bgSunken
                        if model.playback.player == nil, model.playback.poster == nil {
                            Text(model.playback.unavailable ?? "Nothing to show.").font(.sh(.ui)).foregroundStyle(sh.textSecondary)
                        } else {
                            CaptureVideoStage(playback: model.playback).padding(SH.Space.xxxl)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.playback.folder]) }
                .buttonStyle(.sh(.ghost))
            if model.playback.videoURL != nil {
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
}

/// The video, through AVKit's player view without its own controls (the viewer and the review draw theirs).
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

/// Play, the time, and the scrubber with a tick per mark, flag and click.
struct CaptureViewerBar: View {
    let model: CaptureViewerModel

    var body: some View {
        let sh = Color.sh
        let playback = model.playback
        HStack(spacing: SH.Space.l) {
            Button(action: playback.toggle) {
                ZStack {
                    Image(systemName: "play.fill").opacity(playback.playing ? 0 : 1)
                    Image(systemName: "pause.fill").opacity(playback.playing ? 1 : 0)
                }
                .frame(width: AppLayout.captureViewerPlay, height: AppLayout.captureViewerPlay)
                .background(sh.bgRaised, in: Circle())
                .overlay(Circle().strokeBorder(sh.lineStrong))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(playback.player == nil)
            .help(playback.player == nil ? (playback.unavailable ?? "No video") : (playback.playing ? "Pause" : "Play"))
            .accessibilityLabel(playback.playing ? "Pause" : "Play")
            Text(CaptureSummary.clock(playback.time) + " / " + CaptureSummary.clock(playback.duration))
                .font(.sh(.ui))
                .monospacedDigit()
                .foregroundStyle(sh.textSecondary)
            CaptureScrubber(time: playback.time, duration: playback.duration, ticks: model.ticks, seek: playback.seek)
        }
        .padding(.horizontal, SH.Space.xxl)
        .frame(height: AppLayout.captureViewerBarHeight)
        .background(sh.bgWindow)
    }
}

struct CaptureScrubber: View {
    let time: TimeInterval
    let duration: TimeInterval
    let ticks: [CaptureViewerTick]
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
                        .fill(tick.emphasized ? sh.lantern : sh.textTertiary)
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

/// The side column: what was said and done, in time order. The sentence being spoken is
/// highlighted; a row seeks there.
struct CaptureSaidAndDone: View {
    let model: CaptureViewerModel

    var body: some View {
        let speaking = model.speaking
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text("Said and done")
                        .font(.sh(.ui))
                        .foregroundStyle(Color.sh.textTertiary)
                        .padding(.horizontal, SH.Space.m)
                        .padding(.top, SH.Space.l)
                        .padding(.bottom, SH.Space.xs)
                        .accessibilityAddTraits(.isHeader)
                    if model.rows.isEmpty {
                        Text(model.playback.manifest.transcript?.note ?? "Nothing was clicked, drawn or said.")
                            .font(.sh(.ui))
                            .foregroundStyle(Color.sh.textSecondary)
                            .padding(.horizontal, SH.Space.m)
                    }
                    ForEach(model.rows) { row in
                        CaptureSaidAndDoneRow(row: row, speaking: row.id == speaking) { model.playback.seek(row.at) }
                            .id(row.id)
                    }
                    if let note = model.playback.manifest.transcript?.note, !model.rows.isEmpty {
                        Text(note).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .padding(SH.Space.m)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(SH.Space.l)
            }
            .onChange(of: speaking) { _, id in
                guard let id, model.playback.playing else { return }
                reader.scrollTo(id, anchor: .center)
            }
        }
        .background(Color.sh.bgWindow)
    }
}

struct CaptureSaidAndDoneRow: View {
    let row: CaptureViewerRow
    let speaking: Bool
    let seek: () -> Void

    var body: some View {
        let sh = Color.sh
        Button(action: seek) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                Text(row.label)
                    .font(.sh(.ui))
                    .monospacedDigit()
                    .foregroundStyle(sh.textTertiary)
                    .frame(width: AppLayout.captureLineLabelWidth, alignment: .leading)
                Group {
                    switch row.kind {
                    case .flag: Text("Flagged. ").foregroundStyle(sh.textSecondary) + Text(row.text).foregroundStyle(sh.textPrimary)
                    case .said: Text(row.text).foregroundStyle(sh.textPrimary)
                    case .done, .mark: Text(row.text).foregroundStyle(sh.textSecondary)
                    }
                }
                .font(.sh(.ui))
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SH.Space.m)
            .padding(.vertical, SH.Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: speaking))
        .accessibilityLabel("\(row.label), \(row.kind == .flag ? "flagged, " : "")\(row.text)")
        .accessibilityAddTraits(speaking ? .isSelected : [])
    }
}
