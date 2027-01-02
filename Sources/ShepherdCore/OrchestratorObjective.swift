import Foundation

/// A persistent goal tracked by an Orchestrator across worker turns, work-list trims, and restarts.
/// Groups related assignments explicitly and distinguishes research-only work from fix objectives
/// that require an actual merged change before resolving as done.
public struct OrchestratorObjective: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        /// Requires a verified merged change before it can be finished as `.done`.
        /// A finished research thread or closed (unmerged) pull request alone cannot resolve it.
        case fix
        /// Investigation or research only; may finish as `.done` once research completes.
        case research
    }

    public enum State: String, Codable, Hashable, Sendable {
        case open
        case needsYou = "needs_you"
        case done
        case stopped

        public var isOpen: Bool { self == .open || self == .needsYou }
    }

    public static let maxTitleLength = 200
    public static let maxGoalLength = 2000
    public static let maxItemLength = 240
    public static let maxSteps = 40
    public static let maxBlockers = 20

    /// Short per-lead identifier, for people and models to say: "O1".
    public let id: Int
    public var title: String
    /// Original goal from the person, preserved across trim and restart.
    public var goal: String
    public var kind: Kind
    public var state: State
    /// Linked work numbers (W IDs), preserved even after settled rows trim out of `OrchestratorLead.work`.
    public var workIDs: [Int]
    /// Linked change work numbers confirmed merged by GitHub while linked, preserved across trim and restart.
    public var mergedWorkIDs: [Int]
    /// Linked non-change work numbers confirmed completed while linked, preserved across trim and restart.
    public var completedWorkIDs: [Int]
    /// Attempted steps taken toward this objective, oldest first, capped at `maxSteps`.
    public var attemptedSteps: [String]
    /// Remaining blockers currently holding this objective back.
    public var blockers: [String]
    /// Next authorized action planned for this objective, if any.
    public var nextAction: String?
    /// Short resolution or waiting note set by `finishObjective`.
    public var note: String?
    /// True once the lead has been reminded of this unresolved objective in its current stretch.
    public var reminded: Bool {
        didSet { if !reminded { reminderID = nil } }
    }
    /// Durable operation ID of an in-flight objective reminder for restart deduplication.
    public var reminderID: UUID?
    /// Set by Stop All: keeps reminders disarmed across unrelated person messages and restarts
    /// until explicit authorized resumption (Resume, new linked work, or reopen).
    public var stoppedByPerson: Bool?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int,
        title: String,
        goal: String,
        kind: Kind = .fix,
        state: State = .open,
        workIDs: [Int] = [],
        mergedWorkIDs: [Int] = [],
        completedWorkIDs: [Int] = [],
        attemptedSteps: [String] = [],
        blockers: [String] = [],
        nextAction: String? = nil,
        note: String? = nil,
        reminded: Bool = false,
        reminderID: UUID? = nil,
        stoppedByPerson: Bool? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.title = title
        self.goal = goal
        self.kind = kind
        self.state = state
        self.workIDs = workIDs
        self.mergedWorkIDs = mergedWorkIDs
        self.completedWorkIDs = completedWorkIDs
        self.attemptedSteps = attemptedSteps
        self.blockers = blockers
        self.nextAction = nextAction
        self.note = note
        self.reminded = reminded
        self.reminderID = reminderID
        self.stoppedByPerson = stoppedByPerson
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, goal, kind, state, workIDs, mergedWorkIDs, completedWorkIDs
        case attemptedSteps, blockers, nextAction, note, reminded, reminderID, stoppedByPerson, createdAt, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        goal = try c.decodeIfPresent(String.self, forKey: .goal) ?? title
        // A kind or state from a newer build must not drop the lead.
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .fix
        state = (try? c.decodeIfPresent(State.self, forKey: .state)) ?? .stopped
        workIDs = try c.decodeIfPresent([Int].self, forKey: .workIDs) ?? []
        mergedWorkIDs = try c.decodeIfPresent([Int].self, forKey: .mergedWorkIDs) ?? []
        completedWorkIDs = try c.decodeIfPresent([Int].self, forKey: .completedWorkIDs) ?? []
        attemptedSteps = try c.decodeIfPresent([String].self, forKey: .attemptedSteps) ?? []
        blockers = try c.decodeIfPresent([String].self, forKey: .blockers) ?? []
        nextAction = try c.decodeIfPresent(String.self, forKey: .nextAction)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        reminded = try c.decodeIfPresent(Bool.self, forKey: .reminded) ?? false
        reminderID = try c.decodeIfPresent(UUID.self, forKey: .reminderID)
        stoppedByPerson = try c.decodeIfPresent(Bool.self, forKey: .stoppedByPerson)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    mutating func appendStep(_ raw: String) {
        let line = Self.normalizeItem(raw)
        guard !line.isEmpty else { return }
        if attemptedSteps.last == line { return }
        attemptedSteps.append(line)
        if attemptedSteps.count > Self.maxSteps {
            attemptedSteps.removeFirst(attemptedSteps.count - Self.maxSteps)
        }
    }

    static func normalizeItem(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return String(trimmed.prefix(maxItemLength))
    }

    static func normalizeList(_ values: [String], limit: Int) -> [String] {
        var result: [String] = []
        for raw in values {
            let item = normalizeItem(raw)
            if !item.isEmpty { result.append(item) }
        }
        if result.count > limit {
            return Array(result.suffix(limit))
        }
        return result
    }
}

extension OrchestratorWork {
    /// Independent GitHub-confirmed merge on a change assignment, never quarantined.
    var isVerifiedMergedChange: Bool {
        kind == .change && state == .merged && !needsOutcomeValidation && pullRequest?.merged == true
    }

    /// Confirmed completion on a non-change assignment, never quarantined.
    var isCompletedNonChange: Bool {
        kind != .change && state == .done && !needsOutcomeValidation
    }
}

extension OrchestratorLead {
    public static let settledObjectiveLimit = 40
    static let objectiveReceiptLimit = 256

    public func objective(_ id: Int) -> OrchestratorObjective? {
        objectives.first { $0.id == id }
    }

    func objectiveIndex(_ id: Int) -> Int? {
        objectives.firstIndex { $0.id == id }
    }

    /// Creates a new persistent objective and optionally links existing work items to it.
    /// Idempotent when `callID` is supplied: a retry with the same `callID` returns the prior
    /// objective number without duplicating the objective or re-applying steps.
    /// Retroactively linking already-merged or already-done work groups it for history only
    /// and never credits delivery toward resolving the new objective.
    @discardableResult
    public mutating func createObjective(
        title: String,
        goal: String,
        kind: OrchestratorObjective.Kind = .fix,
        workIDs: [Int] = [],
        attemptedSteps: [String] = [],
        addStep: String? = nil,
        blockers: [String] = [],
        nextAction: String? = nil,
        callID: String? = nil,
        at now: Date
    ) throws(OrchestratorRefusal) -> Int {
        if let callID {
            guard !callID.isEmpty, callID.utf8.count <= 1024 else {
                throw OrchestratorRefusal("Invalid objective receipt.")
            }
            if let prior = objectiveReceipts?[Self.receiptKey(callID)] {
                guard prior > 0, prior < nextObjectiveNumber else {
                    throw OrchestratorRefusal("Invalid objective receipt.")
                }
                return prior
            }
        }
        let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(OrchestratorObjective.maxTitleLength))
        let cleanGoal = String(goal.trimmingCharacters(in: .whitespacesAndNewlines).prefix(OrchestratorObjective.maxGoalLength))
        guard !cleanTitle.isEmpty, !cleanGoal.isEmpty else {
            throw OrchestratorRefusal("Give the objective a title and the original goal.")
        }
        guard nextObjectiveNumber < Int.max - 1 else {
            throw OrchestratorRefusal("Invalid objective number.")
        }
        let orderedWork = try validatedWorkLinks(workIDs, forObjective: nil)
        let id = nextObjectiveNumber
        nextObjectiveNumber += 1

        for wid in orderedWork {
            if let idx = work.firstIndex(where: { $0.id == wid }) {
                work[idx].objectiveID = id
            }
        }
        let cleanNext = nextAction.map(OrchestratorObjective.normalizeItem).flatMap { $0.isEmpty ? nil : $0 }
        var objective = OrchestratorObjective(
            id: id,
            title: cleanTitle,
            goal: cleanGoal,
            kind: kind,
            state: .open,
            workIDs: orderedWork,
            mergedWorkIDs: [],
            completedWorkIDs: [],
            attemptedSteps: OrchestratorObjective.normalizeList(attemptedSteps, limit: OrchestratorObjective.maxSteps),
            blockers: OrchestratorObjective.normalizeList(blockers, limit: OrchestratorObjective.maxBlockers),
            nextAction: cleanNext,
            note: nil,
            reminded: false,
            reminderID: nil,
            stoppedByPerson: nil,
            createdAt: now,
            updatedAt: now
        )
        if let addStep {
            objective.appendStep(addStep)
        }
        objectives.append(objective)
        if let callID {
            var receipts = objectiveReceipts ?? [:]
            receipts[Self.receiptKey(callID)] = id
            if receipts.count > Self.objectiveReceiptLimit {
                let keep = Set(receipts.sorted { $0.value > $1.value }.prefix(Self.objectiveReceiptLimit).map(\.key))
                receipts = receipts.filter { keep.contains($0.key) }
            }
            objectiveReceipts = receipts
        }
        return id
    }

    /// Updates an existing objective's tracked goal, steps, blockers, next action, or linked work.
    /// Downgrading a `.fix` objective to `.research` is refused so merge proof cannot be bypassed.
    /// Metadata-only edits do not re-arm a consumed reminder or lift a Stop All disarm.
    public mutating func updateObjective(
        _ id: Int,
        title: String? = nil,
        goal: String? = nil,
        kind: OrchestratorObjective.Kind? = nil,
        linkWork: [Int]? = nil,
        attemptedSteps: [String]? = nil,
        addStep: String? = nil,
        blockers: [String]? = nil,
        nextAction: String? = nil,
        reopen: Bool = false,
        at now: Date
    ) throws(OrchestratorRefusal) {
        guard let index = objectiveIndex(id) else {
            throw OrchestratorRefusal("There is no O\(id).")
        }
        guard objectives[index].state.isOpen else {
            throw OrchestratorRefusal("O\(id) is already \(objectives[index].state.rawValue). Create a new objective for new work.")
        }
        if let kind, objectives[index].kind == .fix, kind == .research {
            throw OrchestratorRefusal("Cannot change fix objective O\(id) to research. Finish O\(id) as stopped or needs_you, or create a separate research objective.")
        }
        if reopen {
            if objectives[index].state == .needsYou {
                objectives[index].state = .open
                objectives[index].note = nil
            }
            objectives[index].stoppedByPerson = nil
            objectives[index].reminded = false
        }

        if let linkWork, !linkWork.isEmpty {
            let valid = try validatedWorkLinks(linkWork, forObjective: id)
            var linkedAnyOpen = false
            for wid in valid {
                if let wIdx = work.firstIndex(where: { $0.id == wid }) {
                    work[wIdx].objectiveID = id
                    if !objectives[index].workIDs.contains(wid) {
                        objectives[index].workIDs.append(wid)
                        if work[wIdx].state.isOpen { linkedAnyOpen = true }
                    }
                }
            }
            // Only linking active/open work authorizes fresh follow-through; retroactively linking
            // already-settled work never earns delivery credit or lifts a Stop All disarm.
            if linkedAnyOpen {
                objectives[index].stoppedByPerson = nil
                objectives[index].reminded = false
            }
        }

        if let title {
            let clean = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(OrchestratorObjective.maxTitleLength))
            guard !clean.isEmpty else { throw OrchestratorRefusal("Objective title cannot be empty.") }
            objectives[index].title = clean
        }
        if let goal {
            let clean = String(goal.trimmingCharacters(in: .whitespacesAndNewlines).prefix(OrchestratorObjective.maxGoalLength))
            guard !clean.isEmpty else { throw OrchestratorRefusal("Objective goal cannot be empty.") }
            objectives[index].goal = clean
        }
        if let kind {
            objectives[index].kind = kind
        }
        if let attemptedSteps {
            objectives[index].attemptedSteps = OrchestratorObjective.normalizeList(attemptedSteps, limit: OrchestratorObjective.maxSteps)
        }
        if let addStep {
            objectives[index].appendStep(addStep)
        }
        if let blockers {
            objectives[index].blockers = OrchestratorObjective.normalizeList(blockers, limit: OrchestratorObjective.maxBlockers)
        }
        if let nextAction {
            let clean = OrchestratorObjective.normalizeItem(nextAction)
            objectives[index].nextAction = clean.isEmpty ? nil : clean
        }
        objectives[index].updatedAt = now
    }

    /// Settles an objective as `done`, `stopped`, or `needs_you`.
    /// A `.fix` objective cannot be marked `.done` without a verified merged change delivered while
    /// linked to this objective and with no open linked work: a finished research thread, closed
    /// unmerged pull request, quarantined Fleet result, or retroactively linked old merge cannot resolve it.
    public mutating func finishObjective(
        _ id: Int,
        _ outcome: OrchestratorObjective.State,
        note: String,
        at now: Date
    ) throws(OrchestratorRefusal) {
        guard let index = objectiveIndex(id) else {
            throw OrchestratorRefusal("There is no O\(id).")
        }
        guard [.done, .stopped, .needsYou].contains(outcome) else {
            throw OrchestratorRefusal("Invalid objective outcome.")
        }
        let cleanNote = OrchestratorWork.firstLine(note)
        guard !cleanNote.isEmpty else {
            throw OrchestratorRefusal("Provide a short note explaining the outcome for O\(id).")
        }
        guard objectives[index].state.isOpen else {
            throw OrchestratorRefusal("O\(id) is already \(objectives[index].state.rawValue).")
        }
        if outcome == .done {
            let obj = objectives[index]
            let linked = obj.workIDs.compactMap { self[$0] }
            let open = linked.filter(\.state.isOpen)
            if !open.isEmpty {
                let names = open.map { "W\($0.id)" }.joined(separator: ", ")
                throw OrchestratorRefusal("O\(id) still has open work (\(names)). Finish or settle that work first, or mark O\(id) needs_you or stopped.")
            }
            if linked.contains(where: \.needsOutcomeValidation) {
                throw OrchestratorRefusal("O\(id) has unverified Fleet work. Wait for verification before marking it done.")
            }
            switch obj.kind {
            case .fix:
                guard !obj.mergedWorkIDs.isEmpty else {
                    throw OrchestratorRefusal("O\(id) is a fix objective and cannot be marked done without a merged change delivered for this objective. A finished research thread, closed pull request, or unrelated prior merge does not resolve a fix. Dispatch a fix, or finish O\(id) as stopped or needs_you.")
                }
            case .research:
                let hasCompleted = !obj.completedWorkIDs.isEmpty || !obj.mergedWorkIDs.isEmpty
                guard hasCompleted else {
                    throw OrchestratorRefusal("O\(id) has no completed work delivered for this objective yet. Finish a research thread first, or finish O\(id) as stopped or needs_you.")
                }
            }
        }
        objectives[index].state = outcome
        objectives[index].note = cleanNote
        objectives[index].reminded = false
        objectives[index].reminderID = nil
        objectives[index].stoppedByPerson = nil
        if outcome == .done {
            objectives[index].blockers = []
            objectives[index].nextAction = nil
        } else if outcome == .stopped {
            objectives[index].nextAction = nil
        }
        objectives[index].updatedAt = now
        trimObjectives()
    }

    // MARK: Internal hooks from work lifecycle

    func validateObjectiveForLink(_ objectiveID: Int) throws(OrchestratorRefusal) {
        guard let obj = objective(objectiveID) else {
            throw OrchestratorRefusal("There is no O\(objectiveID).")
        }
        guard obj.state.isOpen else {
            throw OrchestratorRefusal("O\(objectiveID) is already \(obj.state.rawValue). Create a new objective for new work.")
        }
    }

    mutating func attachWork(_ workID: Int, toObjective objectiveID: Int, at now: Date) {
        guard let index = objectiveIndex(objectiveID) else { return }
        if !objectives[index].workIDs.contains(workID) {
            objectives[index].workIDs.append(workID)
        }
        objectives[index].stoppedByPerson = nil
        objectives[index].reminded = false
        objectives[index].updatedAt = now
    }

    mutating func recordObjectiveWorkEvent(
        workID: Int,
        step: String? = nil,
        merged: Bool = false,
        completedNonChange: Bool = false,
        revokeDeliveryCredit: Bool = false,
        rearmReminder: Bool = false,
        at now: Date
    ) {
        guard let oid = self[workID]?.objectiveID, let index = objectiveIndex(oid) else { return }
        if !objectives[index].workIDs.contains(workID) {
            objectives[index].workIDs.append(workID)
        }
        if revokeDeliveryCredit {
            objectives[index].mergedWorkIDs.removeAll { $0 == workID }
            objectives[index].completedWorkIDs.removeAll { $0 == workID }
        }
        if merged, !objectives[index].mergedWorkIDs.contains(workID) {
            objectives[index].mergedWorkIDs.append(workID)
        }
        if completedNonChange, !objectives[index].completedWorkIDs.contains(workID) {
            objectives[index].completedWorkIDs.append(workID)
        }
        if let step {
            objectives[index].appendStep(step)
        }
        if rearmReminder && objectives[index].state == .open && objectives[index].stoppedByPerson != true {
            objectives[index].reminded = false
        }
        objectives[index].updatedAt = now
    }

    /// Stop All disarms every open objective across unrelated person messages, restarts, and stale ACKs
    /// until explicit authorized resumption (`resume`, new linked work, or `reopen`).
    mutating func disarmObjectivesForStop() {
        for i in objectives.indices {
            objectives[i].reminderID = nil
            if objectives[i].state.isOpen {
                objectives[i].reminded = true
                objectives[i].stoppedByPerson = true
            }
        }
    }

    /// Explicit person Resume re-authorizes open objectives stopped by Stop All.
    mutating func resumeObjectivesAfterStop() {
        for i in objectives.indices where objectives[i].stoppedByPerson == true {
            objectives[i].stoppedByPerson = nil
            if objectives[i].state == .open {
                objectives[i].reminded = false
            }
        }
    }

    mutating func trimObjectives() {
        let protected = protectedObjectiveIDs()
        let settled = objectives.filter { !$0.state.isOpen && !protected.contains($0.id) }
        guard settled.count > Self.settledObjectiveLimit else { return }
        let old = Set(settled.prefix(settled.count - Self.settledObjectiveLimit).map(\.id))
        objectives.removeAll { old.contains($0.id) }
    }

    /// Settled objectives (`done` or `stopped`) with no pending/open/unheard/review-protected/parked work.
    public var clearablePastObjectives: [OrchestratorObjective] {
        let protected = protectedObjectiveIDs()
        return objectives.filter { !$0.state.isOpen && !protected.contains($0.id) }
    }

    /// Total clearable history across settled work rows and settled objectives.
    public var clearablePastCount: Int {
        clearablePastWork.count + clearablePastObjectives.count
    }

    /// True when Clear Past Work has at least one settled work row or settled objective to drop.
    public var hasClearablePastWork: Bool {
        !clearablePastWork.isEmpty || !clearablePastObjectives.isEmpty
    }

    private func protectedObjectiveIDs() -> Set<Int> {
        let unheard = Set(updates.map(\.work))
        return Set(work.filter {
            $0.state.isOpen || ($0.state == .stopped && $0.detail == Self.stoppedByPerson)
                || unheard.contains($0.id) || $0.reviewProtected || $0.reviewOperations?.isEmpty == false
                || $0.needsOutcomeValidation
        }.compactMap(\.objectiveID))
    }

    // MARK: Unresolved objective follow-through

    /// True when at least one linked work item (or its active reviewer) is actively running,
    /// queued to start, verifying a Fleet outcome, or waiting on the person.
    public func hasActiveWork(for objective: OrchestratorObjective) -> Bool {
        for wid in objective.workIDs {
            guard let item = self[wid] else { continue }
            if item.needsOutcomeValidation { return true }
            switch item.state {
            case .working, .needsYou:
                return true
            case .waiting:
                if !isBlockedByDeadDependency(item) { return true }
            case .inReview:
                if let reviewer = pendingReviewer(for: wid),
                   reviewer.state == .working || (reviewer.state == .waiting && !isBlockedByDeadDependency(reviewer)) {
                    return true
                }
            case .failed, .done, .merged, .stopped:
                continue
            }
        }
        return false
    }

    private func isBlockedByDeadDependency(_ item: OrchestratorWork) -> Bool {
        var pending = item.after
        var visited = Set<Int>()
        while let dep = pending.popLast() {
            guard visited.insert(dep).inserted, let earlier = self[dep] else { continue }
            switch earlier.state {
            case .failed, .stopped: return true
            case .waiting: pending += earlier.after
            default: continue
            }
        }
        return false
    }

    var unattendedObjectiveIndices: [Int] {
        guard !stopped, updates.isEmpty else { return [] }
        return objectives.indices.filter {
            let obj = objectives[$0]
            return obj.state == .open && !obj.reminded && obj.stoppedByPerson != true && !hasActiveWork(for: obj)
        }
    }

    /// Open objectives with no active work that have not yet been reminded in this stretch.
    public var objectivesAwaitingAttention: [OrchestratorObjective] {
        unattendedObjectiveIndices.map { objectives[$0] }
    }

    private func validatedWorkLinks(_ ids: [Int], forObjective target: Int?) throws(OrchestratorRefusal) -> [Int] {
        var ordered: [Int] = []
        var seen = Set<Int>()
        for wid in ids {
            guard let item = self[wid] else {
                throw OrchestratorRefusal("There is no W\(wid) to link.")
            }
            if let existing = item.objectiveID, existing != target {
                throw OrchestratorRefusal("W\(wid) is already linked to O\(existing).")
            }
            if seen.insert(wid).inserted {
                ordered.append(wid)
            }
        }
        return ordered
    }
}
