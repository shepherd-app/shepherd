import Foundation
import ShepherdCore

/// What a client asks about Orchestrators (`RemoteRequest.orchestrators`). Reading and writing to one is its thread's.
public enum OrchestratorRequest: Codable, Hashable, Sendable {
    case start(OrchestratorStart)
    /// Stops the Orchestrator and everything it dispatched; nothing more starts until the person writes to it or resumes it.
    case stop(AgentID)
    case resume(AgentID)
}

/// Sent only over this Mac's authenticated local socket. Never inferred from a mobile hello.
public struct AssignmentGrant: Codable, Hashable, Sendable {
    public let device: UUID
    public let lead: AgentID
    public let allowed: Bool

    public init(device: UUID, lead: AgentID, allowed: Bool) {
        self.device = device
        self.lead = lead
        self.allowed = allowed
    }
}

/// A compare-and-set against the current sender receipt. Never accepts a task, path or caller identity.
public struct AssignmentControl: Codable, Hashable, Sendable {
    public enum Action: Codable, Hashable, Sendable {
        case cancel
        case retarget(UUID)
        case send
    }

    public var lead: AgentID
    public var work: Int
    public var attempt: UUID
    public var dispatch: UUID
    public var action: Action

    public init(lead: AgentID, work: Int, attempt: UUID, dispatch: UUID, action: Action) {
        self.lead = lead
        self.work = work
        self.attempt = attempt
        self.dispatch = dispatch
        self.action = action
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
