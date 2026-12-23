import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// How an Orchestrator's work looks, the same on the Mac, iPhone and iPad.

extension OrchestratorTone {
    @MainActor public var color: Color {
        switch self {
        case .working: Color.sh.running
        case .attention: Color.sh.lantern
        case .done: Color.sh.done
        case .stopped: Color.sh.textTertiary
        }
    }
}

/// How work stands, as a still dot: the words beside it say it too.
public struct OrchestratorToneDot: View {
    let tone: OrchestratorTone

    public init(_ tone: OrchestratorTone) { self.tone = tone }

    public var body: some View {
        Circle().fill(tone.color).frame(width: SHLeadMetrics.toolbarDot, height: SHLeadMetrics.toolbarDot).accessibilityHidden(true)
    }
}

/// One assignment in the Work list: what it is, where it stands and with whom, and when it last moved.
public struct OrchestratorWorkRow: View {
    let row: OrchestratorWork.Row
    let wraps: Bool

    /// `wraps`: the text takes the lines it needs (a phone's narrow row) rather than two each.
    public init(row: OrchestratorWork.Row, wraps: Bool = false) {
        self.row = row
        self.wraps = wraps
    }

    public var body: some View {
        HStack(spacing: SH.Space.m) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text(row.title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary).lineLimit(wraps ? nil : 2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: SH.Space.s) {
                    OrchestratorToneDot(row.tone)
                    Text(row.line)
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(wraps ? nil : 2)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 0)
            // By the minute: a relative-style Text counts seconds, which redraws every row of an open list each second.
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(ForgePresentation.age(row.updatedAt, now: context.date))
            }
            .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
            Image(systemName: "chevron.right").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
        }
        .padding(.vertical, SH.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// A team event in the lead's conversation. Only typed team notes override a native turn's default note. Prose, bubbles and
/// streaming code stay native.
public struct OrchestratorEntryView: View {
    let entry: OrchestratorEntry
    let work: OrchestratorResult?
    let selected: Bool
    let open: ((AssignmentID) -> Void)?

    /// `selected`: its work is open beside the conversation. `open`: nil inside the record itself, where the event
    /// opens nothing and reads in full.
    public init(entry: OrchestratorEntry, work: OrchestratorResult?, selected: Bool = false, open: ((AssignmentID) -> Void)?) {
        self.entry = entry
        self.work = work
        self.selected = selected
        self.open = open
    }

    private var label: String? { OrchestratorEvent.label(entry, in: work) }

    public var body: some View {
        switch entry.kind {
        case .failure: linked(symbol: "exclamationmark.triangle", failed: true)
        case .evidence, .file: card(symbol: entry.kind == .file ? SHGlyph.document.symbolName : "checkmark.seal")
        default: linked(symbol: entry.kind == .usage ? "chart.bar" : "person", failed: false)
        }
    }

    private func linked(symbol: String, failed: Bool) -> some View {
        opening(
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                Image(systemName: symbol).font(.system(size: SHLeadMetrics.toolbarGlyph - 2)).accessibilityHidden(true)
                Text([label, entry.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.sh(.caption)).lineLimit(open == nil ? nil : 3).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(failed ? Color.sh.lantern : Color.sh.textSecondary)
            .shTouchTarget(height: SH.Space.xl)
            .background(selected ? Color.sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: SH.Radius.m)))
    }

    private func card(symbol: String) -> some View {
        opening(
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                if let label {
                    Label(label, systemImage: symbol)
                        .font(.sh(.caption, weight: .medium)).foregroundStyle(Color.sh.textSecondary)
                }
                Text(entry.text).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary).lineLimit(open == nil ? nil : 6)
                    .multilineTextAlignment(.leading)
            }
            .padding(SH.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.sh.bgSelected : Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.l))
            .shBorder(Color.sh.lineStrong, radius: SH.Radius.l))
    }

    @ViewBuilder private func opening(_ content: some View) -> some View {
        if let open, OrchestratorEvent.opensWork(entry), let id = entry.assignmentID {
            Button { open(id) } label: { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens this work")
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            content
        }
    }
}
