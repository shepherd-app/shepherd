import Foundation
import ShepherdCore
import ShepherdSessions
import ShepherdProtocol
import ShepherdRemote

/// Executor-only ordinary worker creation. No owner placement, hidden Space or caller path.
@MainActor
final class ProjectExecutionController {
    private let hosting: RuntimeHosting
    init(hosting: RuntimeHosting) { self.hosting = hosting }

    func launch(_ assignment: ProjectExecutionAssignment) async throws -> AgentID {
        let server = hosting.server
        guard hosting.settings.projectsEnabled else { throw LogicalProjectsError("unsupported", "Enable Projects in Settings > Experiments.") }
        // A follow-up restores a particular conversation, not a fresh model pick.
        let listing: ModelListing? = if assignment.model != nil,
            server.state.projectExecutions.first(where: { $0.key == assignment.key })?.previousOperationID == nil {
            await Task.detached { server.projectModelListing() }.value
        } else { nil }
        let state = server.state
        guard hosting.settings.projectsEnabled, let receipt = state.projectExecutions.first(where: { $0.key == assignment.key }),
              receipt.assignment == assignment, receipt.phase == .reserved,
              let space = state.spaces.first(where: { $0.id == assignment.executorSpaceID && !$0.hidden && !$0.holdsDesigns && !$0.holdsProjects }) else {
            throw AgentStartFailure(message: "Execution reservation or visible Space is no longer available.")
        }
        if receipt.previousOperationID == nil, let model = assignment.model, listing?.models.contains(model) != true {
            throw AgentStartFailure(message: "Selected model is unavailable on this executor.")
        }
        if let operation = receipt.previousOperationID {
            guard let previous = state.projectExecutions.first(where: {
                $0.key.operationID == operation && $0.key.ownerID == receipt.key.ownerID && $0.key.projectID == receipt.key.projectID
            }), let entry = previous.matchedUserEntryID,
            let agent = state.agents.first(where: { $0.id == assignment.reservedWorkerID }),
            agent.spaceID == space.id, agent.effectivePiSessionID == previous.sessionID,
            let tab = state.tabs.first(where: { $0.id == agent.tabID }),
            let pane = tab.layout.leaves.first(where: { $0.id == agent.paneID }),
            SessionServer.projectWorkerFolder(pane.cwd, worktree: agent.worktreePath, space: space.path) else {
                throw AgentStartFailure(message: "The original worker or conversation identity is no longer available.")
            }
            if let session = pane.sessionID, await server.sessionInfo(sessionID: session)?.isAlive == true {
                return agent.id // A manual idle restoration won the race; the receiver revalidates it.
            }
            try await hosting.restartAgent(agent, tab, pane, entry)
            return agent.id
        }
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path,
                                    reservedAgentID: assignment.reservedWorkerID,
                                    model: assignment.model,
                                    thinking: assignment.thinking.flatMap(ThinkingLevel.init(rawValue:)) ?? hosting.settings.agentDefaults.thinking,
                                    initialPrompt: nil,
                                    initialName: assignment.title)
        return try await Self.startWorker(hosting, config, space: space, title: assignment.title, operationID: assignment.key.operationID)
    }

    /// Starts a Project task's new worker: a task placed here, or one this owner runs itself (`ProjectCoordinatorController.launch`).
    /// It gets its own worktree from the Space's base, never the checkout someone may be working in on this Mac, nor one another
    /// task writes. It stays with the worker thread, for its follow-ups, like any worktree thread's. A folder outside git runs as is.
    /// A Space that is a folder of a larger repository starts its worker in that folder of the worktree, as `agent_spawn` does.
    static func startWorker(_ hosting: RuntimeHosting, _ config: NewAgentConfig, space: Space, title: String,
                            operationID: UUID) async throws -> AgentID {
        var config = config
        let worktree = try await makeWorktree(space: space, title: title, operationID: operationID,
                                              fetchFirst: hosting.settings.worktreeFetchBeforeCreate)
        if let worktree {
            config.workingDirectory = worktree.folder
            config.worktreeBranch = worktree.branch
            config.worktreeBase = worktree.base
            config.worktreePath = worktree.path
        }
        do { return try await hosting.startAgent(config) } catch {
            // Nothing ran there yet.
            if let worktree {
                let repo = space.path
                _ = await Task.detached { try? GitWorktree.remove(repo: repo, branch: worktree.branch, worktree: worktree.path) }.value
            }
            throw error
        }
    }

    /// A new `project/<title>-<operation>` worktree of `space`'s repository from its base, as an automation run's: the Space's
    /// `worktreeBase`, else origin's default branch, fetched first when Settings ▸ Worktrees says so. Nil for a folder outside git.
    /// `folder` is the Space's folder in it: its top, unless the Space is a folder of the repository that the base has too.
    nonisolated static func makeWorktree(space: Space, title: String, operationID: UUID, fetchFirst: Bool) async throws
        -> (path: String, branch: String, base: String, folder: String)? {
        let repo = (space.path as NSString).expandingTildeInPath, projectBase = space.worktreeBase
        let slug = String(SkillsText.slug(title).prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let branch = "project/\(slug.isEmpty ? "task" : slug)-\(operationID.uuidString.lowercased().prefix(6))"
        return try await Task.detached { () -> (path: String, branch: String, base: String, folder: String)? in
            guard (try? GitWorktree.primaryCheckout(at: repo)) != nil else { return nil }
            let resolution = GitWorktree.resolveBase(repo: repo, mode: .fresh, fetchFirst: fetchFirst, projectBase: projectBase)
            let path = try GitWorktree.add(repo: repo, branch: branch, from: resolution.startPoint)
            // The base may not have the folder yet; the thread then starts at the top, as `agent_spawn`'s does.
            let folder = GitWorktree.folderInCheckout(repo).map { URL(fileURLWithPath: path).appendingPathComponent($0).path }
            return (path, branch, resolution.display, folder.flatMap { SessionServer.folderExists($0) ? $0 : nil } ?? path)
        }.value
    }

    /// Serves executions placed on this executor (`onProjectExecutionLaunch`).
    func install() {
        hosting.server.onProjectExecutionLaunch = { [weak self] request, completion in
            Task { @MainActor in
                guard let self else { completion(.failure(AgentStartFailure(message: "Executor closed"))); return }
                do { completion(.success(try await self.launch(request))) }
                catch { completion(.failure(error)) }
            }
        }
    }
}
