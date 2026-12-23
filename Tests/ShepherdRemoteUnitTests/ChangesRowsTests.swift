import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// The one folding and re-anchoring rule the Mac's Changes pane and the iPhone and iPad review
/// share. The Mac's own rows over it are ShepherdAppUnitTests' `ChangesRowsTests`.
@Suite("Changes rows")
struct ChangesRowsTests {
    /// A 300-line new file, and a hunk that replaces 20 lines with 12.
    private static let long = DiffFile.parse(
        "diff --git a/new.swift b/new.swift\nnew file mode 100644\n--- /dev/null\n+++ b/new.swift\n@@ -0,0 +1,300 @@\n"
            + (1...300).map { "+new \($0)" }.joined(separator: "\n") + "\n"
            + "diff --git a/old.swift b/old.swift\n--- a/old.swift\n+++ b/old.swift\n@@ -40,21 +40,13 @@\n line\n"
            + (1...20).map { "-old \($0)" }.joined(separator: "\n") + "\n" + (1...12).map { "+new \($0)" }.joined(separator: "\n") + "\n")

    private static func folds(_ rows: [ChangesRow]) -> [ChangesFoldSpan] {
        rows.compactMap { if case .fold(let span, _, _) = $0 { span } else { nil } }
    }

    /// No added or removed line folds, however long its run; only the unchanged lines before a hunk do.
    @Test(arguments: [false, true])
    func addedAndRemovedLinesNeverFold(split: Bool) {
        #expect(Self.long.map(\.displayPath) == ["new.swift", "old.swift"])
        #expect(Self.folds(ChangesRows.rows(Self.long[0], split: split)).isEmpty)
        #expect(ChangesRows.rows(Self.long[0], split: split).count == 300)
        #expect(Self.folds(ChangesRows.rows(Self.long[1], split: split)) == [ChangesFoldSpan(lines: 1...39, loaded: false)])
        #expect(ChangesRows.rows(Self.long[1], split: split).count == (split ? 1 + 1 + 20 : 1 + 1 + 32))
    }

    /// The iPhone and iPad draw a hunk's header under the fold before it.
    @Test func hunkHeadsFollowTheFoldBeforeThem() {
        let rows = ChangesRows.rows(Self.long[1], split: false, hunkHeads: true)
        guard case .fold = rows[0], case .hunk(_, let header) = rows[1], case .line = rows[2] else {
            Issue.record("unexpected head: \(rows.prefix(3))"); return
        }
        #expect(header.hasPrefix("@@ -40,21"))
    }

    /// A hunk that only adds starts after the old line its header names.
    @Test func aHunkThatOnlyAddsStartsAfterItsHeadersOldLine() {
        #expect(ChangesRows.oldStart("@@ -12,0 +13,5 @@ func x()") == 12)
        let hunk = DiffHunk(header: "@@ -12,0 +13,2 @@", lines: [DiffLine(kind: .added, text: "a", oldLine: nil, newLine: 13, id: 1)])
        #expect(ChangesRows.firstOldLine(hunk) == 13 && ChangesRows.lastOldLine(hunk) == 12)
    }

    // MARK: Comments

    private static func file(_ body: String) -> DiffFile {
        DiffFile.parse("diff --git a/a.go b/a.go\n--- a/a.go\n+++ b/a.go\n\(body)\n")[0]
    }

    private static func comment(_ text: String, on content: String, in file: DiffFile) throws -> ReviewComment {
        let line = try #require(file.hunks.flatMap(\.lines).first { $0.text == content })
        return try #require(ReviewComment(text: text, line: line, in: file))
    }

    /// A hunk that appears above shifts every line's id: the comment follows its side, number and
    /// text, keeping when it was written.
    @Test func aCommentFollowsItsLineWhenIdsShift() throws {
        let before = Self.file("@@ -20,2 +20,2 @@\n keep\n-was\n+now")
        let after = Self.file("@@ -1,2 +1,2 @@\n top\n-a\n+b\n@@ -20,2 +20,2 @@\n keep\n-was\n+now")
        let comment = try Self.comment("Wrap it", on: "now", in: before)
        let moved = ChangesRows.reanchor([comment], in: after)[0]
        #expect(moved.lineID != comment.lineID)
        #expect(after.hunks.flatMap(\.lines).first { $0.id == moved.lineID }?.text == "now")
        #expect(moved.text == "Wrap it" && moved.createdAt == comment.createdAt && moved.lineNumber == comment.lineNumber)
    }

    /// A comment whose line is gone keeps its id for the Mac; detached it takes one no line has,
    /// the same as the draft on its line, and finds the line again when it comes back.
    @Test func aCommentWhoseLineIsGoneSitsUnderNoOtherLine() throws {
        let before = Self.file("@@ -20,2 +20,2 @@\n keep\n-was\n+now")
        let after = Self.file("@@ -20,2 +20,2 @@\n keep\n-was\n+later")
        let comment = try Self.comment("Wrap it", on: "now", in: before)
        let other = try Self.comment("Keep", on: "keep", in: before)
        #expect(ChangesRows.reanchor([comment], in: after) == [comment])
        let moved = ChangesRows.reanchor([comment, other, comment], in: after, detaches: true)
        #expect(!after.hunks.flatMap(\.lines).map(\.id).contains(moved[0].lineID))
        #expect(moved[0].lineID == moved[2].lineID && moved[1] == other)
        #expect(moved[0].content == "now" && moved[0].text == "Wrap it", "it still quotes the line it was written on")
        #expect(ChangesRows.reanchor(moved, in: after, detaches: true) == moved, "a second reload leaves it")
        #expect(ChangesRows.reanchor(moved, in: before, detaches: true) == [comment, other, comment])
    }

    // MARK: Following turns

    @Test func aTurnSettlesWhenItEndsIsUndoneOrRedone() {
        let id = UUID()
        let turn = { (state: ChangesTurn.State) in ChangesTurn(id: id, startedAt: 1, state: state) }
        #expect(!turn(.running).settled(since: nil))
        #expect(turn(.ready).settled(since: turn(.running)) && turn(.ready).settled(since: nil))
        #expect(!turn(.ready).settled(since: turn(.ready)))
        #expect(turn(.undone).settled(since: turn(.ready)) && turn(.ready).settled(since: turn(.undone)))
        let scopes: [ChangesScope] = [.uncommitted, .unstaged, .branch(base: nil), .lastTurn, .turn(id: id), .staged, .pullRequest,
                                      .commits(first: "a", last: "b")]
        #expect(scopes.map(\.followsTurns) == [true, true, true, true, true, false, false, false])
    }

    @Test func copyingAPatchAsACommandWrapsItInAHereDocument() {
        #expect(changesApplyCommand("diff --git a/x b/x\n") == "git apply --3way <<'SHEPHERD_PATCH'\ndiff --git a/x b/x\nSHEPHERD_PATCH\n")
        #expect(changesApplyCommand("SHEPHERD_PATCH").hasPrefix("git apply --3way <<'SHEPHERD_PATCH_'"), "a marker the patch never holds")
    }
}
