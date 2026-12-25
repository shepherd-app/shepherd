import SwiftUI

// The background tasks above the composer (BackgroundTasks boards): the commands an agent left running, one row each in
// the subagent tray's card, with their own clocks. A row opens onto the end of what its command printed, and stops it.

/// One task's row, as the app derives it.
public struct SHBackgroundTaskValue: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        case running, done, failed, stopped

        var word: String {
            switch self {
            case .running: "Running"
            case .done: "Done"
            case .failed: "Failed"
            case .stopped: "Stopped"
            }
        }
    }

    public var id: String
    public var title: String
    /// Its command's first line, in mono under the title (a phone leaves it out).
    public var detail: String?
    public var state: State
    public var since: Date
    public var until: Date?
    public var hasOutput: Bool

    public init(id: String, title: String, detail: String? = nil, state: State, since: Date, until: Date? = nil, hasOutput: Bool = true) {
        self.id = id
        self.title = title
        self.detail = detail
        self.state = state
        self.since = since
        self.until = until
        self.hasOutput = hasOutput
    }

    public var running: Bool { state == .running }
}

/// What an open row shows of its task's output.
public enum SHBackgroundTaskOutput: Equatable, Sendable {
    case loading
    /// The last lines it printed; none when it printed nothing yet.
    case lines([String])
    case unavailable

    /// The lines a row has room for.
    public static let shownLines = 8
}

public enum SHBackgroundTrayMetrics {
    /// Rows the card shows before it scrolls inside.
    public static let visibleRows = 5
    /// A phone's one-line row.
    public static let phoneRowHeight: CGFloat = 48
    public static let chevron: CGFloat = 9

    public static func rowHeight(_ size: SHSubagentTraySize) -> CGFloat {
        size == .phone ? phoneRowHeight : max(size.metrics.rowHeight, SHSubagentTrayMetrics.trayRowMinimum)
    }
}

extension SHSubagentTrayMetrics {
    /// A two-line row's least height at any size.
    static let trayRowMinimum: CGFloat = 46
}

/// "3 background tasks", "2 running, 1 done" and Collapse, over the rows.
public struct SHBackgroundTaskTray<Rows: View>: View {
    let title: String
    let tally: String
    let size: SHSubagentTraySize
    let collapsed: Bool
    let onToggle: () -> Void
    @ViewBuilder let rows: () -> Rows

    public init(title: String, tally: String, size: SHSubagentTraySize, collapsed: Bool, onToggle: @escaping () -> Void,
                @ViewBuilder rows: @escaping () -> Rows) {
        self.title = title
        self.tally = tally
        self.size = size
        self.collapsed = collapsed
        self.onToggle = onToggle
        self.rows = rows
    }

    public var body: some View {
        let sh = Color.sh
        let m = size.metrics
        let label = collapsed ? "Show the background tasks" : "Collapse the background tasks"
        SHDockStack(size: size, showsTray: true, showsQueue: false) {
            VStack(spacing: 0) {
                HStack(spacing: SH.Space.m) {
                    HStack(spacing: SH.Space.m) {
                        Text(title).font(.sh(.ui, weight: .semibold)).foregroundStyle(sh.textPrimary)
                            .lineLimit(1).fixedSize()
                            .shContentTransition(.numeric())
                        Text(tally).font(.sh(.ui, weight: .regular)).foregroundStyle(sh.textSecondary)
                            .lineLimit(1).truncationMode(.tail)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: SH.Space.m)
                    Button(action: onToggle) { SHTurningChevron(isOpen: !collapsed, closed: .up, open: .down) }
                        .buttonStyle(.shIcon(size: m.headerButton))
                        .help(label)
                        .accessibilityLabel(label)
                }
                .padding(.leading, m.headerLeading)
                .padding(.trailing, m.headerTrailing)
                .frame(minHeight: m.headerHeight)
                if !collapsed {
                    rows().shTransition(.disclosure)
                }
            }
            .accessibilityElement(children: .contain)
        } queue: {
            EmptyView()
        }
    }
}

/// One task: what it is for over its command, Stop while the pointer is over a running one (on touch, once it is open), its
/// state and clock, and a chevron that opens its output.
public struct SHBackgroundTaskRow: View {
    let value: SHBackgroundTaskValue
    let size: SHSubagentTraySize
    let output: SHBackgroundTaskOutput?
    let onToggle: () -> Void
    let onStop: (() -> Void)?
    @State private var hovering: Bool

    /// `output` is nil while the row is closed; `onStop` is nil when the task can't be stopped (it ended, or its thread takes
    /// no commands). `hovering` seeds the pointer state (previews).
    public init(_ value: SHBackgroundTaskValue, size: SHSubagentTraySize, output: SHBackgroundTaskOutput?, hovering: Bool = false,
                onToggle: @escaping () -> Void, onStop: (() -> Void)?) {
        self.value = value
        self.size = size
        self.output = output
        self.onToggle = onToggle
        self.onStop = onStop
        _hovering = State(initialValue: hovering)
    }

    private var isOpen: Bool { output != nil }
    /// A task with no output opens only on touch, for its Stop.
    private var opens: Bool { value.hasOutput || (size != .pointer && onStop != nil) }

    public var body: some View {
        let sh = Color.sh
        let m = size.metrics
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: m.rowSpacing) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(value.title).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textPrimary)
                        .lineLimit(1).truncationMode(.tail)
                        .help(value.title)
                    if size != .phone, let detail = value.detail {
                        Text(detail).font(.sh(.mono)).foregroundStyle(sh.textTertiary).lineLimit(1).truncationMode(.tail)
                            .help(detail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if size == .pointer, let onStop, hovering || isOpen {
                    Button("Stop", action: onStop).buttonStyle(.sh(.ghost, size: .s))
                        .accessibilityLabel("Stop \(value.title)")
                        .shTransition(.hover)
                }
                HStack(spacing: 0) {
                    Text(size == .phone && value.running ? "" : value.state.word + ", ")
                    SHElapsedText(since: value.since, until: value.until, style: .long)
                }
                .font(.sh(.caption))
                .foregroundStyle(value.state == .failed ? sh.failed : sh.textSecondary)
                .lineLimit(1).fixedSize()
                SHTurningChevron(isOpen: isOpen)
                    .font(.system(size: SHBackgroundTrayMetrics.chevron, weight: .semibold))
                    .foregroundStyle(sh.textTertiary)
                    .opacity(opens ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: SHBackgroundTrayMetrics.rowHeight(size))
            .contentShape(Rectangle())
            .onTapGesture { if opens { onToggle() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            .accessibilityAddTraits(opens ? .isButton : [])
            .accessibilityHint(opens ? (isOpen ? "Hides its output" : "Shows its output") : "")
            .accessibilityAction { if opens { onToggle() } }
            .accessibilityActions { if let onStop { Button("Stop", action: onStop) } }
            if let output {
                VStack(alignment: .leading, spacing: SH.Space.m) {
                    if value.hasOutput { well(output) }
                    if size != .pointer, let onStop {
                        Button("Stop", action: onStop).buttonStyle(.sh(.secondary))
                            .frame(minHeight: SH.Height.touch)
                            .accessibilityLabel("Stop \(value.title)")
                    }
                }
                .padding(.bottom, SH.Space.m)
                .shTransition(.disclosure)
            }
        }
        .padding(.leading, m.rowLeading)
        .padding(.trailing, m.rowTrailing)
        #if os(macOS)
        .background(hovering || isOpen ? sh.bgHover : .clear, in: RoundedRectangle(cornerRadius: SHSubagentTrayMetrics.macRowRadius))
        .padding(.horizontal, SHSubagentTrayMetrics.macRowMargin)
        #endif
        .onHover { inside in if hovering != inside { hovering = inside } }
        .shAnimation(.hover, value: hovering)
    }

    private var spoken: String {
        [value.title, value.state.word.lowercased(), SHDuration.text((value.until ?? .now).timeIntervalSince(value.since), .long)]
            .joined(separator: ", ")
    }

    private func well(_ output: SHBackgroundTaskOutput) -> some View {
        let sh = Color.sh
        return VStack(alignment: .leading, spacing: SH.Space.xxs) {
            switch output {
            case .loading: Text("Reading its output…").font(.sh(.caption))
            case .unavailable: Text("Its output can’t be read right now.").font(.sh(.caption))
            case .lines(let lines) where lines.isEmpty: Text(value.running ? "Nothing printed yet." : "It printed nothing.").font(.sh(.caption))
            case .lines(let lines):
                ForEach(Array(lines.suffix(SHBackgroundTaskOutput.shownLines).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line).font(.sh(.mono)).lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .foregroundStyle(sh.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SH.Space.l)
        .padding(.vertical, SH.Space.m)
        .background(sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.m))
        .accessibilityElement(children: .combine)
    }
}
