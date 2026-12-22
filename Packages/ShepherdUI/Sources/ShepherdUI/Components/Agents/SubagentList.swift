import SwiftUI

// The Subagents tab of the side pane (SubagentList board): every subagent of a thread, the
// current turn's first and the earlier ones after, each opening in the inspector. The values are
// the tray's (`SHSubagentTrayRun`), so a run reads the same in both; the app hands every value in,
// derived once per change. The tab is the Mac's: iPad and iPhone list runs with their own cards.

public enum SHSubagentListMetrics {
    /// The board's row: `min-height: 52px`.
    public static let rowHeight: CGFloat = 52
    /// The redesign's page (`.sa`): 14pt over the header and 8pt in, rows padded 8 at radius 9, their title and
    /// its facts 7pt apart, the two columns 16pt apart; a section's head 30pt, 10pt below the rows before it.
    public static let macPagePadding: CGFloat = 14
    public static let macRowPadding: CGFloat = SH.Space.m
    public static let macRowRadius: CGFloat = 9
    public static let macTitleGap: CGFloat = 7
    public static let macColumnGap: CGFloat = SH.Space.xl
    public static let macSectionHeight: CGFloat = 30
    public static let macSectionTop: CGFloat = 10
}

#if os(macOS)
/// "5 subagents" and the tally: "1 running · 1 waiting on parent · 2 done · 1 stopped".
public struct SHSubagentListSummary: View, Equatable {
    let title: String
    let tally: [SHSubagentTraySummary.Part]

    public init(title: String, tally: [SHSubagentTraySummary.Part]) {
        self.title = title
        self.tally = tally
    }

    public var body: some View {
        // The boards' `.sah`: the count in `ui` semibold, its tally in words after it, 8pt in and 4pt under.
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
            Text(title).font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary).lineLimit(1).fixedSize()
                .shContentTransition(.numeric())
            Text(tally.map(\.text).joined(separator: ", ")).font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textSecondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SH.Space.m)
        .padding(.bottom, SH.Space.xs)
        .padding(.top, SHSubagentListMetrics.macPagePadding)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([title] + tally.map(\.text)).joined(separator: ", "))
        .accessibilityAddTraits(.isHeader)
    }
}

/// "This turn · started 2:41 PM", "Earlier in this thread · 1:58 PM".
public struct SHSubagentListSection: View, Equatable {
    let title: String
    let time: String?

    public init(_ title: String, time: String? = nil) {
        self.title = title
        self.time = time
    }

    public var body: some View {
        let sh = Color.sh
        // The boards' `.sag`: "This turn" in `caption` medium and its time in regular, both `textTertiary`.
        HStack(spacing: SH.Space.m) {
            Text(title).font(.sh(.caption, weight: .medium)).foregroundStyle(sh.textTertiary).lineLimit(1)
            if let time { Text(time).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1) }
            Spacer(minLength: 0)
        }
        .frame(height: SHSubagentListMetrics.macSectionHeight)
        .padding(.horizontal, SH.Space.m)
        .padding(.top, SHSubagentListMetrics.macSectionTop)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One run: its state, its name and role over what it is doing (or asked its parent, or did), its
/// diff and time, and a chevron. The whole row is one button that opens the run in the inspector;
/// the run's own controls live there.
public struct SHSubagentListRow: View, Equatable {
    let run: SHSubagentTrayRun
    let open: () -> Void

    public init(_ run: SHSubagentTrayRun, open: @escaping () -> Void) {
        self.run = run
        self.open = open
    }

    public nonisolated static func == (a: SHSubagentListRow, b: SHSubagentListRow) -> Bool { a.run == b.run }

    public var body: some View {
        let _ = SHRenderProbe.tick("subagents.listRow")
        let sh = Color.sh
        Button(action: open) {
            HStack(spacing: SHSubagentListMetrics.macColumnGap) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    HStack(alignment: .firstTextBaseline, spacing: SHSubagentListMetrics.macTitleGap) {
                        Text(run.name).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textPrimary)
                            .lineLimit(1).truncationMode(.tail)
                        if let role = run.role {
                            Text(role).font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1).layoutPriority(1)
                        }
                    }
                    detail
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: SH.Space.m) {
                    if let added = run.added, let removed = run.removed {
                        SHDiffStat(added: added, removed: removed, font: .sh(.caption))
                    }
                    SHSubagentStateWord(run: run)
                    Image(systemName: "chevron.right")
                        .font(.system(size: SHSubagentTrayMetrics.chevron - 1, weight: .semibold))
                        .foregroundStyle(sh.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(SHSubagentListMetrics.macRowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: SHSubagentListMetrics.macRowRadius))
        .accessibilityLabel(run.accessibilityLabel)
        .accessibilityHint("Opens the run")
    }

    /// What it is doing, why it waits, what it did, or why it failed: one plain line (the board's `.sl-line`).
    @MainActor private var detail: some View {
        let sh = Color.sh
        let (text, color): (String, Color) = switch run.line {
        case .working(let verb, let subject, _): ([verb, subject].compactMap { $0 }.joined(separator: " "), sh.textSecondary)
        case .waiting(let text), .result(let text): (text, sh.textSecondary)
        case .asked(let question): (question.isEmpty ? "asked the parent" : "asked the parent: " + question, sh.textSecondary)
        case .failed(let reason): (reason, sh.failed)
        }
        return Text(text).font(.sh(.ui, weight: .regular)).foregroundStyle(color).lineLimit(1).truncationMode(.tail)
    }
}
#endif
