import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A client's agent queries served by `SessionServer` with no app (`serveAgentQueries`), over
/// `host.sock`: a worktree thread is read and deleted with its checkout, a thread's change is
/// committed (each as an operation polled by id), and a thread's subagents, transcript and
/// working tree are read.
@Suite("Worktrees hosted by the server", .mainActorExclusive)
@MainActor
struct WorktreeHostingTests {
    private struct Hosted {
        let scratch: ScratchServer
        let client: RemoteHostClient
        let queries: WorktreeQueries
        let repo: URL
        let space: Space

        func stop() {
            client.disconnect()
            scratch.stop()
        }
    }

    private func host(projectBase: String? = nil) async throws -> Hosted {
        let h = try ScratchServer.fresh()
        let queries = h.server.serveAgentQueries(WorktreeHosting(defaults: {
            .init(generateDescription: false)
        }, deleteAgent: { id, _ in try await h.server.deleteAgent(id) }))
        // `sh`, not the login shell, as the app's commit tests run it.
        queries.commitRunner = { shRunner($0, cwd: $1) }
        let repo = h.dir.appendingPathComponent("acme-web")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try "# acme-web\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Acme Tests"],
                     ["config", "user.email", "tests@example.com"], ["add", "."], ["commit", "-qm", "initial"]] {
            try git(args, in: repo)
        }
        let space = Space(name: "acme-web", path: repo.path, worktreeBase: projectBase)
        try await h.server.addSpace(space)
        let path = h.dir.appendingPathComponent("h.sock").path
        let tokenURL = h.dir.appendingPathComponent("remote-token")
        try h.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        _ = try await client.connect(host: "", port: 0, token: try String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), clientName: "Shepherd")
        return Hosted(scratch: h, client: client, queries: queries, repo: repo, space: space)
    }

    private func addAgent(_ name: String, cwd: String, in hosted: Hosted, branch: String? = nil, piSessionID: String? = nil) async throws -> AgentID {
        let pane = LeafPane(cwd: cwd)
        let tab = ShepherdCore.Tab(spaceID: hosted.space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: name, spaceID: hosted.space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true, piSessionID: piSessionID,
                          worktreeBranch: branch, worktreeBase: branch == nil ? nil : "main", worktreePath: branch == nil ? nil : cwd)
        try await hosted.scratch.server.addAgent(agent, withTab: tab)
        return agent.id
    }

    /// The operation as the client polls it, once the host has finished it.
    private func finished(_ id: UUID, agentID: AgentID, in hosted: Hosted) async throws -> RemoteWorktreeOperation {
        let queries = hosted.queries
        try await eventuallyOnMain("the host to finish the operation") { queries.operations[id]?.finished == true }
        guard case .worktreeOperation(let operation) = try await hosted.client.agentQuery(agentID: agentID, query: .worktreeStatus(operationID: id)) else {
            throw RemoteCreateAgentError("expected an operation")
        }
        return operation
    }

    private func commit(_ text: String, to file: String, message: String, in tree: URL) throws {
        try text.write(to: tree.appendingPathComponent(file), atomically: true, encoding: .utf8)
        for args in [["add", "."], ["commit", "-qm", message]] { try git(args, in: tree) }
    }

    private func worktreeInfo(_ agentID: AgentID, in hosted: Hosted) async throws -> RemoteWorktreeInfo {
        guard case .worktreeInfo(let info) = try await hosted.client.agentQuery(agentID: agentID, query: .worktreeInfo) else {
            throw RemoteCreateAgentError("expected worktree info")
        }
        return info
    }

    /// Deletes the worktree with what `info` warned of confirmed.
    private func deleteWorktree(_ agentID: AgentID, _ info: RemoteWorktreeInfo, in hosted: Hosted) async throws -> RemoteWorktreeOperation {
        let id = UUID()
        _ = try await hosted.client.agentQuery(agentID: agentID, query: .deleteWorktree(operationID: id, confirmedWarning: info.warning, fingerprint: info.fingerprint))
        return try await finished(id, agentID: agentID, in: hosted)
    }

    @Test func aClientReadsAWorktreeThreadThenDeletesItWithItsCheckout() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        try commit("fix\n", to: "fix.txt", message: "fix", in: URL(fileURLWithPath: checkout))
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")

        let info = try await worktreeInfo(agentID, in: hosted)
        #expect(info.branch == "agent/fix-login")
        // Over the local socket the client is this Mac's own app: the in-process rule and words.
        #expect(info.warning == "1 commit only on this branch", "the branch's own commit is the loss the client confirms")

        let operation = try await deleteWorktree(agentID, info, in: hosted)

        #expect(operation.error == nil)
        #expect(!hosted.scratch.server.state.agents.contains { $0.id == agentID })
        #expect(!FileManager.default.fileExists(atPath: checkout))
        #expect(!(try git(["branch", "--format=%(refname:short)"], in: hosted.repo)).contains("agent/fix-login"))
    }

    /// The branch card renames the branch, and the host's checkout refresh records the new name
    /// first (keeping the old one as Shepherd's own): Delete still removes the renamed branch.
    @Test func deleteRemovesABranchRenamedAfterTheHostRecordedIt() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        try git(["branch", "-m", "agent/fix-login", "agent/sign-in"], in: URL(fileURLWithPath: checkout))
        await hosted.scratch.server.setAgentCheckouts([agentID], AgentCheckout(branch: "agent/sign-in", changedFiles: 0))
        #expect(hosted.scratch.server.state.agents.first { $0.id == agentID }?.worktreeOriginalBranch == "agent/fix-login")

        _ = try await hosted.client.agentQuery(agentID: agentID, query: .setWorktree(branch: "agent/sign-in", base: nil))
        let info = try await worktreeInfo(agentID, in: hosted)
        let operation = try await deleteWorktree(agentID, info, in: hosted)

        #expect(operation.error == nil)
        #expect(!FileManager.default.fileExists(atPath: checkout))
        #expect(!(try git(["branch", "--format=%(refname:short)"], in: hosted.repo)).contains("agent/sign-in"))
    }

    /// The checkout switched to another branch: the loss checks count that branch's HEAD, so the
    /// branch Shepherd made goes only when something else holds all its commits.
    @Test(arguments: [false, true])
    func deleteKeepsAnOriginalBranchWhoseCommitsNothingElseHolds(onlyThere: Bool) async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let tree = URL(fileURLWithPath: checkout)
        if onlyThere {
            try commit("fix\n", to: "fix.txt", message: "fix", in: tree)
        }
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        try git(["switch", "-qc", "feat/other", "main"], in: tree)
        await hosted.scratch.server.setAgentCheckouts([agentID], AgentCheckout(branch: "feat/other", changedFiles: 0))

        let info = try await worktreeInfo(agentID, in: hosted)
        #expect(info.branch == "agent/fix-login", "the dialog names the branch Delete removes")
        #expect(info.warning == nil)
        let operation = try await deleteWorktree(agentID, info, in: hosted)

        #expect(operation.error == nil)
        #expect(!FileManager.default.fileExists(atPath: checkout))
        let branches = try git(["branch", "--format=%(refname:short)"], in: hosted.repo)
        #expect(branches.contains("agent/fix-login") == onlyThere)
        #expect(branches.contains("feat/other"))
        #expect(operation.note == (onlyThere ? GitWorktree.keptBranchNote("agent/fix-login") : nil))
    }

    /// A rebase stopped on a conflict leaves HEAD on no branch: Delete still works, and the branch
    /// being rebased keeps the commits only it holds.
    @Test func aWorktreeStoppedMidRebaseIsDeletedAndKeepsItsBranch() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let tree = URL(fileURLWithPath: checkout)
        try commit("# acme-web\nbranch\n", to: "README.md", message: "branch", in: tree)
        try commit("# acme-web\nmain\n", to: "README.md", message: "main moves", in: hosted.repo)
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        #expect(throws: (any Error).self) { try git(["rebase", "main"], in: tree) }

        let info = try await worktreeInfo(agentID, in: hosted)
        #expect(info.branch == "agent/fix-login")
        #expect(info.warning == "1 uncommitted change")
        let operation = try await deleteWorktree(agentID, info, in: hosted)

        #expect(operation.error == nil)
        #expect(!FileManager.default.fileExists(atPath: checkout))
        #expect(try git(["branch", "--format=%(refname:short)"], in: hosted.repo).contains("agent/fix-login"))
        #expect(operation.note == GitWorktree.keptBranchNote("agent/fix-login"))
    }

    /// Commits made on a detached HEAD are on no branch: they are the loss the person confirms.
    @Test func aDetachedWorktreeWarnsOfCommitsOnNoBranchThenDeletes() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let tree = URL(fileURLWithPath: checkout)
        try git(["switch", "-q", "--detach"], in: tree)
        try git(["commit", "-q", "--allow-empty", "-m", "loose"], in: tree)
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")

        let info = try await worktreeInfo(agentID, in: hosted)
        #expect(info.warning == "1 commit on no branch or remote")
        let operation = try await deleteWorktree(agentID, info, in: hosted)

        #expect(operation.error == nil)
        #expect(!FileManager.default.fileExists(atPath: checkout))
        #expect(!(try git(["branch", "--format=%(refname:short)"], in: hosted.repo)).contains("agent/fix-login"),
                "the branch's commits are all on main")
        #expect(operation.note == nil)
    }

    /// Add space on the host refuses a folder a worktree operation holds, and takes it once the operation lets go.
    @Test func aCheckoutWithAWorktreeOperationRunningCannotBecomeASpace() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/busy")
        let canonical = URL(fileURLWithPath: checkout).resolvingSymlinksInPath().standardized.path
        hosted.queries.busy.insert(canonical)

        await #expect(throws: (any Error).self) { _ = try await hosted.client.addSpace(path: checkout) }
        #expect(!hosted.scratch.server.state.spaces.contains { $0.path == checkout })

        hosted.queries.busy.remove(canonical)
        let id = try await hosted.client.addSpace(path: checkout)
        #expect(hosted.scratch.server.state.spaces.contains { $0.id == id })
    }

    @Test func readOnlyComparisonThroughIsolatedHost() async throws {
        let hosted = try await host(projectBase: "nightly")
        defer { hosted.stop() }
        let repo = hosted.repo
        try git(["switch", "-qc", "nightly"], in: repo)
        try commit("release\n", to: "release", message: "release", in: repo)
        try git(["branch", "--set-upstream-to=main"], in: repo)
        try "scratch\n".write(to: repo.appendingPathComponent("scratch"), atomically: true, encoding: .utf8)
        let plain = try await addAgent("plain", cwd: repo.path, in: hosted)
        let explicit = try await addAgent("recorded", cwd: repo.path, in: hosted, branch: "nightly")
        func query(_ request: RemoteAgentQuery) async throws -> RemoteAgentResult {
            try await hosted.client.agentQuery(agentID: plain, query: request)
        }
        // Snapshot before any comparison read: these queries must not write.
        let head = try git(["rev-parse", "HEAD"], in: repo)
        let branches = try git(["branch", "-a"], in: repo)
        let porcelain = try git(["status", "--porcelain"], in: repo)
        guard case .changesOverview(let overview) = try await query(.changesOverview()),
              case .changesList(let files) = try await query(.changesList(scope: overview.defaultScope, options: .init())),
              case .branchStatus(let before) = try await query(.branchStatus),
              case .changesList(let manual) = try await query(.changesList(scope: .branch(base: "refs/heads/main"), options: .init())),
              case .branchStatus(let after) = try await query(.branchStatus),
              case .changesOverview(let recorded) = try await hosted.client.agentQuery(agentID: explicit, query: .changesOverview()),
              case .branchStatus(let override) = try await hosted.client.agentQuery(agentID: explicit, query: .branchStatus)
        else { Issue.record("Missing host read"); return }
        #expect(overview.defaultScope == .uncommitted && overview.defaultBase == "nightly" && overview.pullRequest == nil)
        #expect(files.summary == ["A scratch"] && manual.summary == ["A release", "A scratch"])
        // The plain thread inherits the space's base: status resolves "nightly", idempotently.
        #expect(before == after && after.additions == 1 && after.pull == nil && after.base == "nightly" && after.behind == 0)
        #expect(after.sync == BranchSyncStatus(branch: "nightly", upstream: "refs/heads/main", ahead: 1, behind: 0))
        // The recorded thread's own worktree override wins over the inherited base.
        #expect(override.base == "main" && override.behind == 0)
        #expect(recorded.defaultScope == .branch(base: nil) && recorded.defaultBase == "main")
        // The comparison reads wrote nothing: same HEAD, same branches, same tree.
        #expect(try git(["rev-parse", "HEAD"], in: repo) == head)
        #expect(try git(["branch", "-a"], in: repo) == branches)
        #expect(try git(["status", "--porcelain"], in: repo) == porcelain)
    }

    /// An inherited space base is the base Update reads and runs against; when it goes missing,
    /// status reads no base and Update refuses — even a stale client's origin default — writing nothing.
    @Test func remoteUpdateHonorsInheritedBaseAndRefusesItWhenMissing() async throws {
        let hosted = try await host(projectBase: "origin/release")
        defer { hosted.stop() }
        let origin = hosted.scratch.dir.appendingPathComponent("origin.git")
        try git(["init", "-q", "--bare", "--initial-branch=main", origin.path], in: hosted.scratch.dir)
        try git(["remote", "add", "origin", origin.path], in: hosted.repo)
        try git(["push", "-q", "-u", "origin", "main"], in: hosted.repo)
        try git(["remote", "set-head", "origin", "main"], in: hosted.repo)
        try git(["checkout", "-qb", "release"], in: hosted.repo)
        try commit("release\n", to: "release.txt", message: "release moves", in: hosted.repo)
        try git(["push", "-q", "-u", "origin", "release"], in: hosted.repo)
        try git(["checkout", "-q", "main"], in: hosted.repo)

        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-inherited", from: "origin/main")
        let tree = URL(fileURLWithPath: checkout)
        try git(["fetch", "-q", "origin"], in: tree)
        // No worktree override: the space's base is the thread's base.
        let pane = LeafPane(cwd: checkout)
        let tab = ShepherdCore.Tab(spaceID: hosted.space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "fix-inherited", spaceID: hosted.space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true,
                          worktreeBranch: "agent/fix-inherited", worktreePath: checkout)
        try await hosted.scratch.server.addAgent(agent, withTab: tab)
        func status() async throws -> RemoteBranchStatus? {
            guard case .branchStatus(let read) = try await hosted.client.agentQuery(agentID: agent.id, query: .branchStatus) else { return nil }
            return read
        }

        // Valid inherited base: status reads it and Update runs against it, not origin's default.
        #expect(try await status()?.base == "release")
        #expect(try await status()?.behind == 1)
        guard case .branchUpdate(let stopped) = try await hosted.client.agentQuery(agentID: agent.id, query: .branchUpdate(base: "release", rebase: true)) else {
            Issue.record("expected an update"); return
        }
        #expect(stopped == nil)
        #expect(try await status()?.behind == 0)

        // The inherited base is deleted everywhere; the checkout prunes its copy.
        try git(["push", "-q", "origin", "--delete", "release"], in: hosted.repo)
        try git(["fetch", "-q", "--prune", "origin"], in: tree)
        #expect(try await status()?.base == nil)
        let head = try git(["rev-parse", "HEAD"], in: tree)
        let branches = try git(["branch", "-a"], in: tree)
        let fetched = try git(["rev-parse", "--path-format=absolute", "--git-path", "FETCH_HEAD"], in: tree)
            .trimmingCharacters(in: .newlines)
        let fetchedBefore = try Data(contentsOf: URL(fileURLWithPath: fetched))
        // A stale client still offering origin's default is refused, as is the recorded name itself.
        await #expect(throws: (any Error).self) {
            _ = try await hosted.client.agentQuery(agentID: agent.id, query: .branchUpdate(base: "main", rebase: true))
        }
        await #expect(throws: (any Error).self) {
            _ = try await hosted.client.agentQuery(agentID: agent.id, query: .branchUpdate(base: "release", rebase: true))
        }
        // Nothing was written: same HEAD, same branches, clean tree, untouched FETCH_HEAD.
        #expect(try git(["rev-parse", "HEAD"], in: tree) == head)
        #expect(try git(["branch", "-a"], in: tree) == branches)
        #expect(try git(["status", "--porcelain"], in: tree).isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fetched)) == fetchedBefore)
    }

    /// A worktree override wins over the inherited base; with neither, origin's default stands.
    @Test func remoteUpdatePrefersOverrideThenDefault() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let origin = hosted.scratch.dir.appendingPathComponent("origin.git")
        try git(["init", "-q", "--bare", "--initial-branch=main", origin.path], in: hosted.scratch.dir)
        try git(["remote", "add", "origin", origin.path], in: hosted.repo)
        try git(["push", "-q", "-u", "origin", "main"], in: hosted.repo)
        try git(["remote", "set-head", "origin", "main"], in: hosted.repo)
        try commit("# acme-web\nmore\n", to: "README.md", message: "main moves", in: hosted.repo)
        try git(["push", "-q", "origin", "main"], in: hosted.repo)

        func agentOn(_ branch: String, override: String?) async throws -> AgentID {
            let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: branch, from: "origin/main")
            try git(["fetch", "-q", "origin"], in: URL(fileURLWithPath: checkout))
            let pane = LeafPane(cwd: checkout)
            let tab = ShepherdCore.Tab(spaceID: hosted.space.id, order: 0, layout: .leaf(pane))
            let agent = Agent(name: branch, spaceID: hosted.space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true,
                              worktreeBranch: branch, worktreeBase: override, worktreePath: checkout)
            try await hosted.scratch.server.addAgent(agent, withTab: tab)
            return agent.id
        }
        func base(of id: AgentID) async throws -> String? {
            guard case .branchStatus(let read) = try await hosted.client.agentQuery(agentID: id, query: .branchStatus) else { return "?" }
            return read.base
        }
        let overrideID = try await agentOn("agent/override", override: "origin/main")
        #expect(try await base(of: overrideID) == "main")
        guard case .branchUpdate(let stopped) = try await hosted.client.agentQuery(agentID: overrideID, query: .branchUpdate(base: "main", rebase: true)) else {
            Issue.record("expected an update"); return
        }
        #expect(stopped == nil)
        let defaultID = try await agentOn("agent/default", override: nil)
        #expect(try await base(of: defaultID) == "main")
    }

    /// A device's branch sheet: the host reads how far the branch is behind its base, runs Update on
    /// the person's tap, and a conflict stops it until Abort puts the branch back.
    @Test func aClientReadsABranchUpdatesItAndAbortsAConflict() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let tree = URL(fileURLWithPath: checkout)
        try commit("fix\n", to: "fix.txt", message: "fix", in: tree)
        try commit("# acme-web\nmore\n", to: "README.md", message: "main moves", in: hosted.repo)
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        func status() async throws -> RemoteBranchStatus? {
            guard case .branchStatus(let read) = try await hosted.client.agentQuery(agentID: agentID, query: .branchStatus) else { return nil }
            return read
        }

        let before = try await status()
        #expect(before?.base == "main" && before?.behind == 1 && before?.additions == 1 && before?.conflict == nil)
        guard case .branchUpdate(let stopped) = try await hosted.client.agentQuery(agentID: agentID, query: .branchUpdate(base: "main", rebase: true)) else {
            Issue.record("expected an update"); return
        }
        #expect(stopped == nil)
        #expect(try await status()?.behind == 0)

        // Both sides change the same line: the rebase stops, and Abort leaves the branch as it was.
        try commit("# acme-web\nmain\n", to: "README.md", message: "main again", in: hosted.repo)
        try commit("# acme-web\nbranch\n", to: "README.md", message: "branch", in: tree)
        let head = try git(["rev-parse", "HEAD"], in: tree)
        guard case .branchUpdate(let conflict) = try await hosted.client.agentQuery(agentID: agentID, query: .branchUpdate(base: "main", rebase: true)) else {
            Issue.record("expected an update"); return
        }
        #expect(conflict == RemoteBranchConflict(rebase: true, files: ["README.md"]))
        #expect(try await status()?.conflict?.files == ["README.md"])
        _ = try await hosted.client.agentQuery(agentID: agentID, query: .branchAbort)
        #expect(try await status()?.conflict == nil)
        #expect(try git(["rev-parse", "HEAD"], in: tree) == head)
    }

    @Test func remoteUpdateRejectsCustomFetchBeforeWriting() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let tree = URL(fileURLWithPath: checkout)
        let id = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        let head = try git(["rev-parse", "HEAD"], in: tree)
        try git(["branch", "victim"], in: tree)
        try commit("changed\n", to: "README.md", message: "main moves", in: hosted.repo)
        try git(["remote", "add", "origin", hosted.repo.path], in: tree)
        try git(["config", "remote.origin.fetch", "+refs/heads/main:refs/heads/victim"], in: tree)
        let fetchHead = try git(["rev-parse", "--path-format=absolute", "--git-path", "FETCH_HEAD"], in: tree)
            .trimmingCharacters(in: .newlines)
        await #expect(throws: (any Error).self) {
            _ = try await hosted.client.agentQuery(agentID: id, query: .branchUpdate(base: "main", rebase: true))
        }
        #expect(!FileManager.default.fileExists(atPath: fetchHead))
        #expect(try git(["rev-parse", "victim"], in: tree) == head)
        #expect(try git(["rev-parse", "HEAD"], in: tree) == head)
    }

    @Test func remoteUpdateUsesOriginPrefixedRecordedBaseAndRefusesManualBase() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let origin = hosted.scratch.dir.appendingPathComponent("origin.git")
        try git(["init", "-q", "--bare", "--initial-branch=main", origin.path], in: hosted.scratch.dir)
        try git(["remote", "add", "origin", origin.path], in: hosted.repo)
        try git(["push", "-q", "-u", "origin", "main"], in: hosted.repo)
        try git(["remote", "set-head", "origin", "main"], in: hosted.repo)

        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-origin", from: "origin/main")
        let tree = URL(fileURLWithPath: checkout)
        try commit("fix\n", to: "fix.txt", message: "fix", in: tree)
        let pane = LeafPane(cwd: checkout)
        let tab = ShepherdCore.Tab(spaceID: hosted.space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "fix-origin", spaceID: hosted.space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true,
                          worktreeBranch: "agent/fix-origin", worktreeBase: "origin/main", worktreePath: checkout)
        try await hosted.scratch.server.addAgent(agent, withTab: tab)

        // Advance origin/main directly via primary checkout push.
        try commit("# acme-web\nupstream\n", to: "README.md", message: "upstream", in: hosted.repo)
        try git(["push", "-q", "origin", "main"], in: hosted.repo)
        let upstreamTip = try git(["rev-parse", "HEAD"], in: hosted.repo).trimmingCharacters(in: .whitespacesAndNewlines)

        // A manual/non-recorded base is refused.
        try git(["branch", "other"], in: tree)
        await #expect(throws: (any Error).self) {
            _ = try await hosted.client.agentQuery(agentID: agent.id, query: .branchUpdate(base: "other", rebase: true))
        }

        // The recorded `origin/main` base matches the short base name `"main"` from `.branchStatus`.
        guard case .branchStatus(let status) = try await hosted.client.agentQuery(agentID: agent.id, query: .branchStatus) else {
            Issue.record("expected branch status"); return
        }
        #expect(status.base == "main")
        guard case .branchUpdate(let conflict) = try await hosted.client.agentQuery(agentID: agent.id, query: .branchUpdate(base: "main", rebase: true)) else {
            Issue.record("expected branch update"); return
        }
        #expect(conflict == nil)
        #expect(try git(["rev-parse", "HEAD~1"], in: tree).trimmingCharacters(in: .whitespacesAndNewlines) == upstreamTip)
    }

    /// A device stops waiting long before the Mac's own Update would, so the host's limit for it is shorter.
    @Test func aDevicesUpdateStopsAtItsOwnShorterLimit() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        let tree = URL(fileURLWithPath: checkout)
        try commit("fix\n", to: "fix.txt", message: "fix", in: tree)
        try commit("# acme-web\nmore\n", to: "README.md", message: "main moves", in: hosted.repo)
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        // The rebase is already under way when its checkout hook runs, and the hook outlasts the limit.
        let hook = hosted.repo.appendingPathComponent(".git/hooks/post-checkout")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nsleep 30\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

        let server = hosted.scratch.server
        do {
            _ = try await BranchGit.$deviceUpdateTimeout.withValue(3) {
                try await server.branch(.branchUpdate(base: "main", rebase: true), agentID: agentID)
            }
            Issue.record("expected the device's limit to stop the rebase")
        } catch let failure as BranchGit.Failure {
            #expect(failure.timedOut)
        }
    }

    /// A commit, a worktree delete and a branch Update run inside the host, so it waits for them before it becomes the next
    /// build, and not for ever.
    @Test func anUpdateWaitsForAnOperationInACheckout() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let server = hosted.scratch.server
        // No such bundle: past the checks the answer is that the build isn't there, and nothing is ever replaced.
        let bundle = hosted.scratch.dir.appendingPathComponent("Next.app")
        let waiting = "finishing a commit or worktree change"

        hosted.queries.busy.insert(hosted.repo.path)
        try await eventually("the update to wait") { @Sendable in await server.becomeBuild(at: bundle) == waiting }
        #expect(hosted.queries.handoffBlocker(now: ContinuousClock.now + WorktreeQueries.handoffPatience) == nil)
        hosted.queries.busy.remove(hosted.repo.path)
        #expect(hosted.queries.handoffBlocker() == nil)

        let checkout = try GitWorktree.add(repo: hosted.repo.path, branch: "agent/fix-login")
        try commit("# acme-web\nmore\n", to: "README.md", message: "main moves", in: hosted.repo)
        let agentID = try await addAgent("fix-login", cwd: checkout, in: hosted, branch: "agent/fix-login")
        let gate = hosted.scratch.dir.appendingPathComponent("hook-gate")
        let hook = hosted.repo.appendingPathComponent(".git/hooks/post-checkout")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nwhile [ ! -f '\(gate.path)' ]; do sleep 0.1; done\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        defer { FileManager.default.createFile(atPath: gate.path, contents: nil) }

        let update = Task { try await server.branch(.branchUpdate(base: "main", rebase: true), agentID: agentID) }
        try await eventually("the update to wait for the branch Update") { @Sendable in await server.becomeBuild(at: bundle) == waiting }
        FileManager.default.createFile(atPath: gate.path, contents: nil)
        _ = try await update.value
        #expect(hosted.queries.handoffBlocker() == nil)
    }

    @Test func aClientCommitsAThreadsChangeThroughTheHost() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        try "changed\n".write(to: hosted.repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "new\n".write(to: hosted.repo.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let agentID = try await addAgent("docs", cwd: hosted.repo.path, in: hosted)

        guard case .commitInfo(let info) = try await hosted.client.agentQuery(agentID: agentID, query: .commitInfo) else {
            Issue.record("expected commit info"); return
        }
        #expect(info.files.map(\.path) == ["README.md", "notes.txt"])
        guard case .commitMessage(let title, _, let drafted) = try await hosted.client.agentQuery(agentID: agentID, query: .commitMessage(paths: ["notes.txt"])) else {
            Issue.record("expected a message"); return
        }
        #expect(title == "Add notes.txt" && !drafted, "with drafting off the host writes it from the file list")

        let id = UUID()
        let options = RemoteCommitOptions(head: info.head, files: info.files.filter { $0.path == "README.md" }, title: "Update the readme",
                                          body: "", push: .none)
        _ = try await hosted.client.agentQuery(agentID: agentID, query: .commit(operationID: id, options: options))
        let operation = try await finished(id, agentID: agentID, in: hosted)

        #expect(operation.error == nil)
        #expect(try git(["log", "-1", "--format=%s"], in: hosted.repo).hasPrefix("Update the readme"))
        #expect(try git(["status", "--porcelain"], in: hosted.repo) == "?? notes.txt\n")
    }

    /// The header's branch chip follows a commit from review and a review's load at once: the
    /// host reads the thread's checkout again (`onThreadFocused`, what `watchCheckouts` reads on).
    @Test func aCommitOrAReviewLoadReadsTheCheckoutAgain() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        try "changed\n".write(to: hosted.repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let agentID = try await addAgent("docs", cwd: hosted.repo.path, in: hosted)
        let reads = Locked<[AgentID]>([])
        hosted.scratch.server.onThreadFocused = { id in reads.withValue { $0.append(id) } }

        _ = try await hosted.client.agentQuery(agentID: agentID, query: .changesList(scope: .uncommitted, options: ChangesOptions()))
        try await eventuallyOnMain("the review's load to read the checkout") { reads.current == [agentID] }

        guard case .commitInfo(let info) = try await hosted.client.agentQuery(agentID: agentID, query: .commitInfo) else {
            Issue.record("expected commit info"); return
        }
        let id = UUID()
        _ = try await hosted.client.agentQuery(agentID: agentID, query: .commit(operationID: id, options: RemoteCommitOptions(
            head: info.head, files: info.files, title: "Update the readme", body: "", push: .none)))
        #expect(try await finished(id, agentID: agentID, in: hosted).error == nil)
        try await eventuallyOnMain("the commit to read the checkout") { reads.current == [agentID, agentID] }
    }

    @Test func aClientReadsAThreadsSubagentsTranscriptAndWorkingTree() async throws {
        let hosted = try await host()
        defer { hosted.stop() }
        let agentID = try await addAgent("docs", cwd: hosted.repo.path, in: hosted, piSessionID: "sess-docs")
        try "changed\n".write(to: hosted.repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let sessions = PiSessionFile.projectDirectory(forCwd: hosted.repo.path, sessionsRoot: hosted.scratch.server.pi.sessionsRoot)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try (#"{"type":"message","message":{"role":"user","content":"Tidy the marmalade docs"}}"# + "\n")
            .write(to: sessions.appendingPathComponent("2026_sess-docs.jsonl"), atomically: true, encoding: .utf8)
        let rows = [ChildRun(runID: "run-1", label: "worker: restyle", state: "running")]
        // Seen once the host has taken the rows: its own handler runs first.
        let published = Locked(false)
        let hostHandler = hosted.scratch.server.onAgentChildren
        hosted.scratch.server.onAgentChildren = { hostHandler?($0, $1); published.withValue { $0 = true } }
        let pi = try ExtensionClient(path: hosted.scratch.socketPath)
        try pi.send(.setAgentChildren(agentID: agentID, children: rows))
        try await eventuallyOnMain("the host to take the published subagents") { published.withValue { $0 } }
        let client = hosted.client
        guard case .children(let children) = try await client.agentQuery(agentID: agentID, query: .children) else {
            Issue.record("expected subagents"); return
        }
        #expect(children == rows)

        guard case .search(let snippet) = try await client.agentQuery(agentID: agentID, query: .search(query: "marmalade")) else {
            Issue.record("expected a search answer"); return
        }
        #expect(snippet?.contains("marmalade") == true)
        guard case .review(let data, let reference) = try await client.agentQuery(agentID: agentID, query: .review(pullRequest: false)) else {
            Issue.record("expected a review"); return
        }
        #expect(reference == nil)
        #expect(try JSONDecoder().decode([DiffFile].self, from: data).map(\.displayPath) == ["README.md"])
    }
}
