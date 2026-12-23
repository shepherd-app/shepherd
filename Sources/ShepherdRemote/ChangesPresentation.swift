import Foundation
import ShepherdProtocol

// What the Changes pane says around its diff, shared by the Mac and the iOS client: the send
// bar that replaced the overall comment box (ChangesSplit, MobileChanges), the message it sends,
// and the "Edited N files" card drawn from the turns the host recorded.

/// "Send 1 comment", "Send 3 comments" (MobileChanges' button).
public func reviewSendTitle(comments: Int) -> String {
    "Send \(comments) comment\(comments == 1 ? "" : "s")"
}

/// The send bar's two lines: "1 comment" over "on outbox.go, not sent yet" (or "on 2 files").
public func reviewPendingText(_ comments: [ReviewComment]) -> (count: String, detail: String) {
    let count = "\(comments.count) comment\(comments.count == 1 ? "" : "s")"
    let files = Set(comments.map(\.fileID))
    let place = files.count == 1 ? (comments.first.map { ($0.filePath as NSString).lastPathComponent } ?? "") : "\(files.count) files"
    return (count, "on \(place), not sent yet")
}

/// "just now", "12m ago", then the clock time: when a comment was written.
public func reviewCommentAge(_ date: Date, now: Date = Date()) -> String {
    let seconds = now.timeIntervalSince(date)
    if seconds < 60 { return "just now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
    return nativeClockText(date.timeIntervalSince1970 * 1000)
}

/// The review as the agent's next turn: every line comment, in the order the pane lists files,
/// under the scope it was written against ("Branch · vs main"). There is no overall comment:
/// anything else is said in the thread.
public func formatChangesReview(fileIDs: [String], comments: [ReviewComment], scopeTitle: String) -> String {
    formatReview(fileIDs: fileIDs, comments: comments, summary: "", reference: scopeTitle)
}

extension NativeTurnChanges {
    /// The card for a turn the host recorded: its files (the first `ChangesLimits.turnFiles`)
    /// as the card lists them. nil for a turn that changed nothing.
    public init?(turn: ChangesTurn) {
        guard turn.fileCount > 0 else { return nil }
        let files = turn.files.map { file in
            File(path: file.path, status: file.status == .added ? .added : file.status == .deleted ? .deleted : .modified,
                 added: file.added, removed: file.removed)
        }
        self.init(files: files, added: turn.added, removed: turn.removed, fileCount: turn.fileCount, turnID: turn.id,
                  undone: turn.state == .undone, canUndo: turn.canUndo, canRedo: turn.canRedo)
    }
}

/// The recorded turns by the user message (pi's stamp on it) that opened each, the last recorded
/// for a stamp winning: one pass over the record instead of one per reply drawn.
public func changesTurnsByMessage(_ turns: [ChangesTurn]?) -> [Double: ChangesTurn] {
    guard let turns else { return [:] }
    return Dictionary(turns.compactMap { turn in turn.messageTimestamp.map { ($0, turn) } }, uniquingKeysWith: { _, last in last })
}
