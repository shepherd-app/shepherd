import SwiftUI

// The thread details card's parts (ThreadDetailsCard board, `GlassBranchCard`; TDPhoneB, TDPad, TDDuo on touch): flat rows of a
// glyph, a label and a quiet value or chevron, in groups split by hairlines; the thread's subagents hung from tree lines; and the
// folded form, one row or pill of the branch and what the subagents are doing. The Mac and the touch client draw the card from
// these, each wiring its own actions.

/// The card's sizes: the boards' 32pt rows on the Mac, 44pt touch targets on iPhone and iPad.
public enum SHDetailsCardMetrics {
    #if os(iOS)
    public static let rowHeight: CGFloat = 44
    /// A subagent's two lines with their padding, for a long list's scroll.
    public static let subagentRowHeight: CGFloat = 56
    /// The card over a touch thread, and the popover the pill opens.
    public static let width: CGFloat = 340
    /// The folded pill: as tall as a touch target needs, its widest before the branch truncates.
    public static let compactHeight: CGFloat = 40
    #else
    public static let rowHeight: CGFloat = 32
    public static let subagentRowHeight: CGFloat = 46
    public static let width: CGFloat = 324
    public static let compactHeight: CGFloat = SH.Height.controlS
    #endif
    public static let compactMaxWidth: CGFloat = 420
    /// 10pt in from the card's padding, 10pt between the glyph, the label and the value; the 16pt glyph and 10pt chevron columns.
    public static let rowInset: CGFloat = 10
    public static let rowGap: CGFloat = 10
    public static let glyph: CGFloat = 16
    public static let chevron: CGFloat = 10
    /// A subagent's words start 36pt in, past the tree line down the glyph column; the tick is 14pt down and 10pt long,
    /// with a 6pt corner where the line ends.
    public static let subagentIndent: CGFloat = 36
    public static let treeTick: CGFloat = 14
    public static let treeArm: CGFloat = 10
    public static let treeCorner: CGFloat = 6
}

/// Which way a row's trailing chevron points: ⌄ opens a menu or picker, › opens something beside or over the thread.
public enum SHDetailsChevron: Sendable { case down, right }

/// One flat row (`.gtc-r`): the glyph column, the label in `ui` medium (mono for a branch), a quiet value, the chevron.
public struct SHDetailsRow<Value: View>: View {
    let symbol: String
    let label: String
    let mono: Bool
    let chevron: SHDetailsChevron?
    let value: Value

    public init(symbol: String, label: String, mono: Bool = false, chevron: SHDetailsChevron? = nil, @ViewBuilder value: () -> Value) {
        self.symbol = symbol
        self.label = label
        self.mono = mono
        self.chevron = chevron
        self.value = value()
    }

    public var body: some View {
        HStack(spacing: SHDetailsCardMetrics.rowGap) {
            Image(systemName: symbol)
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .frame(width: SHDetailsCardMetrics.glyph, height: SHDetailsCardMetrics.glyph)
                .accessibilityHidden(true)
            Group {
                if mono {
                    Text(label).font(.sh(.mono, weight: .medium)).truncationMode(.middle)
                } else {
                    Text(label).font(.sh(.ui, weight: .medium))
                }
            }
            .foregroundStyle(Color.sh.textPrimary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: SH.Space.s) { value }
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
                .fixedSize()
            if let chevron {
                // A row's direction is fixed for it: one chevron turned, never a renamed symbol.
                SHTurningChevron(isOpen: chevron == .down, closed: .right, open: .down)
                    .font(.sh(.micro))
                    .foregroundStyle(Color.sh.textTertiary)
                    .frame(width: SHDetailsCardMetrics.chevron)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, SHDetailsCardMetrics.rowInset)
        .frame(maxWidth: .infinity, minHeight: SHDetailsCardMetrics.rowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

extension SHDetailsRow where Value == EmptyView {
    public init(symbol: String, label: String, mono: Bool = false, chevron: SHDetailsChevron? = nil) {
        self.init(symbol: symbol, label: label, mono: mono, chevron: chevron) { EmptyView() }
    }
}

/// The hairline between the card's groups (`.gtc-sep`), with the card's padding above and under it.
public struct SHDetailsSeparator: View {
    public init() {}

    public var body: some View {
        Rectangle().fill(Color.sh.lineSubtle).frame(height: 1)
            .padding(.vertical, SH.Space.s)
            .accessibilityHidden(true)
    }
}

/// The subagents group's header: "3 subagents", what they are doing, and the chevron that folds the rows.
public struct SHDetailsSubagentsHeader: View {
    let title: String
    let summary: String
    let collapsed: Bool
    let toggle: () -> Void

    public init(title: String, summary: String, collapsed: Bool, toggle: @escaping () -> Void) {
        self.title = title
        self.summary = summary
        self.collapsed = collapsed
        self.toggle = toggle
    }

    public var body: some View {
        Button(action: toggle) {
            HStack(spacing: SHDetailsCardMetrics.rowGap) {
                Image(systemName: "person.2")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .frame(width: SHDetailsCardMetrics.glyph, height: SHDetailsCardMetrics.glyph)
                    .accessibilityHidden(true)
                Text(title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(summary).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1).fixedSize()
                SHTurningChevron(isOpen: !collapsed, closed: .right, open: .down)
                    .font(.sh(.micro)).foregroundStyle(Color.sh.textTertiary)
                    .frame(width: SHDetailsCardMetrics.chevron)
            }
            .padding(.horizontal, SHDetailsCardMetrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: SHDetailsCardMetrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        .accessibilityLabel("\(title), \(summary)")
        .accessibilityValue(collapsed ? "hidden" : "shown")
    }
}

/// One subagent as the card draws it (`.gtc-sub`).
public struct SHDetailsSubagent: Equatable, Identifiable, Sendable {
    /// The run's state in words at the row's end: a live run's time, else a word. Only a failure has a color.
    public enum State: Equatable, Sendable {
        case elapsed(since: Date)
        case word(String)
        case failed(String)
    }

    public var id: String
    public var name: String
    public var role: String?
    public var detail: String
    public var state: State
    public var accessibilityLabel: String

    public init(id: String, name: String, role: String?, detail: String, state: State, accessibilityLabel: String) {
        self.id = id
        self.name = name
        self.role = role
        self.detail = detail
        self.state = state
        self.accessibilityLabel = accessibilityLabel
    }
}

/// A run's row: its name and state on the first line, its role and what it is doing under it, hung from the tree line. The caller
/// makes it a button (it opens the run) and adds its menu.
public struct SHDetailsSubagentRow: View {
    let value: SHDetailsSubagent
    /// The tree line ends at this row.
    let last: Bool

    public init(_ value: SHDetailsSubagent, last: Bool) {
        self.value = value
        self.last = last
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: SHDetailsCardMetrics.rowGap) {
                Text(value.name).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                state.font(.sh(.caption)).lineLimit(1).fixedSize()
            }
            (Text(value.role.map { $0 + " " } ?? "").foregroundStyle(Color.sh.textTertiary)
                + Text(value.detail).foregroundStyle(Color.sh.textSecondary))
                .font(.sh(.caption)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, SH.Space.xs + 1)
        .padding(.leading, SHDetailsCardMetrics.subagentIndent)
        .padding(.trailing, SHDetailsCardMetrics.rowInset)
        .frame(minHeight: SHDetailsCardMetrics.rowHeight)
        .background(alignment: .topLeading) { SHDetailsTreeLine(last: last) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(value.accessibilityLabel)
    }

    @ViewBuilder private var state: some View {
        switch value.state {
        case .elapsed(let since): SHElapsedText(since: since).foregroundStyle(Color.sh.textTertiary)
        case .word(let word): Text(word).foregroundStyle(Color.sh.textTertiary)
        case .failed(let word): Text(word).foregroundStyle(AgentState.failed.textColor)
        }
    }
}

/// The tree line a run hangs from (`.gtc-sub::before/::after`): down the glyph column's middle, a tick to the row's name, and on
/// the last run a corner where the line ends.
struct SHDetailsTreeLine: View {
    let last: Bool

    var body: some View {
        let x = SHDetailsCardMetrics.rowInset + SHDetailsCardMetrics.glyph / 2
        let tick = SHDetailsCardMetrics.treeTick
        let corner = SHDetailsCardMetrics.treeCorner
        let arm = SHDetailsCardMetrics.treeArm
        Canvas { context, size in
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            if last {
                path.addLine(to: CGPoint(x: x, y: tick - corner))
                path.addQuadCurve(to: CGPoint(x: x + corner, y: tick), control: CGPoint(x: x, y: tick))
                path.addLine(to: CGPoint(x: x + arm, y: tick))
            } else {
                path.addLine(to: CGPoint(x: x, y: size.height))
                path.move(to: CGPoint(x: x, y: tick))
                path.addLine(to: CGPoint(x: x + arm, y: tick))
            }
            context.stroke(path, with: .color(Color.sh.lineSubtle), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

/// The folded card: the branch with its +/− (and how far behind on the Mac), then what the subagents are doing. A raised row
/// over the Mac's thread; a glass pill under the touch bar (TDPhoneB, TDDuo), which drops the +/− where it is narrow.
public struct SHDetailsCompact: View {
    public struct Git: Equatable, Sendable {
        public var additions: Int
        public var deletions: Int
        public var behind: Int
        public var base: String?

        public init(additions: Int, deletions: Int, behind: Int = 0, base: String? = nil) {
            self.additions = additions
            self.deletions = deletions
            self.behind = behind
            self.base = base
        }
    }

    let branch: String?
    let git: Git?
    let subagents: String?

    public init(branch: String?, git: Git?, subagents: String?) {
        self.branch = branch
        self.git = git
        self.subagents = subagents
    }

    public var body: some View {
        #if os(iOS)
        ViewThatFits(in: .horizontal) {
            row(showsGit: true)
            row(showsGit: false)
        }
        .padding(.horizontal, SH.Space.l + 2)
        .frame(height: SHDetailsCardMetrics.compactHeight)
        .glassEffect(.regular.interactive(), in: Capsule())
        #else
        row(showsGit: true)
            .padding(.horizontal, SH.Space.m)
            .frame(height: SHDetailsCardMetrics.compactHeight)
            .frame(maxWidth: SHDetailsCardMetrics.compactMaxWidth)
            .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
            .shBorder(Color.sh.lineSubtle, radius: SH.Radius.s)
            .fixedSize(horizontal: true, vertical: false)
        #endif
    }

    private func row(showsGit: Bool) -> some View {
        HStack(spacing: SH.Space.s) {
            if let branch {
                SHGlyph.gitBranch.image.font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                // The branch keeps its room before the subagents' words do.
                Text(branch).font(.sh(.mono)).foregroundStyle(Color.sh.textPrimary).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                if showsGit, let git {
                    SHDiffStat(added: git.additions, removed: git.deletions, font: .sh(.mono))
                    #if os(macOS)
                    if git.behind > 0 {
                        Text("↓\(git.behind)").font(.sh(.mono)).foregroundStyle(Color.sh.textSecondary)
                            .accessibilityLabel("\(git.behind) behind \(git.base ?? "base")")
                    }
                    #endif
                }
            }
            if let subagents {
                if branch != nil {
                    Rectangle().fill(Color.sh.lineSubtle).frame(width: 1, height: SH.Space.l + 2).accessibilityHidden(true)
                }
                Image(systemName: "person.2").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
                Text(subagents).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(1).fixedSize()
                    .accessibilityLabel("Subagents: \(subagents)")
            }
            #if os(iOS)
            Image(systemName: "chevron.down").font(.sh(.micro)).foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
            #endif
        }
    }
}
