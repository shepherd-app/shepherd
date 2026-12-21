import Foundation
import ShepherdCore
import ShepherdProtocol

/// The Project preference a native thread picker changes. A later settings save or task activation wins.
struct ProjectModelPick: Sendable {
    var projectID: ProjectID
    var epoch: UInt64
    var agentID: AgentID
    var operation: UUID?
    var previous: String?
    var model: String
}

extension SessionServer {
    /// Models a Project can launch on this owner, with harness-qualified IDs as stored in its settings.
    /// May ask a harness for its catalog; call off the main actor and the server queue.
    public func projectModelListing() -> ModelListing { offeredModels().forNewThreads }

    /// Server queue. A worker pick belongs to this task, never to all of the Project's other workers.
    func projectModelPick(_ agentID: AgentID, model: String) -> ProjectModelPick? {
        guard projectsEnabled else { return nil }
        for project in store.state.projects {
            let operation: UUID?, previous: String?
            if project.coordinatorAgentID == agentID {
                operation = nil
                previous = project.settings.conversationModel
            } else if let task = project.tasks.first(where: { $0.workerAgentID == agentID && $0.destination == .local && $0.phase != .resolved }) {
                operation = task.operationID
                previous = task.model
            } else { continue }
            guard model != previous else { return nil }
            return .init(projectID: project.id, epoch: logicalProjectEpoch, agentID: agentID, operation: operation, previous: previous, model: model)
        }
        return nil
    }

    func saveProjectModelPick(_ pick: ProjectModelPick) async throws {
        _ = try await updateRuntimeProject(pick.projectID, expectedEpoch: pick.epoch) { project in
            if let operation = pick.operation {
                guard let i = project.tasks.firstIndex(where: { $0.operationID == operation && $0.workerAgentID == pick.agentID }),
                      project.tasks[i].phase != .resolved, project.tasks[i].model == pick.previous else { return }
                project.tasks[i].model = pick.model
                project.tasks[i].revision += 1
            } else if project.coordinatorAgentID == pick.agentID, project.settings.conversationModel == pick.previous {
                project.settings.conversationModel = pick.model
            }
        }
    }

    /// A Project's helper controller, not the visible child rows, proves the activation has drained.
    func projectAllowsHandOff(_ id: AgentID) -> Bool {
        guard let scope = currentProjectChildScope[id] else { return true }
        return !projectChildAdmitted.contains(scope) || projectChildDrained.contains(scope) || projectChildStopped.contains(scope)
    }

    /// The old process stopped at a boundary without live helpers. Rebind only its still-authorized
    /// activation before the replacement can run a tool; never resume work a Project paused in the gap.
    func admitProjectHandOff(_ id: AgentID, thread: RPCThreadState) -> Bool {
        guard let operation = projectPromptInFlight[id], let project = store.state.projects.first(where: {
            $0.coordinatorAgentID == id || $0.tasks.contains { $0.workerAgentID == id && $0.operationID == operation }
        }) else { return true }
        guard projectsEnabled, !project.paused, projectRunStarts[project.id] != nil else { return false }
        guard let old = currentProjectChildScope[id] else { return true }
        guard old.key.operationID == operation, old.sessionID == thread.piSessionID,
              !projectChildClosed.contains(old), !projectChildTakenOver.contains(old), !projectChildStopped.contains(old),
              let task = project.tasks.first(where: { $0.operationID == operation && $0.phase.occupiesSlot }),
              let next = projectChildScope(project, task: task, thread: thread), old.key == next.key, old.epoch == next.epoch else { return false }
        currentProjectChildScope[id] = next
        pruneProjectChildScopes()
        return true
    }

    /// The conversation picker saves Project settings. A live turn moves at its next boundary; a cold or paused
    /// coordinator waits for normal Project admission. Dispatch rechecks the saved preference on every delivery.
    func applyProjectConversationModel(_ project: Project) {
        guard !project.paused, projectRunStarts[project.id] != nil, let model = project.settings.conversationModel,
              let id = project.coordinatorAgentID, let agent = store.state.agents.first(where: { $0.id == id && $0.coordinatorFor == project.id }),
              let thread = rpcThread(forAgent: id), thread.running, let session = thread.piSessionID else { return }
        let pick = AgentEngine.parse(model)
        let change = NativeThreadRequest.setModel(expectedSessionID: session, generation: thread.generation,
            operationID: UUID(), model: pick.engine.rawValue + ":" + pick.model)
        _ = routeHarnessChange(change, agent: agent, projectReplay: true) { result in
            if case .failure(_, let message) = result { thread.recordHostNotice(message) }
        }
    }
}
