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
        try git(["commit", "--allow-empty", "-qm", "only here"], in: linked)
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
}
