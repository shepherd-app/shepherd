import SwiftUI

// Messages other agents sent, as one compact card (AgentOriginCard): a row per message, each
// with its sender's reference and name and first words, opening to the full original body in
// place. Same measurements, type and actions as a work report's rows; neutral throughout.

/// What kind of agent message a row is: a note, a steer read mid-turn, or one whose thread
/// closed before its summary arrived.
public enum SHAgentMessageKind: Sendable {
    case note, steer, gone

    /// "Message", "Steer", "Unavailable": the word the row wears beside the time.
    public var word: String {
        switch self {
        case .note: "Message"
        case .steer: "Steer"
        case .gone: "Unavailable"
        }
    }

    /// The outline the board draws for it, 14pt stroked 1.4.
    @ViewBuilder public var glyph: some View {
        switch self {
        case .note: SHAgentNoteGlyph()
        case .steer: SHAgentSteerGlyph()
        case .gone: SHAgentGoneGlyph()
        }
    }
}

/// The board's outlines, transcribed from AgentOriginCard (14pt box, round caps and joins).
private struct SHAgentNoteGlyph: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 2, y: 2.5))
            path.addLine(to: CGPoint(x: 12, y: 2.5))
            path.addLine(to: CGPoint(x: 12, y: 9.5))
            path.addLine(to: CGPoint(x: 7.5, y: 9.5))
            path.addLine(to: CGPoint(x: 4.5, y: 12))
            path.addLine(to: CGPoint(x: 4.5, y: 9.5))
            path.addLine(to: CGPoint(x: 2, y: 9.5))
            path.closeSubpath()
        }
        .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        .frame(width: 14, height: 14)
    }
}

private struct SHAgentSteerGlyph: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 7, y: 2))
            path.addLine(to: CGPoint(x: 7, y: 9))
            path.move(to: CGPoint(x: 4.5, y: 6.5))
            path.addLine(to: CGPoint(x: 7, y: 9))
            path.addLine(to: CGPoint(x: 9.5, y: 6.5))
            path.move(to: CGPoint(x: 3, y: 12.5))
            path.addLine(to: CGPoint(x: 11, y: 12.5))
        }
        .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        .frame(width: 14, height: 14)
    }
}

private struct SHAgentGoneGlyph: View {
    var body: some View {
        Path { path in
            path.addEllipse(in: CGRect(x: 1.5, y: 1.5, width: 11, height: 11))
            path.move(to: CGPoint(x: 4, y: 4))
            path.addLine(to: CGPoint(x: 10, y: 10))
        }
        .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        .frame(width: 14, height: 14)
    }
}

/// The boards' 13pt on the Mac; on touch 15 for the name and 13 for everything beside them.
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

/// One agent's message: its reference, name and first line; pressed, the message itself.
/// `narrow` puts the status and preview under the name (a phone, a folded Duo).
public struct SHAgentMessageRow<Message: View>: View {
    let reference: String?
    let name: String
    let kind: SHAgentMessageKind
    let line: String
    let time: String?
    let isOpen: Bool
    let isFull: Bool
    let narrow: Bool
    let ruled: Bool
    let actions: [SHWorkReportAction]
    let toggle: () -> Void
    let showFull: () -> Void
    let message: () -> Message
    @State private var height: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(reference: String? = nil, name: String, kind: SHAgentMessageKind, line: String, time: String? = nil,
                isOpen: Bool, isFull: Bool, narrow: Bool, ruled: Bool,
                actions: [SHWorkReportAction], toggle: @escaping () -> Void, showFull: @escaping () -> Void,
                @ViewBuilder message: @escaping () -> Message) {
        self.reference = reference
        self.name = name
        self.kind = kind
        self.line = line
        self.time = time
        self.isOpen = isOpen
        self.isFull = isFull
        self.narrow = narrow
        self.ruled = ruled
        self.actions = actions
        self.toggle = toggle
        self.showFull = showFull
        self.message = message
    }

    private var stacked: Bool { narrow || typeSize.isAccessibilitySize }
    private var clips: Bool { !isFull && height > SHWorkReportMetrics.clipHeight }
    private var statusText: String { [kind.word, time].compactMap { $0 }.joined(separator: " · ") }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if ruled { SHHairline() }
            Button(action: toggle) { head }
                .buttonStyle(.shRow(radius: 0))
                .accessibilityLabel([reference, name, kind.word, time, isOpen || line.isEmpty ? nil : line].compactMap { $0 }.joined(separator: ", "))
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
            kind.glyph
                .foregroundStyle(sh.textSecondary)
                .frame(width: SHWorkReportMetrics.glyphColumn)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: SHWorkReportMetrics.gap) {
                    if let reference {
                        Text(reference).font(.sh(.code)).foregroundStyle(sh.textSecondary).fixedSize()
                    }
                    Text(name).font(SHAgentMessageType.title).foregroundStyle(sh.textPrimary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : narrow ? 2 : 1)
                        .multilineTextAlignment(.leading)
                }
                if stacked {
                    underline
                } else if !isOpen, !line.isEmpty {
                    Text(line).foregroundStyle(sh.textSecondary).lineLimit(1)
                }
            }
            .font(SHAgentMessageType.meta)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !stacked {
                Text(statusText).font(SHAgentMessageType.meta).foregroundStyle(sh.textSecondary).fixedSize()
            }
            SHThreadChevron(isExpanded: isOpen).foregroundStyle(sh.textTertiary)
        }
        .help(name)
        .padding(.horizontal, SHWorkReportMetrics.side)
        .padding(.vertical, SHWorkReportMetrics.rowVertical)
        .contentShape(Rectangle())
    }

    /// "Steer · Hold the upload…" under the name; open, the status alone.
    @ViewBuilder private var underline: some View {
        let words = isOpen ? statusText : [statusText, line.isEmpty ? nil : line].compactMap { $0 }.joined(separator: " · ")
        if !words.isEmpty {
            Text(words).foregroundStyle(Color.sh.textSecondary)
                .lineLimit(kind == .note && !typeSize.isAccessibilitySize ? 1 : 2)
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
            if kind == .gone || !shown.isEmpty {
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
                    // A closed thread offers no Open thread: the note says why.
                    if kind == .gone {
                        Text("Its thread was closed, so it can’t be opened.")
                            .font(SHAgentMessageType.meta)
                            .foregroundStyle(Color.sh.textSecondary)
                            .frame(minHeight: SHWorkReportMetrics.actionHeight)
                    }
                }
                #if os(macOS)
                .padding(.vertical, SH.Space.s)
                #endif
            } else {
                Color.clear.frame(height: SHWorkReportMetrics.bodyBottom)
            }
        }
        .padding(.leading, stacked ? SHWorkReportMetrics.side : SHWorkReportMetrics.wordsInset)
        .padding(.trailing, SHWorkReportMetrics.side)
    }
}

#Preview("Agent messages") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.l) {
            SHWorkReportCard(title: "2 messages from other agents", time: "11:31", label: "2 messages from other agents") {
                SHAgentMessageRow(reference: "W524", name: "Migration prober", kind: .note,
                                  line: "The nightly migration leaves four test threads behind; it is safe to re-run.",
                                  isOpen: false, isFull: false, narrow: false, ruled: false, actions: [], toggle: {}, showFull: {}) {
                    Text("The nightly migration leaves four test threads behind.").font(.sh(.ui, weight: .regular))
                }
                SHAgentMessageRow(reference: "W521", name: "Release planner", kind: .steer,
                                  line: "Hold the upload change until the person has tried it on the train.", time: "11:31",
                                  isOpen: true, isFull: false, narrow: false, ruled: true,
                                  actions: [SHWorkReportAction("Open thread", spoken: "Open thread") {}], toggle: {}, showFull: {}) {
                    Text("Hold the upload change until the person has tried it on the train.").font(.sh(.ui, weight: .regular))
                }
            }
            SHWorkReportCard(title: nil, time: nil, label: "Message from W522, Link checker") {
                SHAgentMessageRow(reference: "W522", name: "Link checker", kind: .gone,
                                  line: "Its thread closed before the summary arrived.",
                                  isOpen: true, isFull: false, narrow: false, ruled: false, actions: [], toggle: {}, showFull: {}) {
                    Text("The link checker finished, but its thread was closed before the summary arrived.").font(.sh(.ui, weight: .regular))
                }
            }
        }
        .frame(width: 560)
    }
}
