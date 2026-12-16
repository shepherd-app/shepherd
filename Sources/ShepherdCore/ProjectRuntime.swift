import Foundation

public enum ProjectTaskMarker: Sendable {}
public typealias ProjectTaskID = Identifier<ProjectTaskMarker>

/// A local ordinary thread's assignment, not a second transcript or a success assertion.
public struct ProjectTask: Codable, Hashable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable {
        /// settled: the worker turn stopped, not success or resolution. resolved: terminal assignment.
        case queued, reserved, running, waiting, settled, resolved, unknown, failed
        public var occupiesSlot: Bool { [.reserved, .running, .waiting, .unknown].contains(self) }
    }
    public var id: ProjectTaskID
    public var operationID: UUID
    public var previousOperations: [UUID]?
    public var resolutionOperations: [UUID]?
    public var nativeDeliveryID: UUID?
    public var workerSessionID: String?
    /// Missing in legacy state means the initial helper/publication scope (epoch zero).
    public var childScopeEpoch: UInt64?
    public var workerAgentID: AgentID
    public var spaceID: SpaceID
    public var host: ProjectHostReference?
    public var destination: ProjectHostReference { host ?? .local }
    public var executionAssignment: ProjectExecutionAssignment?
    public var executionReceipt: ProjectExecutionReceipt?
    public var title: String
    public var prompt: String
    /// The model and thinking level the coordinator chose for this task (`project_assign`, `project_follow_up`); nil takes
    /// the Project's thread model and the owner's default thinking.
    public var model: String?
    public var thinking: String?
    /// The person's conversation images the coordinator attached to the current activation; its turn carries their bytes. A
    /// follow-up replaces them (nil: none). Earlier activations keep theirs in durable history.
    public var attachments: [ProjectAttachment]?
    public var phase: Phase
    public var revision: UInt64
    public var error: String?
    public var settledAt: Double?
    public var question: String?
    public var pendingAnswer: ProjectQuestionAnswer?
    /// What the person answered on a question card during the current activation, as "question → answer", recorded by the owner when
    /// the worker took it. The coordinator never sees that answer otherwise: it goes straight to the worker. nil (legacy or none).
    public var personAnswers: [String]?
    /// How many restarts in a row cut off this task's work: its worker turn, or the coordinator's turn reviewing its event (a worker
    /// turn that settles on its own clears it). Bounds the coordinator wake-ups a restart makes for the task (`restartWakeLimit`).
    public var restartInterruptions: Int?
    public static let restartWakeLimit = 3
    /// The newest review/delivery facts (at most `ProjectTaskOutcome.hotPerTask`), each bound to one exact activation. Older facts
    /// are archived to durable history before they leave this working copy and are paged with `.outcomes`. nil (legacy or none
    /// recorded) is unknown, never success.
    public var outcomes: [ProjectTaskOutcome]?
    /// How many earlier facts live only in durable history. Lifetime facts are never capped or deleted.
    public var archivedOutcomeCount: Int?
    /// The Project brief this task last received (`Project.briefDigest`) and the activation that carried it. A turn carries the
    /// brief when it is the task's first with one, or when the brief changed since; a retried delivery of the same activation keeps it.
    public var briefReceipt: BriefReceipt?
    public struct BriefReceipt: Codable, Hashable, Sendable {
        public var sha256: String
        public var operationID: UUID
        public init(sha256: String, operationID: UUID) { self.sha256 = sha256; self.operationID = operationID }
    }

    /// Decides, in the mutation that delivers this activation, whether its turn carries `brief`, recording the receipt when it
    /// does, and returns the block to put ahead of the prompt (empty when it carries none).
    public mutating func carryBrief(_ brief: [ProjectBriefItem]) -> String {
        guard let digest = Project.briefDigest(brief),
              briefReceipt?.operationID == operationID || briefReceipt?.sha256 != digest else { return "" }
        briefReceipt = .init(sha256: digest, operationID: operationID)
        return Project.briefBlock(brief, updated: !(previousOperations ?? []).isEmpty)
    }
    /// The newest fact recorded for the current activation; an older activation's facts are not this one's.
    public var currentOutcome: ProjectTaskOutcome? { outcomes?.last { $0.operationID == operationID } }

    /// Moves the oldest already-archived facts out of the working copy until it holds `hotPerTask`. The current activation's newest
    /// fact always stays, so a row never reads unknown while its fact exists. An unarchived fact is never removed.
    public mutating func retireOutcomes(archived: Set<UUID>) {
        guard var list = outcomes, list.count > ProjectTaskOutcome.hotPerTask else { return }
        let pinned = currentOutcome?.id
        while list.count > ProjectTaskOutcome.hotPerTask, let i = list.firstIndex(where: { $0.id != pinned && archived.contains($0.id) }) {
            list.remove(at: i)
            archivedOutcomeCount = (archivedOutcomeCount ?? 0) + 1
        }
        outcomes = list
    }

    public init(id: ProjectTaskID = .init(), operationID: UUID, workerAgentID: AgentID = .init(),
                spaceID: SpaceID, title: String, prompt: String, phase: Phase = .queued, revision: UInt64 = 1,
                host: ProjectHostReference? = nil, model: String? = nil, thinking: String? = nil) {
        self.id = id; self.operationID = operationID; self.workerAgentID = workerAgentID
        self.host = host; self.model = model; self.thinking = thinking
        self.spaceID = spaceID; self.title = title; self.prompt = prompt; self.phase = phase; self.revision = revision
    }
}

/// A fact about one exact task activation, separate from its runtime phase. Recording it never changes the phase, reopens the
/// task or touches its worker. Coordinator-recorded facts are the coordinator's claim, not the person's approval.
public struct ProjectTaskOutcome: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case accepted, needsChanges, merged, uploaded, available
        /// Delivery facts name their evidence (a PR, commit, build or release reference); review verdicts may not.
        public var needsEvidence: Bool { [.merged, .uploaded, .available].contains(self) }
        public var label: String {
            switch self {
            case .accepted: "Accepted"
            case .needsChanges: "Needs changes"
            case .merged: "Merged"
            case .uploaded: "Uploaded"
            case .available: "Available"
            }
        }
    }
    /// The working-state bound, not a lifetime quota: older facts are archived, never refused or dropped.
    public static let hotPerTask = 4
    /// One explicit `.outcomes` history page.
    public static let pageSize = 8
    public static let maximumEvidenceBytes = 256
    /// The recording operation's identity (its replay receipt).
    public var id: UUID
    /// The exact task activation this fact is about.
    public var operationID: UUID
    public var kind: Kind
    public var evidence: String?
    /// The coordinator that recorded it; nil is the owner's own Project control.
    public var recordedBy: AgentID?
    /// Host-assigned milliseconds since 1970.
    public var recordedAt: Double
    public init(id: UUID, operationID: UUID, kind: Kind, evidence: String? = nil, recordedBy: AgentID? = nil, recordedAt: Double) {
        self.id = id; self.operationID = operationID; self.kind = kind; self.evidence = evidence
        self.recordedBy = recordedBy; self.recordedAt = recordedAt
    }
}

/// A durable outcome record: the fact with its exact task identity. Explicit read responses only.
public struct ProjectArchivedOutcome: Codable, Hashable, Sendable {
    public var taskID: ProjectTaskID
    public var outcome: ProjectTaskOutcome
    public init(taskID: ProjectTaskID, outcome: ProjectTaskOutcome) { self.taskID = taskID; self.outcome = outcome }
}

/// The native answer envelope is persisted opaquely to avoid a Core -> Protocol dependency.
/// Only the owner decodes it, rechecking the original native fence immediately before delivery.
public struct ProjectQuestionAnswer: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Sendable { case queued, delivering, delivered, failed, unknown }
    public var operationID: UUID
    public var sessionID: String
    public var generation: String
    public var dialogID: String
    public var request: Data
    public var phase: Phase
    public init(operationID: UUID, sessionID: String, generation: String, dialogID: String, request: Data, phase: Phase = .queued) {
        self.operationID = operationID; self.sessionID = sessionID; self.generation = generation
        self.dialogID = dialogID; self.request = request; self.phase = phase
    }
}

/// Durable send identity. A process or connection disappearing never authorizes replaying a
/// delivery whose outcome is unknown; the ordinary native transcript remains authoritative.
public struct ProjectMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable { case queued, delivering, delivered, unknown, failed }
    public var id: UUID
    public var text: String
    public var phase: Phase
    public var source: ProjectEventSource?
    /// Redacted native refusal detail for a known failed send, never proof of an unknown outcome.
    public var failureDetail: String?
    /// Only the owner's human `.message` admission sets this; legacy/synthetic messages are ineligible.
    public var humanSubmitted: Bool?
    /// The decision card (`Project.decisions`) this human message answers; nil for an ordinary message.
    public var decisionID: UUID?
    /// A worker event whose coordinator turn has started and not yet settled. A restart that finds it still open puts the event
    /// back in the queue (`SessionServer` startup), so the coordinator's review the restart cut off happens again. nil: none open.
    public var coordinatorTurnOpen: Bool?
    /// The coordinator's internal reason for ending this worker event's turn with no reply (`project_no_reply`). The conversation
    /// draws no reply for that turn; this record and the native transcript keep it inspectable. nil: it replied as usual.
    public var noReply: String?
    public var answerReceipts: [ProjectChatAnswerReceipt]?
    public var nativeDeliveryID: UUID?
    /// Private owner input blobs, not artifacts or model-tool context. Bytes never enter state.json.
    public var images: [ProjectInputImage]?
    /// The coordinator's own reminder coming due (`ProjectReminder`): an owner wake-up like a worker event, never the person's words.
    public var reminder: ProjectReminder?
    /// A wake-up the owner made for the coordinator (a worker event or a reminder), not something the person sent.
    public var isWakeup: Bool { source != nil || reminder != nil }
    public init(id: UUID, text: String, phase: Phase = .queued, source: ProjectEventSource? = nil, images: [ProjectInputImage]? = nil) {
        self.id = id; self.text = text; self.phase = phase; self.source = source; self.images = images
    }
}

/// A follow-up the coordinator set for itself (`project_set_reminder`), held in its Project until due. It fires once, as a
/// queued wake-up message carrying the note and the task's phase then; it is dropped if its task is resolved first, and held
/// (not fired) while the Project is paused, so it comes due on resume.
public struct ProjectReminder: Codable, Hashable, Sendable, Identifiable {
    /// Pending reminders per Project.
    public static let maximumCount = 16
    public static let maximumNoteLength = 500
    public static let minimumDelay: Double = 60
    public static let maximumDelay: Double = 7 * 24 * 3600
    /// The setting operation's identity (its replay receipt).
    public var id: UUID
    /// nil: about the Project as a whole.
    public var taskID: ProjectTaskID?
    public var note: String
    /// Milliseconds since 1970, host clock.
    public var dueAt: Double
    public init(id: UUID, taskID: ProjectTaskID?, note: String, dueAt: Double) {
        self.id = id; self.taskID = taskID; self.note = note; self.dueAt = dueAt
    }
}

/// A bounded human-message receipt binds a relay operation to the original native answer.
public struct ProjectChatAnswerReceipt: Codable, Hashable, Sendable {
    public var taskID: ProjectTaskID
    public var questionEventID: UUID
    public var nativeAnswer: ProjectQuestionAnswer
    public init(taskID: ProjectTaskID, questionEventID: UUID, nativeAnswer: ProjectQuestionAnswer) {
        self.taskID = taskID; self.questionEventID = questionEventID; self.nativeAnswer = nativeAnswer
    }
}

public struct ProjectInputImage: Codable, Hashable, Sendable {
    public var id: UUID
    public var mimeType: String
    public var name: String?
    public var byteCount: Int
    public init(id: UUID, mimeType: String, name: String? = nil, byteCount: Int) {
        self.id = id; self.mimeType = mimeType; self.name = name; self.byteCount = byteCount
    }
}

/// One of the person's conversation images, cited by its input id (`project_assign`/`project_follow_up` attachments). The bytes stay
/// the owner's private blob under the message that carried them; this is only the reference.
public struct ProjectAttachment: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The person's message whose stored input holds the bytes.
    public var messageID: UUID
    public var mimeType: String
    public var name: String?
    public var byteCount: Int
    public init(messageID: UUID, image: ProjectInputImage) {
        id = image.id; self.messageID = messageID; mimeType = image.mimeType; name = image.name; byteCount = image.byteCount
    }
    public var input: ProjectInputImage { .init(id: id, mimeType: mimeType, name: name, byteCount: byteCount) }
}

/// Durable provenance doubles as the event receipt: one task activation/dialog wakes at most once.
public struct ProjectEventSource: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case settled, question, failed }
    public var kind: Kind
    public var taskID: ProjectTaskID
    public var operationID: UUID
    public var workerAgentID: AgentID
    public var sessionID: String?
    public var dialogID: String?
    public var generation: String?
    public init(kind: Kind, taskID: ProjectTaskID, operationID: UUID, workerAgentID: AgentID, sessionID: String?, dialogID: String? = nil, generation: String? = nil) {
        self.kind = kind; self.taskID = taskID; self.operationID = operationID; self.workerAgentID = workerAgentID
        self.sessionID = sessionID; self.dialogID = dialogID; self.generation = generation
    }
}

public extension ShepherdState {
    /// A Project's coordinator, by the mark on its agent or by the Project record naming it — full
    /// record or summary alike, so a state that carries only summaries still names its coordinator.
    func isProjectCoordinator(_ agent: Agent) -> Bool {
        agent.coordinatorFor != nil
            || projects.contains { $0.coordinatorAgentID == agent.id }
            || (projectSummaries?.contains { $0.coordinatorAgentID == agent.id } ?? false)
    }
    func isProjectCoordinator(_ id: AgentID) -> Bool { agents.contains { $0.id == id && isProjectCoordinator($0) } }
    func isOrdinaryThread(_ agent: Agent) -> Bool { !isDesignAgent(agent) && !isProjectCoordinator(agent) }
    /// A thread a Project started for one of its tasks (owned here, or run here for another host's Project). It lives under its
    /// Project, never in the sidebar's own lists; it still asks, notifies and opens like any thread.
    func isProjectWorker(_ id: AgentID) -> Bool {
        projects.contains { $0.tasks.contains { $0.workerAgentID == id } }
            || (projectSummaries?.contains { $0.tasks.contains { $0.workerAgentID == id } } ?? false)
            || projectExecutions.contains { $0.assignment?.reservedWorkerID == id }
            || agents.contains { $0.id == id && ($0.executionFor != nil || $0.projectWorkerFor.map { project in
                projects.contains { $0.id == project } || (projectSummaries?.contains { $0.id == project } ?? false)
            } == true) }
    }
    /// Every worker's id at once (`isProjectWorker` per agent walks projects, executions and agents each time): build it once
    /// per pass over the agents, then ask `isSidebarThread(_:workers:)`.
    var projectWorkerIDs: Set<AgentID> {
        var ids = Set<AgentID>()
        for project in projects { for task in project.tasks { ids.insert(task.workerAgentID) } }
        // A summaries client's state has no full records: its task rows are the worker names it has.
        for summary in projectSummaries ?? [] { for task in summary.tasks { ids.insert(task.workerAgentID) } }
        for execution in projectExecutions { if let id = execution.assignment?.reservedWorkerID { ids.insert(id) } }
        var projectIDs = Set(projects.map(\.id))
        for summary in projectSummaries ?? [] { projectIDs.insert(summary.id) }
        for agent in agents where agent.executionFor != nil || agent.projectWorkerFor.map(projectIDs.contains) == true { ids.insert(agent.id) }
        return ids
    }
    /// What the sidebar lists as a thread of its own: an ordinary thread no Project started, and no thread's side chat (`/btw`).
    func isSidebarThread(_ agent: Agent) -> Bool { isOrdinaryThread(agent) && !isProjectWorker(agent.id) && agent.sideChatOf == nil }
    /// `isSidebarThread` with the workers already gathered (`projectWorkerIDs`), for a loop over every agent.
    func isSidebarThread(_ agent: Agent, workers: Set<AgentID>) -> Bool {
        isOrdinaryThread(agent) && !workers.contains(agent.id) && agent.sideChatOf == nil
    }
    var withoutProjectCoordinators: ShepherdState {
        var copy = self
        let ids = Set(agents.filter { $0.coordinatorFor != nil }.map(\.id))
        let tabs = Set(agents.filter { ids.contains($0.id) }.map(\.tabID))
        copy.agents.removeAll { ids.contains($0.id) }
        copy.tabs.removeAll { tabs.contains($0.id) || $0.inspectorFor.map(ids.contains) == true }
        copy.spaces.removeAll { $0.holdsProjects }
        return copy
    }
}
