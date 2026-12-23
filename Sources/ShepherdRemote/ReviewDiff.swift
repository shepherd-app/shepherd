import Foundation
import ShepherdProtocol

// What a review makes of a diff, shared by the Mac's review pane and the iOS client: line
// comments, the message Request changes and Commit send the agent, and a file for a path a tool
// call named. A file's rows are `ChangesRows`.

/// A reviewer's comment on one diff line.
public struct ReviewComment: Identifiable, Hashable, Sendable {
    public let fileID: String
    public let lineID: Int
    public let filePath: String
    public let lineNumber: Int
    public let marker: String
    public let content: String
    public var text: String
    public var createdAt = Date()

    public var id: String { "\(fileID):\(lineID)" }
    public var path: String { filePath }
    public var line: Int { lineNumber }

    public init(
        fileID: String,
        lineID: Int,
        filePath: String,
        lineNumber: Int,
        marker: String = " ",
        content: String = "",
        text: String
    ) {
        self.fileID = fileID
        self.lineID = lineID
        self.filePath = filePath
        self.lineNumber = lineNumber
        self.marker = marker
        self.content = content
        self.text = text
    }

    /// The comment on `line` of `file`; nil for blank text (saving a blank comment removes it).
    public init?(text: String, line: DiffLine, in file: DiffFile) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.init(fileID: file.id, lineID: line.id, filePath: file.displayPath, lineNumber: line.newLine ?? line.oldLine ?? 0,
                  marker: line.kind.reviewMarker, content: line.text, text: trimmed)
    }
}

/// The review as the agent's next message: every comment in file then line order, quoting its
/// line, then the overall comment.
public func formatReview(files: [DiffFile], comments: [ReviewComment], summary: String, reference: String? = nil) -> String {
    formatReview(fileIDs: files.map(\.id), comments: comments, summary: summary, reference: reference)
}

/// `formatReview` ordered by file ids (`DiffFile.id`, `ChangesFile.id`: the path) rather than
/// loaded diffs: the Changes pane lists files before it loads their hunks.
public func formatReview(fileIDs: [String], comments: [ReviewComment], summary: String, reference: String? = nil) -> String {
    var output = ["Diff review (\(reference ?? "working tree vs HEAD")):", ""]
    let fileOrder = Dictionary(fileIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
    let orderedComments = comments.filter {
        !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }.sorted { lhs, rhs in
        let leftFile = fileOrder[lhs.fileID] ?? Int.max
        let rightFile = fileOrder[rhs.fileID] ?? Int.max
        if leftFile != rightFile { return leftFile < rightFile }
        if lhs.lineNumber != rhs.lineNumber { return lhs.lineNumber < rhs.lineNumber }
        return lhs.lineID < rhs.lineID
    }

    if orderedComments.isEmpty {
        output.append("No line comments.")
    } else {
        for (index, comment) in orderedComments.enumerated() {
            if index > 0 { output.append("") }
            // A comment on the whole file (the Changes pane's file header) quotes no line.
            output.append(comment.lineID < 0 ? "\(comment.filePath) (the whole file)"
                                             : "\(comment.filePath):\(comment.lineNumber) [\(comment.marker) \(comment.content)]")
            output.append(contentsOf: comment.text
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "  \($0)" }
            )
        }
    }

    let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedSummary.isEmpty {
        output.append("")
        output.append("Overall: \(trimmedSummary)")
    }
    return output.joined(separator: "\n")
}

/// The most files a commit request names; the rest are counted.
public let reviewCommitRequestFileLimit = 50

/// Commit: the agent commits the files under review, named so it can't decide there is nothing
/// left (a new file it never staged), addressing the review first when it has notes.
public func formatCommitRequest(files: [DiffFile], comments: [ReviewComment], summary: String, reference: String? = nil) -> String {
    var output = files.isEmpty ? ["Commit these changes."] : ["Commit these changes:"]
    output += files.prefix(reviewCommitRequestFileLimit).map { file in
        switch ReviewFileStatus(file) {
        case .added: "- \(file.displayPath) (new)"
        case .deleted: "- \(file.displayPath) (deleted)"
        case .renamed: "- \(file.displayPath) (renamed from \(file.oldPath ?? "?"))"
        case .modified: "- \(file.displayPath)"
        }
    }
    if files.count > reviewCommitRequestFileLimit {
        output.append("- and \(files.count - reviewCommitRequestFileLimit) more")
    }
    let hasNotes = !comments.isEmpty || !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    if hasNotes {
        output += ["", "Before committing, address the review below.", "",
                   formatReview(files: files, comments: comments, summary: summary, reference: reference)]
    }
    return output.joined(separator: "\n")
}

extension DiffLine.Kind {
    /// The sign a review quotes a line with.
    public var reviewMarker: String {
        switch self {
        case .context: return " "
        case .added: return "+"
        case .removed: return "-"
        }
    }
}

/// The diff file `path` names: exact, or either path ending in the other (tool calls report
/// absolute or cwd-relative paths; diff paths are repository-relative).
public func reviewFile(matching path: String, in files: [DiffFile]) -> DiffFile? {
    files.first { $0.displayPath == path }
        ?? files.first { path.hasSuffix("/" + $0.displayPath) || $0.displayPath.hasSuffix("/" + path) }
}
