import CryptoKit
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
    /// A design task's worker: the design's own chat (a design agent, in the designs space, working in the design's folder).
    public var designID: DesignID?
    public init(projectID: ProjectID, agentID: AgentID, spaceID: SpaceID, cwd: String, name: String, model: String?,
                thinking: String? = nil, coordinator: Bool, designID: DesignID? = nil) {
        self.projectID = projectID; self.agentID = agentID; self.spaceID = spaceID
        self.cwd = cwd; self.name = name; self.model = model; self.thinking = thinking; self.coordinator = coordinator
        self.designID = designID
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
        case .message(let id, _, _), .assign(let id, _, _, _, _, _, _, _, _), .followUp(_, let id, _, _, _, _), .remember(let id, _, _), .proposeSpace(let id, _, _, _),
             .recordOutcome(let id, _, _, _, _), .createDesign(let id, _, _, _): id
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
    case answer(operationID: UUID, taskID: ProjectTaskID, questionEventID: UUID, humanReplyID: UUID, answer: NativeDialogAnswer)
    case proposeSpace(operationID: UUID, path: String?, spaceID: SpaceID?, originTaskID: ProjectTaskID?)
    case decideSpace(proposalID: UUID, expectedProposalRevision: UInt64, accept: Bool)
    case remember(operationID: UUID, text: String, taskID: ProjectTaskID)
    case message(operationID: UUID, text: String, images: [NativeImage]? = nil)
    /// `model` and `thinking` are the coordinator's choice for this one task; nil takes the Project's defaults. `attachments` cites
    /// the person's conversation images (`Project.conversationAttachments` ids) the turn carries; nil (and older callers) none.
    /// `designIDs`: designs linked to the Project that the worker builds from or works on; owner-local workers only.
    case assign(operationID: UUID, spaceID: SpaceID, title: String, prompt: String, host: ProjectHostReference? = nil,
                model: String? = nil, thinking: String? = nil, attachments: [UUID]? = nil, designIDs: [DesignID]? = nil)
    /// Start a design in the Project's design system, on the owner: a design task whose worker is the new design's own chat, with
    /// `prompt` as that chat's first message. The design's ID there is `operationID` (`ProjectDesignNaming.designID`); it is linked
    /// to the Project (Files ▸ Designs, "Made here") and stays in Designs. `requestedBy` is the asking thread's task, which the owner
    /// binds itself; nil is the coordinator's.
    case createDesign(operationID: UUID, title: String, prompt: String, requestedBy: ProjectTaskID? = nil)
    /// Continue the original unresolved assignment after its turn settles. Resolved tasks are terminal.
    case followUp(taskID: ProjectTaskID, operationID: UUID, text: String, model: String? = nil, thinking: String? = nil,
                  attachments: [UUID]? = nil)
    case resolve(taskID: ProjectTaskID, operationID: UUID? = nil)
    /// Append one review/delivery fact about the exact settled or resolved activation `taskOperationID`. Never changes the phase.
    case recordOutcome(operationID: UUID, taskID: ProjectTaskID, taskOperationID: UUID, kind: ProjectTaskOutcome.Kind, evidence: String? = nil)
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

/// A Project design's identity: the design `createDesign` starts is named by its operation, so a retried call, a thread on another
/// Mac and the owner all name the same design without a round trip.
public enum ProjectDesignNaming {
    public static func designID(_ operation: UUID) -> DesignID { DesignID(rawValue: operation.uuidString.lowercased()) }
    public static let maximumTitleBytes = 200
    public static let maximumPromptBytes = 16_384

    /// What a design task's chat is told ahead of its brief (whose design it is, the system it draws in), fenced so the chat shows
    /// only the brief the coordinator or thread wrote (`DesignViewRecord.strippingFence`).
    public static let briefOpen = "[Shepherd Project design]\n"
    public static let briefClose = "\n[/Shepherd Project design]\n\n"
    public static func fencedBrief(_ context: String, brief: String) -> String { briefOpen + context + briefClose + brief }
    /// The message that asks a design's chat to redraw in `system` (the Project's new design system): named by the design and the
    /// system, so a client draws it as "From <project>" without being told, and a repeated change to the same system is one message.
    public static func restyleOperation(_ design: DesignID, system: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("shepherd.project-design.restyle\u{0}\(design.rawValue)\u{0}\(system)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50; bytes[8] = bytes[8] & 0x3F | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    /// `message` without that lead; any other text unchanged.
    public static func strippingBrief(_ message: String) -> String {
        guard message.hasPrefix(briefOpen), let end = message.range(of: briefClose) else { return message }
        return String(message[end.upperBound...])
    }
}

public extension RemoteProtocol {
    /// The owner starts designs for its Projects (`ProjectRuntimeRequest.createDesign`) and its tasks may be design tasks
    /// (`ProjectTask.drawnDesignID`). Offered with `designsCapability`, while the Design tool is on.
    static let projectDesignCreateCapability = Capability.projectDesignCreate.rawValue
    static let projectWorkerCapability = Capability.projectWorker.rawValue
    static let projectResultCapability = Capability.projectResult.rawValue
}

public enum ProjectRuntimeResult: Codable, Hashable, Sendable {
    case hosts([ProjectHostOption])
    case project(Project)
    case native(NativeThreadResult)
}
