import Foundation

public enum OrchestratorMarker: Sendable {}
public enum EngineerMarker: Sendable {}
public enum AssignmentMarker: Sendable {}
public enum InitiativeMarker: Sendable {}
public enum AttemptMarker: Sendable {}
public typealias OrchestratorID = Identifier<OrchestratorMarker>
public typealias EngineerID = Identifier<EngineerMarker>
public typealias AssignmentID = Identifier<AssignmentMarker>
public typealias InitiativeID = Identifier<InitiativeMarker>
public typealias AttemptID = Identifier<AttemptMarker>

public struct OrchestratorSummary: Identifiable, Hashable, Codable, Sendable {
    public let id: OrchestratorID
    public var name: String
    public var revision: Int
    public var working: Int
    public var stopped: Bool
    /// Explicit lead choices, independent of engineer assignments. Absent on older teams.
    public var model: String?
    public var thinking: String?
    public var serviceTier: ServiceTier?
    /// A turn is queued or in progress, even before the first engineer starts.
    public var leadBusy: Bool?
    public var updatedAt: Date

    public init(id: OrchestratorID = .init(), name: String, revision: Int = 0, working: Int = 0,
                stopped: Bool = false, updatedAt: Date = Date()) {
        self.id = id; self.name = name; self.revision = revision; self.working = working
        self.stopped = stopped; self.updatedAt = updatedAt
    }
}

public struct OrchestratorEngineer: Identifiable, Hashable, Codable, Sendable {
    public let id: EngineerID
    public var name: String
    public var expertise: String

    public init(id: EngineerID = .init(), name: String, expertise: String) {
        self.id = id; self.name = name; self.expertise = expertise
    }
}

public struct OrchestratorInitiative: Identifiable, Hashable, Codable, Sendable {
    public let id: InitiativeID
    public var title: String
    public var stopped: Bool

    public init(id: InitiativeID = .init(), title: String, stopped: Bool = false) {
        self.id = id; self.title = title; self.stopped = stopped
    }
}

/// Only a whole viewer message can be a control. The composer uses this for routing;
/// the owner resolves it again against the current team before acting.
public enum OrchestratorControl: Equatable, Sendable {
    case stop(InitiativeID?)
    case resume(InitiativeID?)

    public init?(_ text: String, initiatives: [OrchestratorInitiative]) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        guard let verb = words.first?.lowercased(), verb == "stop" || verb == "resume" else { return nil }
        var target: InitiativeID?
        if words.count == 2 {
            let name = words[1].trimmingCharacters(in: .whitespaces)
            // A real initiative named Team or Everything takes precedence over the alias.
            // Never turn an ambiguous name into a whole-team command.
            let matches = initiatives.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
            if matches.count == 1 {
                target = matches[0].id
            } else if !matches.isEmpty || !["the team", "team", "everything"].contains(name.lowercased()) {
                return nil
            }
        }
        self = verb == "stop" ? .stop(target) : .resume(target)
    }

    public var isStop: Bool {
        if case .stop = self { return true }
        return false
    }
}

/// Optional on older assignments: FIFO at priority zero, unpaused, no prerequisites.
public struct OrchestratorScheduleOptions: Codable, Hashable, Sendable {
    public var priority: Int?
    public var paused: Bool?
    public var dependencies: [AssignmentID]?

    public init(priority: Int? = nil, paused: Bool? = nil, dependencies: [AssignmentID]? = nil) {
        self.priority = priority; self.paused = paused; self.dependencies = dependencies
    }
}

public struct OrchestratorAssignment: Identifiable, Hashable, Codable, Sendable {
    public enum Check: String, Hashable, Codable, Sendable {
        case passed, failed, inconclusive
    }

    public enum Phase: String, Hashable, Codable, Sendable {
        case queued, waiting, running, reported, verified, failed, stopping, stopped, unknown
    }

    public let id: AssignmentID
    public let engineerID: EngineerID
    public let initiativeID: InitiativeID?
    public let spaceID: SpaceID
    public let title: String
    public var attemptID: AttemptID
    public var phase: Phase
    /// Aggregate of the engineer's checks for this attempt. Old reports contain no verdict.
    public var check: Check?
    public var detail: String
    public var model: String?
    public var updatedAt: Date
    /// Set only by the lead's explicit choice when assigning; every attempt keeps it. The host then blocks
    /// every write to the Space (shell included), so the work may run beside the Space's writer. Absent
    /// (older stores, older leads) means a writer.
    public var readOnly: Bool?
    /// Exact reasoning choice for this assignment, retained for follow-ups. Absent means pi chooses.
    public var thinking: String?

    /// Opt-in for a writer's entire assignment. Absence is the original, shared checkout.
    public var isolated: Bool?
    /// Host-provided review location. A planned checkout has no base until Git preparation succeeds.
    public var worktree: Worktree?

    public struct Worktree: Hashable, Codable, Sendable {
        public let path: String
        public let branch: String
        public var base: String?
        public var review: String?

        public init(path: String, branch: String) {
            self.path = path; self.branch = branch
        }
    }

    public var schedule: OrchestratorScheduleOptions?

    public var isReadOnly: Bool { readOnly == true }

    public init(id: AssignmentID = .init(), engineerID: EngineerID, initiativeID: InitiativeID? = nil,
                spaceID: SpaceID, title: String, attemptID: AttemptID = .init(), phase: Phase = .queued,
                detail: String = "", model: String? = nil, updatedAt: Date = Date(), readOnly: Bool? = nil, thinking: String? = nil) {
        self.id = id; self.engineerID = engineerID; self.initiativeID = initiativeID; self.spaceID = spaceID
        self.title = title; self.attemptID = attemptID; self.phase = phase; self.detail = detail
        self.model = model; self.updatedAt = updatedAt; self.readOnly = readOnly; self.thinking = thinking
    }
}

/// A team-scoped transcript entry. A link always resolves to the attempt that produced it,
/// even if another attempt has since taken over the same assignment.
public struct OrchestratorEntry: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case person, lead, instruction, engineer, progress, evidence, file, usage, failure }
    public let id: UUID
    public let kind: Kind
    public let text: String
    public let assignmentID: AssignmentID?
    public let attemptID: AttemptID?
    public let date: Date
    /// A transcript records attachment count, never the image bytes.
    public var imageCount: Int?

    /// Older viewers receive the attachment note in plain text. Rich viewers draw it once as a label.
    public var messageText: String {
        guard kind == .person, let imageCount else { return text }
        let note = imageCount == 1 ? "1 image attached" : "\(imageCount) images attached"
        if text == note { return "" }
        let suffix = "\n\n" + note
        return text.hasSuffix(suffix) ? String(text.dropLast(suffix.count)) : text
    }

    public init(id: UUID = UUID(), kind: Kind, text: String, assignmentID: AssignmentID? = nil,
                attemptID: AttemptID? = nil, date: Date = Date()) {
        self.id = id; self.kind = kind; self.text = text; self.assignmentID = assignmentID
        self.attemptID = attemptID; self.date = date
    }
}
