import Foundation
import ShepherdCore

/// Work instructions go through the lead's inbox. Scheduler controls only affect existing, pending work.
public enum OrchestratorRequest: Codable, Hashable, Sendable {
    case list
    case read(OrchestratorID)
    case history(OrchestratorID, assignmentID: AssignmentID?, before: UUID?)
    case schedule(OrchestratorID, operationID: UUID, expectedRevision: Int, action: OrchestratorScheduleAction)
    case message(OrchestratorID, operationID: UUID, expectedRevision: Int, text: String)
    /// Explicit lead settings and images travel atomically with the message. Never downgrade to text on older hosts.
    case compose(OrchestratorID, operationID: UUID, expectedRevision: Int, text: String, images: [NativeImage], model: String?, thinking: String?,
                 serviceTier: ServiceTier? = nil)
    case stop(OrchestratorID, operationID: UUID, expectedRevision: Int, initiativeID: InitiativeID?)
    case resume(OrchestratorID, operationID: UUID, expectedRevision: Int, initiativeID: InitiativeID?)
}

/// A replacement, never an append. A fresh viewer gets this same value with the newest page.
/// The entry ID fences one activation; the sequence also fences a page racing a newer push.
public struct OrchestratorStream: Codable, Hashable, Sendable {
    public let lead: OrchestratorID
    public let entry: OrchestratorEntry
    public let sequence: UInt64

    public init(lead: OrchestratorID, entry: OrchestratorEntry, sequence: UInt64) {
        self.lead = lead; self.entry = entry; self.sequence = sequence
    }
}

public struct OrchestratorResult: Codable, Hashable, Sendable {
    /// The visible assistant text in progress, separate from committed entries and their cursor.
    public var stream: OrchestratorStream?
    public var leads: [OrchestratorSummary]
    public var engineers: [OrchestratorEngineer]
    public var initiatives: [OrchestratorInitiative]
    public var assignments: [OrchestratorAssignment]
    public var entries: [OrchestratorEntry]
    public var before: UUID?
    /// Recent observed writes and provider calls, separate from the lead's conversation.
    public var activity: [OrchestratorEntry]?
    /// Pending work in dispatch order, then active and settled assignments. Absent from older hosts.
    public var schedule: [OrchestratorScheduleItem]?

    public init(leads: [OrchestratorSummary] = [], engineers: [OrchestratorEngineer] = [],
                initiatives: [OrchestratorInitiative] = [], assignments: [OrchestratorAssignment] = [],
                entries: [OrchestratorEntry] = [], before: UUID? = nil) {
        self.leads = leads; self.engineers = engineers; self.initiatives = initiatives
        self.assignments = assignments; self.entries = entries; self.before = before
    }
}

/// One short operation, never a change to a lead's working directory or tool permissions.
public enum OrchestratorDirectAction: Codable, Hashable, Sendable {
    case read(path: String)
    case search(query: String)
    case edit(path: String, oldText: String, newText: String)
    case write(path: String, content: String)
    case shell(command: String)
}

/// Authenticated by the extension socket, never by a team ID chosen by a model.
public enum OrchestratorTool: Codable, Hashable, Sendable {
    case team
    case inspectSchedule
    case schedule(operationID: UUID, expectedRevision: Int, action: OrchestratorScheduleAction)
    case direct(operationID: UUID, spaceID: SpaceID, action: OrchestratorDirectAction)
    case recall(query: String)
    case report(assignmentID: AssignmentID, attemptID: AttemptID, before: UUID?)
    case assign(operationID: UUID, engineer: String, expertise: String, initiative: String?, spaceID: SpaceID,
                title: String, prompt: String, model: String?, readOnly: Bool? = nil, thinking: String? = nil, isolated: Bool? = nil, schedule: OrchestratorScheduleOptions? = nil)
    case followUp(operationID: UUID, assignmentID: AssignmentID, prompt: String, model: String?, thinking: String? = nil)
    case review(operationID: UUID, assignmentID: AssignmentID, attemptID: AttemptID, evidence: String,
                outcome: OrchestratorAssignment.Check? = nil)
    case progress(operationID: UUID, text: String)
    case evidence(operationID: UUID, text: String, outcome: OrchestratorAssignment.Check? = nil)
}
