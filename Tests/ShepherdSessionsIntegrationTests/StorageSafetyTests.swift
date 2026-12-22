import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Storage safety", .integrationTimeLimit)
struct StorageSafetyTests {
    @Test func cleanupRequiresAStillCleanMergedCheckout() async throws {
        let repo = try makeScratchRepo()
        let root = try makeScratchDirectory("storage")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: repo) }
        let linked = root.appendingPathComponent("external")
        try git(["worktree", "add", "-q", "-b", "topic", linked.path], in: repo)
        let state = ShepherdState(spaces: [Space(name: "Atlas", path: repo.path)])
        let storage = WorktreeStorage()
        let rows = try await storage.review(confirmation: nil) { state }
        let ticket = try #require(rows.first?.actions.first)
        let patch = linked.appendingPathComponent("keep.patch")
        try "saved".write(to: patch, atomically: true, encoding: .utf8)
        await #expect(throws: RemoteCreateAgentError.self) { try await storage.review(confirmation: ticket.id) { state } }
        #expect(try String(contentsOf: patch, encoding: .utf8) == "saved")
        try FileManager.default.removeItem(at: patch)
        let refreshed = try await storage.review(confirmation: nil) { state }
        let fresh = try #require(refreshed.first?.actions.first)
        let after = try await storage.review(confirmation: fresh.id) { state }
        #expect(after.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: linked.path))
        #expect(try git(["branch", "--list", "topic"], in: repo).contains("topic"))
    }

    @Test func lockedUnmergedAndDetachedCheckoutsAreVisibleButProtected() async throws {
        let repo = try makeScratchRepo()
        let root = try makeScratchDirectory("storage")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: repo) }
        let linked = root.appendingPathComponent("external")
        try git(["worktree", "add", "-q", "-b", "topic", linked.path], in: repo)
        let state = ShepherdState(spaces: [Space(name: "Atlas", path: repo.path)])
        let storage = WorktreeStorage()
        func inspect() async throws -> WorktreeStorageRow {
            let rows = try await storage.review(confirmation: nil) { state }
            return try #require(rows.first)
        }
        try git(["worktree", "lock", linked.path], in: repo)
        #expect(try await inspect().actions.isEmpty)
        try git(["worktree", "unlock", linked.path], in: repo)
        try "only here".write(to: linked.appendingPathComponent("only.txt"), atomically: true, encoding: .utf8)
        try git(["add", "only.txt"], in: linked)
        try git(["commit", "-qm", "only here"], in: linked)
        #expect(try await inspect().actions.isEmpty)
        try git(["switch", "--detach", "-q", "HEAD~1"], in: linked)
        let row = try await inspect()
        #expect(row.branch == "Detached HEAD")
        #expect(row.actions.isEmpty)
    }

    @Test func onlyIgnoredCompilerCachesAreOfferedAndActivityBlocksThem() async throws {
        let repo = try makeScratchRepo()
        let root = try makeScratchDirectory("storage")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: repo) }
        let linked = root.appendingPathComponent("external")
        try git(["worktree", "add", "-q", "-b", "topic", linked.path], in: repo)
        let cache = linked.appendingPathComponent("DerivedData/ModuleCache.noindex")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try "DerivedData/\n".write(to: linked.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "fixture".write(to: linked.appendingPathComponent("DerivedData/info.plist"), atomically: true, encoding: .utf8)
        let module = cache.appendingPathComponent("Atlas.pcm")
        try "module".write(to: module, atomically: true, encoding: .utf8)
        let state = ShepherdState(spaces: [Space(name: "Atlas", path: repo.path)])
        let recovered = root.appendingPathComponent("recovered")
        let storage = WorktreeStorage { try FileManager.default.moveItem(at: $0, to: recovered) }
        func actions() async throws -> [String?] {
            let rows = try await storage.review(confirmation: nil) { state }
            return try #require(rows.first).actions.map(\.output)
        }
        #expect(try await actions() == ["DerivedData/ModuleCache.noindex"])
        let handle = try FileHandle(forReadingFrom: module)
        #expect(try await actions().isEmpty)
        try handle.close()
        let note = cache.appendingPathComponent("notes.patch")
        try "keep".write(to: note, atomically: true, encoding: .utf8)
        #expect(try await actions().isEmpty)
        try FileManager.default.removeItem(at: note)
        try FileManager.default.createSymbolicLink(at: note, withDestinationURL: repo)
        #expect(try await actions().isEmpty)
        try FileManager.default.removeItem(at: note)
        let rows = try await storage.review(confirmation: nil) { state }
        let action = try #require(rows.first?.actions.first)
        _ = try await storage.review(confirmation: action.id) { state }
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(FileManager.default.fileExists(atPath: recovered.appendingPathComponent("Atlas.pcm").path))
        #expect(FileManager.default.fileExists(atPath: linked.appendingPathComponent(".gitignore").path))
    }

    enum Landing: CaseIterable, Sendable {
        case squashed, squashedOnOrigin, squashedOnUpstream, partly, conflicting, reverted
        case droppedByMergeAttribute, droppedByInfoAttribute, onlyOnOwnRemoteCopy, onlyOnLocalUpstream
    }

    @Test(arguments: Landing.allCases)
    func aBranchIsOfferedOnlyWhileABaseHoldsAllOfIt(_ landing: Landing) async throws {
        let repo = try makeScratchRepo(files: ["a.txt": "a\n", "b.txt": "b\n", ".gitattributes": "a.txt merge=ours\n"])
        let root = try makeScratchDirectory("storage")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: repo) }
        try git(["config", "merge.ours.driver", "true"], in: repo)
        let linked = root.appendingPathComponent("external")
        try git(["worktree", "add", "-q", "-b", "topic", linked.path], in: repo)
        func commit(_ files: [String: String], in directory: URL) throws {
            for (name, contents) in files {
                try contents.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            try git(["commit", "-qam", "change"], in: directory)
        }
        try commit(["a.txt": "topic\n", "b.txt": "topic\n"], in: linked)
        func squash() throws {
            try git(["merge", "-q", "--squash", "topic"], in: repo)
            try git(["commit", "-qm", "squash"], in: repo)
        }
        /// The primary checkout moves to a branch tracking `upstream`, then the linked one commits again.
        func follow(_ upstream: String) throws {
            try git(["switch", "-q", "-c", "next", "--track", upstream], in: repo)
            try commit(["b.txt": "more\n"], in: linked)
        }
        switch landing {
        case .squashed:
            try squash()
        case .squashedOnOrigin:
            try squash()
            try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: repo)
            try git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"], in: repo)
            try git(["reset", "-q", "--hard", "HEAD~1"], in: repo)
        case .squashedOnUpstream:
            try squash()
            try git(["remote", "add", "origin", root.path], in: repo)
            try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: repo)
            try git(["branch", "-q", "--set-upstream-to=origin/main"], in: repo)
            try git(["reset", "-q", "--hard", "HEAD~1"], in: repo)
        case .onlyOnOwnRemoteCopy:
            try git(["remote", "add", "origin", root.path], in: repo)
            try git(["update-ref", "refs/remotes/origin/topic", "topic"], in: repo)
            try follow("origin/topic")
            try git(["update-ref", "refs/remotes/origin/topic", "topic"], in: repo)
        case .onlyOnLocalUpstream:
            try follow("topic")
        case .droppedByInfoAttribute:
            // The branch deletes a line the base edits, which `union` settles by keeping the base's.
            try commit(["a.txt": ""], in: linked)
            try commit(["a.txt": "main\n", "b.txt": "topic\n"], in: repo)
            try "a.txt merge=union\n".write(to: repo.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        case .partly:
            try commit(["a.txt": "topic\n"], in: repo)
        case .conflicting:
            try commit(["a.txt": "topic\n", "b.txt": "main\n"], in: repo)
        case .reverted:
            try squash()
            try git(["revert", "--no-edit", "HEAD"], in: repo)
        case .droppedByMergeAttribute:
            try commit(["a.txt": "main\n", "b.txt": "topic\n"], in: repo)
        }
        func written() throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: repo.appendingPathComponent(".git/objects").path).sorted()
                + [git(["for-each-ref"], in: repo)]
        }
        let before = try written()
        let state = ShepherdState(spaces: [Space(name: "Atlas", path: repo.path)])
        let storage = WorktreeStorage()
        let rows = try await storage.review(confirmation: nil) { state }
        let row = try #require(rows.first)
        #expect(try written() == before)
        guard [.squashed, .squashedOnOrigin, .squashedOnUpstream].contains(landing) else {
            #expect(row.status.contains("unmerged commits"))
            #expect(row.actions.isEmpty)
            return
        }
        #expect(row.status.hasSuffix("Clean, changes already in a base branch"))
        let ticket = try #require(row.actions.first)
        _ = try await storage.review(confirmation: ticket.id) { state }
        #expect(!FileManager.default.fileExists(atPath: linked.path))
        #expect(try git(["branch", "--list", "topic"], in: repo).contains("topic"))
    }

    @Test func buildFoldersAreOfferedAndMovedWholeOnlyWhileVerified() async throws {
        let repo = try makeScratchRepo(files: [".gitignore": ".build/\nDerivedData/\n"])
        let root = try makeScratchDirectory("storage")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: repo) }
        let linked = root.appendingPathComponent("external")
        try git(["worktree", "add", "-q", "-b", "topic", linked.path], in: repo)
        let files = FileManager.default
        func url(_ name: String) -> URL { linked.appendingPathComponent(name) }
        for name in [".build/workspace-state.json", ".build/test.log", ".build/out/Products/Atlas.bin",
                     ".build/artifacts/atlas/Atlas.bin", ".build/ios-dd/info.plist", ".build/ios-dd/Build/Atlas.o",
                     "DerivedData/info.plist", "DerivedData/Build/Atlas.o", "DerivedData/ModuleCache.noindex/Atlas.pcm"] {
            try files.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            try "fixture".write(to: url(name), atomically: true, encoding: .utf8)
        }
        let state = ShepherdState(spaces: [Space(name: "Atlas", path: repo.path)])
        let recovered = root.appendingPathComponent("recovered")
        try files.createDirectory(at: recovered, withIntermediateDirectories: true)
        let storage = WorktreeStorage { try FileManager.default.moveItem(at: $0, to: recovered.appendingPathComponent($0.lastPathComponent)) }
        func actions() async throws -> [WorktreeStorageRow.Action] {
            let rows = try await storage.review(confirmation: nil) { state }
            return try #require(rows.first).actions
        }
        let all: [String?] = [".build/ios-dd", ".build/out", "DerivedData"]
        #expect(try await actions().map(\.output) == all)

        try files.moveItem(at: url(".build/workspace-state.json"), to: root.appendingPathComponent("marker"))
        #expect(try await actions().map(\.output) == [".build/ios-dd", "DerivedData"])
        try files.moveItem(at: root.appendingPathComponent("marker"), to: url(".build/workspace-state.json"))

        try git(["add", "-f", ".build/out/Products/Atlas.bin"], in: linked)
        #expect(try await actions().map(\.output) == all.filter { $0 != ".build/out" })
        try git(["rm", "-q", "--cached", ".build/out/Products/Atlas.bin"], in: linked)

        let outside = root.appendingPathComponent("outside")
        try files.moveItem(at: url(".build/out"), to: outside)
        try files.createSymbolicLink(at: url(".build/out"), withDestinationURL: outside)
        #expect(try await actions().map(\.output) == all.filter { $0 != ".build/out" })
        try files.removeItem(at: url(".build/out"))
        try files.moveItem(at: outside, to: url(".build/out"))

        try files.moveItem(at: url(".build/out/Products"), to: outside)
        try "kept".write(to: url(".build/out/App.zip"), atomically: true, encoding: .utf8)
        #expect(try await actions().map(\.output) == all.filter { $0 != ".build/out" })
        try files.removeItem(at: url(".build/out/App.zip"))
        try files.moveItem(at: outside, to: url(".build/out/Products"))

        let stale = try #require(try await actions().first)
        try git(["commit", "-q", "--allow-empty", "-m", "base moved"], in: repo)
        await #expect(throws: RemoteCreateAgentError.self) { try await storage.review(confirmation: stale.id) { state } }

        let handle = try FileHandle(forReadingFrom: url(".build/out/Products/Atlas.bin"))
        #expect(try await actions().isEmpty)
        try handle.close()

        for output in all.compactMap({ $0 }) {
            let action = try #require(try await actions().first { $0.output == output })
            _ = try await storage.review(confirmation: action.id) { state }
            #expect(!files.fileExists(atPath: url(output).path))
        }
        #expect(files.fileExists(atPath: recovered.appendingPathComponent("out/Products/Atlas.bin").path))
        #expect(files.fileExists(atPath: recovered.appendingPathComponent("DerivedData/ModuleCache.noindex/Atlas.pcm").path))
        #expect(files.fileExists(atPath: url(".build/test.log").path))
        #expect(files.fileExists(atPath: url(".build/artifacts/atlas/Atlas.bin").path))
    }
}
