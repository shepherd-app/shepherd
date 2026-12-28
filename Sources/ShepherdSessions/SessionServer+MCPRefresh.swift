import Foundation
import ShepherdCore
import ShepherdProtocol

enum MCPRefreshAssignmentIdentity: Codable, Hashable, Sendable {
    case task(projectID: ProjectID, taskID: ProjectTaskID, operationID: UUID, workerAgentID: AgentID,
              spaceID: SpaceID, host: ProjectHostReference?)
    case execution(key: ProjectExecutionKey, taskID: ProjectTaskID, workerAgentID: AgentID, spaceID: SpaceID)
}

/// The durable assignment the requester owned when MCP setup started. Task phase and revision are deliberately absent:
/// finishing a turn keeps the assignment, while a follow-up or replacement task changes its operation/task identity.
enum MCPRefreshAssignmentFence: Codable, Hashable, Sendable {
    case ordinary
    case projectWorker(Set<MCPRefreshAssignmentIdentity>)
    case untrackedProjectWorker

    var canRefresh: Bool {
        switch self {
        case .ordinary: true
        case .projectWorker(let assignments): !assignments.isEmpty
        case .untrackedProjectWorker: false
        }
    }
}

struct PendingMCPRefresh: Codable, Hashable, Sendable {
    var sessionID: SessionID
    var assignment: MCPRefreshAssignmentFence
}

func mcpSetupOutcomeAfterSavedConfig(refreshAccepted: Bool?, cancelled: Bool,
                                     assignmentCurrent: Bool) -> MCPSetupOutcome? {
    guard refreshAccepted != nil || cancelled else { return nil }
    guard !cancelled else { return .saved }
    return refreshAccepted == true && assignmentCurrent ? .refreshPending : .saved
}

extension SessionServer {
    /// Returns only after the server queue accepts or rejects this exact live session and Project assignment.
    /// Acceptance does not mean the new server is ready.
    @MainActor
    public func requestMCPRefresh(for agentID: AgentID) async -> Bool {
        guard let context = mcpRefreshContext(for: agentID, in: state), context.assignment.canRefresh else {
            return false
        }
        return await requestMCPRefresh(for: agentID, sessionID: context.sessionID, assignment: context.assignment)
    }

    /// Setup uses the assignment captured when the proposal was made, not whichever task later occupies the same Agent.
    @MainActor
    func requestMCPRefresh(for agentID: AgentID, sessionID: SessionID, assignment: MCPRefreshAssignmentFence,
                           acceptingIf: @escaping @Sendable () -> Bool = { true }) async -> Bool {
        guard assignment.canRefresh,
              let context = mcpRefreshContext(for: agentID, in: state),
              context.sessionID == sessionID, context.assignment == assignment else { return false }

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { continuation.resume(returning: false); return }
                let accept: @Sendable () -> Void = { [weak self] in
                    guard let self else { continuation.resume(returning: false); return }
                    self.queue.async {
                        guard acceptingIf() else { continuation.resume(returning: false); return }
                        let accepted = self.acceptMCPRefresh(agentID, sessionID: sessionID, assignment: assignment)
                        continuation.resume(returning: accepted)
                    }
                }
                if let gate = self.mcpRefreshAcceptanceGate {
                    gate(agentID, accept)
                } else {
                    guard acceptingIf() else { continuation.resume(returning: false); return }
                    let accepted = self.acceptMCPRefresh(agentID, sessionID: sessionID, assignment: assignment)
                    continuation.resume(returning: accepted)
                }
            }
        }
    }

    func mcpRefreshContext(for agentID: AgentID, in state: ShepherdState) -> (sessionID: SessionID, assignment: MCPRefreshAssignmentFence)? {
        guard let agent = state.agents.first(where: { $0.id == agentID }),
              let engine = agent.engine, engine != .pi,
              agent.sideChatOf == nil, agent.coordinatorFor == nil, agent.designID == nil,
              agent.automationOrigin == nil, !state.isProjectCoordinator(agentID),
              let paneID = agent.paneID,
              let sessionID = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID)?.sessionID else { return nil }
        return (sessionID, mcpRefreshAssignment(for: agentID, in: state))
    }

    func mcpRefreshAssignment(for agentID: AgentID, in state: ShepherdState) -> MCPRefreshAssignmentFence {
        guard state.isProjectWorker(agentID) else { return .ordinary }
        var assignments = Set<MCPRefreshAssignmentIdentity>()
        for project in state.projects {
            for task in project.tasks where task.workerAgentID == agentID && task.phase != .resolved {
                assignments.insert(.task(projectID: project.id, taskID: task.id, operationID: task.operationID,
                                         workerAgentID: task.workerAgentID, spaceID: task.spaceID, host: task.host))
            }
        }
        for project in state.projectSummaries ?? [] {
            for task in project.tasks where task.workerAgentID == agentID && task.phase != .resolved {
                assignments.insert(.task(projectID: project.id, taskID: task.id, operationID: task.operationID,
                                         workerAgentID: task.workerAgentID, spaceID: task.spaceID, host: task.host))
            }
        }
        for receipt in state.projectExecutions where receipt.phase.active {
            guard let assignment = receipt.assignment, assignment.reservedWorkerID == agentID else { continue }
            assignments.insert(.execution(key: receipt.key, taskID: assignment.taskID, workerAgentID: assignment.reservedWorkerID,
                                          spaceID: assignment.executorSpaceID))
        }
        return assignments.isEmpty ? .untrackedProjectWorker : .projectWorker(assignments)
    }

    func mcpRefreshAssignmentIsCurrent(_ agentID: AgentID, expected: MCPRefreshAssignmentFence, in state: ShepherdState) -> Bool {
        expected.canRefresh && mcpRefreshAssignment(for: agentID, in: state) == expected
    }
}
