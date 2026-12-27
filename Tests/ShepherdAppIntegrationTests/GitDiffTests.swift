import Foundation
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions
@testable import ShepherdApp

@Suite("Per-file revert", .integrationTimeLimit)
struct GitDiffRevertTests {
    @Test(arguments: ["*.txt", ":(glob)*.txt", "[ab].txt"])
    func revertingALiteralFilenameLeavesOtherFilesAndTheirStagingAlone(path: String) throws {
        let repo = try makeScratchRepo(files: [path: "original selected\n", "a.txt": "original other\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        let selected = repo.appendingPathComponent(path)
        let other = repo.appendingPathComponent("a.txt")
        try "staged selected\n".write(to: selected, atomically: true, encoding: .utf8)
        try "staged other\n".write(to: other, atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try "working selected\n".write(to: selected, atomically: true, encoding: .utf8)
        try "working other\n".write(to: other, atomically: true, encoding: .utf8)
        let otherIndex = try git(["ls-files", "--stage", "--", "a.txt"], in: repo)
        let head = try git(["rev-parse", "HEAD"], in: repo)
        let file = try #require(GitDiff.load(cwd: repo.path, reference: nil).first { $0.displayPath == path })

        try GitDiff.revert(file, cwd: repo.path)

        #expect(try String(contentsOf: selected, encoding: .utf8) == "original selected\n")
        #expect(try git(["show", ":" + path], in: repo) == "original selected\n")
        #expect(try String(contentsOf: other, encoding: .utf8) == "working other\n")
        #expect(try git(["ls-files", "--stage", "--", "a.txt"], in: repo) == otherIndex)
        #expect(try git(["rev-parse", "HEAD"], in: repo) == head)
    }

    /// The new file goes to the Trash and its source keeps the person's edits, though git calls it a copy of that source.
    @Test func revertingACopiedFileKeepsTheEditsInTheFileItWasCopiedFrom() throws {
        let original = (1...20).map { "line \($0)\n" }.joined()
        let repo = try makeScratchRepo(files: ["a.swift": original])
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["config", "diff.renames", "copies"], in: repo)
        let source = repo.appendingPathComponent("a.swift"), copy = repo.appendingPathComponent("copied-\(UUID().uuidString).swift")
        try (original + "edited\n").write(to: source, atomically: true, encoding: .utf8)
        try original.write(to: copy, atomically: true, encoding: .utf8)
        try git(["add", copy.lastPathComponent], in: repo)
        try #require(git(["diff", "HEAD"], in: repo).contains("copy from a.swift"), "git reports the copy under this setting")
        let file = try #require(GitDiff.load(cwd: repo.path, reference: nil).first { $0.displayPath == copy.lastPathComponent })

        try GitDiff.revert(file, cwd: repo.path)

        #expect(try String(contentsOf: source, encoding: .utf8) == original + "edited\n")
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try git(["status", "--porcelain"], in: repo) == " M a.swift\n")
    }

    @Test func revertingACopyPreservesTheSourceIndexIfTheSourceDisappeared() throws {
        let original = (1...20).map { "line \($0)\n" }.joined()
        let repo = try makeScratchRepo(files: ["source.txt": original])
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["config", "diff.renames", "copies"], in: repo)
        let source = repo.appendingPathComponent("source.txt")
        let copy = repo.appendingPathComponent("copy-\(UUID().uuidString).txt")
        let edited = original + "staged only\n"
        try edited.write(to: source, atomically: true, encoding: .utf8)
        try original.write(to: copy, atomically: true, encoding: .utf8)
        try git(["add", "source.txt", copy.lastPathComponent], in: repo)
        let file = try #require(GitDiff.load(cwd: repo.path, reference: nil).first { $0.displayPath == copy.lastPathComponent })
        try #require(file.oldPath == "source.txt" && file.isRenamed)
        try FileManager.default.removeItem(at: source)

        try GitDiff.revert(file, cwd: repo.path)

        #expect(try git(["show", ":source.txt"], in: repo) == edited)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test(.enabled(if: (try? FileManager.default.temporaryDirectory
        .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false))
    func revertingARenameThatOnlyChangedCaseKeepsTheFile() throws {
        let repo = try makeScratchRepo(files: ["Foo.swift": "struct Foo {}\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["mv", "Foo.swift", "foo.swift"], in: repo)
        let file = try #require(GitDiff.load(cwd: repo.path, reference: nil).first)
        #expect(file.isRenamed)

        try GitDiff.revert(file, cwd: repo.path)

        #expect(try FileManager.default.contentsOfDirectory(atPath: repo.path).filter { $0 != ".git" } == ["Foo.swift"])
        #expect(try git(["status", "--porcelain"], in: repo).isEmpty)
    }
}

@Suite("Review diff under the person's git settings", .integrationTimeLimit)
struct GitDiffSettingsTests {
    @Test func aNameWithAQuoteOrBackslashIsListedAndCommits() throws {
        let tracked = [#"say "hi".txt"#, #"back\slash.txt"#]
        let repo = try makeScratchRepo(files: Dictionary(uniqueKeysWithValues: tracked.map { ($0, "a\n") }))
        defer { try? FileManager.default.removeItem(at: repo) }
        let new = [#"new "one".txt"#, #"new\two.txt"#]
        for path in tracked + new {
            try "b\n".write(to: repo.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        let files = try GitDiff.load(cwd: repo.path, reference: nil)

        #expect(Set(files.map(\.displayPath)) == Set(tracked + new))
        try BranchGit.commit(cwd: repo.path, paths: files.map(\.displayPath), message: "Commit all", amend: false)
        #expect(try git(["status", "--porcelain"], in: repo).isEmpty)
    }

    @Test(arguments: [["diff.mnemonicprefix", "true"], ["diff.noprefix", "true"], ["diff.external", "true"]])
    func theListedPathsStillCommit(setting: [String]) throws {
        let repo = try makeScratchRepo(files: ["ledger.go": "a\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["config"] + setting, in: repo)
        try "b\n".write(to: repo.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        // An empty file has no `---`/`+++` lines: its path comes from the `diff --git` line alone.
        try Data().write(to: repo.appendingPathComponent("empty.go"))

        let files = try GitDiff.load(cwd: repo.path, reference: nil)

        #expect(files.map(\.oldPath) == ["ledger.go", nil])
        #expect(files.map(\.newPath) == ["ledger.go", "empty.go"])
        let viewed = try #require(GitDiff.fileChange(path: repo.appendingPathComponent("ledger.go").path))
        #expect(viewed.file.oldPath == "ledger.go" && viewed.file.newPath == "ledger.go")
        try BranchGit.commit(cwd: repo.path, paths: files.map(\.displayPath), message: "Commit both", amend: false)
        #expect(try git(["status", "--porcelain"], in: repo).isEmpty)
    }
}
