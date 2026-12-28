import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite(.integrationTimeLimit)
struct OrchestratorCheckoutTests {
    @Test func liveQueueCannotRetireWhenPausedUnreadOrWorking() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host)
        _ = try await pi.ready()
        try await eventually("idle thread") { try await pi.thread { $0.canRetireAutomatically } }
        try await pi.thread { thread in
            thread.paused = true
            #expect(!thread.canRetireAutomatically)
            thread.paused = false
            thread.historyUnread = true
            #expect(!thread.canRetireAutomatically)
            thread.historyUnread = false
            thread.items = [.init(entry: .init(id: UUID(), text: "queued", sentAt: 1), images: [])]
            #expect(!thread.canRetireAutomatically)
            thread.items = []
            thread.handle(.agentStart)
            #expect(!thread.canRetireAutomatically)
        }
    }

    /// Only the repository and linked checkout created below are ever handed to Git.
    /// Change the checkout after the desk's preflight but before server retirement.
    @Test(arguments: ["edit", "commit", "alsoKept", "ignored", "unchanged", "wrongBranch", "wrongRepository", "assume-unchanged", "skip-worktree", "occupant", "pending", "nestedChat"])
    func automaticCloseKeepsTheOriginalBaseline(kind: String) async throws {
        let repo = try makeScratchRepo(files: ["README.md": "initial", ".gitignore": "ignored.txt\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = try makeScratchDirectory("automatic-close")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-b", "worker", path.path], in: repo)

        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let space = Fixture.space(path: repo.path)
        var owner = Fixture.agent(in: space, name: "lead")
        var worker = Fixture.agent(in: space, status: .done)
        worker.agent.worktreeBranch = "worker"
        worker.agent.worktreePath = path.path
        let now = Date()
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Read", brief: "Read", kind: .research, spaceID: space.id), at: now)
        _ = lead.claim(id, thread: worker.agent.id, branch: "worker", at: now)
        _ = lead.started(id, thread: worker.agent.id, model: nil)
        try lead.settle(id, .done, note: "Done", at: now)
        owner.agent.orchestrator = lead
        try await host.seed(Fixture.workspace([owner, worker], space: space))
        func capture() throws -> GitWorktree.AutomaticClose {
            try GitWorktree.AutomaticClose(repo: repo.path, path: path.path, branch: "worker", pushedHead: "", policy: .orchestrator)
        }
        if kind == "assume-unchanged" || kind == "skip-worktree" {
            try git(["update-index", "--" + kind, "README.md"], in: path)
            let hidden = path.appendingPathComponent("README.md")
            try "hidden".write(to: hidden, atomically: true, encoding: .utf8)
            #expect(try git(["status", "--porcelain"], in: path).isEmpty)
            #expect(throws: GitWorktree.Failure.self) { try capture() }
            #expect(try String(contentsOf: hidden, encoding: .utf8) == "hidden")
            return
        }
        let proof = try capture()
        let retirement = AutomaticRetirement(owner: owner.agent.id, work: try #require(lead[id]),
                                                agent: worker.agent, checkout: proof)
        if kind == "unchanged" {
            try await host.server.retireAutomatically(retirement)
            #expect(!host.server.state.agents.contains { $0.id == worker.agent.id })
            #expect(!FileManager.default.fileExists(atPath: path.path))
            return
        }

        if kind == "occupant" || kind == "pending" || kind == "nestedChat" {
            if kind == "occupant" {
                let fork = Fixture.agent(in: space)
                var tab = fork.tab
                tab.layout = tab.layout.updatingLeaf(try #require(fork.agent.paneID)) {
                    $0.cwd = path.appendingPathComponent("subfolder").path
                }
                try await host.server.addAgent(fork.agent, withTab: tab)
            } else {
                var target = worker.agent.id
                if kind == "nestedChat" {
                    for _ in 0..<2 {
                        var chat = Fixture.agent(in: space)
                        chat.agent.sideChatOf = target
                        try await host.server.addAgent(chat.agent, withTab: chat.tab)
                        target = chat.agent.id
                    }
                }
                let input = RPCThreadState.QueueItem(entry: .init(id: UUID(), text: "unread", sentAt: 1), images: [])
                let recovery = AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery"))
                try recovery.save(.init(sessionID: "offline", active: false, items: [], pending: [input],
                                        paused: true, mode: .oneAtATime), for: target)
            }
            await #expect(throws: (any Error).self) { try await host.server.retireAutomatically(retirement) }
            #expect(host.server.state.agents.count == (kind == "occupant" ? 3 : kind == "nestedChat" ? 4 : 2))
            #expect(FileManager.default.fileExists(atPath: path.path))
            return
        }
        if kind == "wrongRepository" {
            // A matching path and branch name do not authorize deletion of another repo's checkout.
            let other = try makeScratchRepo()
            defer { try? FileManager.default.removeItem(at: other) }
            let moved = root.appendingPathComponent("moved")
            try git(["worktree", "move", path.path, moved.path], in: repo)
            try git(["worktree", "add", "-b", "worker", path.path], in: other)
            await #expect(throws: OrchestratorRefusal.self) { try await host.server.retireAutomatically(retirement) }
            #expect(host.server.state.agents.contains { $0.id == worker.agent.id })
            let replacement = try GitWorktree.primaryCheckout(at: other.path)
            let original = try GitWorktree.primaryCheckout(at: repo.path)
            #expect(try GitWorktree.identity(at: path.path).repo == replacement)
            #expect(try GitWorktree.identity(at: moved.path).repo == original)
            return
        }
        if kind == "wrongBranch" {
            try git(["switch", "-c", "other"], in: path)
            await #expect(throws: OrchestratorRefusal.self) { try await host.server.retireAutomatically(retirement) }
            #expect(host.server.state.agents.contains { $0.id == worker.agent.id })
            #expect(try GitWorktree.identity(at: path.path).branch == "other")
            return
        }
        let file = path.appendingPathComponent(kind == "ignored" ? "ignored.txt" : "README.md")
        try "new work".write(to: file, atomically: true, encoding: .utf8)
        if kind == "commit" || kind == "alsoKept" {
            try git(["commit", "-am", "unpushed"], in: path)
            if kind == "alsoKept" {
                // A second safety check alone would now pass. The original fingerprint must still match.
                try git(["branch", "other"], in: path)
                #expect(try OrchestratorDesk.closeBlocker(worktree: path.path, branch: "worker", pushedHead: "") == nil)
            }
        }
        await #expect(throws: OrchestratorRefusal.self) { try await host.server.retireAutomatically(retirement) }
        #expect(host.server.state.agents.contains { $0.id == worker.agent.id })
        // A race after thread retirement must also fail at the final removal gate.
        await #expect(throws: GitWorktree.Failure.self) { try await proof.remove(verifyUnused: {}) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "new work")
    }

    /// The screenshot case (merged PR #1551): a settled checkout holding preexisting ignored files AND directories is
    /// retained intact — ignored never proves a file is a regenerable build output (`.env`, a local database). The gate
    /// refuses, the desk names why on the row, and the thread, checkout and every ignored file survive.
    @Test @MainActor func mergedWorkerWithIgnoredOutputsIsRetainedWithItsCheckoutIntact() async throws {
        let repo = try makeScratchRepo(files: ["README.md": "initial", ".gitignore": "ignored.txt\n.build/\n.env\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = try makeScratchDirectory("automatic-close")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-b", "worker", path.path], in: repo)
        try FileManager.default.createDirectory(at: path.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try "build output".write(to: path.appendingPathComponent(".build/output.o"), atomically: true, encoding: .utf8)
        try "precious".write(to: path.appendingPathComponent("ignored.txt"), atomically: true, encoding: .utf8)
        try "SECRET=top".write(to: path.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        do {
            _ = try GitWorktree.AutomaticClose(repo: repo.path, path: path.path, branch: "worker", pushedHead: "", policy: .orchestrator)
            Issue.record("preexisting ignored files must block automatic removal")
        } catch let failure as GitWorktree.Failure {
            #expect(failure.message == "Checkout changed or contains ignored files.")
        }

        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let space = Fixture.space(path: repo.path)
        var owner = Fixture.agent(in: space, name: "lead")
        var worker = Fixture.agent(in: space, status: .done)
        worker.agent.worktreeBranch = "worker"
        worker.agent.worktreePath = path.path
        let now = Date()
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Ship it", brief: "Do it", spaceID: space.id), at: now)
        _ = lead.claim(id, thread: worker.agent.id, branch: "worker", at: now)
        _ = lead.started(id, thread: worker.agent.id, model: nil)
        lead.turnEnded(worker.agent.id, text: "Opened the pull request", pullRequest: nil, at: now)
        // Stopped with its thread present: the desk's tick is a no-op, so only the merge settles and retains.
        lead.stopped = true
        owner.agent.orchestrator = lead
        try await host.seed(Fixture.workspace([owner, worker], space: space))
        // Served after the seed: nothing races the seeded state's broadcast.
        host.server.serveOrchestrators(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head,
                                   worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let desk = try #require(host.server.orchestratorDesk)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 1551)
        desk.pullRequestSeen(worker.agent.id, ThreadPullRequest(ref: ref, state: .merged, headRefName: "worker"))
        try await eventuallyOnMain("the merge to settle and the retention reason to land") {
            host.server.state.agents.first { $0.id == owner.agent.id }?.orchestrator?[id]?.detail
                == "Thread kept: Checkout changed or contains ignored files."
        }
        #expect(host.server.state.agents.contains { $0.id == worker.agent.id }, "the thread is retained")
        #expect(FileManager.default.fileExists(atPath: path.path), "the checkout is retained")
        #expect(try String(contentsOf: path.appendingPathComponent(".build/output.o"), encoding: .utf8) == "build output")
        #expect(try String(contentsOf: path.appendingPathComponent("ignored.txt"), encoding: .utf8) == "precious")
        #expect(try String(contentsOf: path.appendingPathComponent(".env"), encoding: .utf8) == "SECRET=top")
    }
}
