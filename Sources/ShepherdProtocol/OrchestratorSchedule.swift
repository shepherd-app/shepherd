import ShepherdCore

/// These edit the pending queue, never the viewer's Stop or the host's recovery hold.
public enum OrchestratorScheduleAction: Codable, Hashable, Sendable {
    case priority(assignmentID: AssignmentID, value: Int)
    /// Complete order of pending work. Higher priority still wins; this orders ties.
    case reorder(assignmentIDs: [AssignmentID])
    case pause(assignmentID: AssignmentID)
    case resume(assignmentID: AssignmentID)
    /// Re-evaluate all pending work without changing priority, pauses or any other gate.
    case dispatch
    /// Replace prerequisites. Only the current verified attempt satisfies each prerequisite.
    case dependencies(assignmentID: AssignmentID, requires: [AssignmentID])
}

/// A current decision, not persisted launch authority. A missing position means the assignment
/// is no longer pending. `blockers` includes simultaneous reasons, not just the first gate.
public struct OrchestratorScheduleItem: Identifiable, Codable, Hashable, Sendable {
    public let id: AssignmentID
    public let attemptID: AttemptID
    public let phase: OrchestratorAssignment.Phase
    public let position: Int?
    public let priority: Int
    public let paused: Bool
    public let dependencies: [AssignmentID]
    public let blockers: [String]

    public init(_ work: OrchestratorAssignment, position: Int?, blockers: [String]) {
        id = work.id; attemptID = work.attemptID; phase = work.phase
        self.position = position; self.blockers = blockers
        priority = work.schedule?.priority ?? 0
        paused = work.schedule?.paused == true
        dependencies = work.schedule?.dependencies ?? []
    }
}
