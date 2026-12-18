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
    /// Only worker operations need this binding. Older receipts have no trustworthy attempt.
    var attempt: AttemptID?
    var rejection: String?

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
    /// Changes only when the owner places an automatic writer in its worktree, in the commit that delivers it.
    var folder: String
    var model: String?
    /// The turn's reasoning level, pinned with `model` when queued. Absent on older stores.
    var thinking: String?
    var serviceTier: ServiceTier?
    var delivered = false
    var reviewEvent = false
    var cancelled = false
}

/// The lead's model, reasoning level and speed. Engineers never read it.
struct LeadChoice: Equatable, Sendable {
    var model: String?
    var thinking: String?
    var serviceTier: ServiceTier?
}

/// Where a writer assigned without an explicit checkout choice runs. `pending` until it is first eligible to start.
enum AutomaticCheckout: String, Codable, Sendable {
    case pending, shared, isolated
}

struct OrchestratorTeam: Codable {
    var summary: OrchestratorSummary
    var engineers: [OrchestratorEngineer] = []
    var initiatives: [OrchestratorInitiative] = []
    var assignments: [OrchestratorAssignment] = []
    var turns: [OrchestratorDelivery] = []
    var receipts: [UUID: OrchestratorReceipt] = [:]
    /// Entries retain a readable note for older clients. Its presence alone is not
    /// proof of an attachment: someone may have typed those exact words.
    private(set) var imageCounts: [UUID: Int]?
    var learning = OrchestratorLearning()
    var observedModels: [AttemptID: String] = [:]
    var leadSession = UUID().uuidString.lowercased()
    var held = false
    /// Folder keys of engineers that may still be writing, by assignment. Absent in older stores.
    var writerFolders: [String: [String]]?
    var writerMarkers: [String: UUID]?
    var writerBoots: [String: UUID]?
    /// Private folder identities survive release of the writer reservation, for corrections.
    var isolations: [String: OrchestratorIsolation]?
    /// Writers assigned without an explicit checkout choice. The owner settles each one, durably and before its launch,
    /// and every later attempt keeps that checkout. Absent for readers, explicit choices and older records, which keep
    /// the assignment's stored `isolated` (absent: the shared checkout).
    var automaticCheckouts: [String: AutomaticCheckout]?
    /// The last accepted viewer instruction, excluding intervening worker events.
    var directionRevision: Int?
    /// Revision before a run of activity-only records. A lead's own token usage is logged between
    /// its inspection and its next tool call, but cannot change a scheduling decision.
    var scheduleRevision: Int?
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

    /// A passed verdict, from an engineer or the lead, whose own text ends on a failing result
    /// is a mislabel, not a pass. Only the last current result counts, so a corrected pass that
    /// cites an earlier failure still stands. Anything unclear is accepted: this is a guard
    /// against an obvious contradiction, not a judge of the evidence.
    static func rejectContradictedPass(_ text: String) throws {
        guard EvidenceReading.endsInFailure(text) else { return }
        throw OrchestrationError("This passed verdict contradicts its evidence, which ends in a failing test or nonzero exit. Record the outcome as failed, or rerun and report the final passing result.")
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
            return try acceptMessage(raw, imageCount: 0, choice: nil, folder: folder)
        case .compose:
            // The owner validates the lead's choice against the catalog and calls `acceptMessage` itself.
            throw OrchestrationError("Expected a direction, not a composed message.")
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
        case let .schedule(_, _, expected, action): return [try schedule(action, expectedRevision: expected)]
        case .read, .history, .list: throw OrchestrationError("Expected a direction, not a read.")
        }
    }

    /// A person's message to the lead. The turn is pinned to the lead's choice as of now, so a later change
    /// never moves a queued message. `choice` is the already validated whole choice that replaces the summary's
    /// (a nil member is the host default); nil keeps the summary's. The transcript keeps the words and a plain note of how many images came with them.
    mutating func acceptMessage(_ raw: String, imageCount: Int, choice: LeadChoice?, folder: String) throws -> [OrchestratorEntry] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty && imageCount > 0 ? "" : try Self.text(raw)
        guard !summary.stopped else { throw OrchestrationError("This team is stopped. Say resume to restart it.") }
        held = false
        if let choice { (summary.model, summary.thinking, summary.serviceTier) = (choice.model, choice.thinking, choice.serviceTier) }
        turns.append(.init(assignment: nil, attempt: nil, prompt: text, session: leadSession, folder: folder,
                           model: summary.model, thinking: summary.thinking, serviceTier: summary.serviceTier))
        let shown = imageCount > 0 ? (text.isEmpty ? "" : text + "\n\n") + OrchestratorImages.note(imageCount) : text
        let entry = OrchestratorEntry(kind: .person, text: shown)
        if imageCount > 0 {
            if imageCounts == nil { imageCounts = [:] }
            imageCounts?[entry.id] = imageCount
        }
        return [entry]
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

    /// Unlike free text, a model ID must never be trimmed, redacted into another ID or fuzzy-matched.
    private static func pin(_ model: String) throws -> String {
        let parts = model.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }), !model.contains(where: \.isNewline),
              try text(model, max: 256) == model else {
            throw OrchestrationError("Use the exact provider/id from orchestrator_team.")
        }
        return model
    }

    mutating func delegate(_ command: OrchestratorTool, spaces: [Space], directory: URL,
                           selectModel: (OrchestratorAssignment, OrchestratorLearning) throws -> String?) throws -> OrchestratorEntry {
        let assignment: OrchestratorAssignment
        let instruction: String
        let folder: String
        switch command {
        case let .assign(_, rawName, expertise, group, spaceID, title, prompt, model, readOnly, thinking, isolated, schedule):
            guard isolated != true || readOnly != true else {
                throw OrchestrationError("Choose either a read-only assignment or an isolated writer, not both.")
            }
            let name = try Self.text(rawName, max: 128)
            guard let space = spaces.first(where: { !$0.hidden && $0.id == spaceID }) else {
                throw OrchestrationError("Select a current Space on this Mac.")
            }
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
            var job = OrchestratorAssignment(engineerID: engineer.id, initiativeID: initiative, spaceID: spaceID,
                                             title: try Self.text(title, max: 256), model: try model.map(Self.pin),
                                             readOnly: readOnly == true ? true : nil, thinking: thinking)
            if isolated == nil, readOnly != true {
                if automaticCheckouts == nil { automaticCheckouts = [:] }
                automaticCheckouts?[job.id.rawValue] = .pending
            }
            if isolated == true {
                let isolation = try OrchestratorIsolation(source: space.path, assignment: job.id, directory: directory)
                job.isolated = true
                if isolations == nil { isolations = [:] }
                isolations?[job.id.rawValue] = isolation
                folder = isolation.worktree.path
            } else { folder = space.path }
            assignment = job
            assignments.append(assignment)
            if let schedule { try setSchedule(schedule, for: assignment.id) }
            instruction = prompt
        case let .followUp(_, id, prompt, model, thinking):
            let i = try index(id)
            guard [.reported, .verified, .failed, .stopped].contains(assignments[i].phase),
                  let space = spaces.first(where: { !$0.hidden && $0.id == assignments[i].spaceID }) else {
                throw OrchestrationError("Follow up only after this attempt settles in its original Space.")
            }
            if assignments[i].isolated == true {
                guard let isolation = isolations?[id.rawValue], isolation.source == space.path else {
                    throw OrchestrationError("The original Space changed. Inspect the retained worktree before continuing.")
                }
                folder = isolation.worktree.path
            } else { folder = space.path }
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
            if let model { assignments[i].model = try Self.pin(model) }
            if let thinking { assignments[i].thinking = thinking }
            assignment = assignments[i]; instruction = prompt
        default: throw OrchestrationError("Expected an assignment or correction.")
        }
        guard permits(assignment) else { throw OrchestrationError("The person stopped this work.") }
        let model = try selectModel(assignment, learning)
        assignments[try index(assignment.id)].model = model
        let text = try Self.text(instruction)
        turns.append(.init(assignment: assignment.id, attempt: assignment.attemptID, prompt: text,
                           session: assignment.id.rawValue, folder: folder, model: model, thinking: assignment.thinking))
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
        if passed { try Self.rejectContradictedPass(text) }
        updates.removeAll { $0 == id }
        // Waiting for independent checks isn't a failed review. Keep the attempt
        // reviewable without ever changing the engineer's own evidence or verdict.
        if outcome == .inconclusive {
            assignments[i].detail = "Review inconclusive"
            assignments[i].updatedAt = Date()
            return .init(kind: .progress, text: "Review inconclusive: " + text, assignmentID: id, attemptID: attempt)
        }
        awaitingVerdict?[id] = nil
        assignments[i].phase = passed ? .verified : .failed
        assignments[i].detail = passed ? "Verified" : "Review failed"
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

/// A separate green check cannot cancel a failure. Distinguish a previous run
/// and a documented fix from a report combining unrelated results.
enum EvidenceReading {
    private static let sentenceBreak = "([.;!?])\\s+"
    private static let history = #"\b(?:earlier|previously|before(?=\s+(?:the\s+)?(?:fix|patch|change|correction|repair)\b)|prior|originally|initially|formerly|baseline|used to)\b|\b(?:had|was|were)\s+(?:been\s+)?(?:fail|exit)"#
    private static let stillCurrent = #"\b(?:still|again|remains?|currently)\b"#
    private static let turn = #"\b(?:now|but|then|however|after(?:\s+the\s+\w+)?|re-?runs?|re-?running)\b[\s:,-]*"#
    private static let none = #"\b(?:failures?|errors?|failed)\s*[:=]\s*0\b|\b(?:0|no|zero|none)\s+(?:\w+\s+)?(?:fail\w*|errors?)\b"#
    private static let exitFailure = #"\bexit(?:s|ed|ing)?(?:\s+(?:with|code|status|value))*\s*[:=]?\s*-?[1-9]\d*\b"#
    private static let failing = [
        exitFailure,
        #"\b(?:failures?|errors?|failed)\s*[:=]\s*[1-9]\d*\b"#,
        #"\bnon-?zero\s+(?:exit|status|failure|error)"#,
        #"\b(?:exit|status)(?:\s+code)?\s*(?:of|was|:|=)?\s*non-?zero\b"#,
        #"\b[1-9]\d*\s+(?:\w+\s+)?(?:failed|failures?|failing)\b"#,
        #"\b\w{0,80}(?:test|check|build|suite|run|command|assertion|case)s?\b[^.;\n]{0,40}\b(?:fail(?:ed|s|ing|ures?)|errored|crashed)\b"#,
        #"^\s*(?:✘|✗|✖|✕|fail\b(?!\s*=\s*0\b)|failed\b|failure\b|error\b)"#,
        #"\b(?:new|current|updated) (?:code|script|version|implementation|revision|copy|build) (?:(?:also|both) )?fail(?:s|ed)?\b"#,
        #"\bactual(?: (?:result|output))?\s*[:=]\s*(?:fail(?:ed|ure)?|error)\b"#,
        #"\bnot\s+(?:pass|passing|passed|working|fixed)\b|\bno\s+(?:\w+\s+)?passing\b|\bstill\s+(?:broken|fail\w*)\b"#,
    ]
    private static let passing = [
        #"\bexit(?:s|ed|ing)?(?:\s+(?:with|code|status|value))*\s*[:=]?\s*0\b"#,
        #"\bpass(?:ed|es|ing)?\b|✔|✓|\bsucceed(?:ed|s)?\b|\bsuccessful\b|\ballclear\b"#,
    ]

    static func endsInFailure(_ text: String) -> Bool {
        var unresolved = false
        var sawPass = false
        var needsCurrentPass = false
        let broken = text.replacingOccurrences(of: sentenceBreak, with: "$1\n", options: .regularExpression)
        for line in broken.split(whereSeparator: \.isNewline) {
            let clause = line.trimmingCharacters(in: .whitespaces).lowercased()
            // A guard in a pasted shell test describes what *would* happen on failure.
            // Do not discard the rest of a listing: real command output may follow it.
            if clause.range(of: #"^(?:(?:it|(?:the )?(?:script|test|suite|test\.sh)) exits? [1-9]\d* if any (?:case|test|check) fails|\[\s*\"?\$fail\"?\s+(?:-eq|=)\s+0\s*\]\s*\|\|\s*exit [1-9]\d*)[.;]?$"#, options: .regularExpression) != nil {
                needsCurrentPass = true
                continue
            }
            guard let current = current(clause), let failed = reading(current) else { continue }
            if failed {
                // A negative control demonstrates that the regression test caught the old bug.
                // Require a separate passing result and keep any current failure binding.
                if current.range(of: #"\b(?:old|previous|original|pre-fix) (?:script|version|code|implementation|revision|copy|[\w-]+\.sh)\b"#, options: .regularExpression) != nil,
                   current.range(of: #"\b(?:but|current|updated|new|still|now|however|present|fixed|latest)\b"#, options: .regularExpression) == nil {
                    needsCurrentPass = needsCurrentPass || !sawPass
                    continue
                }
                unresolved = true
            } else if unresolved, current.range(of: #"\b(?:fixed|after the fix|with the fix|reran|rerun|retested|after fixing)\b"#, options: .regularExpression) != nil {
                unresolved = false
            }
            if !failed, !current.hasPrefix("expected") {
                needsCurrentPass = false
                sawPass = true
            }
        }
        return unresolved || needsCurrentPass
    }

    /// The part of a sentence that describes this attempt now. A sentence about an earlier run
    /// counts only from the point where it turns to the present.
    private static func current(_ line: String) -> String? {
        guard line.range(of: history, options: .regularExpression) != nil,
              line.range(of: stillCurrent, options: .regularExpression) == nil else { return line }
        var tail: String?
        var from = line.startIndex
        while let hit = line.range(of: turn, options: .regularExpression, range: from..<line.endIndex) {
            tail = String(line[hit.upperBound...]); from = hit.upperBound
        }
        return tail
    }

    private static func reading(_ line: String) -> Bool? {
        let line = line.replacingOccurrences(of: none, with: " allclear ", options: .regularExpression)
        if failing.contains(where: { line.range(of: $0, options: .regularExpression) != nil }) { return true }
        if passing.contains(where: { line.range(of: $0, options: .regularExpression) != nil }) { return false }
        return nil
    }
}
