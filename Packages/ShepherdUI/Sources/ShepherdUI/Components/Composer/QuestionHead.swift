import SwiftUI

// The head every Mac question starts with (QuestionDockRadio): the question, with no dot before it
// (AskPics), then Hide the question. Hidden, a question shrinks to one line
// (QuestionStates › hidden, in `SHQuestionDockHidden`) that still holds the composer's place.

public enum SHQuestionHeadMetrics {
    public static let height: CGFloat = 26
    /// The heading and Hide the question, 10pt apart.
    public static let spacing: CGFloat = 10
    public static let hideButton: CGFloat = 26
    /// The open head's chevron: small, as the board's "⌄".
    public static let hideGlyph: CGFloat = 10
    /// The hidden line's glyph and the room between its parts.
    public static let hiddenGlyph: CGFloat = 14
    public static let hiddenSpacing: CGFloat = 10
}

/// OrchAsk: only a typed lead decision supplies this row. The existing thread link
/// table owns navigation; it never receives the answer or switches on arrival.
public struct SHQuestionSource: View {
    private let work: Int
    private let title: String
    private let workerID: String
    @Environment(\.shThreadLinks) private var links

    public init(work: Int, title: String, workerID: String) {
        self.work = work
        self.title = title
        self.workerID = workerID
    }

    public var body: some View {
        HStack(spacing: SH.Space.xs) {
            Text(verbatim: "W\(work)").fontWeight(.semibold).foregroundStyle(Color.sh.textPrimary).layoutPriority(1)
            Text("·")
            Text(verbatim: title).lineLimit(1).truncationMode(.tail)
            if let links, let worker = links.links[workerID.lowercased()] {
                Text("·")
                Button {
                    links.open(worker.id)
                } label: {
                    Text("Open thread").fontWeight(.medium)
                        .foregroundStyle(Color.sh.textPrimary)
                        #if os(iOS)
                        .frame(minHeight: SH.Height.touch)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityHint("Open the worker for W\(work)")
            }
        }
        .font(.sh(.caption))
        .foregroundStyle(Color.sh.textSecondary)
        .lineLimit(1)
    }
}

/// The agent's glyph in lantern: a question mark.
struct SHQuestionAskerGlyph: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(Color.sh.lanternText)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The head: the eyebrow ("AGENT IS ASKING", "· 1 of N" when several questions wait) over the
/// question, and Hide the question at the top trailing.
public struct SHQuestionHead: View {
    /// What every question says it is: the agent's own, since a subagent asks its parent.
    public static let title = "Agent is asking"

    let count: Int
    let question: String
    let hideHelp: String
    let hide: () -> Void
    /// The Mac head's inset in the card: the board's own, or a picture question's (AskPics), flush with its cards.
    let leading: CGFloat?

    /// `hideHelp`: Hide the question's tooltip, with its key when it has one. `leading`: the Mac head's leading inset
    /// when it is not the dock's usual one.
    public init(count: Int = 1, question: String, hideHelp: String = "Hide the question", leading: CGFloat? = nil,
                hide: @escaping () -> Void) {
        self.leading = leading
        self.count = count
        self.question = question
        self.hideHelp = hideHelp
        self.hide = hide
    }

    public var body: some View {
        #if os(macOS)
        let B = SHQuestionBoardMetrics.self
        HStack(alignment: .top, spacing: B.headSpacing) {
            title
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            Button(action: hide) {
                Image(systemName: "chevron.down").font(.system(size: B.headChevron, weight: .medium))
            }
                .buttonStyle(.shIcon(size: SHQuestionHeadMetrics.hideButton))
                .help(hideHelp)
                .accessibilityLabel("Hide the question")
        }
        .padding(B.headInset)
        .padding(.leading, leading.map { $0 - B.headInset.leading } ?? 0)
        .accessibilityElement(children: .contain)
        #else
        HStack(alignment: .top, spacing: SHQuestionHeadMetrics.spacing) {
            SHQuestionHeading(count: count, question: question)
            Button(action: hide) {
                Image(systemName: "chevron.down").font(.system(size: SHQuestionHeadMetrics.hideGlyph, weight: .medium))
            }
                .buttonStyle(.shIcon(size: SHQuestionHeadMetrics.hideButton))
                .help(hideHelp)
                .accessibilityLabel("Hide the question")
        }
        #endif
    }

    #if os(macOS)
    /// The question in 14 semibold (the redesign draws no eyebrow); "1 of N" follows it in
    /// `textTertiary` when several questions wait.
    private var title: some View {
        let sh = Color.sh
        let asked = Text(SHProseInline.unrouted(question)).foregroundStyle(sh.textPrimary)
        let more = Text(count > 1 ? "\u{2002}1 of \(count)" : "").font(.sh(.caption, weight: .regular)).foregroundStyle(sh.textTertiary)
        return Text("\(asked)\(more)")
            .font(.sh(.body, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityLabel((count > 1 ? "\(Self.title), 1 of \(count): " : "\(Self.title): ") + question)
    }
    #endif
}

/// A hidden question: one line with its glyph, the question (truncating), a small Answer and
/// Show the question, either of which brings the whole question back.
public struct SHQuestionHiddenLine: View {
    let question: String
    let showHelp: String
    let show: () -> Void

    public init(question: String, showHelp: String = "Show the question", show: @escaping () -> Void) {
        self.question = question
        self.showHelp = showHelp
        self.show = show
    }

    public var body: some View {
        HStack(spacing: SHQuestionHeadMetrics.hiddenSpacing) {
            #if !os(macOS)
            SHQuestionAskerGlyph(size: SHQuestionHeadMetrics.hiddenGlyph)
            #endif
            Text(SHProseInline.unrouted(question)).font(.sh(.headline)).foregroundStyle(Color.sh.textPrimary)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("\(SHQuestionHead.title): \(question)")
            Button("Answer", action: show)
                .buttonStyle(.sh(.secondary, size: .s))
                .accessibilityLabel("Answer the question")
            Button(action: show) { Image(systemName: "chevron.up") }
                .buttonStyle(.shIcon(size: SHQuestionHeadMetrics.hideButton))
                .help(showHelp)
                .accessibilityLabel("Show the question")
        }
        .frame(minHeight: SHQuestionHeadMetrics.height)
        .accessibilityElement(children: .contain)
    }
}
