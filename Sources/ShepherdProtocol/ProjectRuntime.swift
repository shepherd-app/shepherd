import Foundation
import ShepherdCore

/// Owner-local launch handed to the app's ordinary session creator after durable reservation.
/// This is not a remote execution contract or permission for a model to spawn peers.
public struct ProjectRuntimeLaunch: Sendable {
    public var projectID: ProjectID
    public var agentID: AgentID
    public var spaceID: SpaceID
    public var cwd: String
    public var name: String
    public var model: String?
    /// A `ThinkingLevel` raw value; nil takes the owner's default.
    public var thinking: String?
    public var coordinator: Bool
    public init(projectID: ProjectID, agentID: AgentID, spaceID: SpaceID, cwd: String, name: String, model: String?,
                thinking: String? = nil, coordinator: Bool) {
        self.projectID = projectID; self.agentID = agentID; self.spaceID = spaceID
        self.cwd = cwd; self.name = name; self.model = model; self.thinking = thinking; self.coordinator = coordinator
    }
}

/// Owner-validated actions. Extension callers receive only the explicitly permitted subset.
public enum ProjectRuntimeRequest: Codable, Hashable, Sendable {
    public var targetTaskID: ProjectTaskID? {
        switch self {
        case .followUp(let id, _, _, _, _, _), .resolve(let id, _), .reopen(let id), .remember(_, _, let id), .recordOutcome(_, let id, _, _, _),
             .outcomes(let id, _, _): id
        default: nil
        }
    }
    public var operationID: UUID? {
        switch self {
        case .message(let id, _, _), .assign(let id, _, _, _, _, _, _, _), .followUp(_, let id, _, _, _, _), .remember(let id, _, _), .proposeSpace(let id, _, _, _),
             .recordOutcome(let id, _, _, _, _), .setReminder(let id, _, _, _, _),
             .askDecision(let id, _, _, _, _), .closeDecision(let id, _, _, _), .answerDecision(let id, _, _, _),
             .rememberPerson(let id, _, _), .pin(let id, _, _), .unpin(let id, _): id
        case .resolve(_, let id): id
        default: nil
        }
    }
    case conversation
    case read
    case worker(taskID: ProjectTaskID)
    case inspect(taskID: ProjectTaskID, operationID: UUID? = nil)
    /// Explicit indexed history and immutable final-result pages. Neither is a success assertion.
    case history(taskID: ProjectTaskID? = nil, beforeSequence: Int64? = nil, includeBodies: Bool? = nil)
    case result(taskID: ProjectTaskID, operationID: UUID, offset: Int64 = 0, sha256: String? = nil)
    /// Explicit page of one task's durable outcome facts, newest first, optionally one exact activation. Not a success assertion.
    case outcomes(taskID: ProjectTaskID, operationID: UUID? = nil, beforeSequence: Int64? = nil)
    /// What the Project's threads and their helpers have spent (`Project.usage`). The coordinator's `project_usage` and the owner's
    /// Usage tab; a remote owner needs `projectUsageCapability`.
    case usage
    case answer(operationID: UUID, taskID: ProjectTaskID, questionEventID: UUID, humanReplyID: UUID, answer: NativeDialogAnswer)
    case proposeSpace(operationID: UUID, path: String?, spaceID: SpaceID?, originTaskID: ProjectTaskID?)
    case decideSpace(proposalID: UUID, expectedProposalRevision: UInt64, accept: Bool)
    case remember(operationID: UUID, text: String, taskID: ProjectTaskID)
    /// The coordinator ends a worker-event turn with no reply for the person; `reason` is recorded on that event, never shown as chat.
    /// Refused on a turn answering the person's own message.
    case noReply(reason: String)
    /// A fact the person stated, sourced by the exact human message the coordinator's current turn answers (`projectHumanReply`).
    case rememberPerson(operationID: UUID, text: String, messageID: UUID)
    /// Pin a note (`text`) or a snapshot of a Project or linked-Space text file into the brief every new task receives. Pinning the
    /// same file again replaces its snapshot.
    case pin(operationID: UUID, source: ProjectBriefItem.Source, text: String? = nil)
    case unpin(operationID: UUID, itemID: UUID)
    /// The coordinator's decision card (`project_ask_decision`). The decision's ID is this operation's.
    case askDecision(operationID: UUID, question: String, options: [ProjectDecision.Option], recommended: String? = nil, allowsText: Bool? = nil)
    /// The coordinator closes an open decision that no longer applies (`project_close_decision`); a later answer is refused.
    case closeDecision(operationID: UUID, decisionID: UUID, reason: ProjectDecision.Closure, note: String? = nil)
    /// The person's answer on the card: exactly one of an offered option's label or their own words (when the card takes them).
    /// Human controls only; it reaches the coordinator as the person's own message.
    case answerDecision(operationID: UUID, decisionID: UUID, option: String? = nil, text: String? = nil)
    case message(operationID: UUID, text: String, images: [NativeImage]? = nil)
    /// `model` and `thinking` are the coordinator's choice for this one task; nil takes the Project's defaults. `attachments` cites
    /// the person's conversation images (`Project.conversationAttachments` ids) the turn carries; nil (and older callers) none.
    case assign(operationID: UUID, spaceID: SpaceID, title: String, prompt: String, host: ProjectHostReference? = nil,
                model: String? = nil, thinking: String? = nil, attachments: [UUID]? = nil)
    /// Continue the original unresolved assignment after its turn settles. Resolved tasks are terminal.
    case followUp(taskID: ProjectTaskID, operationID: UUID, text: String, model: String? = nil, thinking: String? = nil,
                  attachments: [UUID]? = nil)
    case resolve(taskID: ProjectTaskID, operationID: UUID? = nil)
    /// Append one review/delivery fact about the exact settled or resolved activation `taskOperationID`. Never changes the phase.
    case recordOutcome(operationID: UUID, taskID: ProjectTaskID, taskOperationID: UUID, kind: ProjectTaskOutcome.Kind, evidence: String? = nil)
    /// The coordinator wakes itself once, `delaySeconds` from now or at `dueAt` (ms since 1970), about one task or (nil) the
    /// Project. Exactly one of the two times.
    case setReminder(operationID: UUID, taskID: ProjectTaskID? = nil, delaySeconds: Double? = nil, dueAt: Double? = nil, note: String)
    /// Removes a pending reminder; one already fired or dropped changes nothing.
    case cancelReminder(reminderID: UUID)
    /// Legacy wire compatibility only. New requests refuse with task_resolved; use assign for new work.
    case reopen(taskID: ProjectTaskID)
    case pause
    case resume
}

/// A Project viewer addresses only its owner; no worker is started on the viewing Mac.
public enum ProjectRuntimeTransport: Codable, Hashable, Sendable {
    public var requiresResults: Bool {
        if case .action(_, _, let request) = self {
            switch request { case .worker, .result, .history, .inspect(_, .some), .outcomes: return true; default: break }
        }
        return false
    }
    case hosts
    case action(projectID: ProjectID, expectedRevision: UInt64, request: ProjectRuntimeRequest)
    case conversation(projectID: ProjectID, request: NativeThreadRequest)
    case worker(projectID: ProjectID, taskID: ProjectTaskID, request: NativeThreadRequest)
    case answer(projectID: ProjectID, expectedRevision: UInt64, taskID: ProjectTaskID, request: NativeThreadRequest)

    public var nativeRequest: NativeThreadRequest? {
        switch self {
        case .conversation(_, let request), .worker(_, _, let request), .answer(_, _, _, let request): request
        case .hosts, .action: nil
        }
    }

    public var messageImages: [NativeImage] {
        if case .action(_, _, .message(_, _, let images)) = self { return images ?? [] }
        return []
    }
}

public extension RemoteProtocol {
    static let projectWorkerCapability = Capability.projectWorker.rawValue
    static let projectResultCapability = Capability.projectResult.rawValue
    static let projectUsageCapability = Capability.projectUsage.rawValue
    /// Listed by a client (in `clientCapabilities`): a host sends it Project summaries in pushed state
    /// instead of the full records, which it fetches with `.get` when a page opens. A host that does not
    /// offer it sends the full workspace as always; a client that does not list it reads summaries never.
    public static let projectSummariesCapability = Capability.projectSummaries.rawValue
}

public enum ProjectRuntimeResult: Codable, Hashable, Sendable {
    case hosts([ProjectHostOption])
    case project(Project)
    case native(NativeThreadResult)
}
