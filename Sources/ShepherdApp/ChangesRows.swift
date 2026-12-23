import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// The Changes pane's rows for one file (ChangesSplit, ChangesUnified, FoldRow): unified lines or
// split pairs, with unmodified lines folded by ShepherdRemote's rules (`ChangesRows`); the pane
// builds a file's rows once per state (its layout, reveals, colors) and never while drawing.

/// How the diff is laid out: side by side, or one column.
enum ChangesLayout: Equatable, Sendable {
    case split, unified
}

/// The pane's choice: split when it is at least 900pt wide, else unified, until the reader picks
/// one (the toolbar's toggle, ⌥U).
enum ChangesLayoutChoice: Equatable, Sendable {
    case automatic, split, unified

    static let splitMinWidth: CGFloat = 900

    func resolved(width: CGFloat) -> ChangesLayout {
        switch self {
        case .automatic: width >= Self.splitMinWidth ? .split : .unified
        case .split: .split
        case .unified: .unified
        }
    }
}

extension ChangesFoldSpan {
    /// Lines one reveal arrow shows.
    static let revealStep = 20

    /// The lines a reveal shows: the 20 at the fold's bottom edge (up), the 20 at its top (down),
    /// or all of them.
    func revealed(_ reveal: SHDiffReveal, step: Int = ChangesFoldSpan.revealStep) -> ClosedRange<Int> {
        switch reveal {
        case .all: lines
        case .up: max(lines.lowerBound, lines.upperBound - step + 1)...lines.upperBound
        case .down: lines.lowerBound...min(lines.upperBound, lines.lowerBound + step - 1)
        }
    }
}

extension ChangesRows {
    /// `file`'s rows. `revealed` holds old line numbers of unchanged lines the reader opened;
    /// `colors` are syntax colors by line id and `words` word-diff ranges (UTF-16) by line id.
    /// A modified line's changed words sit on a second layer of its tint (`wordTint`).
    @MainActor
    static func rows(_ file: DiffFile, layout: ChangesLayout, revealed: IndexSet = [], truncated: Bool = false,
                     colors: [Int: AttributedString]? = nil, words: [Int: [Range<Int>]]? = nil) -> [SHChangesRow] {
        let tints = (added: Color.sh.doneTint, removed: Color.sh.failedTint)
        return rows(file, layout: layout, revealed: revealed, truncated: truncated, colors: colors, words: words, tints: tints)
    }

    static func rows(_ file: DiffFile, layout: ChangesLayout, revealed: IndexSet, truncated: Bool,
                     colors: [Int: AttributedString]?, words: [Int: [Range<Int>]]?,
                     tints: (added: Color, removed: Color)) -> [SHChangesRow] {
        if file.isBinary { return [.notice(id: "\(file.id)\u{0}binary", text: "Binary file")] }
        func content(_ line: DiffLine) -> SHDiffLineContent {
            var text = colors?[line.id] ?? AttributedString(line.text)
            if let ranges = words?[line.id], line.kind != .context {
                let tint = line.kind == .added ? tints.added : tints.removed
                for range in DiffWords.stringRanges(ranges, in: line.text) {
                    if let attributed = Range(range, in: text) { text[attributed].backgroundColor = tint }
                }
            }
            return SHDiffLineContent(id: "\(file.id)\u{0}\(line.id)", key: line.id, kind: line.kind.diffKind,
                                     oldNumber: line.oldLine, newNumber: line.newLine, text: text, source: line.text)
        }
        var rows: [SHChangesRow] = ChangesRows.rows(file, split: layout == .split, revealed: revealed).compactMap { row in
            switch row {
            case .hunk: nil // The pane draws none; its folds say where a hunk starts.
            case .line(let line): .line(content(line))
            case .pair(let old, let new):
                .pair(id: "\(file.id)\u{0}p\((old ?? new)?.id ?? 0)", old: old.map(content), new: new.map(content))
            case .fold(let span, let up, let down):
                .fold(SHDiffFold(id: foldID(fileID: file.id, span: span), count: span.lines.count, revealsUp: up, revealsDown: down))
            }
        }
        if truncated {
            rows.append(.notice(id: "\(file.id)\u{0}truncated", text: "The rest of this file is left out: it is too long to show."))
        }
        return rows
    }
}

/// A file's diff in a Changes list: the status letter and counts the list gave, for files whose
/// hunks have not arrived yet.
extension ChangesFile {
    var shStatus: SHFileStatus {
        switch status {
        case .added: .added
        case .deleted: .deleted
        case .renamed: .renamed
        case .modified: .modified
        }
    }
}
