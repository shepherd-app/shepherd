import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// A Project task placed on this Mac runs as the background host launches it (`ProjectExecutionController`): in a worktree of
/// its own, made from the Space's base after a fetch, never in the checkout the Space names, and never in another task's.
@Suite("A placed Project task's worktree", .mainActorExclusive)
@MainActor
struct ProjectExecutionWorktreeTests {
    @Test func placedTasksRunInFreshWorktreesFromTheSpaceBase() async throws {
        try StubPi.installAsEngine()
        // origin has nightly; this Mac's checkout of it sits on main, and nightly moves on after it was cloned,
        // so only a fetch reaches its tip.
        let origin = try makeScratchRepo(files: ["README.md": "# acme-web\n"])
        try git(["branch", "nightly"], in: origin)
        let checkout = try makeScratchDirectory("checkout")
        try git(["clone", "-q", origin.path, checkout.path], in: origin)
        try git(["checkout", "-q", "nightly"], in: origin)
        try "later\n".write(to: origin.appendingPathComponent("later.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: origin)
        try git(["commit", "-qm", "later"], in: origin)
        func head(_ dir: URL) throws -> String { try git(["rev-parse", "HEAD"], in: dir).trimmingCharacters(in: .whitespacesAndNewlines) }
        let tip = try head(origin), checkoutHead = try head(checkout)
        #expect(tip != checkoutHead)

        let host = try ScratchServer()
        defer { host.stop() }
        let settings = AppSettings(store: ScratchDefaults())
        settings.projectsEnabled = true
        settings.worktreeFetchBeforeCreate = true
        let runtime = LocalHostRuntimeTests.serve(host.server, settings: settings)
        defer { _ = runtime }
        try await host.server.addSpace(Space(name: "acme-web", path: checkout.path, worktreeBase: "origin/nightly"))
        let space = try #require(host.server.state.spaces.first { $0.name == "acme-web" })

        let assignments = (0..<2).map { _ in
            ProjectExecutionAssignment(key: .init(ownerID: UUID(), projectID: ProjectID(), operationID: UUID()), taskID: ProjectTaskID(),
                                       reservedWorkerID: AgentID(), executorSpaceID: space.id, title: "Fix the checkout", prompt: "tools:0")
        }
        for assignment in assignments { _ = try await host.server.projectExecution(.execute(assignment)) }
        try await eventuallyOnMain("both placed tasks settle", timeout: .seconds(60)) {
            assignments.allSatisfy { a in host.server.state.projectExecutions.first { $0.key == a.key }?.phase == .settled }
        }

        var paths: [String] = []
        for assignment in assignments {
            let worker = try #require(host.server.state.agents.first { $0.id == assignment.reservedWorkerID })
            let path = try #require(worker.worktreePath, "the worker runs in a worktree")
            paths.append(path)
            #expect(worker.spaceID == space.id)
            #expect(worker.worktreeBranch?.hasPrefix("project/fix-the-checkout-") == true)
            #expect(worker.worktreeBase == "origin/nightly")
            #expect(try head(URL(fileURLWithPath: path)) == tip, "from the Space's base as fetched, not the checkout's HEAD")
            let pane = try #require(host.server.state.tabs.first { $0.id == worker.tabID }?.layout.leaves.first)
            #expect(pane.cwd == path)
            let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue })
            #expect(URL(fileURLWithPath: launch.cwd).resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath())
            #expect(host.server.state.projectExecutions.first { $0.key == assignment.key }?.outcome == nil, "a normal settle is no error")
        }
        #expect(Set(paths).count == 2, "two tasks never share a checkout")
        #expect(!paths.contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == checkout.resolvingSymlinksInPath() })
        #expect(try head(checkout) == checkoutHead && GitWorktree.currentBranch(repo: checkout.path) == "main",
                "the Space's own checkout is untouched")
    }
}
