import Foundation
import ShepherdCore

/// What a client asks about Orchestrators (`RemoteRequest.orchestrators`). Reading and writing to one is its thread's.
public enum OrchestratorRequest: Codable, Hashable, Sendable {
    case start(OrchestratorStart)
    case worker(WorkerRequest)
    /// Stops the Orchestrator and everything it dispatched; nothing more starts until the person writes to it or resumes it.
    case stop(AgentID)
    case resume(AgentID)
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

/// Both ends match this receipt against their own ledger. No host, path or arbitrary native command.
public struct WorkerRequest: Codable, Hashable, Sendable {
    public enum Action: Codable, Hashable, Sendable {
        case inspect
        /// Zero-based choice. No raw input, permission or native dialog ID.
        case answer(address: WorkerConsultation.Address, option: Int)
    }
    public let lead: AgentID
    public let work: Int
    public let dispatchID: UUID
    public let worker: AgentID
    public let action: Action

    public init(lead: AgentID, work: Int, dispatchID: UUID, worker: AgentID, action: Action = .inspect) {
        self.lead = lead
        self.work = work
        self.dispatchID = dispatchID
        self.worker = worker
        self.action = action
    }

    public var fits: Bool {
        work > 0 && ((try? JSONEncoder().encode(self).count) ?? .max) <= 16 * 1024
    }
}

/// Ephemeral, untrusted display data only. No thread actions, files, image handles or tool output.
/// The question ID is an opaque single-use ticket, not the harness's dialog ID.
public struct WorkerView: Codable, Hashable, Sendable {
    public let dispatchID: UUID
    public let assistantMessages: Int
    public let question: WorkerConsultation?
    public let accepted: Bool

    public init(dispatchID: UUID, assistantMessages: Int = 0, question: WorkerConsultation? = nil, accepted: Bool = false) {
        self.dispatchID = dispatchID
        self.assistantMessages = assistantMessages
        self.question = question
        self.accepted = accepted
    }
}
