import AppKit
import SwiftUI
import ShepherdCore
import ShepherdRemote
import ShepherdUI

// Screen capture's panels (CapturePermissions, CaptureStart, CaptureRecording, CaptureReview,
// CaptureDestination). Each reports its size so its panel hugs it (`CapturePanels.resize`).

extension View {
    /// Its ideal size, told to `report` whenever it changes, with room around it for the popover's shadow.
    func captureSized(_ report: @escaping (CGSize) -> Void) -> some View {
        padding(SH.Space.xl)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { report($0) }
    }
}

// MARK: The ink

/// The strokes and numbered pins over the recording screen, in the overlay's points.
struct CaptureInkLayer: View {
    let controller: CaptureController

    var body: some View {
        CaptureInkCanvas(marks: controller.marks, drawing: controller.drawing)
    }

    static func path(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for point in points.dropFirst() { path.addLine(to: point) }
        return path
    }
}

// MARK: The capsule

/// The capsule and the hint row under it (CaptureStart, CaptureRecording).
struct CaptureCapsuleStack: View {
    let controller: CaptureController
    var onSize: (CGSize) -> Void = { _ in }

    var body: some View {
        VStack(spacing: SH.Space.s) {
            CaptureCapsule(state: .init(controller), undo: controller.undo, cancel: controller.cancel, finish: controller.finish,
                           hover: { controller.capsuleHovered = $0 })
            CaptureHints(shortcut: controller.shortcutDisplay, keysAvailable: controller.keysAvailable)
        }
        .captureSized(onSize)
    }
}

/// The light floating bar while recording: the time, the mode (P1 records the screen), the marks,
/// undo, cancel, and Finish with the shortcut.
struct CaptureCapsule: View {
    struct State: Equatable {
        var startedAt: Date
        var showsModes: Bool
        var marks: String?
        var canUndo: Bool
        var shortcut: String
        /// The microphone's level, 0 to 1; nil when the capture is silent (no meter).
        var level: Double?
        /// The last words heard.
        var heard: String?

        @MainActor init(_ controller: CaptureController) {
            startedAt = controller.startedAt
            showsModes = controller.showsModes
            marks = controller.marks.summary
            canUndo = !controller.marks.isEmpty
            shortcut = controller.shortcutDisplay
            level = controller.micLevel
            heard = controller.heard
        }

        init(startedAt: Date, showsModes: Bool, marks: String?, canUndo: Bool, shortcut: String, level: Double? = nil, heard: String? = nil) {
            self.startedAt = startedAt
            self.showsModes = showsModes
            self.marks = marks
            self.canUndo = canUndo
            self.shortcut = shortcut
            self.level = level
            self.heard = heard
        }
    }

    let state: State
    var now: Date? = nil
    let undo: () -> Void
    let cancel: () -> Void
    let finish: () -> Void
    var hover: (Bool) -> Void = { _ in }

    var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.l) {
            HStack(spacing: SH.Space.s) {
                Text("Recording").foregroundStyle(sh.textSecondary).fontWeight(.regular)
                Group {
                    if let now {
                        Text(CaptureSummary.clock(now.timeIntervalSince(state.startedAt)))
                    } else {
                        TimelineView(.periodic(from: state.startedAt, by: 1)) { context in
                            Text(CaptureSummary.clock(context.date.timeIntervalSince(state.startedAt)))
                        }
                    }
                }
                .fontWeight(.semibold)
            }
            .font(.sh(.ui))
            .monospacedDigit()
            .foregroundStyle(sh.textPrimary)
            .accessibilityElement(children: .combine)
            if let level = state.level {
                CaptureLevelMeter(level: level, bars: AppLayout.captureMeterBars)
            }
            if let heard = state.heard, !state.showsModes {
                Text(heard)
                    .font(.sh(.ui))
                    .foregroundStyle(sh.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: AppLayout.captureHeardWidth, alignment: .leading)
                    .accessibilityLabel("Heard: \(heard)")
            }
            if state.showsModes {
                // P1 records the screen under the pointer; Area and Window come with video.
                Text("Screen")
                    .font(.sh(.ui))
                    .foregroundStyle(sh.textPrimary)
                    .padding(.horizontal, SH.Space.m)
                    .frame(height: SH.Height.controlS)
                    .background(sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                    .padding(SH.Space.xxs)
                    .background(sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                    .accessibilityLabel("Recording the screen")
                    .shTransition(.disclosure)
            } else if let marks = state.marks {
                Text(marks)
                    .font(.sh(.ui))
                    .foregroundStyle(sh.textTertiary)
                    .shTransition(.disclosure)
            }
            HStack(spacing: SH.Space.xs) {
                SHHairline(.vertical).frame(height: SH.Height.controlS)
                if state.canUndo {
                    Button(action: undo) { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.shIcon(size: AppLayout.captureIconButton))
                        .accessibilityLabel("Undo the last mark")
                        .help("Undo the last mark")
                }
                Button(action: cancel) { Image(systemName: "xmark") }
                    .buttonStyle(.shIcon(size: AppLayout.captureIconButton))
                    .accessibilityLabel("Cancel the capture")
                    .help("Cancel: nothing is kept")
            }
            Button(action: finish) { SHButtonTitle("Finish", chord: state.shortcut) }
                .buttonStyle(.sh(.primary))
                .clipShape(Capsule())
                .accessibilityLabel("Finish the capture")
        }
        .padding(.leading, SH.Space.xl)
        .padding(.trailing, SH.Space.s)
        .frame(height: AppLayout.captureCapsuleHeight)
        .background(sh.bgRaised, in: Capsule())
        .shPopover(radius: AppLayout.captureCapsuleHeight / 2)
        .onHover(perform: hover)
        .shAnimation(.disclosure, value: state.showsModes)
    }
}

/// The microphone's level as bars (CaptureRecording): taller to the middle, lit up to the level.
struct CaptureLevelMeter: View {
    let level: Double
    let bars: Int

    var body: some View {
        let lit = CaptureAudioLevel.lit(level, bars: bars)
        HStack(alignment: .center, spacing: SH.Space.xxs) {
            ForEach(0..<bars, id: \.self) { index in
                let middle = Double(bars - 1) / 2
                let share = 1 - abs(Double(index) - middle) / (middle + 1)
                Capsule()
                    .fill(index < lit ? Color.sh.textPrimary : Color.sh.lineStrong)
                    .frame(width: AppLayout.captureMeterBarWidth, height: AppLayout.captureMeterHeight * max(0.35, share))
            }
        }
        .frame(height: AppLayout.captureMeterHeight)
        .accessibilityElement()
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int((level * 100).rounded())) percent")
    }
}

/// The hints under the capsule: ⇧ drag to draw, ⇧ click to pin, ⌘Z undo (only when the keys
/// work), and the shortcut that finishes.
struct CaptureHints: View {
    let shortcut: String
    let keysAvailable: Bool

    var body: some View {
        HStack(spacing: SH.Space.l) {
            hint(["⇧"], "drag to draw")
            hint(["⇧"], "click to pin")
            if keysAvailable { hint(["⌘", "Z"], "undo") }
            hint(ChordCaps.keys(shortcut), "finish")
        }
        .padding(.horizontal, SH.Space.l)
        .frame(height: AppLayout.captureHintHeight)
        .background(Color.sh.bgRaised, in: Capsule())
        .shPopover(radius: AppLayout.captureHintHeight / 2)
    }

    private func hint(_ keys: [String], _ words: String) -> some View {
        HStack(spacing: SH.Space.s) {
            SHKeycap(keys: keys)
            Text(words).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A chord's display split into keycaps: "⌘ ⌘" is two ⌘ caps; "⌥⇧C" one per key.
enum ChordCaps {
    static func keys(_ display: String) -> [String] {
        if display.contains(" ") { return display.split(separator: " ").map(String.init) }
        var caps: [String] = []
        var rest = Substring(display)
        while let first = rest.first, "⌃⌥⇧⌘".contains(first) {
            caps.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { caps.append(String(rest)) }
        return caps
    }
}

// MARK: Permissions

/// The first press before Screen Recording is on (CapturePermissions): what capture needs, and
/// nothing records until it is allowed.
struct CapturePermissionsSheet: View {
    let controller: CaptureController
    var onSize: (CGSize) -> Void = { _ in }

    var body: some View {
        CapturePermissionsCard(screenRecording: controller.permissions.screenRecording,
                               microphone: controller.permissions.microphone,
                               accessibility: controller.permissions.accessibility,
                               computerUse: controller.settings.computerUseEnabled,
                               allowScreenRecording: controller.permissions.requestScreenRecording,
                               allowMicrophone: controller.permissions.requestMicrophone,
                               allowAccessibility: controller.permissions.requestAccessibility,
                               notNow: controller.dismissPermissions, start: controller.startFromPermissions)
            .captureSized(onSize)
            // Granted in System Settings while the sheet is up: read again each second.
            .task {
                while !Task.isCancelled {
                    controller.permissions.refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

struct CapturePermissionsCard: View {
    let screenRecording: Bool
    var microphone = false
    let accessibility: Bool
    let computerUse: Bool
    var allowScreenRecording: () -> Void = {}
    var allowMicrophone: () -> Void = {}
    var allowAccessibility: () -> Void = {}
    var notNow: () -> Void = {}
    var start: () -> Void = {}

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: 0) {
            Text("Show a thread what you see")
                .font(.sh(.title))
                .foregroundStyle(sh.textPrimary)
            Text("Talk, click and draw over any app. Shepherd records it, with what you said, and sends it to a thread. Nothing records until you allow it.")
                .font(.sh(.ui))
                .foregroundStyle(sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, SH.Space.s)
                .padding(.bottom, SH.Space.l)
            row(title: "Screen Recording", optional: false,
                subtitle: screenRecording && computerUse ? "Already allowed for Computer use" : "Lets Shepherd take the picture") {
                if screenRecording { allowed } else {
                    Button("Allow…", action: allowScreenRecording).buttonStyle(.sh(.ghost, size: .s))
                        .accessibilityLabel("Allow Screen Recording")
                }
            }
            row(title: "Microphone", optional: false, subtitle: "For what you say, transcribed on this Mac. Without it, frames and clicks only") {
                if microphone { allowed } else {
                    Button("Allow…", action: allowMicrophone).buttonStyle(.sh(.ghost, size: .s))
                        .accessibilityLabel("Allow the microphone")
                }
            }
            row(title: "Accessibility", optional: true, subtitle: "So ⌘Z and esc work while you record") {
                if accessibility { allowed } else {
                    Button("Open Settings", action: allowAccessibility).buttonStyle(.sh(.ghost, size: .s))
                        .accessibilityLabel("Open Accessibility settings")
                }
            }
            SHHairline()
            HStack(spacing: SH.Space.l) {
                Text("If macOS asks to reopen Shepherd, say yes. Running threads keep going.")
                    .font(.sh(.caption))
                    .foregroundStyle(sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Not now", action: notNow)
                    .buttonStyle(.sh(.ghost))
                    .keyboardShortcut(.cancelAction)
                Button("Start capture", action: start)
                    .buttonStyle(.sh(.primary))
                    .clipShape(Capsule())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, SH.Space.l)
        }
        .padding(SH.Space.xl)
        .frame(width: AppLayout.capturePermissionsWidth)
        .background(sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.xxl))
        .shPopover(radius: SH.Radius.xxl)
    }

    private var allowed: some View {
        Text("Allowed").font(.sh(.ui)).foregroundStyle(Color.sh.textTertiary)
    }

    private func row<Trailing: View>(title: String, optional: Bool, subtitle: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        let sh = Color.sh
        return VStack(spacing: 0) {
            SHHairline()
            HStack(spacing: SH.Space.l) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    let name = Text(title).foregroundStyle(sh.textPrimary)
                    let note = Text(optional ? " optional" : "").foregroundStyle(sh.textTertiary)
                    Text("\(name)\(note)").font(.sh(.ui))
                    Text(subtitle).font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                }
                Spacer(minLength: SH.Space.l)
                trailing()
            }
            .padding(.vertical, SH.Space.m)
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: Finishing

/// Between Finish and the review: the recording is closed and its key frames are being made.
struct CaptureFinishingNote: View {
    var onSize: (CGSize) -> Void = { _ in }

    var body: some View {
        SHBusyLabel("Making key frames", font: .sh(.ui))
            .padding(.horizontal, SH.Space.xl)
            .frame(height: AppLayout.captureCapsuleHeight)
            .background(Color.sh.bgRaised, in: Capsule())
            .shPopover(radius: AppLayout.captureCapsuleHeight / 2)
            .accessibilityLabel("Making key frames from the recording")
            .captureSized(onSize)
    }
}

// MARK: A failed finish

struct CaptureFailureNote: View {
    let controller: CaptureController
    var onSize: (CGSize) -> Void = { _ in }

    var body: some View {
        HStack(spacing: SH.Space.l) {
            Text(controller.failure ?? "")
                .font(.sh(.ui))
                .foregroundStyle(Color.sh.textPrimary)
                .frame(maxWidth: AppLayout.capturePermissionsWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button("OK", action: controller.dismissFailure).buttonStyle(.sh(.secondary, size: .s))
        }
        .padding(SH.Space.l)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.l))
        .shPopover()
        .captureSized(onSize)
    }
}

// MARK: Review

/// The capsule opened into the review (CaptureReview): the frame with its marks, its line, the
/// note for the agent, the thread it goes to, and Discard, Send now and Add to draft (the default).
struct CaptureReviewPanel: View {
    let controller: CaptureController
    @Bindable var model: CaptureReviewModel
    /// The card's tallest (`CapturePanels.reviewMaxHeight`).
    var maxHeight: CGFloat = .infinity
    var onSize: (CGSize) -> Void = { _ in }

    var body: some View {
        CaptureReviewCard(model: model, sendNowChord: controller.keys.chord(for: .alternateSend),
                          discard: controller.discard, sendNow: controller.sendNow, addToDraft: controller.addToDraft,
                          play: controller.openViewer, maxHeight: maxHeight)
            .captureSized(onSize)
    }
}

struct CaptureReviewCard: View {
    @Bindable var model: CaptureReviewModel
    var sendNowChord: KeyChord = ShortcutAction.alternateSend.defaultChord
    var discard: () -> Void = {}
    var sendNow: () -> Void = {}
    var addToDraft: () -> Void = {}
    /// The recording in the viewer, with its timeline.
    var play: () -> Void = {}
    /// Opens the thread menu at once (the CaptureDestination preview).
    var menuOpen = false
    /// The tallest the card may be (its screen's visible height, less the panel's margins): past
    /// it the frames, lines and note scroll and the buttons stay in view.
    var maxHeight: CGFloat = .infinity
    @State private var picking = false
    @State private var contentHeight: CGFloat = 0
    @State private var actionsHeight: CGFloat = 0
    @FocusState private var noteFocused: Bool

    /// How tall the scrolling part may be: all of its content when that fits.
    static func scrollHeight(content: CGFloat, actions: CGFloat, maxHeight: CGFloat) -> CGFloat {
        let room = maxHeight - SH.Space.xl * 2 - SH.Space.l - actions
        return max(0, min(content, room))
    }

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.l) {
            // The content sits `xs` inside the scroll's clip, and the clip `xs` outside the card's
            // padding, so the note's focus ring is never cut.
            ScrollView {
                content
                    .padding(SH.Space.xs)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: Self.scrollHeight(content: contentHeight, actions: actionsHeight, maxHeight: maxHeight + SH.Space.xs * 2))
            .padding(-SH.Space.xs)
            actions
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionsHeight = $0 }
        }
        .padding(SH.Space.xl)
        .frame(width: AppLayout.captureReviewWidth)
        .background(sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.xxl))
        .shPopover(radius: SH.Radius.xxl)
        .onAppear {
            noteFocused = true
            if menuOpen { picking = true }
        }
    }

    /// Everything above the buttons: the header, the frames and their lines, the note, the thread.
    private var content: some View {
        let sh = Color.sh
        return VStack(alignment: .leading, spacing: SH.Space.l) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                    Text("Capture").font(.sh(.title)).foregroundStyle(sh.textPrimary)
                    Text(model.meta).font(.sh(.ui)).foregroundStyle(sh.textSecondary)
                    Spacer(minLength: SH.Space.m)
                    Button(action: play) { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .buttonStyle(.shIcon)
                        .accessibilityLabel("Open in the viewer")
                        .help("Open in the viewer, with what was said and done")
                    Button(action: discard) { Image(systemName: "xmark") }
                        .buttonStyle(.shIcon)
                        .accessibilityLabel("Discard the capture")
                        .help("Discard")
                }
                Text(model.source).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1)
            }
            CaptureVideoStage(playback: model.playback)
                .aspectRatio(Self.aspect(model.result.manifest), contentMode: .fit)
                // Leave the lower half for the focused note and its destination on short screens.
                .frame(maxWidth: .infinity, maxHeight: min(AppLayout.captureReviewVideoHeight,
                    Self.scrollHeight(content: .infinity, actions: actionsHeight, maxHeight: maxHeight) / 2))
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text(model.happened).font(.sh(.ui)).foregroundStyle(sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = model.wordsNote {
                    Text(note).font(.sh(.caption)).foregroundStyle(sh.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text("Note for the agent").font(.sh(.caption)).foregroundStyle(sh.textSecondary)
                TextField("What to look at, what you expected", text: $model.note, axis: .vertical)
                    .textFieldStyle(.sh())
                    .lineLimit(2...5)
                    .focused($noteFocused)
                    .onSubmit(addToDraft)
                    .accessibilityLabel("Note for the agent")
            }
            HStack(spacing: SH.Space.l) {
                Text("To").font(.sh(.ui)).foregroundStyle(sh.textSecondary)
                destinationButton
            }
            if let error = model.error {
                Text(error).font(.sh(.caption)).foregroundStyle(sh.failed).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Discard, Send now and Add to draft: always in view.
    private var actions: some View {
        let sh = Color.sh
        return HStack(spacing: SH.Space.m) {
                Button(action: discard) {
                    HStack(spacing: SH.Space.s) {
                        Text("Discard")
                        Text("esc").font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                    }
                }
                .buttonStyle(.sh(.ghost))
                .keyboardShortcut(.cancelAction)
                Spacer(minLength: SH.Space.l)
                Button(action: sendNow) { SHButtonTitle("Send now", chord: sendNowChord.display) }
                    .buttonStyle(.sh(.ghost))
                    .keyboardShortcut(sendNowChord.shortcut)
                    .disabled(!model.canSend)
                Button(action: addToDraft) { SHButtonTitle("Add to draft", chord: KeyChord(key: "return").display) }
                    .buttonStyle(.sh(.primary))
                    .clipShape(Capsule())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSend)
        }
    }

    /// The recording's shape (its pixels), for the video's frame.
    static func aspect(_ manifest: CaptureManifest) -> CGFloat {
        let target = manifest.target
        guard target.pixelWidth > 0, target.pixelHeight > 0 else { return 16.0 / 10.0 }
        return CGFloat(target.pixelWidth) / CGFloat(target.pixelHeight)
    }

    private var destinationButton: some View {
        let sh = Color.sh
        return Button { picking.toggle() } label: {
            HStack(spacing: SH.Space.m) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(model.destinationTitle).font(.sh(.ui)).foregroundStyle(sh.textPrimary).lineLimit(1)
                    if let detail = model.destinationDetail {
                        Text(detail).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: SH.Space.m)
                if model.destinationIsSuggested {
                    Text("Suggested").font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                }
                SHGlyph.popupChevrons.image
                    .font(.sh(.caption))
                    .foregroundStyle(sh.textTertiary)
            }
            .padding(.horizontal, SH.Space.l)
            .padding(.vertical, SH.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.m))
            .shBorder(sh.lineStrong, radius: SH.Radius.m)
            .contentShape(RoundedRectangle(cornerRadius: SH.Radius.m))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("To: \(model.destinationTitle)")
        .accessibilityHint("Choose the thread the capture goes to")
        .popover(isPresented: $picking, arrowEdge: .top) {
            CaptureDestinationMenu(model: model) { picking = false }
        }
    }
}

/// The thread menu (CaptureDestination): find a thread, the suggestion, recent threads, a new
/// thread in the suggestion's space, or in another space.
struct CaptureDestinationMenu: View {
    @Bindable var model: CaptureReviewModel
    let close: () -> Void
    @State private var query = ""
    @State private var otherSpaces = false

    private func matches(_ thread: CaptureReviewModel.Thread) -> Bool {
        query.isEmpty || thread.name.localizedCaseInsensitiveContains(query) || thread.detail.localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: SH.Space.m) {
                Image(systemName: "magnifyingglass").foregroundStyle(sh.textTertiary).accessibilityHidden(true)
                TextField(model.projects.isEmpty ? "Find a thread" : "Find a thread or Project", text: $query)
                    .textFieldStyle(.plain)
                    .font(.sh(.ui))
            }
            .padding(SH.Space.l)
            SHHairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let suggested = model.suggestedThread, matches(suggested) {
                        section("Suggested")
                        threadRow(suggested)
                    }
                    let recent = model.recentThreads.filter(matches)
                    if !recent.isEmpty {
                        section("Recent")
                        ForEach(recent) { thread in threadRow(thread) }
                    }
                    let projects = model.projects.filter {
                        query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.detail.localizedCaseInsensitiveContains(query)
                    }
                    if !projects.isEmpty {
                        section("Projects")
                        ForEach(projects) { project in
                            row(name: project.name, detail: project.detail, selected: model.destination == .project(project.id)) {
                                choose(.project(project.id))
                            }
                        }
                    }
                    SHHairline().padding(.vertical, SH.Space.s)
                    if let home = model.homeSpace {
                        Button { choose(.newThread(home.id)) } label: {
                            HStack(spacing: SH.Space.m) {
                                Image(systemName: "plus").frame(width: SH.Space.xl).foregroundStyle(sh.textSecondary)
                                Text("New thread in \(home.name)").foregroundStyle(sh.textPrimary)
                                Spacer(minLength: SH.Space.m)
                                Text("the capture is its first message").font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                            }
                            .font(.sh(.ui))
                            .padding(.horizontal, SH.Space.m)
                            .frame(minHeight: SH.Height.controlL)
                        }
                        .buttonStyle(.shRow(selected: model.destination == .newThread(home.id)))
                    }
                    if model.spaces.count > 1 {
                        Button { withSHAnimation(.disclosure) { otherSpaces.toggle() } } label: {
                            Text("New thread in another space…")
                                .font(.sh(.ui))
                                .foregroundStyle(sh.textPrimary)
                                .padding(.leading, SH.Space.m + SH.Space.xl + SH.Space.m)
                                .frame(maxWidth: .infinity, minHeight: SH.Height.controlL, alignment: .leading)
                        }
                        .buttonStyle(.shRow())
                        if otherSpaces {
                            ForEach(model.spaces.filter { $0.id != model.homeSpace?.id }) { space in
                                Button { choose(.newThread(space.id)) } label: {
                                    Text(space.name)
                                        .font(.sh(.ui))
                                        .foregroundStyle(sh.textPrimary)
                                        .padding(.leading, SH.Space.m + SH.Space.xl + SH.Space.m + SH.Space.l)
                                        .frame(maxWidth: .infinity, minHeight: SH.Height.controlL, alignment: .leading)
                                }
                                .buttonStyle(.shRow(selected: model.destination == .newThread(space.id)))
                            }
                        }
                    }
                }
                .padding(SH.Space.s)
            }
            .frame(maxHeight: AppLayout.captureDestinationListHeight)
        }
        .frame(width: AppLayout.captureReviewWidth - SH.Space.xl * 2)
        .background(sh.bgRaised)
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(.sh(.caption))
            .foregroundStyle(Color.sh.textTertiary)
            .padding(.horizontal, SH.Space.m)
            .padding(.top, SH.Space.m)
            .padding(.bottom, SH.Space.xs)
    }

    private func threadRow(_ thread: CaptureReviewModel.Thread) -> some View {
        row(name: thread.name, detail: thread.detail, selected: model.destination == .thread(thread.id)) { choose(.thread(thread.id)) }
    }

    /// A thread's or a Project's row: the check, its name, and its detail under it.
    private func row(name: String, detail: String, selected: Bool, pick: @escaping () -> Void) -> some View {
        let sh = Color.sh
        return Button(action: pick) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                Image(systemName: "checkmark")
                    .font(.sh(.caption))
                    .frame(width: SH.Space.xl)
                    .foregroundStyle(sh.textPrimary)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(name).font(.sh(.ui)).foregroundStyle(sh.textPrimary).lineLimit(1)
                    Text(detail).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SH.Space.m)
            .frame(minHeight: AppLayout.captureDestinationRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: selected))
        .accessibilityLabel("\(name), \(detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(_ destination: CaptureReviewModel.Destination) {
        model.destination = destination
        close()
    }
}
