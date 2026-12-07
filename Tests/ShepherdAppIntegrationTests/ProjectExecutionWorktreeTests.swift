import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// A Project task runs as the background host launches it (`ProjectExecutionController.startWorker`), whether another Mac placed
/// it here or this Mac's own Project runs it: in a worktree of its own, made from the Space's base after a fetch, never in the
/// checkout the Space names, and never in another task's.
@Suite("A placed Project task's worktree", .mainActorExclusive)
@MainActor
struct ProjectExecutionWorktreeTests {
    @Test func placedTasksRunInFreshWorktreesFromTheSpaceBase() async throws {
        let (checkout, tip, checkoutHead) = try Self.repository()
        let host = try ScratchServer()
        defer { host.stop() }
        let runtime = Self.serve(host.server)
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
            #expect(try Self.head(URL(fileURLWithPath: path)) == tip, "from the Space's base as fetched, not the checkout's HEAD")
            let pane = try #require(host.server.state.tabs.first { $0.id == worker.tabID }?.layout.leaves.first)
            #expect(pane.cwd == path)
            let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue })
            #expect(URL(fileURLWithPath: launch.cwd).resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath())
            #expect(host.server.state.projectExecutions.first { $0.key == assignment.key }?.outcome == nil, "a normal settle is no error")
        }
        #expect(Set(paths).count == 2, "two tasks never share a checkout")
        #expect(!paths.contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == checkout.resolvingSymlinksInPath() })
        #expect(try Self.head(checkout) == checkoutHead && GitWorktree.currentBranch(repo: checkout.path) == "main",
                "the Space's own checkout is untouched")
    }

    /// A Project's own tasks on this Mac start the same way, and a follow-up continues in the task's worktree, even after the
    /// host restarted and the thread has to start again.
    @Test func localTasksRunInFreshWorktreesAndAFollowUpKeepsItsOwn() async throws {
        let (checkout, tip, checkoutHead) = try Self.repository()
        let host = try ScratchServer()
        defer { host.stop() }
        let runtime = Self.serve(host.server)
        defer { _ = runtime }
        try await host.server.addSpace(Space(name: "acme-web", path: checkout.path, worktreeBase: "origin/nightly"))
        let server = host.server
        let space = try #require(server.state.spaces.first { $0.name == "acme-web" })
        guard case .project(let created) = try await server.logicalProjects(.create(projectID: ProjectID(), name: "Acme", goal: "Fix it",
                                                                                     linkedSpaceIDs: [space.id])) else {
            Issue.record("no Project"); return
        }
        func project() -> Project? { server.state.projects.first { $0.id == created.id } }
        func perform(_ request: ProjectRuntimeRequest) async throws {
            try await eventuallyAsync("revision-fenced owner action") {
                do {
                    _ = try await runtime.coordinator.perform(projectID: created.id, expectedRevision: project()?.revision ?? 0, request: request)
                    return true
                } catch let error as LogicalProjectsError where ["stale_project", "project_busy"].contains(error.code) { return false }
            }
        }
        try await perform(.assign(operationID: UUID(), spaceID: space.id, title: "Fix the checkout", prompt: "tools:0"))
        try await perform(.assign(operationID: UUID(), spaceID: space.id, title: "Fix the checkout", prompt: "tools:0"))
        try await eventuallyOnMain("both local tasks settle", timeout: .seconds(60)) {
            project()?.tasks.count == 2 && project()?.tasks.allSatisfy { $0.phase == .settled } == true
        }

        var paths: [String] = []
        for task in project()?.tasks ?? [] {
            let worker = try #require(server.state.agents.first { $0.id == task.workerAgentID })
            let path = try #require(worker.worktreePath, "the worker runs in a worktree")
            paths.append(path)
            #expect(worker.spaceID == space.id)
            #expect(worker.worktreeBranch == "project/fix-the-checkout-\(task.operationID.uuidString.lowercased().prefix(6))")
            #expect(worker.worktreeBase == "origin/nightly")
            #expect(try Self.head(URL(fileURLWithPath: path)) == tip, "from the Space's base as fetched, not the checkout's HEAD")
            #expect(server.state.tabs.first { $0.id == worker.tabID }?.layout.leaves.first?.cwd == path)
            let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue })
            #expect(URL(fileURLWithPath: launch.cwd).resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath())
        }
        #expect(Set(paths).count == 2, "two tasks never share a checkout")
        #expect(!paths.contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == checkout.resolvingSymlinksInPath() })
        #expect(try Self.head(checkout) == checkoutHead && GitWorktree.currentBranch(repo: checkout.path) == "main",
                "the Space's own checkout is on its branch")
        #expect(try git(["status", "--porcelain"], in: checkout).isEmpty, "and its files are untouched")

        // The host restarts (an update, a login) before the follow-up: the worker's thread starts again, in its own worktree.
        let first = try #require(project()?.tasks.first)
        let worktrees = try git(["worktree", "list"], in: checkout)
        host.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: host.dir)
        defer { restarted.stop() }
        let again = Self.serve(restarted.server)
        defer { _ = again }
        func reopened() -> Project? { restarted.server.state.projects.first { $0.id == created.id } }
        let follow = UUID()
        try await eventuallyAsync("the follow-up is accepted") {
            do {
                _ = try await again.coordinator.perform(projectID: created.id, expectedRevision: reopened()?.revision ?? 0,
                                                        request: .followUp(taskID: first.id, operationID: follow, text: "tools:0"))
                return true
            } catch let error as LogicalProjectsError where ["stale_project", "project_busy"].contains(error.code) { return false }
        }
        try await eventuallyOnMain("the follow-up settles", timeout: .seconds(60)) {
            reopened()?.tasks.first { $0.id == first.id }.map { $0.operationID == follow && $0.phase == .settled } == true
        }
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == first.workerAgentID.rawValue }
        #expect(launches.count == 2, "the same thread started again")
        #expect(launches.last.map { URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath() }
                == URL(fileURLWithPath: paths[0]).resolvingSymlinksInPath(), "in the task's own worktree")
        #expect(restarted.server.state.agents.first { $0.id == first.workerAgentID }?.worktreePath == paths[0])
        #expect(try git(["worktree", "list"], in: checkout) == worktrees, "no other worktree was made")
    }

    /// A settled worker whose pi died (a crash, out of memory, killed) while the host kept running: a follow-up starts the same
    /// thread again in its worktree and delivers there, as a host restart does, instead of failing on the dead process.
    @Test func aFollowUpAfterTheWorkersPiDiedStartsItAgainInItsWorktree() async throws {
        let (checkout, _, _) = try Self.repository()
        let host = try ScratchServer()
        defer { host.stop() }
        let runtime = Self.serve(host.server)
        defer { _ = runtime }
        try await host.server.addSpace(Space(name: "acme-web", path: checkout.path, worktreeBase: "origin/nightly"))
        let space = try #require(host.server.state.spaces.first { $0.name == "acme-web" })
        let project = try await LocalProject(host.server, runtime.coordinator, space: space)
        try await project.perform(.assign(operationID: UUID(), spaceID: space.id, title: "Fix the checkout", prompt: "tools:0"))
        try await eventuallyOnMain("the task settles", timeout: .seconds(60)) { project.tasks.first?.phase == .settled }
        let task = try #require(project.tasks.first)
        let path = try #require(host.server.state.agents.first { $0.id == task.workerAgentID }?.worktreePath)

        try await Self.killPi(host.server, task.workerAgentID)
        let follow = UUID()
        try await project.perform(.followUp(taskID: task.id, operationID: follow, text: "tools:0"))
        try await eventuallyOnMain("the follow-up settles", timeout: .seconds(60)) {
            project.tasks.first.map { $0.operationID == follow && ($0.phase == .settled || $0.phase == .failed) } == true
        }
        #expect(project.tasks.first?.phase == .settled, "\(project.tasks.first?.error ?? "")")
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == task.workerAgentID.rawValue }
        #expect(launches.count == 2, "the same thread started again")
        #expect(launches.last.map { URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath() }
                == URL(fileURLWithPath: path).resolvingSymlinksInPath(), "in the task's own worktree")
    }

    /// A Space that is a folder of a larger repository: the worktree is of the whole repository, and the worker starts in the
    /// Space's folder of it, as an `agent_spawn` or Fleet thread does. A follow-up after its pi died starts there again.
    @Test func aLocalTaskInASubfolderSpaceStartsInThatFolderOfItsWorktree() async throws {
        let (checkout, _, _) = try Self.repository()
        let host = try ScratchServer()
        defer { host.stop() }
        let runtime = Self.serve(host.server)
        defer { _ = runtime }
        let folder = checkout.appendingPathComponent("apps/web")
        try await host.server.addSpace(Space(name: "web", path: folder.path, worktreeBase: "origin/nightly"))
        let space = try #require(host.server.state.spaces.first { $0.name == "web" })
        let project = try await LocalProject(host.server, runtime.coordinator, space: space)
        try await project.perform(.assign(operationID: UUID(), spaceID: space.id, title: "Fix the page", prompt: "tools:0"))
        try await eventuallyOnMain("the task settles", timeout: .seconds(60)) { project.tasks.first?.phase == .settled }
        let task = try #require(project.tasks.first)
        let worker = try #require(host.server.state.agents.first { $0.id == task.workerAgentID })
        let root = try #require(worker.worktreePath, "the worktree is the repository's")
        #expect(Self.canonical(root) != Self.canonical(checkout.path) && FileManager.default.fileExists(atPath: root + "/README.md"))
        let expected = Self.canonical(root + "/apps/web")
        #expect(host.server.state.tabs.first { $0.id == worker.tabID }?.layout.leaves.first.map { Self.canonical($0.cwd) } == expected)
        #expect(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue }.map { Self.canonical($0.cwd) } == expected)

        try await Self.killPi(host.server, task.workerAgentID)
        let follow = UUID()
        try await project.perform(.followUp(taskID: task.id, operationID: follow, text: "tools:0"))
        try await eventuallyOnMain("the follow-up settles", timeout: .seconds(60)) {
            project.tasks.first.map { $0.operationID == follow && ($0.phase == .settled || $0.phase == .failed) } == true
        }
        #expect(project.tasks.first?.phase == .settled, "\(project.tasks.first?.error ?? "")")
        #expect(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue }.map { Self.canonical($0.cwd) } == expected)
    }

    /// The same for a task another Mac placed here, and for its follow-up after the worker's pi died.
    @Test func aPlacedTaskInASubfolderSpaceStartsInThatFolderOfItsWorktree() async throws {
        // A follow-up here continues only the conversation pi named by the thread's ID, and resumes it after a restart, as pi
        // does and the stub does when told to.
        let messages = try makeScratchDirectory("messages").appendingPathComponent("messages.json").path
        let (checkout, _, _) = try Self.repository(later: ["apps/web/stub-pi-startup.json":
            #"{"sessionIdFromArgs": true, "messagesFile": "\#(messages)"}"#])
        let host = try ScratchServer()
        defer { host.stop() }
        let runtime = Self.serve(host.server)
        defer { _ = runtime }
        try await host.server.addSpace(Space(name: "web", path: checkout.appendingPathComponent("apps/web").path, worktreeBase: "origin/nightly"))
        let space = try #require(host.server.state.spaces.first { $0.name == "web" })
        let key = ProjectExecutionKey(ownerID: UUID(), projectID: ProjectID(), operationID: UUID())
        let first = ProjectExecutionAssignment(key: key, taskID: ProjectTaskID(), reservedWorkerID: AgentID(), executorSpaceID: space.id,
                                               title: "Fix the page", prompt: "tools:0")
        _ = try await host.server.projectExecution(.execute(first))
        try await eventuallyOnMain("the placed task settles", timeout: .seconds(60)) {
            host.server.state.projectExecutions.first { $0.key == key }?.phase == .settled
        }
        let worker = try #require(host.server.state.agents.first { $0.id == first.reservedWorkerID })
        let root = try #require(worker.worktreePath)
        let expected = Self.canonical(root + "/apps/web")
        #expect(host.server.state.tabs.first { $0.id == worker.tabID }?.layout.leaves.first.map { Self.canonical($0.cwd) } == expected)
        #expect(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue }.map { Self.canonical($0.cwd) } == expected)

        // Shepherd checks the conversation pi would resume from holds the settled turn: the line pi wrote for it.
        let entry = try #require(host.server.state.projectExecutions.first { $0.key == key }?.matchedUserEntryID)
        let file = try #require(PiSessionFile.file(sessionID: worker.effectivePiSessionID, cwd: root + "/apps/web",
                                                   sessionsRoot: host.server.pi.sessionsRoot))
        let line = #"{"type":"message","id":"e0","parentId":null,"timestamp":"2026-09-24T00:00:01.000Z","message":{"role":"user","content":"tools:0","timestamp":\#(entry.dropFirst("user:".count))}}"#
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: Data((line + "\n").utf8)); try handle.close()

        try await Self.killPi(host.server, worker.id)
        var next = first
        next.key.operationID = UUID()
        _ = try await host.server.projectExecution(.execute(next))
        try await eventuallyOnMain("the follow-up settles", timeout: .seconds(60)) {
            host.server.state.projectExecutions.first { $0.key == next.key }.map { $0.phase == .settled || $0.phase == .failed } == true
        }
        let receipt = host.server.state.projectExecutions.first { $0.key == next.key }
        #expect(receipt?.phase == .settled, "\(receipt?.outcome ?? "")")
        #expect(StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue }.count == 2, "the same thread started again")
        #expect(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == worker.id.rawValue }.map { Self.canonical($0.cwd) } == expected)
    }

    /// A Project on this Mac with `space` linked, and its revision-fenced owner actions.
    @MainActor private struct LocalProject {
        let server: SessionServer
        let coordinator: ProjectCoordinatorController
        let id: ProjectID
        init(_ server: SessionServer, _ coordinator: ProjectCoordinatorController, space: Space) async throws {
            guard case .project(let created) = try await server.logicalProjects(.create(projectID: ProjectID(), name: "Acme", goal: "Fix it",
                                                                                         linkedSpaceIDs: [space.id])) else {
                throw CancellationError()
            }
            (self.server, self.coordinator, id) = (server, coordinator, created.id)
        }
        var tasks: [ProjectTask] { server.state.projects.first { $0.id == id }?.tasks ?? [] }
        func perform(_ request: ProjectRuntimeRequest) async throws {
            try await eventuallyAsync("revision-fenced owner action") {
                do {
                    let revision = server.state.projects.first { $0.id == id }?.revision ?? 0
                    _ = try await coordinator.perform(projectID: id, expectedRevision: revision, request: request)
                    return true
                } catch let error as LogicalProjectsError where ["stale_project", "project_busy"].contains(error.code) { return false }
            }
        }
    }

    /// Kills the worker's pi as a crash would, and waits until the host has seen it exit. The host stays up.
    private static func killPi(_ server: SessionServer, _ agentID: AgentID) async throws {
        let pid = try await server.enqueue { @Sendable in try #require(server.rpcThread(forAgent: agentID)).session.processIdentifier }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventuallyAsync("the host sees pi exit") {
            (try? await server.enqueue { @Sendable in server.rpcThread(forAgent: agentID)?.session.isAlive != true }) == true
        }
    }

    private static func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path }

    /// origin has nightly; this Mac's checkout of it sits on main, and nightly moves on after it was cloned,
    /// so only a fetch reaches its tip. `apps/web` is a folder of it, for a Space that is one.
    private static func repository(later files: [String: String] = [:]) throws -> (checkout: URL, tip: String, checkoutHead: String) {
        try StubPi.installAsEngine()
        let origin = try makeScratchRepo(files: ["README.md": "# acme-web\n", "apps/web/index.html": "<p>web</p>\n"])
        try git(["branch", "nightly"], in: origin)
        let checkout = try makeScratchDirectory("checkout")
        try git(["clone", "-q", origin.path, checkout.path], in: origin)
        try git(["checkout", "-q", "nightly"], in: origin)
        for (path, contents) in files.merging(["later.txt": "later\n"], uniquingKeysWith: { a, _ in a }) {
            try contents.write(to: origin.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try git(["add", "."], in: origin)
        try git(["commit", "-qm", "later"], in: origin)
        let tip = try head(origin), checkoutHead = try head(checkout)
        #expect(tip != checkoutHead)
        return (checkout, tip, checkoutHead)
    }

    /// The host's runtime, fetching before a worktree.
    private static func serve(_ server: SessionServer) -> (coordinator: ProjectCoordinatorController, execution: ProjectExecutionController) {
        let settings = AppSettings(store: ScratchDefaults())
        settings.projectsEnabled = true
        settings.worktreeFetchBeforeCreate = true
        return LocalHostRuntimeTests.serve(server, settings: settings)
    }

    private static func head(_ dir: URL) throws -> String {
        try git(["rev-parse", "HEAD"], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
