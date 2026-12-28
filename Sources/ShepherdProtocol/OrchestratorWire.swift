import Foundation
import ShepherdCore

/// What a client asks about Orchestrators (`RemoteRequest.orchestrators`). Reading and writing to one is its thread's.
public enum OrchestratorRequest: Codable, Hashable, Sendable {
    case start(OrchestratorStart)
    /// Stops the Orchestrator and everything it dispatched; nothing more starts until the person writes to it or resumes it.
    case stop(AgentID)
    case resume(AgentID)
    /// Drops the Orchestrator's settled history: merged, done and stopped rows no open work references
    /// (`OrchestratorLead.clearPastWork`). Needs `Capability.orchestratorClearPastWork`, so an older host never decodes it.
    case clearPastWork(AgentID)

    /// Whether the host must list `Capability.orchestratorClearPastWork` before this is sent to it.
    public var requiresClearPastWork: Bool {
        if case .clearPastWork = self { return true }
        return false
    }
}

public struct OrchestratorStart: Codable, Hashable, Sendable {
    /// Where its work goes unless it says otherwise.
    public var spaceID: SpaceID
    public var prompt: String?
    public var images: [NativeImage]
    public var model: String?
    public var thinking: ThinkingLevel?
    /// The new thread's id, chosen by the client.
    public var agentID: AgentID?

    public init(spaceID: SpaceID, prompt: String?, images: [NativeImage] = [], model: String? = nil, thinking: ThinkingLevel? = nil, agentID: AgentID? = nil) {
        self.spaceID = spaceID
        self.prompt = prompt
        self.images = images
        self.model = model
        self.thinking = thinking
        self.agentID = agentID
    }
}
