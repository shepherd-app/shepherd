import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

struct OrchestrationError: Error, LocalizedError, CustomStringConvertible, Sendable {
    let description: String
    var errorDescription: String? { description }
    init(_ description: String) { self.description = description }
}

/// The receipt and the state change it describes are committed together. A retry after a lost
/// response reads the current projection. It must not enqueue a second prompt.
struct OrchestratorReceipt: Codable {
    let digest: Data
    let reply: String

    static func fingerprint(_ payload: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(payload)))
    }
}

/// Durable work waiting for a specific conversation. Agent IDs, unlike engineer IDs, last
/// only for a single activation. A late exit can never settle the next correction.
struct OrchestratorDelivery: Codable, Sendable {
    var agent = AgentID()
    let assignment: AssignmentID?
    let attempt: AttemptID?
    let prompt: String
    var session: String
    let folder: String
    var model: String?
    var delivered = false
    var reviewEvent = false
    var cancelled = false
}

struct OrchestratorTeam: Codable {
    var summary: OrchestratorSummary
    var engineers: [OrchestratorEngineer] = []
    var initiatives: [OrchestratorInitiative] = []
    var assignments: [OrchestratorAssignment] = []
    var turns: [OrchestratorDelivery] = []
    var receipts: [UUID: OrchestratorReceipt] = [:]
    var learning = OrchestratorLearning()
    var observedModels: [AttemptID: String] = [:]
    var leadSession = UUID().uuidString.lowercased()
    var held = false
    /// Folder keys of engineers that may still be writing, by assignment. Absent in older stores.
    var writerFolders: [String: [String]]?
    var writerMarkers: [String: UUID]?
    var writerBoots: [String: UUID]?
    /// The last accepted viewer instruction, excluding intervening worker events.
    var directionRevision: Int?
    var updates: [AssignmentID] = []
    /// Unanswered report attempts get at most one reminder once the team is idle.
    var awaitingVerdict: [AssignmentID: AttemptID]?

    static func text(_ text: String, max: Int = 16_384) throws -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= max else {
            throw OrchestrationError("Expected nonempty text of at most \(max) bytes.")
        }
        return NativeRedaction.projectData(value)
    }

    func index(_ id: AssignmentID) throws -> Int {
        guard let i = assignments.firstIndex(where: { $0.id == id }) else {
            throw OrchestrationError("This assignment does not belong to the team.")
        }
        return i
    }

    func permits(_ work: OrchestratorAssignment) -> Bool {
        !summary.stopped && !held && !initiatives.contains(where: { $0.id == work.initiativeID && $0.stopped })
    }

    mutating func accept(_ request: OrchestratorRequest, folder: String) throws -> [OrchestratorEntry] {
        switch request {
        case .message(_, _, _, let raw):
            let text = try Self.text(raw)
            guard !summary.stopped else { throw OrchestrationError("This team is stopped. Say resume to restart it.") }
            held = false
            turns.append(.init(assignment: nil, attempt: nil, prompt: text, session: leadSession, folder: folder))
            return [.init(kind: .person, text: text)]
        case .stop(_, _, _, let initiative):
            let target = try setStop(true, initiative: initiative)
            let affected = Set(assignments.filter { initiative == nil || $0.initiativeID == initiative }.map(\.id))
            updates.removeAll { affected.contains($0) }
            awaitingVerdict = awaitingVerdict?.filter { !affected.contains($0.key) }
            turns.removeAll { turn in
                !turn.delivered && (initiative == nil || turn.assignment.map(affected.contains) == true)
            }
            for i in turns.indices where initiative == nil || turns[i].assignment.map(affected.contains) == true {
                turns[i].cancelled = true
            }
            for i in assignments.indices where affected.contains(assignments[i].id) {
                switch assignments[i].phase {
                case .running:
                    assignments[i].phase = .stopping; assignments[i].detail = "Waiting for interruption"
                case .queued, .waiting:
                    assignments[i].phase = .stopped; assignments[i].detail = "Stopped before launch"
                default: continue
                }
            }
            return [.init(kind: .person, text: "Stop \(target)"), .init(kind: .progress, text: "New work blocked for \(target).")]
        case .resume(_, _, _, let initiative):
            guard !assignments.contains(where: { ($0.phase == .stopping || $0.phase == .unknown) && (initiative == nil || $0.initiativeID == initiative) }),
                  !(initiative == nil && summary.stopped && turns.contains(where: \.delivered)) else {
                throw OrchestrationError("Wait for confirmation that earlier work has stopped.")
            }
            let target = try setStop(false, initiative: initiative)
            return [.init(kind: .person, text: "Resume \(target)"), .init(kind: .progress, text: "Ready for new instructions. Earlier work was not replayed.")]
        case .read, .history, .list: throw OrchestrationError("Expected a direction, not a read.")
        }
    }

    private mutating func setStop(_ stopped: Bool, initiative: InitiativeID?) throws -> String {
        guard let initiative else {
            summary.stopped = stopped
            if !stopped { held = false }
            return "the team"
        }
        guard let i = initiatives.firstIndex(where: { $0.id == initiative }) else {
            throw OrchestrationError("That initiative is no longer available.")
        }
        initiatives[i].stopped = stopped
        return initiatives[i].title
    }

    mutating func delegate(_ command: OrchestratorTool, spaces: [Space]) throws -> OrchestratorEntry {
        let assignment: OrchestratorAssignment
        let instruction: String
        let folder: String
        switch command {
        case let .assign(_, rawName, expertise, group, spaceID, title, prompt, model):
            let name = try Self.text(rawName, max: 128)
            guard let space = spaces.first(where: { !$0.hidden && $0.id == spaceID }) else {
                throw OrchestrationError("Select a current Space on this Mac.")
            }
            folder = space.path
            let engineer: OrchestratorEngineer
            if let current = engineers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                engineer = current
            } else {
                engineer = .init(name: name, expertise: try Self.text(expertise, max: 2_048))
                engineers.append(engineer)
            }
            var initiative: InitiativeID?
            if let group {
                let title = try Self.text(group, max: 160)
                if let item = initiatives.first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
                    initiative = item.id
                } else {
                    let item = OrchestratorInitiative(title: title)
                    initiatives.append(item); initiative = item.id
                }
            }
            assignment = .init(engineerID: engineer.id, initiativeID: initiative, spaceID: spaceID,
                               title: try Self.text(title, max: 256), model: try model.map { try Self.text($0, max: 256) })
            assignments.append(assignment)
            instruction = prompt
        case let .followUp(_, id, prompt, model):
            let i = try index(id)
            guard [.reported, .verified, .failed, .stopped].contains(assignments[i].phase),
                  let space = spaces.first(where: { !$0.hidden && $0.id == assignments[i].spaceID }) else {
                throw OrchestrationError("Follow up only after this attempt settles in its original Space.")
            }
            folder = space.path
            if assignments[i].phase == .reported, let actual = observedModels[assignments[i].attemptID] {
                learning.record(assignment: id, attempt: assignments[i].attemptID, task: assignments[i].title,
                                model: actual, verified: false)
            }
            // A lead can correct a report in the same turn in which it arrived. Do not
            // re-label the old review notification with the correction’s new attempt ID.
            updates.removeAll { $0 == id }
            awaitingVerdict?[id] = nil
            turns.removeAll { $0.assignment == id && !$0.delivered }
            assignments[i].attemptID = .init(); assignments[i].phase = .queued
            assignments[i].check = nil
            assignments[i].updatedAt = Date(); assignments[i].detail = "Queued correction"
            if let model { assignments[i].model = try Self.text(model, max: 256) }
            assignment = assignments[i]; instruction = prompt
        default: throw OrchestrationError("Expected an assignment or correction.")
        }
        guard permits(assignment) else { throw OrchestrationError("The person stopped this work.") }
        let text = try Self.text(instruction)
        turns.append(.init(assignment: assignment.id, attempt: assignment.attemptID, prompt: text,
                           session: assignment.id.rawValue, folder: folder, model: assignment.model))
        return .init(kind: .instruction, text: text, assignmentID: assignment.id, attemptID: assignment.attemptID)
    }

    mutating func review(_ id: AssignmentID, attempt: AttemptID, evidence: String,
                         outcome: OrchestratorAssignment.Check?) throws -> OrchestratorEntry {
        let i = try index(id)
        guard permits(assignments[i]), assignments[i].attemptID == attempt, assignments[i].phase == .reported,
              let outcome else {
            throw OrchestrationError("Review needs a settled result and a verdict for this exact attempt.")
        }
        let passed = outcome == .passed
        guard !passed || assignments[i].check == .passed else {
            throw OrchestrationError("This attempt lacks passing evidence. Request a correction with fresh checks.")
        }
        let text = try Self.text(evidence, max: 4_096)
        updates.removeAll { $0 == id }
        awaitingVerdict?[id] = nil
        assignments[i].phase = passed ? .verified : .failed
        assignments[i].detail = passed ? "Verified" : outcome == .failed ? "Review failed" : "Review inconclusive"
        assignments[i].updatedAt = Date()
        if let actual = observedModels[attempt] {
            learning.record(assignment: id, attempt: attempt, task: assignments[i].title, model: actual, verified: passed)
        }
        return .init(kind: passed ? .evidence : .failure, text: text, assignmentID: id, attemptID: attempt)
    }

    /// A host restart is not a new instruction. Never replay a possibly delivered prompt.
    mutating func interruptForRestart() -> [OrchestratorEntry] {
        guard !turns.isEmpty || !updates.isEmpty else { return [] }
        held = true
        for i in assignments.indices {
            switch assignments[i].phase {
            case .queued, .waiting: assignments[i].phase = .stopped; assignments[i].detail = "Held after restart"
            case .running, .stopping: assignments[i].phase = .unknown; assignments[i].detail = "Interrupted; outcome not confirmed"
            default: continue
            }
        }
        // Never reopen a pi session whose previous process might still be live.
        if turns.contains(where: { $0.assignment == nil && $0.delivered }) {
            leadSession = UUID().uuidString.lowercased()
        }
        turns.removeAll(); updates.removeAll(); awaitingVerdict = nil
        return [.init(kind: .failure, text: "The host restarted. Earlier work was not replayed.")]
    }
}
