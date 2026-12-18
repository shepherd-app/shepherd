import SwiftUI

/// The goal's presentation, independent of an agent's turn or the goal runner. `ready` is Goal
/// turned on with no task yet; `resting` is a working goal waiting, with no tokens, to wake itself.
public enum SHGoalState: CaseIterable, Equatable, Sendable {
    case ready, working, resting, checking, met, paused, needsYou

    var label: String {
        switch self {
        case .ready: "Ready"
        case .working: "Working"
        case .resting: "Resting"
        case .checking: "Checking"
        case .met: "Met"
        case .paused: "Paused"
        case .needsYou: "Needs you"
        }
    }

    var offersPause: Bool { self == .working || self == .resting || self == .checking }
    var offersResume: Bool { self == .paused || self == .needsYou }
    var offersWake: Bool { self == .resting }

    /// The status line ("Working, 6m 40s"); Ready and Needs you carry no time.
    public func spokenText(time: String) -> String {
        self == .needsYou || self == .ready || time.isEmpty ? label : "\(label), \(time)"
    }

    var agentState: AgentState {
        switch self {
        case .working, .checking: .running
        case .met: .done
        case .ready, .paused, .resting: .idle
        case .needsYou: .attention
        }
    }

    /// The word's color: the state's own when it is news (working, met, needs you), else secondary.
    @MainActor var color: Color {
        switch self {
        case .working, .checking, .met, .needsYou: agentState.textColor
        case .ready, .resting, .paused: Color.sh.textSecondary
        }
    }
}

public enum SHGoalSize: Equatable, Sendable {
    case desktop, touch

    /// The chip as drawn; on touch its hit area is `hitTarget` tall.
    public var chipHeight: CGFloat { self == .desktop ? SHGoalMetrics.desktopChipHeight : SHGoalMetrics.touchChipHeight }
    public var hitTarget: CGFloat {
        #if os(iOS)
        SH.Height.touch
        #else
        self == .desktop ? chipHeight : SH.Height.touch
        #endif
    }
    var font: CGFloat { self == .desktop ? SHGoalMetrics.desktopFont : SHGoalMetrics.touchFont }
}

/// The goal chip and its panel (GoalChip board): a capsule centered above the composer.
public enum SHGoalMetrics {
    public static let desktopChipHeight: CGFloat = 26
    public static let touchChipHeight: CGFloat = SH.Height.controlL
    public static let desktopFont: CGFloat = 12
    public static let touchFont: CGFloat = 13
    /// The note beside a state in the queue's header ("before the goal continues").
    public static let metaFont: CGFloat = 11
    public static let glyph: CGFloat = 13
    public static let glyphStroke: CGFloat = glyph * 1.5 / 16
    public static let desktopPillFont: CGFloat = 10.5
    public static let desktopPillHeight: CGFloat = 20
    /// The panel the chip opens: wide enough for a goal's first lines without a sheet on the Mac.
    public static let panelWidth: CGFloat = 340
    /// The longest the chip's note runs before it truncates ("waiting for CI on #482").
    public static let chipNoteWidth: CGFloat = 220
}

/// The goal above the composer: its state and time in a centered capsule. Tapping it opens the
/// panel (`SHGoalPanel`) with the goal, its numbers and its controls.
public struct SHGoalChip: View {
    let state: SHGoalState
    let time: String
    let note: String
    let size: SHGoalSize
    let clockStart: Date?
    let wakesAt: Date?
    let action: () -> Void

    /// `time` is the elapsed time to show; `clockStart` keeps it ticking while the goal works.
    /// `wakesAt` counts a resting goal down ("wakes in 12m"). `note` follows Needs you (its reason).
    public init(state: SHGoalState, time: String, note: String = "", size: SHGoalSize = .desktop,
                clockStart: Date? = nil, wakesAt: Date? = nil, action: @escaping () -> Void) {
        self.state = state
        self.time = time
        self.note = note
        self.size = size
        self.clockStart = clockStart
        self.wakesAt = wakesAt
        self.action = action
    }

    public var body: some View {
        let _ = SHRenderProbe.tick("goal.chip")
        Button(action: action) {
            if let clockStart, state == .working || state == .checking {
                TimelineView(SHElapsedSchedule(start: clockStart, style: .long)) { context in
                    let _ = SHRenderProbe.tick("goal.clock")
                    capsule(detail: SHGoalTime.text(context.date.timeIntervalSince(clockStart)))
                }
            } else if let wakesAt, state == .resting {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    capsule(detail: SHGoalTime.wakes(at: wakesAt, now: context.date))
                }
            } else {
                capsule(detail: state == .needsYou ? note : state == .ready ? "" : time)
            }
        }
        .buttonStyle(SHPressableStyle(height: size.chipHeight))
        .help("Goal: show the goal and its controls")
    }

    /// "wakes in 12m": a resting goal's countdown, the chip's and its panel's words.
    public static func wakesText(at date: Date, now: Date = Date()) -> String { SHGoalTime.wakes(at: date, now: now) }

    private func capsule(detail: String) -> some View {
        let sh = Color.sh
        return HStack(spacing: SH.Space.s) {
            SHGoalGlyph().foregroundStyle(sh.textSecondary)
            if state == .working { SHStatusDot(.running, size: 6) }
            Text(state.label).foregroundStyle(state.color).fixedSize()
            if !detail.isEmpty {
                Text(detail).foregroundStyle(sh.textTertiary).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: SHGoalMetrics.chipNoteWidth, alignment: .leading).fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(.shSans(size.font, .medium)).monospacedDigit()
        .padding(.leading, SH.Space.m)
        .padding(.trailing, SH.Space.l)
        .frame(minHeight: size.chipHeight)
        .background(sh.bgRaised, in: Capsule())
        .shBorder(sh.lineSubtle, in: Capsule())
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Goal, " + state.label + (detail.isEmpty ? "" : ", " + detail))
        .accessibilityHint("Shows the goal and its controls")
        .accessibilityAddTraits(.isButton)
    }
}

/// What the chip opens: the goal, what it waits for, its numbers and its controls. A popover on
/// the Mac and iPad, a sheet on iPhone.
public struct SHGoalPanel: View {
    let state: SHGoalState
    let status: String
    let text: String
    let note: String
    let detail: String
    let size: SHGoalSize
    let enabled: Bool
    let resumeEnabled: Bool
    let pause: () -> Void
    let resume: () -> Void
    let turnOff: () -> Void

    /// `status` is the header's line ("Resting, wakes in 12m"); `note` what a resting goal waits for or
    /// why it needs you; `detail` the numbers ("1h 06m worked · 412k tokens · 22h 31m left").
    /// `resume` is Resume, or Wake now while resting.
    public init(state: SHGoalState, status: String, text: String, note: String = "", detail: String = "",
                size: SHGoalSize = .desktop, enabled: Bool = true, resumeEnabled: Bool = true,
                pause: @escaping () -> Void, resume: @escaping () -> Void, turnOff: @escaping () -> Void) {
        self.state = state
        self.status = status
        self.text = text
        self.note = note
        self.detail = detail
        self.size = size
        self.enabled = enabled
        self.resumeEnabled = resumeEnabled
        self.pause = pause
        self.resume = resume
        self.turnOff = turnOff
    }

    public var body: some View {
        let sh = Color.sh
        let buttonSize: SHButtonStyle.Size = size == .desktop ? .s : .l
        VStack(alignment: .leading, spacing: SH.Space.l) {
            HStack(spacing: SH.Space.s) {
                SHGoalGlyph().foregroundStyle(sh.textSecondary)
                Text("Goal").font(.sh(.body).weight(.semibold)).foregroundStyle(sh.textPrimary)
                Text(status).font(.sh(.body)).foregroundStyle(state == .needsYou ? state.color : sh.textSecondary)
                    .monospacedDigit().lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if state == .ready {
                Text("Send a task. It runs until it's done, needs you, or 24 hours pass.")
                    .font(.sh(.body)).foregroundStyle(sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(text).font(.sh(.body)).foregroundStyle(sh.textPrimary)
                    .lineLimit(size == .desktop ? 8 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !note.isEmpty || !detail.isEmpty {
                VStack(alignment: .leading, spacing: SH.Space.xs) {
                    if !note.isEmpty { Text(note) }
                    if !detail.isEmpty { Text(detail).monospacedDigit() }
                }
                .font(.sh(.caption)).foregroundStyle(sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: SH.Space.m) {
                Spacer(minLength: 0)
                if state.offersPause {
                    Button("Pause", action: pause).buttonStyle(.sh(.secondary, size: buttonSize))
                }
                Button("Turn off", action: turnOff).buttonStyle(.sh(.secondary, size: buttonSize))
                    .help("Turn Goal off for this thread")
                if state.offersWake || state.offersResume {
                    Button(state.offersWake ? "Wake now" : "Resume", action: resume)
                        .buttonStyle(.sh(.primary, size: buttonSize))
                        .disabled(!resumeEnabled)
                }
            }
            .disabled(!enabled)
        }
        .padding(SH.Space.xl)
        .frame(width: size == .desktop ? SHGoalMetrics.panelWidth : nil, alignment: .leading)
        .frame(maxWidth: size == .desktop ? nil : .infinity, alignment: .leading)
    }
}

/// The compact "Goal · time" marker in a thread's header.
public struct SHGoalHeaderPill: View {
    let time: String

    let clockStart: Date?

    public init(time: String, clockStart: Date? = nil) {
        self.time = time
        self.clockStart = clockStart
    }

    public var body: some View {
        if let clockStart {
            TimelineView(SHElapsedSchedule(start: clockStart, style: .long)) { context in
                let _ = SHRenderProbe.tick("goal.headerClock")
                pill(time: SHGoalTime.text(context.date.timeIntervalSince(clockStart)))
            }
        } else {
            pill(time: time)
        }
    }

    @ViewBuilder private func pill(time: String) -> some View {
        #if os(iOS)
        // "Goal, 6m 40s" in the status line (iPadThread), no pill.
        Text(time.isEmpty ? "Goal" : "Goal, \(time)").font(.sh(.caption)).monospacedDigit()
            .foregroundStyle(Color.sh.textSecondary).fixedSize()
            .accessibilityElement(children: .combine)
        #else
        macPill(time: time)
        #endif
    }

    private func macPill(time: String) -> some View {
        HStack(spacing: SH.Space.s) {
            SHGoalGlyph()
            Text(time.isEmpty ? "Goal" : "Goal · \(time)").font(.shMono(SHGoalMetrics.desktopPillFont)).monospacedDigit()
        }
        .foregroundStyle(AgentState.running.textColor)
        .padding(.horizontal, SH.Space.m)
        .frame(height: SHGoalMetrics.desktopPillHeight)
        .background(AgentState.running.tint ?? .clear, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Goal clocks retain the native goal's unpadded minutes/seconds copy, not SHDuration's row copy.
enum SHGoalTime {
    static func text(_ elapsed: TimeInterval) -> String {
        let seconds = Int(min(max(elapsed, 0), Double(Int.max / 2)))
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }
    /// "wakes in 12m", "wakes in 1h 5m", "waking" once due.
    static func wakes(at date: Date, now: Date) -> String {
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded(.up))
        guard minutes > 0 else { return "waking" }
        return minutes >= 60 ? "wakes in \(minutes / 60)h \(minutes % 60)m" : "wakes in \(minutes)m"
    }
}

/// Two stroked rings, rather than SF's target with a third ring or a filled center.
public struct SHGoalGlyph: View {
    public init() {}

    public var body: some View {
        SHGoalRings().stroke(lineWidth: SHGoalMetrics.glyphStroke)
            .frame(width: SHGoalMetrics.glyph, height: SHGoalMetrics.glyph)
            .accessibilityHidden(true)
    }
}

private struct SHGoalRings: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 16
        var path = Path()
        for radius in [6.0, 2.4] {
            path.addEllipse(in: CGRect(x: rect.midX - radius * unit, y: rect.midY - radius * unit,
                                       width: 2 * radius * unit, height: 2 * radius * unit))
        }
        return path
    }
}

