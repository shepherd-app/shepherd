import Foundation
import ShepherdProtocol

// A file's diff as rows, shared by the Mac's Changes pane and the iPhone and iPad review: every
// added and removed line shows, unchanged lines away from a change fold, and a comment finds its
// line again after a reload. Values only: each app maps a row to what it draws.

/// A fold of unmodified lines: the old line numbers it hides, and whether they came with the
/// diff (a run inside a full file) or sit between hunks (the file must be fetched whole first).
public struct ChangesFoldSpan: Hashable, Sendable {
    public let lines: ClosedRange<Int>
    public let loaded: Bool

    public init(lines: ClosedRange<Int>, loaded: Bool) {
        self.lines = lines
        self.loaded = loaded
    }
}

/// One row of a file's diff.
public enum ChangesRow: Equatable, Sendable {
    /// A hunk's header, only where asked for (`hunkHeads`).
    case hunk(id: String, header: String)
    case line(DiffLine)
    /// Side by side; either side may be missing, never both.
    case pair(old: DiffLine?, new: DiffLine?)
    case fold(ChangesFoldSpan, revealsUp: Bool, revealsDown: Bool)
}

public enum ChangesRows {
    /// Unchanged lines kept beside a change before the rest fold (git's own context).
    static let context = 3
    /// The fewest unchanged lines a fold hides; a shorter run shows.
    static let minimumFold = 4

    /// A fold's id: the file's, then the old lines it hides and whether they are loaded.
    public static func foldID(fileID: String, span: ChangesFoldSpan) -> String {
        "\(fileID)\u{0}f\(span.lines.lowerBound)-\(span.lines.upperBound)\(span.loaded ? "" : "g")"
    }

    /// The span a fold's id names.
    public static func span(ofFold id: String) -> ChangesFoldSpan? {
        guard let marker = id.range(of: "\u{0}f", options: .backwards) else { return nil }
        var tail = id[marker.upperBound...]
        let loaded = !tail.hasSuffix("g")
        if !loaded { tail = tail.dropLast() }
        let bounds = tail.split(separator: "-").compactMap { Int($0) }
        guard bounds.count == 2, bounds[0] <= bounds[1] else { return nil }
        return ChangesFoldSpan(lines: bounds[0]...bounds[1], loaded: loaded)
    }

    /// `file`'s rows, unified or `split`. `revealed` holds old line numbers of unchanged lines the
    /// reader opened. With `hunkHeads` each hunk starts with its header, after the fold before it.
    public static func rows(_ file: DiffFile, split: Bool, revealed: IndexSet = [], hunkHeads: Bool = false) -> [ChangesRow] {
        var rows: [ChangesRow] = []
        // Consecutive shown lines, laid out together (split pairs a run of removals with the
        // additions after it).
        var block: [DiffLine] = []
        func flush() {
            guard !block.isEmpty else { return }
            if split {
                rows.append(contentsOf: pairs(block).map { ChangesRow.pair(old: $0, new: $1) })
            } else {
                rows.append(contentsOf: block.map { ChangesRow.line($0) })
            }
            block = []
        }

        var previousOldEnd = 0
        let hunks = file.hunks.filter { !$0.lines.isEmpty }
        for (hunkIndex, hunk) in hunks.enumerated() {
            // Lines between hunks came without the diff: a fold that fetches the file whole.
            if let firstOld = firstOldLine(hunk), firstOld - 1 > previousOldEnd {
                let span = ChangesFoldSpan(lines: (previousOldEnd + 1)...(firstOld - 1), loaded: false)
                flush()
                rows.append(.fold(span, revealsUp: true, revealsDown: hunkIndex > 0))
            }
            if hunkHeads {
                flush()
                rows.append(.hunk(id: "\(file.id)\u{0}\(hunk.id)", header: hunk.header))
            }
            let lines = hunk.lines
            let near = nearChanges(lines)
            let hasChanges = near.contains(true)
            var hidden: [DiffLine] = []
            func closeHidden(atEnd: Bool) {
                guard !hidden.isEmpty else { return }
                // A run too short to be worth a fold row stays in view.
                guard hidden.count >= minimumFold else {
                    block.append(contentsOf: hidden)
                    hidden = []
                    return
                }
                let numbers = hidden.compactMap(\.oldLine)
                if let first = numbers.first, let last = numbers.last {
                    flush()
                    let atStart = rows.allSatisfy { if case .hunk = $0 { true } else { false } }
                    rows.append(.fold(ChangesFoldSpan(lines: first...last, loaded: true), revealsUp: !atEnd, revealsDown: !atStart))
                }
                hidden = []
            }
            for (index, line) in lines.enumerated() {
                let open = line.oldLine.map { revealed.contains($0) } ?? false
                // A hunk without changes is a whole unchanged file: nothing is kept around it.
                if (near[index] && hasChanges) || open {
                    closeHidden(atEnd: false)
                    block.append(line)
                } else {
                    hidden.append(line)
                }
            }
            let last = hunkIndex == hunks.count - 1
            closeHidden(atEnd: last)
            previousOldEnd = lastOldLine(hunk) ?? previousOldEnd
        }
        flush()
        return rows
    }

    /// Whether each line is a change or within `context` lines of one: two passes, so a whole
    /// file costs its length, not its length times its changes.
    static func nearChanges(_ lines: [DiffLine]) -> [Bool] {
        var distance = Array(repeating: Int.max, count: lines.count)
        var last = Int.min / 2
        for index in lines.indices {
            if lines[index].kind != .context { last = index }
            distance[index] = index - last
        }
        last = Int.max / 2
        for index in lines.indices.reversed() {
            if lines[index].kind != .context { last = index }
            distance[index] = min(distance[index], last - index)
        }
        return distance.map { $0 <= context }
    }

    /// Each unchanged line beside itself; each run of removals beside the additions after it,
    /// line for line, the longer side's extra lines against filler (the pairing `DiffWords` uses).
    static func pairs(_ lines: [DiffLine]) -> [(DiffLine?, DiffLine?)] {
        var result: [(DiffLine?, DiffLine?)] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            switch line.kind {
            case .context:
                result.append((line, line))
                index += 1
            case .removed, .added:
                var removed: [DiffLine] = []
                while index < lines.count, lines[index].kind == .removed { removed.append(lines[index]); index += 1 }
                var added: [DiffLine] = []
                while index < lines.count, lines[index].kind == .added { added.append(lines[index]); index += 1 }
                for offset in 0..<max(removed.count, added.count) {
                    result.append((offset < removed.count ? removed[offset] : nil, offset < added.count ? added[offset] : nil))
                }
            }
        }
        return result
    }

    /// The old line number a hunk starts at: its first line with one, less the additions before it.
    static func firstOldLine(_ hunk: DiffHunk) -> Int? {
        guard let index = hunk.lines.firstIndex(where: { $0.oldLine != nil }), let number = hunk.lines[index].oldLine else {
            // Only additions: they follow the old line the header names.
            return oldStart(hunk.header).map { $0 + 1 }
        }
        return number
    }

    static func lastOldLine(_ hunk: DiffHunk) -> Int? {
        hunk.lines.last { $0.oldLine != nil }?.oldLine ?? oldStart(hunk.header)
    }

    /// "@@ -12,5 +12,6 @@" → 12.
    static func oldStart(_ header: String) -> Int? {
        guard let minus = header.firstIndex(of: "-") else { return nil }
        let digits = header[header.index(after: minus)...].prefix { $0.isNumber }
        return Int(digits)
    }

    /// Re-anchors comments to `file` after its lines were fetched again (a whole file, another
    /// scope): the same side's line with the same number and text keeps the comment; others keep
    /// their text and cite. A line's id is its place in the diff, so a comment whose line is gone
    /// can share its id with an unrelated line: with `detaches` it takes an id no line has, sits
    /// under none, and finds its line again if a later load brings it back.
    public static func reanchor(_ comments: [ReviewComment], in file: DiffFile, detaches: Bool = false) -> [ReviewComment] {
        let lines = file.hunks.flatMap(\.lines)
        let ids = Set(lines.map(\.id))
        var free = max(ids.max() ?? 0, comments.lazy.filter { $0.fileID == file.id }.map(\.lineID).max() ?? 0) + 1
        /// The id each taken one moved to: a comment and its draft, on one line, move together.
        var detached: [Int: Int] = [:]
        return comments.map { comment in
            guard comment.fileID == file.id, comment.lineID >= 0 else { return comment }
            let match = lines.first { line in
                line.kind.reviewMarker == comment.marker && line.text == comment.content
                    && (line.kind == .removed ? line.oldLine : line.newLine) == comment.lineNumber
            }
            if let match { return match.id == comment.lineID ? comment : comment.anchored(to: match.id) }
            guard detaches, ids.contains(comment.lineID) else { return comment }
            if let id = detached[comment.lineID] { return comment.anchored(to: id) }
            defer { free += 1 }
            detached[comment.lineID] = free
            return comment.anchored(to: free)
        }
    }
}

private extension ReviewComment {
    func anchored(to lineID: Int) -> ReviewComment {
        var moved = ReviewComment(fileID: fileID, lineID: lineID, filePath: filePath, lineNumber: lineNumber, marker: marker,
                                  content: content, text: text)
        moved.createdAt = createdAt
        return moved
    }
}

// MARK: Following the agent's turns

extension ChangesScope {
    /// Whether the new side is the working tree, which Commit… and a file's Revert act on.
    public var comparesWorkingTree: Bool {
        switch self {
        case .uncommitted, .unstaged, .branch: true
        case .lastTurn, .turn, .staged, .commits, .pullRequest: false
        }
    }

    /// Whether a turn ending, an Undo or a Redo can change what the scope shows, so its review reloads.
    public var followsTurns: Bool { comparesWorkingTree || kind == .lastTurn }
}

extension ChangesTurn {
    /// Whether this, the latest turn, settled since `old` was the latest: it ended, or was undone or redone.
    public func settled(since old: ChangesTurn?) -> Bool {
        state != .running && (old?.id != id || old?.state != state)
    }
}

// MARK: Copying the diff

/// A shell command that applies `patch` in the current checkout (Copy git apply command).
public func changesApplyCommand(_ patch: String) -> String {
    var marker = "SHEPHERD_PATCH"
    while patch.contains(marker) { marker += "_" }
    let body = patch.hasSuffix("\n") ? patch : patch + "\n"
    return "git apply --3way <<'\(marker)'\n\(body)\(marker)\n"
}

/// What a copy says when the host cut the patch short.
public let changesPatchTooBig = "This diff is too big to copy from the host. Nothing was copied."
