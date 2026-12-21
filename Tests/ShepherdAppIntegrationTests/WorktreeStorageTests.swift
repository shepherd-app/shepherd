import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Worktree storage", .integrationTimeLimit)
@MainActor
struct WorktreeStorageTests {
    @Test func externalCleanupRechecksIgnoredFilesAndKeepsTheBranch() async throws {
        let sandbox = try WorktreeSandbox()
        defer { sandbox.remove() }
        let linked = sandbox.root.appendingPathComponent("linked")
        try git(["worktree", "add", "-q", "-b", "topic", linked.path], in: sandbox.repo)
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        _ = try #require(await vm.addSpace(at: sandbox.repo))
        let client = try #require(vm.localHost?.settingsClient)
        func scan(_ id: UUID? = nil) async throws -> [WorktreeStorageRow] {
            guard case .worktreeStorage(let rows) = try await client.hostConfig(.worktreeStorage(confirmation: id)) else {
                throw RemoteCreateAgentError("Unexpected response")
            }
            return rows
        }
        let row = try #require(try await scan().first)
        #expect(row.branch == "topic")
        #expect(row.ownership.contains("unknown"))
        #expect((row.bytes ?? 0) > 0)
        let first = try #require(row.actions.first)
        #expect(first.output == nil)
        let patch = linked.appendingPathComponent("pending.patch")
        try "*.patch\n".write(to: sandbox.repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        try "unsaved".write(to: patch, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) { try await scan(first.id) }
        #expect(try String(contentsOf: patch, encoding: .utf8) == "unsaved")
        #expect(try await scan().first?.actions.isEmpty == true)
        try FileManager.default.removeItem(at: patch)
        let fresh = try #require(try await scan().first?.actions.first)
        #expect(try await scan(fresh.id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: linked.path))
        #expect(try sandbox.branches().contains("topic"))
        await #expect(throws: (any Error).self) { try await scan(fresh.id) }
    }
}
