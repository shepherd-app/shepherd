import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Close threads when their pull request merges, kept by the server with no app
/// (`headlessPullRequestHosting`), on real scratch repositories. gh is stood in for: the lookup by
/// the hosting's `lookup`, GitHub's branch deletion by the forge runner.
@Suite("Pull request links hosted by the server", .mainActorExclusive)
@MainActor
struct PullRequestLinksTests {
    nonisolated static let branch = "agent/refund-events"
    nonisolated static let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/payments", number: 31)

    @MainActor final class Setup {
        let h: ScratchServer
        let root: URL
        let repo: URL
        let path: String
        let agentID: AgentID
        let commands = Locked<[[String]]>([])
        var pullState: PullRequestState = .open
        var headRefOid = ""
        var closeOnMerge = true
        /// gh can't reach GitHub.
        var offline = false

        init(status: AgentStatus = .idle) async throws {
            let commands = commands
            h = try ScratchServer(forgeRunner: { command in
                commands.withValue { $0.append(command.arguments) }
                if command.arguments.starts(with: ["gh", "pr", "view"]) {
                    let json = #"{"state":"MERGED","headRefName":"\#(PullRequestLinksTests.branch)","isCrossRepository":false}"#
                    return ForgeOutput(output: Data(json.utf8))
                }
                return ForgeOutput()
            })
            root = try makeScratchDirectory("pr")
            repo = root.appendingPathComponent("payments")
            let origin = root.appendingPathComponent("origin.git")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try "# payments\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Shepherd Tests"],
                         ["config", "user.email", "tests@example.com"], ["add", "."], ["commit", "-qm", "initial"]] {
                _ = try git(args, in: repo)
            }
            _ = try git(["init", "-q", "--bare", "--initial-branch=main", origin.path], in: root)
            _ = try git(["remote", "add", "origin", origin.path], in: repo)
            _ = try git(["push", "-q", "-u", "origin", "main"], in: repo)
            path = try GitWorktree.add(repo: repo.path, branch: PullRequestLinksTests.branch)
            let checkout = URL(fileURLWithPath: path)
            try "refunds\n".write(to: checkout.appendingPathComponent("refunds.txt"), atomically: true, encoding: .utf8)
            _ = try git(["add", "."], in: checkout)
            _ = try git(["commit", "-qm", "Add refund events"], in: checkout)
            _ = try git(["push", "-q", "-u", "origin", PullRequestLinksTests.branch], in: checkout)
            headRefOid = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)

            let space = Space(name: "payments", path: repo.path)
            try await h.server.addSpace(space)
            let id = AgentID()
            let pane = LeafPane(cwd: path, agentID: id)
            let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            var agent = Agent(id: id, name: "Add refund events", spaceID: space.id, tabID: tab.id, paneID: pane.id,
                              worktreeBranch: PullRequestLinksTests.branch)
            agent.worktreePath = path
            agent.status = status
            try await h.server.addAgent(agent, withTab: tab)
            agentID = id
        }

        var deletedOnGitHub: Bool { commands.withValue { $0 }.contains { $0.starts(with: ["gh", "api", "--method=DELETE"]) } }

        func branches() throws -> [String] {
            try git(["branch", "--format=%(refname:short)"], in: repo).split(separator: "\n").map(String.init)
        }

        func stop() {
            h.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Serves the links with gh stood in for by `setup`'s pull request state, each lookup counted.
    private func serve(_ setup: Setup, counting count: Locked<Int> = Locked(0)) -> PullRequestLinks {
        var hosting = setup.h.server.headlessPullRequestHosting(closeOnMerge: { [unowned setup] in setup.closeOnMerge })
        hosting.lookup = { [unowned setup] _ in
            count.withValue { $0 += 1 }
            if setup.offline { throw URLError(.notConnectedToInternet) }
            return ThreadPullRequest(ref: Self.ref, state: setup.pullState, headRefName: Self.branch, headRefOid: setup.headRefOid)
        }
        return setup.h.server.servePullRequestLinks(hosting)
    }

    /// Seen open, then merged: what the poll or a turn's end would read.
    private func merge(_ setup: Setup, _ links: PullRequestLinks) async {
        setup.pullState = .open
        await links.refresh(setup.agentID)
        setup.pullState = .merged
        await links.refresh(setup.agentID)
    }

    @Test func aMergeClosesTheThreadItsWorktreeAndBothBranchesWithNoApp() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let links = serve(setup)

        await merge(setup, links)

        #expect(!setup.h.server.state.agents.contains { $0.id == setup.agentID })
        #expect(!FileManager.default.fileExists(atPath: setup.path))
        #expect(try setup.branches() == ["main"])
        let delete = setup.commands.withValue { $0 }.first { $0.starts(with: ["gh", "api", "--method=DELETE"]) }
        #expect(delete?.last == "repos/acme/payments/git/refs/heads/agent/refund-events")
        #expect(links.links.isEmpty && links.closeNotes.isEmpty)
    }

    enum Kept: String, CaseIterable { case running, unpushed, switchOff, shared }

    @Test(arguments: Kept.allCases)
    func aThreadThatMightLoseWorkStays(_ kept: Kept) async throws {
        let setup = try await Setup(status: kept == .running ? .working : .idle)
        defer { setup.stop() }
        let links = serve(setup)
        switch kept {
        case .unpushed:
            let checkout = URL(fileURLWithPath: setup.path)
            try "more".write(to: checkout.appendingPathComponent("more.txt"), atomically: true, encoding: .utf8)
            _ = try git(["add", "."], in: checkout)
            _ = try git(["commit", "-qm", "Not pushed"], in: checkout)
        case .switchOff: setup.closeOnMerge = false
        case .running: break
        case .shared:
            // A fork works in the same folder.
            _ = try await addSharing(setup)
        }

        await merge(setup, links)

        #expect(setup.h.server.state.agents.contains { $0.id == setup.agentID })
        #expect(FileManager.default.fileExists(atPath: setup.path))
        #expect(try setup.branches().contains(Self.branch))
        #expect(!setup.deletedOnGitHub)
        #expect(links.links[setup.agentID]?.state == .merged)
        switch kept {
        case .running: #expect(links.closeNotes[setup.agentID] == "it's running")
        case .unpushed: #expect(links.closeNotes[setup.agentID] == "1 unpushed commit")
        case .switchOff: #expect(links.closeNotes[setup.agentID] == nil)
        case .shared: #expect(links.closeNotes[setup.agentID] == "another thread uses its checkout")
        }
    }

    /// Hook the ID-only host callback after closeTarget, without replacing its actual removal logic.
    @Test(arguments: ["edit", "commit", "ignored", "fork", "starting", "terminal", "offline", "corrupt", "afterRetirement"])
    func automaticMergeRechecksItsOriginalProofAndOccupants(_ change: String) async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let server = setup.h.server, path = URL(fileURLWithPath: setup.path)
        let terminal = Tab(spaceID: setup.h.server.state.spaces.first?.id, order: 1,
                           layout: .leaf(LeafPane(cwd: setup.path)))
        var extra: [Tab] = []
        let queries = server.serveAgentQueries(.init(defaults: { .init(generateDescription: false) },
                                                     deleteAgent: { _, _ in Issue.record("Manual removal invoked") },
                                                     tabs: {
            if change == "afterRetirement", !server.state.agents.contains(where: { $0.id == setup.agentID }) {
                return [terminal]
            }
            return extra
        }))
        defer { queries.hosting = nil }
        var hosting = server.headlessPullRequestHosting(closeOnMerge: { true })
        hosting.lookup = { _ in
            ThreadPullRequest(ref: Self.ref, state: setup.pullState, headRefName: Self.branch, headRefOid: setup.headRefOid)
        }
        let remove = hosting.removeWorktreeAgent
        var reached = false
        hosting.removeWorktreeAgent = { id in
            reached = true
            switch change {
            case "edit", "commit":
                try "later".write(to: path.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
                if change == "commit" { try git(["commit", "-am", "later"], in: path) }
            case "ignored":
                try "ignored.txt\n".write(to: setup.repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
                try "ignored work".write(to: path.appendingPathComponent("ignored.txt"), atomically: true, encoding: .utf8)
            case "fork": _ = try await self.addSharing(setup)
            case "starting": queries.starting[UUID()] = setup.path
            case "terminal": extra = [terminal]
            case "offline", "corrupt":
                let store = AgentRecoveryStore(directory: setup.h.dir.appendingPathComponent("agent-recovery"))
                let row = RPCThreadState.QueueItem(entry: .init(id: UUID(), text: "unread", sentAt: 1), images: [])
                try store.save(.init(sessionID: "test", active: false, items: [row], pending: [],
                                     paused: true, mode: .oneAtATime), for: id)
                if change == "corrupt" { try Data("{".utf8).write(to: store.file(for: id)) }
            default: break
            }
            return try await remove(id)
        }
        let links = server.servePullRequestLinks(hosting)
        await merge(setup, links)
        #expect(reached)
        #expect(server.state.agents.contains { $0.id == setup.agentID } == (change != "afterRetirement"))
        #expect(FileManager.default.fileExists(atPath: setup.path))
        #expect(try setup.branches().contains(Self.branch))
        #expect(!setup.deletedOnGitHub)
        #expect(links.closeNotes[setup.agentID] != nil)
        #expect(queries.busy.isEmpty)
    }

    /// The chat lives outside the checkout, so the occupancy check cannot mask
    /// losing its input in deleteAgent's recursive side-chat cleanup.
    @Test(arguments: ["active", "queued", "offline"])
    func aMergeCannotDiscardSideChatInput(_ mode: String) async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let server = setup.h.server, parent = setup.agentID
        let rowID = UUID()
        let chatID: AgentID
        let live: PiAgent?
        let storage = AgentRecoveryStore(directory: setup.h.dir.appendingPathComponent("agent-recovery"))
        if mode == "offline" {
            let space = try #require(server.state.spaces.first)
            var chat = Fixture.agent(in: space)
            chat.agent.sideChatOf = parent
            chatID = chat.agent.id
            try await server.addAgent(chat.agent, withTab: chat.tab)
            let row = RPCThreadState.QueueItem(entry: .init(id: rowID, text: "unread", sentAt: 1), images: [])
            try storage.save(.init(sessionID: "offline", active: false, items: [row], pending: [],
                                   paused: true, mode: .oneAtATime), for: chatID)
            live = nil
        } else {
            let pi = try await PiAgent.launch(on: setup.h, cwd: setup.repo)
            chatID = pi.agent.id
            try await server.commitStateOffQueue { state in
                let index = try #require(state.agents.firstIndex { $0.id == chatID })
                state.agents[index].sideChatOf = parent
            }
            _ = try await pi.send("stall", from: try await pi.ready())
            let running = try await pi.snapshot("active side chat") { @Sendable snapshot in snapshot.running }
            if mode == "queued" {
                _ = try await pi.send("unread", operationID: rowID, from: running)
                _ = try await pi.snapshot("queued side chat input") { @Sendable snapshot in snapshot.queue?.items.first?.id == rowID }
            }
            live = pi
        }
        let links = serve(setup)
        await merge(setup, links)
        #expect(server.state.agents.contains { $0.id == parent })
        #expect(server.state.agents.contains { $0.id == chatID && $0.sideChatOf == parent })
        #expect(links.closeNotes[parent] != nil && !setup.deletedOnGitHub)
        #expect(FileManager.default.fileExists(atPath: setup.path))
        if let live {
            let snapshot = try await live.snapshot()
            #expect(snapshot.running)
            if mode == "queued" { #expect(snapshot.queue?.items.first?.id == rowID) }
        } else {
            let saved = try Data(contentsOf: storage.file(for: chatID))
            #expect(try JSONDecoder().decode(AgentRecoveryStore.Checkpoint.self, from: saved).items.first?.entry.id == rowID)
        }
    }

    /// A lookup that failed (waking, offline) is not "no pull request".
    @Test func aFailedLookupKeepsTheLinkForTheNextPoll() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let links = serve(setup)
        await links.poll()

        setup.offline = true
        await links.poll()
        #expect(links.links[setup.agentID]?.state == .open)

        setup.offline = false
        setup.pullState = .merged
        await links.poll()
        #expect(!setup.h.server.state.agents.contains { $0.id == setup.agentID })
    }

    /// A merged thread kept for a file that isn't committed, its merge already seen by the poll.
    private func keptDirty(_ setup: Setup, _ links: PullRequestLinks) async throws -> URL {
        let file = URL(fileURLWithPath: setup.path).appendingPathComponent("draft.txt")
        try "draft".write(to: file, atomically: true, encoding: .utf8)
        await links.poll()
        setup.pullState = .merged
        await links.poll()
        #expect(links.closeNotes[setup.agentID] == "1 uncommitted change")
        return file
    }

    @Test(arguments: [false, true])
    func aKeptMergedThreadIsAskedAboutOnlyOnceNothingKeepsIt(newPullRequest: Bool) async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let asked = Locked(0)
        let links = serve(setup, counting: asked)
        let file = try await keptDirty(setup, links)

        for _ in 0..<3 { await links.poll() }
        #expect(asked.current == 2)

        try FileManager.default.removeItem(at: file)
        if newPullRequest { setup.pullState = .open }
        await links.poll()

        #expect(asked.current == 3)
        #expect(setup.h.server.state.agents.contains { $0.id == setup.agentID } == newPullRequest)
    }

    @Test func aKeptMergedThreadIsLeftAloneWithTheSwitchOff() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let asked = Locked(0)
        let links = serve(setup, counting: asked)
        let file = try await keptDirty(setup, links)
        setup.closeOnMerge = false
        try FileManager.default.removeItem(at: file)

        await links.poll()

        #expect(asked.current == 2)
        #expect(links.closeNotes[setup.agentID] != nil)
    }

    /// A second thread in the first one's folder.
    private func addSharing(_ setup: Setup) async throws -> AgentID {
        let space = try #require(setup.h.server.state.spaces.first)
        let id = AgentID()
        let pane = LeafPane(cwd: setup.path, agentID: id)
        let tab = Tab(spaceID: space.id, order: 1, layout: .leaf(pane))
        try await setup.h.server.addAgent(Agent(id: id, name: "Fork", spaceID: space.id, tabID: tab.id, paneID: pane.id), withTab: tab)
        return id
    }

    @Test(arguments: [false, true])
    func threadsSharingAFolderAskOnceAPass(failing: Bool) async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let other = try await addSharing(setup)
        let asked = Locked(0)
        let links = serve(setup, counting: asked)
        setup.offline = failing

        await links.poll()

        #expect(asked.current == (failing ? 2 : 1), "a lookup that failed is not an answer")
        if !failing { #expect(links.links[setup.agentID]?.state == .open && links.links[other]?.state == .open) }
    }

    @Test func aTurnEndingDuringAPassIsNotOverwrittenByTheOlderAnswer() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        _ = try await addSharing(setup)
        let ids = setup.h.server.state.agents.map(\.id)
        let asked = Locked(0)
        let (held, holding) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var hosting = setup.h.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in
            // The pass's own lookup finds nothing, and answers only after the turn's has found a pull request.
            guard asked.withValue({ $0 += 1; return $0 }) == 1 else { return ThreadPullRequest(ref: Self.ref, state: .open, headRefName: Self.branch) }
            await withCheckedContinuation { _ = holding.yield($0) }
            return nil
        }
        let links = setup.h.server.servePullRequestLinks(hosting)

        let pass = Task { await links.poll() }
        for await release in held {
            await links.refresh(ids[1])
            release.resume()
            break
        }
        await pass.value

        #expect(asked.current == 2)
        #expect(links.links[ids[0]]?.state == .open && links.links[ids[1]]?.state == .open)
    }

    /// The headless host's poll looks every thread up once, then only open pull requests.
    @Test func thePollLooksUpOpenPullRequestsAgain() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let asked = Locked(0)
        var hosting = setup.h.server.headlessPullRequestHosting(closeOnMerge: { true })
        hosting.lookup = { _ in
            asked.withValue { $0 += 1 }
            return ThreadPullRequest(ref: Self.ref, state: .closed, headRefName: Self.branch)
        }
        let links = setup.h.server.servePullRequestLinks(hosting)

        await links.poll()
        await links.poll()

        #expect(asked.current == 1, "a closed pull request isn't looked up again")
        #expect(links.links[setup.agentID]?.state == .closed)
    }
}
