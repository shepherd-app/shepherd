import Foundation
import ShepherdCore

/// The viewer can inspect work, but directs it only through the lead's inbox.
public enum OrchestratorRequest: Codable, Hashable, Sendable {
    case list
    case read(OrchestratorID)
    case history(OrchestratorID, assignmentID: AssignmentID?, before: UUID?)
    case message(OrchestratorID, operationID: UUID, expectedRevision: Int, text: String)
    /// Explicit lead settings and images travel atomically with the message. Never downgrade to text on older hosts.
    case compose(OrchestratorID, operationID: UUID, expectedRevision: Int, text: String, images: [NativeImage], model: String?, thinking: String?,
                 serviceTier: ServiceTier? = nil)
    case stop(OrchestratorID, operationID: UUID, expectedRevision: Int, initiativeID: InitiativeID?)
    case resume(OrchestratorID, operationID: UUID, expectedRevision: Int, initiativeID: InitiativeID?)
}

public struct OrchestratorResult: Codable, Hashable, Sendable {
    public var leads: [OrchestratorSummary]
    public var engineers: [OrchestratorEngineer]
    public var initiatives: [OrchestratorInitiative]
    public var assignments: [OrchestratorAssignment]
    public var entries: [OrchestratorEntry]
    public var before: UUID?
    /// Recent observed writes and provider calls, separate from the lead's conversation.
    public var activity: [OrchestratorEntry]?

    public init(leads: [OrchestratorSummary] = [], engineers: [OrchestratorEngineer] = [],
                initiatives: [OrchestratorInitiative] = [], assignments: [OrchestratorAssignment] = [],
                entries: [OrchestratorEntry] = [], before: UUID? = nil) {
        self.leads = leads; self.engineers = engineers; self.initiatives = initiatives
        self.assignments = assignments; self.entries = entries; self.before = before
    }
}

/// Authenticated by the extension socket, never by a team ID chosen by a model.
public enum OrchestratorTool: Codable, Hashable, Sendable {
    case team
    case recall(query: String)
    case report(assignmentID: AssignmentID, attemptID: AttemptID, before: UUID?)
    case assign(operationID: UUID, engineer: String, expertise: String, initiative: String?, spaceID: SpaceID,
                title: String, prompt: String, model: String?, readOnly: Bool? = nil, thinking: String? = nil, isolated: Bool? = nil)
    case followUp(operationID: UUID, assignmentID: AssignmentID, prompt: String, model: String?, thinking: String? = nil)
    case review(operationID: UUID, assignmentID: AssignmentID, attemptID: AttemptID, evidence: String,
                outcome: OrchestratorAssignment.Check? = nil)
    case progress(operationID: UUID, text: String)
    case evidence(operationID: UUID, text: String, outcome: OrchestratorAssignment.Check? = nil)
}
