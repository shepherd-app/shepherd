import Foundation
import ShepherdCore

/// What a client asks about Orchestrators (`RemoteRequest.orchestrators`). Reading and writing to one is its thread's.
public enum OrchestratorRequest: Codable, Hashable, Sendable {
    case start(OrchestratorStart)
    case worker(WorkerRequest)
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
        guard work > 0, UUID(uuidString: lead.rawValue) != nil, UUID(uuidString: worker.rawValue) != nil else { return false }
        if case .answer(let address, let option) = action {
            guard address.work == work, (0...1).contains(option) else { return false }
        }
        return ((try? JSONEncoder().encode(self).count) ?? .max) <= 16 * 1024
    }
}

/// Ephemeral, untrusted display data only. No thread actions, files, image handles or tool output.
/// The question ID is an opaque single-use ticket, not the harness's dialog ID.
public struct WorkerView: Codable, Hashable, Sendable {
    public let dispatchID: UUID
    public let assistantMessages: Int
    public let question: WorkerConsultation?
    public let accepted: Bool
    /// Member-only; never valid in a viewer reply.
    public let fact: FleetFactRequest.Response?

    /// Check even an authenticated reply before forwarding or rendering anything.
    public func matches(_ query: WorkerRequest) -> Bool {
        guard fact == nil, dispatchID == query.dispatchID, (0...64).contains(assistantMessages) else { return false }
        switch query.action {
        case .inspect:
            guard !accepted else { return false }
            guard let question else { return true }
            return question.address.work == query.work && question.routine != nil
        case .answer:
            return accepted && question == nil && assistantMessages == 0
        }
    }

    public init(dispatchID: UUID, assistantMessages: Int = 0, question: WorkerConsultation? = nil, accepted: Bool = false) {
        self.dispatchID = dispatchID
        self.assistantMessages = assistantMessages
        self.question = question
        self.accepted = accepted
        fact = nil
    }

    public init(dispatchID: UUID, fact: FleetFactRequest.Response) {
        self.dispatchID = dispatchID
        self.fact = fact
        assistantMessages = 0
        question = nil
        accepted = false
    }
}
