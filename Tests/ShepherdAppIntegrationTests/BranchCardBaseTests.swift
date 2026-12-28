import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
import ShepherdSessions

/// The Mac branch card resolves the thread's base preference — worktree override, else the space's
/// inherited base — and repairs when it is missing instead of reading or offering origin's default.
@Suite("Branch card base preference", .mainActorExclusive)
@MainActor
struct BranchCardBaseTests {
    @Test func theCardUsesTheInheritedBaseAndRepairsWhenItIsMissing() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let repo = try BranchGitTests.Clone()
        defer { repo.remove() }
        // The space's inherited base exists with a commit the feature lacks.
        try git(["checkout", "-qb", "release", "origin/main"], in: repo.clone)
        try repo.commit("ledger.go", "a\nb\nrelease\n", in: repo.clone)
        try git(["push", "-q", "-u", "origin", "release"], in: repo.clone)
        try git(["checkout", "-q", "agent/refund-events"], in: repo.clone)
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")

        var space = Fixture.space(path: repo.clone.path)
        space.worktreeBase = "origin/release"
        var agent = Fixture.agent("inherited", in: space, cwd: repo.clone.path)
        agent.agent.worktreeBranch = "agent/refund-events"
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let store = vm.branchCardStore(for: agent.agent.id)
        let head = try repo.head()

        await store.refresh()
        #expect(store.status?.git.base == "release")
        #expect(store.status?.git.behind == 1)
        #expect(store.status?.missingBase == nil)

        // The inherited base is deleted everywhere; the checkout prunes its copy.
        try git(["push", "-q", "origin", "--delete", "release"], in: repo.clone)
        try git(["fetch", "-q", "--prune", "origin"], in: repo.clone)
        await store.refresh()
        #expect(store.status?.git.base == nil)
        #expect(store.status?.git.behind == 0)
        #expect(store.status?.missingBase == "origin/release")
        // Reads read: the checkout is untouched.
        #expect(try repo.head() == head)
        #expect(try git(["status", "--porcelain"], in: repo.clone).isEmpty)
    }
}
