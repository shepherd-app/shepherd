import Foundation
import ShepherdCore

/// Snapshot the exact settled attempt before starting either asynchronous checkout check.
struct OrchestratorRetirement: Sendable {
    let owner: AgentID
    let work: OrchestratorWork
    let agent: Agent
    var checkout: GitWorktree.AutomaticClose?

    func matches(_ current: Agent, lead: OrchestratorLead?) -> Bool {
        current.id == agent.id && current.spaceID == agent.spaceID && current.tabID == agent.tabID && current.paneID == agent.paneID
            && current.worktreePath == checkout?.path && current.worktreePath == agent.worktreePath && current.worktreeBranch == agent.worktreeBranch
            && current.worktreeOriginalBranch == agent.worktreeOriginalBranch
            && current.status != .working && current.status != .blocked && current.waitingOn == nil
            && current.keptQuestion == nil && lead?.work(of: current.id) == work
            && lead?.finishedThreads.contains(current.id) == true
    }
}

extension SessionServer {
    /// Separate from confirmed deletion: no force, no replacement fingerprint.
    @MainActor
    func retireOrchestratorThread(_ retirement: OrchestratorRetirement) async throws {
        let agent = retirement.agent
        let sessions = state.tabs.filter { $0.id == agent.tabID }.flatMap { $0.layout.leaves.compactMap(\.sessionID) }
        try await deleteAgent(agent.id, retirement: retirement)
        guard let checkout = retirement.checkout else { return }
        let deadline = ContinuousClock.now + .seconds(10)
        for session in sessions {
            while await sessionInfo(sessionID: session)?.isAlive == true {
                guard ContinuousClock.now < deadline else { throw GitWorktree.Failure(message: "Agent processes have not stopped. Checkout was kept.") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await Task.detached { try checkout.remove() }.value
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
