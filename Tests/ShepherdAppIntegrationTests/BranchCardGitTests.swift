import Foundation
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
import ShepherdSessions

/// The branch card's git reads on real repositories: the base resolves through origin, the
/// branch counts what it is behind, and Changes counts lines since the branch left its base,
/// committed or not.
@Suite("Branch card git")
struct BranchCardGitTests {
    @Test func untrackedOnlyAndTagCollisionsUseTheWorkingTreeAndRealBase() throws {
        let repo = try BranchGitTests.Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try repo.commit("feature", "committed\n", in: repo.clone)
        try git(["tag", "origin/main", "HEAD"], in: repo.clone)
        try git(["tag", "main", "HEAD"], in: repo.clone)
        let index = repo.clone.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        try "two\nlines\n".write(to: repo.clone.appendingPathComponent("scratch"), atomically: true, encoding: .utf8)
        let card = BranchCardGitReader.read(cwd: cwd, base: nil)
        #expect(card.base == "main" && card.baseRef == "refs/remotes/origin/main")
        #expect(card.additions == 3 && card.deletions == 0)
        let missing = BranchCardGitReader.read(cwd: cwd, base: "origin/deleted")
        #expect(missing.base == nil && missing.additions == 2)
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func aBranchBehindOriginReadsItsLagAndItsOwnLines() throws {
        let repo = try BranchGitTests.Clone()
        defer { repo.remove() }
        let origin = repo.origin, clone = repo.clone
        // origin/main moves on twice.
        for n in 1...2 {
            try "\(n)\n".write(to: origin.appendingPathComponent("other\(n).txt"), atomically: true, encoding: .utf8)
            try git(["add", "."], in: origin)
            try git(["commit", "-qm", "main \(n)"], in: origin)
        }
        try git(["fetch", "-q"], in: clone)
        // The branch commits one line changed and leaves one more uncommitted.
        try "a\nB\n".write(to: clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        try git(["commit", "-qam", "branch"], in: clone)
        try "a\nB\nc\n".write(to: clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)

        let read = BranchCardGitReader.read(cwd: clone.path, base: nil)
        #expect(read.additions == 2 && read.deletions == 1 && read.base == "main" && read.behind == 2)
        #expect(read.ahead == 0 && read.sync?.ahead == nil && read.sync?.behind == nil)
        #expect(read.sync?.readOnlyReason != nil, "one commit above base is not one ahead of an upstream")
        // A worktree's named base resolves the same way.
        #expect(BranchCardGitReader.read(cwd: clone.path, base: "main") == read)
    }

    @Test func aRepositoryWithoutOriginUsesLocalMain() throws {
        let repo = try makeScratchRepo(files: ["a.txt": "a\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        try "a\nb\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let read = BranchCardGitReader.read(cwd: repo.path, base: nil)
        #expect(read.additions == 1 && read.deletions == 0 && read.base == "main" && read.behind == 0 && read.ahead == 0)
        #expect(read.sync?.branch == "main" && read.sync?.upstream == nil)
    }
}

/// The branch card from the toolbar: what it lists for the selected thread, and its actions
/// landing on the existing flows.
@Suite("Branch card actions", .mainActorExclusive)
@MainActor
struct BranchCardActionTests {
    @Test func theCardListsTheSpaceAndCommitOpensItsSheet() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        // Each thread's checkout really is on its branch: the host reads it, and a read that lands
        // (slow machine) replaces the recorded branch with the checkout's.
        let repo = try makeScratchRepo(files: ["file.txt": "before\n"])
        let otherRepo = try makeScratchRepo(files: ["file.txt": "before\n"])
        defer { for url in [repo, otherRepo] { try? FileManager.default.removeItem(at: url) } }
        try git(["switch", "-qc", "agent/refund-events"], in: repo)
        try git(["switch", "-qc", "agent/webhook-retries"], in: otherRepo)
        let space = Fixture.space("payments", path: repo.path)
        var mine = Fixture.agent("refunds", in: space)
        mine.agent.worktreeBranch = "agent/refund-events"
        var other = Fixture.agent("webhooks", in: space, order: 1, cwd: otherRepo.path, status: .blocked)
        other.agent.worktreeBranch = "agent/webhook-retries"
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [mine, other]))
        vm.selectAgent(mine.agent.id)

        let handle = vm.branchCardHandle(for: mine.agent.id)
        let card = try #require(handle.card())
        #expect(card.space == "payments" && card.branch == "agent/refund-events" && card.worktree)
        #expect(card.others == [BranchCardOther(id: other.agent.id, branch: "agent/webhook-retries", state: .attention, detail: "asked you")])

        handle.perform(.commit)
        #expect(vm.branchSheet == .commit(mine.agent.id))

        handle.perform(.select(other.agent.id))
        #expect(vm.selectedAgentID == other.agent.id)
    }

    /// Pull, Sync…, Publish again and tracking are held: the card offers none, and performing one writes nothing and opens nothing.
    @Test func syncWritesAreHeldUntilTurnedOn() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let repo = try BranchGitTests.Clone()
        defer { repo.remove() }
        let branch = try repo.branch()
        try BranchGit.push(cwd: repo.clone.path, branch: branch)
        try git(["update-ref", "-d", "refs/remotes/origin/\(branch)"], in: repo.clone)
        let space = Fixture.space("payments", path: repo.clone.path)
        var mine = Fixture.agent("refunds", in: space)
        mine.agent.worktreeBranch = branch
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [mine]))
        let id = mine.agent.id
        let store = vm.branchCardStore(for: id)
        await store.refresh()
        #expect(!store.handle.syncs && store.status?.git.sync?.upstream != nil)
        let config = repo.clone.appendingPathComponent(".git/config")
        let (head, tracking) = (try repo.head(), try Data(contentsOf: config))

        for action in [BranchCardAction.pull, .sync, .publishAgain, .track("origin/main")] {
            #expect(action.syncsUpstream)
            vm.performBranchCard(action, on: id)
            #expect(vm.branchSheet == nil && !store.pulling)
        }
        #expect(try repo.head() == head)
        #expect(try Data(contentsOf: config) == tracking)
        #expect(!BranchCardAction.push.syncsUpstream && !BranchCardAction.update.syncsUpstream && !BranchCardAction.fetch.syncsUpstream)

        vm.branchSyncWrites = true
        vm.performBranchCard(.publishAgain, on: id)
        #expect(vm.branchSheet == .publishAgain(id) && vm.branchCardHandle(for: id).syncs)
    }

    /// Switch and rename in a worktree thread's checkout also move the branch Shepherd records,
    /// so Delete Worktree acts on the branch the worktree is really on; Change base only records.
    @Test func switchingAWorktreesBranchMovesItsRecord() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let repo = try makeScratchRepo(files: ["file.txt": "x\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["switch", "-qc", "agent/refund-events"], in: repo)
        try git(["branch", "baily/ledger-refactor"], in: repo)
        let space = Fixture.space("payments", path: repo.path)
        var mine = Fixture.agent("refunds", in: space)
        mine.agent.worktreeBranch = "agent/refund-events"
        mine.agent.worktreeBase = "main"
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [mine]))
        let server = app.server
        let id = mine.agent.id

        vm.performBranchCard(.switchBranch("baily/ledger-refactor"), on: id)
        try await eventuallyOnMain("the record follows the switch") {
            server.state.agents.first?.worktreeBranch == "baily/ledger-refactor"
        }
        #expect(try git(["branch", "--show-current"], in: repo).hasPrefix("baily/ledger-refactor"))

        vm.performBranchCard(.changeBase("origin/release"), on: id)
        try await eventuallyOnMain("the base is recorded") { server.state.agents.first?.worktreeBase == "origin/release" }
        #expect(try git(["branch", "--show-current"], in: repo).hasPrefix("baily/ledger-refactor"), "Change base runs no git")

        vm.performBranchCard(.switchBranch("no-such-branch"), on: id)
        try await eventuallyOnMain("a failed switch says why") { vm.actionError != nil }
        #expect(server.state.agents.first?.worktreeBranch == "baily/ledger-refactor")
    }

    @Test func theServerRecordsOnlyAWorktreeThreadsBranch() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: NSTemporaryDirectory())
        let plain = Fixture.agent("plain", in: space)
        _ = try await app.start(with: Fixture.state(spaces: [space], agents: [plain]))
        await #expect(throws: (any Error).self) { try await app.server.setAgentWorktree(plain.agent.id, branch: "x") }
        #expect(app.server.state.agents.first?.worktreeBranch == nil)
    }

    /// The card's pull request opens beside the thread, in the side pane's Pull request tab,
    /// never as the Issues & PRs page.
    @Test func thePullRequestRowOpensTheSidePanesPullRequestTab() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("payments", path: "/tmp/acme-payments")
        let mine = Fixture.agent("refunds", in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [mine]))
        let id = mine.agent.id
        let page = vm.destination

        vm.performBranchCard(.openPull(ForgeItemRef(kind: .pullRequest, repo: "acme/payments", number: 34)), on: id)

        #expect(vm.subagentInspector.open.contains(.local(id)))
        #expect(vm.subagentInspector.tab(for: .local(id)) == .pullRequest)
        #expect(vm.destination == page, "the Issues & PRs page doesn't open")
    }

    @Test func theCardReadsOnItsOwnAndAgainWhenATurnEnds() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let repo = try makeScratchRepo(files: ["file.txt": "a\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        try "a\nb\n".write(to: repo.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        let space = Fixture.space("payments", path: repo.path)
        var mine = Fixture.agent("refunds", in: space, status: .working)
        mine.agent.worktreeBranch = "main"
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [mine]))
        let store = vm.branchCardStore(for: mine.agent.id)
        #expect(vm.branchCardStore(for: mine.agent.id) === store, "one store per thread")

        await store.refresh()
        #expect(store.card?.branch == "main" && store.card?.space == "payments")
        #expect(store.status?.git.additions == 1)

        // The host's agent reports its turns; the app follows its pushes.
        let id = mine.agent.id
        let reporter = try ExtensionClient(path: app.scratch.socketPath)
        try reporter.send(.setAgentStatus(agentID: id, status: .working))
        try await eventuallyOnMain("the turn to start") { vm.state.agents.first?.status == .working }
        let before = store.refreshRequest
        try reporter.send(.setAgentStatus(agentID: id, status: .idle))
        try await eventuallyOnMain("the turn's end to ask the card to read again") { store.refreshRequest == before + 1 }
        try reporter.send(.setAgentStatus(agentID: id, status: .idle))
        // A later request on the host's queue: the repeated report is in.
        _ = try await app.extensionRequest(.listPanes(id: 1, agentID: id))
        await Task.yield()
        #expect(store.refreshRequest == before + 1, "only a turn ending asks")
    }
}

/// When the card asks GitHub for its branch's pull request: beside the git read, except on the
/// base branch, which has none of its own.
@Suite("Branch card pull request", .mainActorExclusive)
@MainActor
struct BranchCardPullRequestTests {
    /// A thread in a clone of a GitHub repository whose default branch is main, and its card. git
    /// is real; the pull request's commands are recorded and answered here.
    @MainActor private final class Scene {
        let app: AppHarness
        let origin: URL
        let clone: URL
        let store: BranchCardStore
        private let commands = Locked<[ForgeCommand]>([])
        private let clock = Locked(Date(timeIntervalSince1970: 1_000))

        /// `gh` answers once `answers` opens; nil: at once.
        init(branch: String, answers: Gate? = nil) async throws {
            app = try AppHarness()
            origin = try makeScratchRepo(files: ["ledger.go": "a\n"])
            clone = try makeScratchDirectory("clone")
            try git(["branch", "release"], in: origin)
            try git(["clone", "-q", origin.path, clone.path], in: clone.deletingLastPathComponent())
            if branch != "main" { try git(["switch", "-qc", branch], in: clone) }
            let space = Fixture.space("payments", path: clone.path)
            var mine = Fixture.agent("refunds", in: space)
            mine.agent.worktreeBranch = branch
            let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [mine]))
            let root = clone.path
            vm.branchForge = ForgeService(pinsURL: app.dir.appendingPathComponent("forge-pins.json"), runner: { [commands] command in
                commands.withValue { $0.append(command) }
                if command.arguments.contains("rev-parse") { return .json(root) }
                if command.arguments.contains("remote") { return .json("git@github.com:\(ForgeFixtures.repo).git") }
                await answers?.wait()
                return .json(ForgeFixtures.authored.replacingOccurrences(of: "agent/refund-events", with: branch))
            }, now: { [clock] in clock.current })
            store = vm.branchCardStore(for: mine.agent.id)
        }

        /// How many times `gh pr list` ran.
        var lookups: Int { commands.current.filter { $0.arguments.starts(with: ["gh", "pr", "list"]) }.count }

        /// Moves past the time a read is reused for.
        func expireReads() { clock.withValue { $0 += ForgeService.ttl + 1 } }

        func stop() {
            app.stop()
            for url in [origin, clone] { try? FileManager.default.removeItem(at: url) }
        }
    }

    @Test func theBaseBranchAsksOnlyOnItsFirstRead() async throws {
        let scene = try await Scene(branch: "main")
        defer { scene.stop() }
        await scene.store.refresh()
        #expect(scene.store.status?.git.base == "main" && scene.store.status?.pull == nil)
        // The first read doesn't wait for its lookup, so it may still be on its way.
        try await eventuallyOnMain("the first read's lookup") { scene.lookups == 1 }

        scene.expireReads()
        await scene.store.refresh()
        #expect(scene.store.status?.git.base == "main" && scene.store.status?.pull == nil)
        #expect(scene.lookups == 1)
    }

    @Test func anotherBranchAsksOnEveryRead() async throws {
        let scene = try await Scene(branch: "agent/refund-events")
        defer { scene.stop() }
        for read in 1...2 {
            await scene.store.refresh()
            #expect(scene.store.status?.git.base == "main" && scene.store.status?.pull != nil)
            #expect(scene.lookups == read)
            scene.expireReads()
        }
    }

    /// The lookup was skipped for the base last read; the read that finds another one asks then.
    @Test func aBranchThatStopsBeingTheBaseShowsItsPullRequestOnThatRead() async throws {
        let scene = try await Scene(branch: "main")
        defer { scene.stop() }
        await scene.store.refresh()
        #expect(scene.store.status?.git.base == "main" && scene.store.status?.pull == nil)

        try git(["remote", "set-head", "origin", "release"], in: scene.clone)
        await scene.store.refresh()
        #expect(scene.store.status?.git.base == "release" && scene.store.status?.pull != nil)
    }

    @Test func theBaseBranchesCardDoesNotWaitForGitHub() async throws {
        let github = Gate()
        let scene = try await Scene(branch: "main", answers: github)
        defer { scene.stop() }
        let reading = Task { await scene.store.refresh() }
        defer { github.open() }
        try await eventuallyOnMain("the lookup to be held") { scene.lookups == 1 }
        try await eventuallyOnMain("the card while GitHub hasn't answered") { scene.store.status != nil }
        #expect(scene.store.status?.git.base == "main" && scene.store.status?.pull == nil)
        github.open()
        await reading.value
    }
}
