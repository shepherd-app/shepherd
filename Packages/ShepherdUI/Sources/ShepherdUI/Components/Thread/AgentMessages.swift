import SwiftUI

// A message another agent sent, as its own compact card: the sender's name and first words,
// opening to the full original body in place. Same measurements, type and actions as a work
// report's row (`SHWorkReportRow`); neutral throughout, with no status word. Values in, and
// what a press does is the caller's.

/// The boards' 13pt on the Mac; on touch 15 for the name and 13 for everything beside it.
@MainActor private enum SHAgentMessageType {
    static var title: Font { .sh(.ui, weight: .medium) }
    static var meta: Font {
        #if os(macOS)
        .sh(.ui)
        #else
        .sh(.caption)
        #endif
    }
}

/// One agent's message: its name and first line; pressed, the message itself. `narrow` puts the
/// time and preview under the name (a phone, a folded Duo).
public struct SHAgentMessageRow<Message: View>: View {
    let name: String
    let line: String
    let time: String?
    let isOpen: Bool
    let isFull: Bool
    let narrow: Bool
    let actions: [SHWorkReportAction]
    let toggle: () -> Void
    let showFull: () -> Void
    let message: () -> Message
    @State private var height: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(name: String, line: String, time: String? = nil, isOpen: Bool, isFull: Bool, narrow: Bool,
                actions: [SHWorkReportAction], toggle: @escaping () -> Void, showFull: @escaping () -> Void,
                @ViewBuilder message: @escaping () -> Message) {
        self.name = name
        self.line = line
        self.time = time
        self.isOpen = isOpen
        self.isFull = isFull
        self.narrow = narrow
        self.actions = actions
        self.toggle = toggle
        self.showFull = showFull
        self.message = message
    }

    private var stacked: Bool { narrow || typeSize.isAccessibilitySize }
    private var clips: Bool { !isFull && height > SHWorkReportMetrics.clipHeight }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) { head }
                .buttonStyle(.shRow(radius: 0))
                .accessibilityLabel([name, time, isOpen || line.isEmpty ? nil : line].compactMap { $0 }.joined(separator: ", "))
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                .accessibilityHint(isOpen ? "Hides the message" : "Shows the message")
            if isOpen {
                opened.shTransition(.content)
            }
        }
    }

    private var head: some View {
        let sh = Color.sh
        return HStack(alignment: .firstTextBaseline, spacing: SHWorkReportMetrics.gap) {
            Image(systemName: "quote.bubble")
                .font(.sh(.caption, weight: .medium))
                .foregroundStyle(sh.textSecondary)
                .frame(width: SHWorkReportMetrics.glyphColumn)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(name).font(SHAgentMessageType.title).foregroundStyle(sh.textPrimary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : narrow ? 2 : 1)
                    .multilineTextAlignment(.leading)
                if stacked {
                    underline
                } else if !isOpen, !line.isEmpty {
                    Text(line).foregroundStyle(sh.textSecondary).lineLimit(1)
                }
            }
            .font(SHAgentMessageType.meta)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !stacked, let time {
                Text(time).font(SHAgentMessageType.meta).foregroundStyle(sh.textSecondary).fixedSize()
            }
            SHThreadChevron(isExpanded: isOpen).foregroundStyle(sh.textTertiary)
        }
        .help(name)
        .padding(.horizontal, SHWorkReportMetrics.side)
        .padding(.vertical, SHWorkReportMetrics.rowVertical)
        .contentShape(Rectangle())
    }

    /// "11:31 · Fixed the fold…" under the name; open, the time alone.
    @ViewBuilder private var underline: some View {
        let words = isOpen ? time : [time, line.isEmpty ? nil : line].compactMap { $0 }.joined(separator: " · ")
        if let words, !words.isEmpty {
            Text(words).foregroundStyle(Color.sh.textSecondary)
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                .multilineTextAlignment(.leading)
        }
    }

    private var opened: some View {
        VStack(alignment: .leading, spacing: 0) {
            message()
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
            let shown = (clips ? [SHWorkReportAction("Show full message", spoken: "Show full message from \(name)", run: showFull)] : []) + actions
            if shown.isEmpty {
                Color.clear.frame(height: SHWorkReportMetrics.bodyBottom)
            } else {
                SHFlowLayout(spacing: SHWorkReportMetrics.actionGap, lineSpacing: 0) {
                    ForEach(shown) { action in
                        Button(action: action.run) {
                            Text(action.title)
                                .font(SHAgentMessageType.title)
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

#Preview("Agent message") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.l) {
            SHWorkReportCard(title: nil, time: nil, label: "Message from Ada") {
                SHAgentMessageRow(name: "Ada", line: "The fold rebuilds the navigator before the saved split is read.",
                                  time: "11:31", isOpen: false, isFull: false, narrow: false, actions: [], toggle: {}, showFull: {}) {
                    Text("The fold rebuilds the navigator before the saved split is read.").font(.sh(.ui, weight: .regular))
                }
            }
            SHWorkReportCard(title: nil, time: nil, label: "Message from An agent") {
                SHAgentMessageRow(name: "An agent", line: "Steer the navigator toward the split you saved.",
                                  time: nil, isOpen: true, isFull: false, narrow: false,
                                  actions: [SHWorkReportAction("Open thread", spoken: "Open thread") {}], toggle: {}, showFull: {}) {
                    Text("Steer the navigator toward the split you saved.").font(.sh(.ui, weight: .regular))
                }
            }
        }
        .frame(width: 560)
    }
}
