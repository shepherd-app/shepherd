import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// Called after an MCP settings save has been trusted and the caller, session, and owner have been revalidated.
    /// `true` means the refresh was accepted for this live session; it does not mean the new server is ready.
    @MainActor
    public func requestMCPRefresh(for agentID: AgentID) -> Bool {
        guard let agent = state.agents.first(where: { $0.id == agentID }),
              let engine = agent.engine, engine != .pi,
              agent.sideChatOf == nil, agent.coordinatorFor == nil, agent.designID == nil,
              agent.automationOrigin == nil,
              !state.isProjectCoordinator(agentID), !state.isProjectWorker(agentID),
              let paneID = agent.paneID,
              let sessionID = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID)?.sessionID else {
            return false
        }

        queue.async { [weak self] in
            self?.acceptMCPRefresh(agentID, sessionID: sessionID)
        }
        return true
    }
}
