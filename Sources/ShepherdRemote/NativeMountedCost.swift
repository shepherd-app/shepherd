import Foundation

/// An estimate, in bytes, of what the views built from a thread's rows hold in memory. It is the Mac's: a reply
/// is laid out whole below `NativeProse.Limits.giantBytes` and a giant one lays out its eager tail
/// (`NativeProse.eagerTail`), while iOS lays out every chunk and does not use this. It is what an agent's hidden
/// layout keeps mounted, which no byte count of the thread's store comes near: a fence holds a text field with
/// its own text system, and a table measures and draws every cell.
///
/// The unit is `NativeMarkdownBlock.proseWeight` (a floor per fence, table cell and image), costed per kind:
/// - a fence: `fenceFloor` up to a kilobyte of code, then `fenceSlope` for each byte above it;
/// - a table: `tableWeight` per unit of weight, 256 to a cell at least;
/// - an image: `imageFloor` units at `imageWeight`, whatever its source (a web or data image is a chip, a file a
///   bounded thumbnail);
/// - text (paragraph, heading, list item, quote, footnote): `textByte` a byte;
/// - a closed disclosure: its summary as text, and a `line` (its content is not drawn until it is opened);
/// - a Mermaid diagram or an agent's page (`html-render`): `mermaid`, mostly in its WebContent process, counted for what it costs the system;
/// - any other line of a row (an activity burst, a thought, a note, an error): `line`; a steer is a `line` and its words
///   as text, like a user row's; a subagent record is a `line` each, though a Project's or worker's thread draws none;
/// - a row: `rowBase` and its items.
///
/// Calibration: the Release QA app, three runs of a fresh app a row, footprint with the purgeable graphics pool taken
/// off, 5 s after the thread is shown with every row loaded. The constants fit the first thread shown in the process.
/// Later threads may be estimated 25 to 60% high for code-heavy replies (a one-time cost of the process, or the QA
/// model's repeated text; not settled), so measure again with distinct content before deriving numbers for them.
///
/// The fits: 483 bytes per unit of weight for a fence on its floor (fences alone), 554 for a table (tables alone; fences
/// with tables, by difference, agree within 1%), 100 a byte of a fence above its floor (the 202 KB fence; the 19 and 67
/// KB fences agree within 25%), 2.5 KB a byte of text (text alone; the mixed reply checks it), 0.5 MiB a line (a tool
/// burst holds 0.6, a thought 0.35) and 0.6 MiB a row (8 and 28 rows). Unmeasured: a fence of 1 to 3 KB, the length of a
/// text block apart from its bytes, and a table that is not 12 cells (the 554 mixes a table's own cost with its cells').
///
/// Placeholders: images (448 is the design's) and Mermaid (the app's footprint grew 22 MiB a diagram; its WebContent
/// process was not measured, and 64 MiB is the design's guess at both).
///
/// The giant path (`eagerCost` of a reply of 128 KB or more, `lazyEdgeCost` of the chunk before its tail) runs low and is
/// not fitted. Four replies of 205 KB on a first thread, three runs each: fences and tables (55 chunks, a tail of 3, 22.7 MiB
/// eager and 9.1 for the edge) held 261 MiB (260 to 262) and 1,174 NSViews against an estimate of 105 (-60%); fences alone
/// (36 chunks, a tail of 3, 15.6 and 7.5) held 214 and 769 against 75 (-65%). The views are the tail's (1,174 is about 10
/// chunks at 117 each, against 103 in the 100 KB replies), so `eagerCost` prices the right chunks and too little for them:
/// the footprint is 156 and 139 MiB over the estimate, close to the same for two fixtures whose estimates differ by 30.
/// A one-time cost of the first thread (above) may be most of it; it was not isolated, since a second thread of such replies
/// loaded 2 of 8 rows in 90 s and its delta (-44, +52 and -42 MiB) is noise. (One run in three fell 70 MiB within a minute
/// of its reading, unexplained.) `lazyEdgeCost`: scrolling 8,000 points up from the
/// end of the thread realized one more chunk of the last reply (+105 NSViews) and added 3 to 5 MiB, against the 9.1 it prices.
///
/// Left out: chunks a lazy stack realizes for a reader scrolled up inside a giant reply, history rows the thread's
/// lazy stack realizes above its eager rows, and that a Mermaid fence still being written is drawn as code
/// (`SHMermaidBlock.renders` wants it finished) though costed as a diagram, and that a page is costed as one where it
/// stays code (iOS, issue bodies, repository files: `SHHTMLBlock` draws it only in a Mac reply).
///
/// Costs are computed with the parse (a chunk's) and in the store's `derive` (a row's), never in a view body.
public enum NativeMountedCost {
    // MARK: Constants

    /// A unit of weight of a fence on its floor. Measured on fences of 350 bytes.
    public static let fenceWeight = 483
    /// A fence of up to 1 KB of code (the weight floor).
    public static let fenceFloor = fenceWeight * NativeMarkdownBlock.codeFloor
    /// A byte of a fence above the floor. Fitted to a 202 KB fence; fences of 19 and 67 KB agree within 25%.
    public static let fenceSlope = 100
    /// A unit of weight of a table (a cell's floor is 256 units). Measured on tables of 12 cells only.
    public static let tableWeight = 554
    /// A unit of weight of an image, which costs its floor (an estimate).
    public static let imageWeight = 448
    /// A byte of text. Every block is a selectable text view of its own, so a byte of text costs five times a byte of
    /// a fence on its floor. Fitted on text blocks alone; the mixed reply, which holds code and tables too, checks it.
    public static let textByte = 2560
    /// A Mermaid diagram: a web view and its process. Mostly out of this process (an estimate).
    public static let mermaid = 64 * 1024 * 1024
    /// One more line in a row: a burst, a thought, a note, an error, a subagent line, a steer's frame. Measured on tool
    /// bursts (0.6 MiB) and thoughts (0.35).
    public static let line = 512 * 1024
    /// What a row costs before its content: its chrome, spacing and footer. Measured, 0.59 MiB a row.
    public static let rowBase = 600 * 1024

    /// What a hidden thread keeps mounted when it lets rows go, at most (`NativeThreadStore.keptRows`): the rows of its last
    /// screen, so that showing it again builds nothing before its first frame. The rows after the last one are kept while they
    /// fit this, the last one alone while it fits `lastRow`.
    public static let lastScreen = 16 * 1024 * 1024
    /// The most a last row alone may cost and still be kept. A reply larger than this (a giant one, 100 KB of fences and tables
    /// costs 250 MiB) is let go with the rest: kept, a hundred hidden threads would hold what the budget exists to bound. Showing
    /// such a thread again builds that reply in one update (about a second), so raising this trades memory for that stall.
    public static let lastRow = 64 * 1024 * 1024
    /// The most rows of a last screen, whatever they cost.
    public static let lastScreenRows = 4

    /// What the views of the rows at the end of a thread may hold, in all, for the thread to lay all of them out for real
    /// (`NativeThreadStore.eagerTailRows`): past it the older rows are the lazy stack's, built as the reader scrolls to them. Building
    /// costs the main thread about 5 ms a MiB and the attribute graph's table fills at about a GiB of what it holds, so a show that built
    /// a tail of 250 MiB replies, thirty rows of them, stalled for seconds and, summed over the layouts kept, aborted the app. A
    /// tail of cheap rows never reaches it.
    public static let eagerTailCap = 256 * 1024 * 1024

    // MARK: Kinds

    /// What the views of `block` hold, once built.
    public static func block(_ value: NativeMarkdownBlock) -> Int {
        switch value {
        case .heading(_, let text), .paragraph(let text):
            return text.utf8.count * textByte
        case .list(_, _, let items):
            return items.reduce(0) { $0 + item($1) }
        case .quote(let inner):
            return inner.reduce(0) { $0 + block($1) }
        case .code(let text, let language):
            if ["mermaid", "html-render"].contains(language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) { return mermaid }
            return fenceFloor + max(0, text.utf8.count - NativeMarkdownBlock.codeFloor) * fenceSlope
        case .rule:
            return 0
        case .table:
            return value.proseWeight * tableWeight
        case .image:
            return NativeMarkdownBlock.imageFloor * imageWeight
        case .details(let summary, _):
            return summary.utf8.count * textByte + line
        case .footnotes:
            return value.proseWeight * textByte
        }
    }

    static func item(_ item: NativeMarkdownListItem) -> Int {
        item.text.utf8.count * textByte + item.children.reduce(0) { $0 + block($1) }
    }

    /// What one item of a reply holds. A prose item holds what its view lays out (`NativeProse.eagerCost`).
    public static func item(_ item: NativeTurnPresentation.Item) -> Int {
        switch item {
        case .prose(_, let text, let prose): item.awaitsParse ? pending(text) : prose.eagerCost
        case .activity(_, let bursts): bursts.count * line
        case .subagents(_, let lines): lines.count * line
        case .images(_, let images): images.count * NativeMarkdownBlock.imageFloor * imageWeight
        case .steer(_, let text, _, _, _): line + text.utf8.count * textByte
        // Closed until pressed, as an activity line is.
        case .workReports(_, let reports, _): reports.count * 2 * line
        case .agentMessages(_, let messages, _): messages.count * 2 * line
        case .thinking, .note, .goalRecord, .hook, .error, .retrying, .compaction, .question: line
        }
    }

    /// What the views of a reply hold while its parse has not landed (the store parses a large reply off the main thread, and the row has
    /// no blocks until it does): the text at the rate of text, which a reply of fences and tables runs near. Costing it nothing would make a
    /// thread of large replies look cheap in the moment it is first drawn, and its whole tail would be built. A giant reply lays out its
    /// tail alone (`NativeProse.eagerTail`: chunks until `Limits.eagerWeight`, and the one that crosses it), so it costs no more than that.
    static func pending(_ text: String) -> Int {
        let bytes = text.utf8.count
        return (bytes >= NativeProse.Limits.giantBytes ? NativeProse.Limits.eagerWeight + NativeProse.Limits.weight : bytes) * textByte
    }

    /// What the items of a reply hold, without the row around them.
    public static func presentation(_ presentation: NativeTurnPresentation) -> Int {
        presentation.items.reduce(0) { $0 + item($1) }
    }

    /// What a row holds: a reply its items, a user row its words.
    public static func row(_ row: NativeThreadRow) -> Int {
        rowBase + (row.presentation.map(presentation) ?? userWords(row.turn))
    }

    /// A row whose reply costs `presentation` (the store keeps it with the presentation).
    static func row(presentation: Int) -> Int { rowBase + presentation }

    static func userWords(_ turn: NativeTurn) -> Int {
        var bytes = 0, reports = 0
        for message in turn.messages {
            let returned = message.workReports.count
            if returned > 0 { reports += returned; continue }
            // PROTOCOL (W532): a message with `agentMessage` costs one closed row
            // (`reports += 1; continue`), like a report, instead of its bytes below.
            for block in message.blocks where block.kind == .text { bytes += block.text.utf8.count }
        }
        return bytes * textByte + reports * 2 * line
    }
}
