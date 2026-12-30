import Foundation
import ShepherdCore
import ShepherdProtocol

/// Record-level binding for a checkout the host keeps in place: ownership was proven but its contents
/// blocked disposal, so only the settled thread retires. Never authorizes touching the checkout.
struct RetainedCheckout: Sendable, Equatable {
    var repo: String
    var path: String
    var branch: String
    var workerIdentity: String?
}

/// The exact thread and checkout accepted by the desk or the PR observer.
struct AutomaticRetirement: Sendable {
    var owner: AgentID?
    var work: OrchestratorWork?
    let agent: Agent
    var checkout: GitWorktree.AutomaticClose?
    var retained: RetainedCheckout?

    func matches(_ current: Agent, state: ShepherdState) -> Bool {
        guard current.id == agent.id, current.spaceID == agent.spaceID, current.tabID == agent.tabID,
              current.paneID == agent.paneID, current.effectivePiSessionID == agent.effectivePiSessionID,
              current.lastActiveAt == agent.lastActiveAt, current.worktreePath == agent.worktreePath,
              current.worktreeBranch == agent.worktreeBranch, current.worktreeOriginalBranch == agent.worktreeOriginalBranch,
              current.status != .working, current.status != .blocked, current.waitingOn == nil,
              current.keptQuestion == nil, current.goalWaitingOn == nil, current.harnessStopped != true,
              current.goalState == nil || current.goalState == NativeGoalState.met.rawValue || current.goalState == NativeGoalState.ready.rawValue,
              current.movedTo == nil, current.sideChatOf == nil,
              // Never recursively delete side chats on an automatic path. Keeping any
              // direct child also protects its entire subtree, including offline queues.
              !state.agents.contains(where: { $0.sideChatOf == current.id }),
              !state.tabs.contains(where: { $0.inspectorFor == current.id }),
              let tab = state.tabs.first(where: { $0.id == current.tabID }),
              tab.layout.leaves.count == 1, tab.layout.firstLeaf.id == current.paneID else { return false }
        if let checkout {
            guard state.spaces.first(where: { $0.id == current.spaceID })?.path == checkout.repo,
                  current.worktreeBranch == checkout.branch,
                  (current.worktreeOriginalBranch ?? checkout.branch) == checkout.branch,
                  current.worktreePath.map({ $0 == checkout.path }) ?? true else { return false }
        } else if let retained {
            guard retained.workerIdentity != nil,
                  state.spaces.first(where: { $0.id == current.spaceID })?.path == retained.repo,
                  current.worktreeBranch == retained.branch,
                  (current.worktreeOriginalBranch ?? retained.branch) == retained.branch,
                  current.worktreePath == retained.path,
                  current.workerCheckoutIdentity == retained.workerIdentity else { return false }
        } else if current.worktreeBranch != nil || current.worktreePath != nil { return false }
        if let owner, let work {
            guard let lead = state.agents.first(where: { $0.id == owner })?.orchestrator else { return false }
            guard work.reportReceipt != nil, let reported = work.reportedAt,
                  current.completedAt.map({ Date(timeIntervalSince1970: $0 / 1000) <= reported }) ?? true else { return false }
            return lead.work(of: current.id) == work && lead.retirableThreads.contains(current.id)
                && current.startedBy?.agentID == owner && current.startedBy?.orchestratorWork == work.id
                && current.orchestrator == nil && current.lastFailure == nil && current.startPhase == nil
                && current.completedAt == agent.completedAt && current.spaceID == work.spaceID
                && current.worktreeOriginalBranch == nil && work.branch == (checkout?.branch ?? retained?.branch)
                && current.workerCheckoutIdentity == (checkout?.workerIdentity ?? retained?.workerIdentity)
                && !state.agents.contains { $0.startedBy?.agentID == current.id }
        }
        // A PR observer must not bypass an Orchestrator's assignment checks.
        return checkout?.policy == .mergedPullRequest && !state.agents.contains { $0.orchestrator?.work(of: current.id) != nil }
    }
}

extension RPCThreadState {
    var canRetireAutomatically: Bool {
        canRecoverCheckpoint() && canCheckpointForHostUpdate && canMoveSpace && !piBusy
            && !paused && !stopRequested && goal?.state != .paused
            && !inputOutcomeUnknown && !recoveryHeld && !recoveryWritePending
            && recoveryDispatchID == nil && !childResultPending && !handOffBegan
    }
}

extension SessionServer {
    /// Separate from confirmed deletion: no force, no replacement fingerprint. With a validated checkout the
    /// checkout is disposed too; with only a retained binding the settled thread retires while its checkout
    /// and branch stay untouched.
    @MainActor
    @discardableResult
    func retireAutomatically(_ retirement: AutomaticRetirement,
                             authorized: @MainActor () -> Bool = { true }) async throws -> String? {
        let agent = retirement.agent
        let path = retirement.checkout.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardized.path }
        let queries = storageQueries
        if let path {
            try queries?.verifyCheckoutAvailable(path)
            queries?.busy.insert(path)
        }
        defer { if let path { queries?.busy.remove(path) } }
        let revision = try await checkAutomaticRetirement(retirement)
        guard authorized() else { throw OrchestratorRefusal("Automatic close no longer authorized.") }
        let checked = state
        if let path { try verifyWorktreeUnused(path, except: agent.id) }
        guard let current = checked.agents.first(where: { $0.id == agent.id }),
              retirement.matches(current, state: checked) else { throw OrchestratorRefusal("The assignment changed. Thread kept.") }
        let sessions = checked.tabs.filter { $0.id == agent.tabID }.flatMap { $0.layout.leaves.compactMap(\.sessionID) }
        try await deleteAgent(agent.id, retirement: retirement, revision: revision, checkedTabs: checked.tabs)
        guard let checkout = retirement.checkout else { return nil }
        let deadline = ContinuousClock.now + .seconds(10)
        for session in sessions {
            while await sessionInfo(sessionID: session)?.isAlive == true {
                guard ContinuousClock.now < deadline else { throw GitWorktree.Failure(message: "Agent processes have not stopped. Checkout was kept.") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        return try await Task.detached { [self] in
            try await checkout.remove(trash: changes.trash) {
                try await self.verifyNoCheckoutSessions(checkout.path)
                // The owner is retired. Even a new occupant reusing its ID must count.
                try self.verifyWorktreeUnused(checkout.path, except: AgentID())
            }
        }.value
    }

    /// Deletes a worktree agent and removes its checkout and local branch. The checkout is checked
    /// as the agent's before anything is retired; after the agent is retired (`retire`, else
    /// `deleteAgent`), its processes must stop within `processTimeout` and `checkUnused` must pass,
    /// or the checkout is kept. Nothing happens for an agent that isn't on a worktree.
    /// Returns the branch `GitWorktree.remove` kept, if it kept one.
    @MainActor
    @discardableResult
    public func deleteAgentRemovingWorktree(_ id: AgentID, checkUnused: () throws -> Void = {},
                                            retire: (() async throws -> Void)? = nil,
                                            processTimeout: Duration = .seconds(10)) async throws -> String? {
        let state = self.state
        guard let agent = state.agents.first(where: { $0.id == id }),
              let branch = agent.worktreeOriginalBranch ?? agent.worktreeBranch,
              let repo = state.spaces.first(where: { $0.id == agent.spaceID })?.path else { return nil }
        let path = agent.worktreePath ?? GitWorktree.destination(repo: repo, branch: branch)
        let sessionIDs = state.tabs.filter { $0.id == agent.tabID }.flatMap { $0.layout.leaves.compactMap(\.sessionID) }
        let (checkoutBranch, fingerprint) = try await Task.detached {
            let identity = try GitWorktree.identity(at: path)
            try GitWorktree.verifyIdentity(worktree: path, repo: repo, branch: identity.branch)
            return (identity.branch, try GitWorktree.deletionFingerprint(worktree: path))
        }.value
        if let retire { try await retire() } else { try await deleteAgent(id) }
        let deadline = ContinuousClock.now + processTimeout
        for sessionID in sessionIDs {
            while await sessionInfo(sessionID: sessionID)?.isAlive == true {
                guard ContinuousClock.now < deadline else { throw GitWorktree.Failure(message: "Agent processes have not stopped. Checkout was kept.") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try checkUnused()
        return try await Task.detached {
            try GitWorktree.remove(repo: repo, branch: branch, worktree: path, fingerprint: fingerprint, checkoutBranch: checkoutBranch)
        }.value
    }
}
