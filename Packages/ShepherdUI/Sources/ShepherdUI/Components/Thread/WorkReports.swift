import SwiftUI

// What dispatched threads sent back to the thread that dispatched them (WorkReturnCard): one card per delivery, a row per thread,
// each opening its report in place. Values in, and what a press does is the caller's.

public enum SHWorkReportMetrics {
    static let side: CGFloat = 14
    static let glyphColumn: CGFloat = SH.Space.xl
    static let gap: CGFloat = SH.Space.m
    static let headTop: CGFloat = 10
    static let headBottom: CGFloat = SH.Space.xs
    static let paragraphGap: CGFloat = SH.Space.m
    static let bodyBottom: CGFloat = SH.Space.l
    /// A long report shows this much until Show full report, its last lines fading into the card.
    static let clipHeight: CGFloat = 220
    static let fadeHeight: CGFloat = 48
    #if os(macOS)
    static let rowVertical: CGFloat = SH.Space.m
    static let actionGap: CGFloat = SH.Space.xl
    static let actionHeight: CGFloat = SH.Height.controlS
    #else
    static let rowVertical: CGFloat = 11
    static let actionGap: CGFloat = 20
    static let actionHeight: CGFloat = SH.Height.touch
    #endif
    /// Where the words start: under the work's number.
    static let wordsInset: CGFloat = side + glyphColumn + gap
}

/// How a thread's turn ended, in the word and the glyph its row wears.
/// Resolved is a handled escalation (needs you, failed, may be stuck) the lead has since
/// moved past: quiet, with no action text, while the open report keeps its original words.
public enum SHWorkReportStatus: Sendable, CaseIterable {
    case finished, failed, needsYou, quiet, resolved

    public var word: String {
        switch self {
        case .finished: "Finished"
        case .failed: "Failed"
        case .needsYou: "Needs you"
        case .quiet: "May be stuck"
        case .resolved: "Resolved"
        }
    }

    var symbol: String {
        switch self {
        case .finished: "checkmark"
        case .failed: "xmark"
        case .needsYou: "exclamationmark"
        case .quiet: "clock"
        case .resolved: SHGlyph.resolved.symbolName
        }
    }

    @MainActor var color: Color {
        switch self {
        case .finished, .quiet, .resolved: Color.sh.textSecondary
        case .failed: AgentState.failed.textColor
        case .needsYou: AgentState.attention.textColor
        }
    }
}

/// A word-only action under an open report.
public struct SHWorkReportAction: Identifiable {
    public var id: String { title }
    let title: String
    let spoken: String
    let run: () -> Void

    /// `spoken` names the report too, since several can be open at once.
    public init(_ title: String, spoken: String, run: @escaping () -> Void) {
        self.title = title
        self.spoken = spoken
        self.run = run
    }
}

/// The card around the rows. `title` heads a delivery of several; one alone has none, and `label` names the card either way.
public struct SHWorkReportCard<Rows: View>: View {
    let title: String?
    let time: String?
    let label: String
    let rows: Rows

    public init(title: String?, time: String?, label: String, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.time = time
        self.label = label
        self.rows = rows()
    }

    public var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                HStack(spacing: SHWorkReportMetrics.gap) {
                    Text(title).foregroundStyle(sh.textSecondary)
                    Spacer(minLength: 0)
                    if let time { Text(time).foregroundStyle(sh.textTertiary).monospacedDigit() }
                }
                .font(SHWorkReportType.meta)
                .padding(.horizontal, SHWorkReportMetrics.side)
                .padding(.top, SHWorkReportMetrics.headTop)
                .padding(.bottom, SHWorkReportMetrics.headBottom)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            rows
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .shCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// The boards' 13pt on the Mac; on touch 15 for titles and 13 for everything beside them.
@MainActor private enum SHWorkReportType {
    static var title: Font { .sh(.ui, weight: .medium) }
    static var meta: Font {
        #if os(macOS)
        .sh(.ui)
        #else
        .sh(.caption)
        #endif
    }
}

/// One thread's report: its number, title, how it ended and its first line; pressed, the report itself. `narrow` puts the status
/// under the title (a phone, a folded Duo).
public struct SHWorkReportRow<Report: View>: View {
    let status: SHWorkReportStatus
    let work: String
    let title: String
    let line: String
    /// Beside the status of a card with no head of its own.
    let time: String?
    /// Above a report that lost its start.
    let note: String?
    let isOpen: Bool
    let isFull: Bool
    let narrow: Bool
    let ruled: Bool
    let actions: [SHWorkReportAction]
    let toggle: () -> Void
    let showFull: () -> Void
    let report: () -> Report
    @State private var height: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(status: SHWorkReportStatus, work: String, title: String, line: String, time: String? = nil, note: String? = nil,
                isOpen: Bool, isFull: Bool, narrow: Bool, ruled: Bool, actions: [SHWorkReportAction],
                toggle: @escaping () -> Void, showFull: @escaping () -> Void, @ViewBuilder report: @escaping () -> Report) {
        self.status = status
        self.work = work
        self.title = title
        self.line = line
        self.time = time
        self.note = note
        self.isOpen = isOpen
        self.isFull = isFull
        self.narrow = narrow
        self.ruled = ruled
        self.actions = actions
        self.toggle = toggle
        self.showFull = showFull
        self.report = report
    }

    private var stacked: Bool { narrow || typeSize.isAccessibilitySize }
    private var clips: Bool { !isFull && height > SHWorkReportMetrics.clipHeight }
    private var statusText: String { [status.word, time].compactMap { $0 }.joined(separator: " · ") }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if ruled { SHHairline() }
            Button(action: toggle) { head }
                .buttonStyle(.shRow(radius: 0))
                .accessibilityLabel([work, title, status.word, time, isOpen || line.isEmpty ? nil : line].compactMap { $0 }.joined(separator: ", "))
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                .accessibilityHint(isOpen ? "Hides the report" : "Shows the report")
            if isOpen {
                opened.shTransition(.content)
            }
        }
    }

    private var head: some View {
        let sh = Color.sh
        return HStack(alignment: .firstTextBaseline, spacing: SHWorkReportMetrics.gap) {
            Image(systemName: status.symbol)
                .font(.sh(.caption, weight: .medium))
                .foregroundStyle(status.color)
                .frame(width: SHWorkReportMetrics.glyphColumn)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: SHWorkReportMetrics.gap) {
                    Text(work).font(.sh(.code)).foregroundStyle(sh.textSecondary).fixedSize()
                    Text(title).font(SHWorkReportType.title).foregroundStyle(sh.textPrimary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : narrow ? 2 : 1)
                        .multilineTextAlignment(.leading)
                }
                if stacked {
                    underline
                } else if !isOpen, !line.isEmpty {
                    Text(line).foregroundStyle(sh.textSecondary).lineLimit(1)
                }
            }
            .font(SHWorkReportType.meta)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !stacked {
                Text(statusText).font(SHWorkReportType.meta).foregroundStyle(status.color).fixedSize()
            }
            SHThreadChevron(isExpanded: isOpen).foregroundStyle(sh.textTertiary)
        }
        .help(title)
        .padding(.horizontal, SHWorkReportMetrics.side)
        .padding(.vertical, SHWorkReportMetrics.rowVertical)
        .contentShape(Rectangle())
    }

    /// "Failed · The provider was overloaded…" under the title; open, the status alone.
    private var underline: some View {
        let words = isOpen || line.isEmpty ? Text(statusText).foregroundStyle(status.color)
            : Text("\(Text(status.word).foregroundStyle(status.color)) · \(line)")
        return words.foregroundStyle(Color.sh.textSecondary)
            .lineLimit(status == .finished && !typeSize.isAccessibilitySize ? 1 : 2)
            .multilineTextAlignment(.leading)
    }

    private var opened: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let note {
                Text(note).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, SHWorkReportMetrics.paragraphGap)
            }
            report()
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .frame(maxHeight: isFull ? nil : SHWorkReportMetrics.clipHeight, alignment: .top)
                .fixedSize(horizontal: false, vertical: true)
                .clipped()
                .overlay(alignment: .bottom) {
                    if clips {
                        let card = Color.sh.bgRaised
                        LinearGradient(colors: [card.opacity(0), card], startPoint: .top, endPoint: .bottom)
                            .frame(height: SHWorkReportMetrics.fadeHeight)
                            .allowsHitTesting(false)
                    }
                }
            let shown = (clips ? [SHWorkReportAction("Show full report", spoken: "Show full report from \(work)", run: showFull)] : []) + actions
            if shown.isEmpty {
                Color.clear.frame(height: SHWorkReportMetrics.bodyBottom)
            } else {
                SHFlowLayout(spacing: SHWorkReportMetrics.actionGap, lineSpacing: 0) {
                    ForEach(shown) { action in
                        Button(action: action.run) {
                            Text(action.title)
                                .font(SHWorkReportType.title)
                                .foregroundStyle(Color.sh.textPrimary)
                                .lineLimit(1)
                                .frame(minHeight: SHWorkReportMetrics.actionHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .shFocusRing(radius: SH.Radius.s)
                        .accessibilityLabel(action.spoken)
                    }
                }
                #if os(macOS)
                .padding(.vertical, SH.Space.s)
                #endif
            }
        }
        .padding(.leading, stacked ? SHWorkReportMetrics.side : SHWorkReportMetrics.wordsInset)
        .padding(.trailing, SHWorkReportMetrics.side)
    }
}

#Preview("Work reports") {
    SHPreviewBoth {
        SHWorkReportCard(title: "4 threads reported back", time: "11:31", label: "4 threads reported back") {
            ForEach(Array(SHWorkReportStatus.allCases.enumerated()), id: \.offset) { index, status in
                SHWorkReportRow(status: status, work: "W\(index + 14)", title: "Find why Duo loses its split after folding",
                                line: "The fold rebuilds the navigator before the saved split is read.", isOpen: index == 1, isFull: false,
                                narrow: false, ruled: index > 0, actions: [SHWorkReportAction("Open thread", spoken: "Open thread") {}],
                                toggle: {}, showFull: {}) {
                    Text("The provider was overloaded and the turn stopped after 5 tries.").font(.sh(.ui, weight: .regular))
                }
            }
        }
        .frame(width: 560)
    }
}
