import Foundation
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdSessions
@testable import ShepherdApp

/// Unified diff text → files, hunks, and numbered lines. Running git is the integration tier;
/// this is the parser alone, on fixture text.
@Suite("Git diff parsing")
struct GitDiffParseTests {
    @Test func aModificationKeepsBothSidesLineNumbers() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/file.txt b/file.txt
        index 1111111..2222222 100644
        --- a/file.txt
        +++ b/file.txt
        @@ -1,3 +1,4 @@ heading
         first
        -old
        +new
        +extra
         last
        """).first)

        #expect(file.oldPath == "file.txt" && file.newPath == "file.txt" && file.displayPath == "file.txt")
        #expect(!file.isNew && !file.isDeleted && !file.isRenamed && !file.isBinary)
        #expect(file.addedCount == 2 && file.removedCount == 1)
        let hunk = try #require(file.hunks.first)
        #expect(hunk.header == "@@ -1,3 +1,4 @@ heading")
        #expect(hunk.lines.map(\.kind) == [.context, .removed, .added, .added, .context])
        #expect(hunk.lines.map(\.text) == ["first", "old", "new", "extra", "last"])
        #expect(hunk.lines.map(\.oldLine) == [1, 2, nil, nil, 3])
        #expect(hunk.lines.map(\.newLine) == [1, nil, 2, 3, 4])
    }

    @Test func aNewFileHasNoOldSide() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/new.txt b/new.txt
        new file mode 100644
        index 0000000..abcdef0
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1,2 @@
        +one
        +two
        """).first)

        #expect(file.oldPath == nil && file.newPath == "new.txt" && file.displayPath == "new.txt")
        #expect(file.isNew && !file.isDeleted)
        #expect(file.hunks.first?.lines.map(\.newLine) == [1, 2])
        #expect(file.hunks.first?.lines.map(\.oldLine) == [nil, nil])
    }

    @Test func aDeletedFileIsShownByItsOldPath() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/old.txt b/old.txt
        deleted file mode 100644
        --- a/old.txt
        +++ /dev/null
        @@ -1,2 +0,0 @@
        -one
        -two
        """).first)

        #expect(file.oldPath == "old.txt" && file.newPath == nil && file.displayPath == "old.txt")
        #expect(file.isDeleted && !file.isNew)
        #expect(file.removedCount == 2)
        #expect(file.hunks.first?.lines.map(\.oldLine) == [1, 2])
    }

    @Test func aPureRenameHasNoHunks() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/old-name.txt b/new-name.txt
        similarity index 100%
        rename from old-name.txt
        rename to new-name.txt
        """).first)

        #expect(file.oldPath == "old-name.txt" && file.newPath == "new-name.txt" && file.displayPath == "new-name.txt")
        #expect(file.isRenamed && file.hunks.isEmpty)
    }

    @Test func binaryFilesAreFlaggedFromEitherGitSpelling() throws {
        let changed = try #require(DiffFile.parse("""
        diff --git a/image.bin b/image.bin
        index 1111111..2222222 100644
        Binary files a/image.bin and b/image.bin differ
        """).first)
        #expect(changed.isBinary && changed.hunks.isEmpty && changed.displayPath == "image.bin")

        let added = try #require(DiffFile.parse("""
        diff --git a/new.bin b/new.bin
        new file mode 100644
        GIT binary patch
        literal 0
        """).first)
        #expect(added.isBinary && added.isNew && added.oldPath == nil && added.newPath == "new.bin")
    }

    @Test func aBinaryFileWithAndInItsNameKeepsItsWholePath() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/Research and Development/logo.png b/Research and Development/logo.png
        index 1111111..2222222 100644
        Binary files a/Research and Development/logo.png and b/Research and Development/logo.png differ
        """).first)

        #expect(file.oldPath == "Research and Development/logo.png" && file.newPath == file.oldPath && !file.isRenamed)
    }

    /// Revert deletes the file a diff names, so a name cut short would delete another one.
    @Test(arguments: ["foo and b/x.png", "q and /dev/null", "q and /dev/null.png", "plan b/notes", "a b/a b/c", "x and b/x and b/y", "notes "])
    func aNewDeletedOrChangedFileKeepsItsWholePath(_ name: String) throws {
        let header = "diff --git a/\(name) b/\(name)\n"
        let empty = try #require(DiffFile.parse(header + "new file mode 100644\nindex 0000000..e69de29").first)
        #expect(empty.newPath == name && empty.oldPath == nil && empty.isNew)
        let added = try #require(DiffFile.parse(header + "new file mode 100644\nBinary files /dev/null and b/\(name) differ").first)
        #expect(added.newPath == name && added.oldPath == nil && added.isNew && added.isBinary)
        let deleted = try #require(DiffFile.parse(header + "deleted file mode 100644\nBinary files a/\(name) and /dev/null differ").first)
        #expect(deleted.oldPath == name && deleted.newPath == nil && deleted.isDeleted)
        let changed = try #require(DiffFile.parse(header + "Binary files a/\(name) and b/\(name) differ").first)
        #expect(changed.oldPath == name && changed.newPath == name && !changed.isRenamed)
    }

    @Test(arguments: ["rename", "copy"])
    func aMovedBinaryFileKeepsTheNamesGitGivesEachSideAlone(_ verb: String) throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/logo.bin b/drag and b/notes.txt
        similarity index 90%
        \(verb) from logo.bin
        \(verb) to drag and b/notes.txt
        index 1111111..2222222 100644
        Binary files a/logo.bin and b/drag and b/notes.txt differ
        """).first)

        #expect(file.oldPath == "logo.bin" && file.newPath == "drag and b/notes.txt" && file.isRenamed && file.isBinary)
    }

    @Test func lineIDsAreUniqueAcrossTheFilesHunks() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/file.txt b/file.txt
        --- a/file.txt
        +++ b/file.txt
        @@ -2,2 +2,2 @@ first
         one
        -two
        +two changed
        @@ -10,1 +10,2 @@ second
         ten
        +eleven
        """).first)

        #expect(file.hunks.map { $0.lines.map(\.id) } == [[0, 1, 2], [3, 4]])
        #expect(file.hunks[1].lines.map(\.oldLine) == [10, nil])
        #expect(file.hunks[1].lines.map(\.newLine) == [10, 11])
        #expect(Set(file.hunks.map(\.id)).count == 2)
    }

    @Test func noNewlineMarkersAreNotLines() throws {
        let file = try #require(DiffFile.parse("""
        diff --git a/file.txt b/file.txt
        --- a/file.txt
        +++ b/file.txt
        @@ -1 +1 @@
        -old
        \\ No newline at end of file
        +new
        \\ No newline at end of file
        """).first)
        #expect(file.hunks.first?.lines.map(\.text) == ["old", "new"])
    }

    @Test func multipleFilesSplitOnTheirHeaders() {
        let files = DiffFile.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -a
        +A
        diff --git a/b.txt b/b.txt
        --- a/b.txt
        +++ b/b.txt
        @@ -1 +1 @@
        -b
        +B
        """)
        #expect(files.map(\.displayPath) == ["a.txt", "b.txt"])
        #expect(files.map(\.addedCount) == [1, 1])
    }

    /// Output without a `diff --git` header still parses from its ---/+++ markers, and CRLF
    /// line endings never leak `\r` into line text.
    @Test func headerlessDiffsAndCRLFLinesParse() throws {
        let file = try #require(DiffFile.parse("--- /dev/null\r\n+++ b/untracked.txt\r\n@@ -0,0 +1 @@\r\n+hello\r\n").first)
        #expect(file.displayPath == "untracked.txt" && file.isNew)
        #expect(file.hunks.first?.lines.map(\.text) == ["hello"])
    }

    @Test func quotedPathsLoseTheirQuotes() throws {
        let file = try #require(DiffFile.parse("""
        diff --git "a/with space.txt" "b/with space.txt"
        --- "a/with space.txt"
        +++ "b/with space.txt"
        @@ -1 +1 @@
        -x
        +y
        """).first)
        #expect(file.displayPath == "with space.txt")
    }

    /// git writes a name with a quote, backslash or (under `core.quotepath`) non-ASCII byte C-quoted.
    @Test func quotedPathsAreUnescaped() {
        let files = DiffFile.parse(#"""
        diff --git "a/say \"hi\".txt" "b/say \"hi\".txt"
        --- "a/say \"hi\".txt"\#t
        +++ "b/say \"hi\".txt"\#t
        @@ -1 +1 @@
        -x
        +y
        diff --git "a/back\\slash" "b/back\\slash"
        new file mode 100644
        diff --git a/plain.txt "b/caf\303\251.txt"
        similarity index 100%
        rename from plain.txt
        rename to "caf\303\251.txt"
        """#)
        #expect(files.map(\.displayPath) == [#"say "hi".txt"#, #"back\slash"#, "café.txt"])
        #expect(files.map(\.oldPath) == [#"say "hi".txt"#, nil, "plain.txt"])
    }

    @Test func emptyInputHasNoFiles() {
        #expect(DiffFile.parse("").isEmpty)
    }
}

/// A tool call reports an absolute or cwd-relative path; diff paths are repository-relative.
@Suite("Review file matching")
struct ReviewFileMatchingTests {
    private let files = [Fixture.diffFile("Sources/App.swift"), Fixture.diffFile("README.md")]

    @Test(arguments: [
        ("Sources/App.swift", "Sources/App.swift"),
        ("/Users/me/repo/Sources/App.swift", "Sources/App.swift"),
        ("App.swift", "Sources/App.swift"),
        ("README.md", "README.md"),
        ("pp.swift", nil),
        ("Other.swift", nil),
    ] as [(String, String?)])
    func pathsMatchExactlyOrOnAPathComponentBoundary(path: String, match: String?) {
        #expect(reviewFile(matching: path, in: files)?.id == match)
    }
}

/// The review the agent receives: every comment with its line for context, in file order.
@Suite("Review formatting")
@MainActor
struct ReviewFormattingTests {
    @Test func commentsFollowFileThenLineOrderWithTheirDiffLine() {
        let files = [Fixture.diffFile("Sources/Foo.swift"), Fixture.diffFile("Sources/Bar.swift")]
        let comments = [
            ReviewComment(fileID: "Sources/Bar.swift", lineID: 0, filePath: "Sources/Bar.swift", lineNumber: 7,
                          marker: "-", content: "old", text: "remove this branch"),
            ReviewComment(fileID: "Sources/Foo.swift", lineID: 3, filePath: "Sources/Foo.swift", lineNumber: 42,
                          marker: "+", content: "let x = 1", text: "prefer a named constant\nand document it"),
            ReviewComment(fileID: "Sources/Foo.swift", lineID: 1, filePath: "Sources/Foo.swift", lineNumber: 2,
                          marker: " ", content: "import Foo", text: "   "),
        ]

        #expect(formatReview(files: files, comments: comments, summary: "  ship it \n") == """
        Diff review (working tree vs HEAD):

        Sources/Foo.swift:42 [+ let x = 1]
          prefer a named constant
          and document it

        Sources/Bar.swift:7 [- old]
          remove this branch

        Overall: ship it
        """)
    }

    @Test func aReviewWithoutCommentsSaysSo() {
        #expect(formatReview(files: [], comments: [], summary: "looks good") == """
        Diff review (working tree vs HEAD):

        No line comments.

        Overall: looks good
        """)
    }

    @Test func theHeaderNamesTheReferenceAndABlankSummaryIsOmitted() {
        #expect(formatReview(files: [], comments: [], summary: " \n", reference: "main..HEAD") == """
        Diff review (main..HEAD):

        No line comments.
        """)
    }

}
