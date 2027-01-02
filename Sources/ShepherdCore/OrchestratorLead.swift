import CryptoKit
import Foundation

/// An Orchestrator: an ordinary thread that dispatches work to other ordinary threads and lands what they make. This is what
/// its thread carries (`Agent.orchestrator`), kept in state.json and sent to every client with the rest of the state, so the
/// work list outlives the threads that did the work. Pure values: the host's `OrchestratorDesk` starts, watches and closes threads.
public struct OrchestratorLead: Codable, Hashable, Sendable {
    /// The person stopped it: nothing starts and nothing wakes the lead until they write to it again or resume it.
    public var stopped = false
    /// Oldest first. Settled work past `settledLimit` is dropped, oldest first.
    public var work: [OrchestratorWork] = []
    /// Persistent objectives tracked across work trims and restarts.
    public var objectives: [OrchestratorObjective] = []
    /// Models the person said work may move to when a provider's limit is reached, in order.
    public var fallbackModels: [String] = []
    /// What the lead hasn't been told yet. Persisted, so a restart loses none.
    public var updates: [OrchestratorUpdate] = []
    /// Threads whose settled history the person explicitly cleared: positive evidence for hiding their quiet retained
    /// rows, scoped to this lead. Missing on older states, which hide nothing.
    public var clearedThreads: Set<AgentID> = []
    /// When each work's escalations were last handled (resumed, finished, settled, cleared), by work number.
    /// A delivered needs-you/failed/stuck card at or before its work's time reads as Resolved;
    /// strictly newer escalations stay loud. Only deliberate handling advances it, never an
    /// escalation, a deletion, a trim or an unrelated update, so a handled card never goes loud
    /// again. Entries survive trim and clear so acknowledged history stays quiet; missing on
    /// older states, which fall back to the work's own movement.
    public var resolvedThrough: [Int: Date] = [:]
    private(set) var nextNumber = 1
    var nextObjectiveNumber = 1
    /// The host archives committed batches before replacing this inline tail. The
    /// witness lets it distinguish a new lead from missing or rolled-back storage.
    package var dispatchReceipts: [String: Range<Int>]?
    package var dispatchWitness: String?
    package var objectiveReceipts: [String: Int]?

    package static func receiptKey(_ id: String) -> String {
        FleetHash(of: Data(id.precomposedStringWithCanonicalMapping.utf8)).hex
    }

    public static let settledLimit = 60
    /// Reviews of one piece of work before it ships with its gaps written down, or goes to the person.
    public static let reviewLimit = 2
    /// Handling remembered per work, newest first. Evicting the oldest may flip very old
    /// handled cards loud (safe); it never hides a pending issue, which has no entry at or
    /// past its delivery. Bounds the persisted and synced index to a few kilobytes.
    public static let resolvedThroughLimit = 200

    public init() {}

    private enum CodingKeys: String, CodingKey { case stopped, work, objectives, fallbackModels, updates, clearedThreads, resolvedThrough, nextNumber, nextObjectiveNumber, dispatchReceipts, dispatchWitness, objectiveReceipts }
    private enum LegacyKeys: String, CodingKey { case dispatchCalls }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stopped = try c.decodeIfPresent(Bool.self, forKey: .stopped) ?? false
        work = try c.decodeIfPresent([OrchestratorWork].self, forKey: .work) ?? []
        // Old head counters survive trimmed reviewers but never include branch-only reviews.
        // Match retained rows against their own head, then compare with the cumulative counter.
        var linked: [Int: [String?: Int]] = [:]
        for reviewer in work {
            if let target = reviewer.reviews {
                linked[target, default: [:]][reviewer.reviewingHead, default: 0] += 1
            }
        }
        for i in work.indices {
            var charges = linked[work[i].id] ?? [:]
            for (head, rounds) in work[i].roundsByHead ?? [:] {
                charges[head] = max(charges[head] ?? 0, min(Self.reviewLimit, rounds))
            }
            work[i].reviewRounds = max(work[i].reviewRounds, charges.values.reduce(0, +))
            work[i].roundsByHead = nil
        }
        fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels) ?? []
        objectives = try c.decodeIfPresent([OrchestratorObjective].self, forKey: .objectives) ?? []
        let savedObjective = try c.decodeIfPresent(Int.self, forKey: .nextObjectiveNumber)
        let highestObjective = objectives.map(\.id).max() ?? 0
        guard highestObjective < Int.max - 1, savedObjective != Int.max else {
            throw DecodingError.dataCorruptedError(forKey: .nextObjectiveNumber, in: c, debugDescription: "Invalid objective number")
        }
        nextObjectiveNumber = max(savedObjective ?? 1, highestObjective + 1)
        objectiveReceipts = try c.decodeIfPresent([String: Int].self, forKey: .objectiveReceipts)
        for (key, oid) in objectiveReceipts ?? [:] {
            guard FleetHash(hex: key) != nil, oid > 0, oid < Int.max - 1, savedObjective == nil || oid < nextObjectiveNumber else {
                throw DecodingError.dataCorruptedError(forKey: .objectiveReceipts, in: c, debugDescription: "Invalid objective receipt")
            }
            nextObjectiveNumber = max(nextObjectiveNumber, oid + 1)
        }
        updates = try c.decodeIfPresent([OrchestratorUpdate].self, forKey: .updates) ?? []
        clearedThreads = try c.decodeIfPresent(Set<AgentID>.self, forKey: .clearedThreads) ?? []
        resolvedThrough = try c.decodeIfPresent([Int: Date].self, forKey: .resolvedThrough) ?? [:]
        pruneResolvedThrough()
        dispatchWitness = try c.decodeIfPresent(String.self, forKey: .dispatchWitness)
        if let dispatchWitness, FleetHash(hex: dispatchWitness) == nil {
            throw DecodingError.dataCorruptedError(forKey: .dispatchWitness, in: c, debugDescription: "Invalid receipt witness")
        }
        dispatchReceipts = try c.decodeIfPresent([String: Range<Int>].self, forKey: .dispatchReceipts)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if let calls = try legacy.decodeIfPresent([String: [Int]].self, forKey: .dispatchCalls) {
            if dispatchReceipts == nil { dispatchReceipts = [:] }
            for (id, numbers) in calls {
                let first = numbers.first ?? 1
                guard first > 0, first <= Int.max - numbers.count,
                      numbers.elementsEqual(first..<(first + numbers.count)) else {
                    throw DecodingError.dataCorruptedError(forKey: .dispatchCalls, in: legacy, debugDescription: "Invalid dispatch batch")
                }
                dispatchReceipts?[Self.receiptKey(id)] = first..<(first + numbers.count)
            }
        }
        let saved = try c.decodeIfPresent(Int.self, forKey: .nextNumber)
        let highest = work.map(\.id).max() ?? 0
        guard highest < Int.max - 1, saved != Int.max, dispatchWitness == nil || saved != nil else {
            throw DecodingError.dataCorruptedError(forKey: .nextNumber, in: c, debugDescription: "Invalid work number")
        }
        nextNumber = max(saved ?? 1, highest + 1)
        for (key, range) in dispatchReceipts ?? [:] {
            guard FleetHash(hex: key) != nil, Self.validBatch(range), saved == nil || range.upperBound <= nextNumber else {
                throw DecodingError.dataCorruptedError(forKey: .dispatchReceipts, in: c, debugDescription: "Invalid dispatch receipt")
            }
            nextNumber = max(nextNumber, range.upperBound)
        }
    }

    /// A single call, never a lifetime limit. Check bounds before subtraction or expansion.
    package static func validBatch(_ range: Range<Int>) -> Bool {
        range.lowerBound > 0 && range.upperBound > range.lowerBound && range.upperBound < Int.max
            && range.upperBound - range.lowerBound <= 65_536
    }

    public subscript(_ id: Int) -> OrchestratorWork? { work.first { $0.id == id } }

    public func work(of thread: AgentID) -> OrchestratorWork? { work.first { $0.threadID == thread } }

    public var isBusy: Bool { work.contains(where: \.canStop) }

    // MARK: The lead's calls

    /// Adds everything one call asks for, or nothing. `after` names a piece by its title in this call, or earlier work as "W3". A bare
    /// number is refused: a model counts it from the start of its own list, where W1 is something long finished.
    public mutating func dispatch(_ asked: [(work: OrchestratorWork.Draft, after: [String])], callID: String? = nil, remoteReviews: [Int: OrchestratorPullRequest] = [:], at now: Date) throws(OrchestratorRefusal) -> [Int] {
        if let callID, dispatchWitness != nil, dispatchReceipts?[Self.receiptKey(callID)] == nil {
            throw OrchestratorRefusal("Check the host's dispatch history before starting this work.")
        }
        return try dispatchAfterLookup(asked, callID: callID, remoteReviews: remoteReviews, at: now)
    }

    /// Only the host can distinguish an archived replay from a fresh call on a cache miss.
    package mutating func dispatchAfterLookup(_ asked: [(work: OrchestratorWork.Draft, after: [String])], callID: String?, archived: Range<Int>? = nil, remoteReviews: [Int: OrchestratorPullRequest] = [:], at now: Date) throws(OrchestratorRefusal) -> [Int] {
        if let callID {
            guard !callID.isEmpty, callID.utf8.count <= 1024 else { throw OrchestratorRefusal("Invalid dispatch receipt.") }
            if let prior = archived ?? dispatchReceipts?[Self.receiptKey(callID)] {
                guard Self.validBatch(prior), prior.upperBound <= nextNumber else { throw OrchestratorRefusal("Invalid dispatch receipt.") }
                return Array(prior)
            }
            guard asked.count < Int.max - nextNumber, Self.validBatch(nextNumber..<(nextNumber + asked.count)) else {
                throw OrchestratorRefusal("Invalid dispatch batch.")
            }
        }
        var next = self, made: [(title: String, id: Int)] = []
        for (work, after) in asked {
            var draft = work
            for name in after.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                let matches = asked.filter { $0.work.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame }
                guard matches.count <= 1 else { throw OrchestratorRefusal("Ambiguous prerequisite “\(name)”. Use a unique title.") }
                let earlier = made.first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
                if !matches.isEmpty, name.first?.lowercased() == "w", let number = Int(name.dropFirst()),
                   next[number] != nil, number != earlier?.id {
                    throw OrchestratorRefusal("“\(name)” names both a title and another work number.")
                }
                if let earlier {
                    draft.after.append(earlier.id)
                } else if name.first == "W" || name.first == "w", let id = Int(name.dropFirst()) {
                    draft.after.append(id)
                } else if !matches.isEmpty {
                    throw OrchestratorRefusal("List “\(name)” before “\(work.title)”, which needs it.")
                } else {
                    throw OrchestratorRefusal("“\(name)” names no work. In after, use the exact title of another piece in this call, or earlier work as \"W3\".")
                }
            }
            made.append((work.title.trimmingCharacters(in: .whitespacesAndNewlines), try next.add(draft, at: now)))
        }
        // Keep pending chains local. An already settled remote change can
        // instead supply its receipt to another worker on that same Mac.
        for (_, id) in made {
            guard let consumer = next.index(id) else { continue }
            if let target = next.work[consumer].reviews, let remote = next[target]?.placement?.remote {
                guard let pr = remoteReviews[target], !pr.merged, pr.number > 0, !pr.url.isEmpty, pr.head == remote.head else {
                    throw OrchestratorRefusal("Remote review requires the published worker result.")
                }
                next.work[consumer].remoteReview = pr
                next.work[consumer].reviewingPullRequest = pr
                next.work[consumer].reviewingHead = pr.head
            }
            let item = next.work[consumer]
            // Local-only work uses the desk's checkout and review admission rules.
            // Never let a remote source fall through to a local branch of the same name.
            if item.requestedHost == "local",
               (item.after + [item.reviews].compactMap { $0 }).allSatisfy({ next[$0]?.placement?.remote == nil && next[$0]?.requestedHost == "local" }) {
                continue
            }
            if let target = item.reviews {
                guard let producer = next[target], producer.repository != nil,
                      let pr = item.reviewingPullRequest, !pr.merged, pr.number > 0, !pr.url.isEmpty,
                      let head = item.reviewingHead, pr.head == head,
                      (producer.placement?.remote != nil ? item.remoteReview == pr : producer.pullRequest == pr),
                      (head.count == 40 || head.count == 64), head.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                    throw OrchestratorRefusal("Review requires a verified producer repository and pull request head.")
                }
            }
            var changes = 0
            for number in Set(item.after + [item.reviews].compactMap({ $0 })) {
                guard let i = next.index(number), next.work[i].state.isOpen else { continue }
                let row = next.work[i]
                if row.kind == .change || item.reviews == number {
                    changes += 1
                    guard changes == 1, row.spaceID == item.spaceID else {
                        throw OrchestratorRefusal("Choose one unmerged starting branch in the same project.")
                    }
                }
                if let remote = row.placement?.remote {
                    guard row.state == .inReview, row.repository?.key == remote.repoKey, FleetWorkerDependency(work: number, remote: remote) != nil,
                          FleetPlacement.isAuto(item.requestedHost) || item.requestedHost == remote.hostID.uuidString else {
                        throw OrchestratorRefusal("W\(number) needs a settled result and a worker on its original Mac.")
                    }
                    next.work[consumer].requestedHost = remote.hostID.uuidString
                    continue
                }
                guard row.requestedHost == nil || row.requestedHost == "local" || FleetPlacement.isAuto(row.requestedHost) else {
                    throw OrchestratorRefusal("W\(number) needs a local branch for this dependency. Dispatch the chain locally.")
                }
                next.work[i].requestedHost = "local"
                if row.state != .inReview, FleetPlacement.isAuto(next.work[consumer].requestedHost) {
                    next.work[consumer].requestedHost = "local"
                }
            }
        }
        if let callID {
            if next.dispatchReceipts == nil { next.dispatchReceipts = [:] }
            next.dispatchReceipts?[Self.receiptKey(callID)] = nextNumber..<next.nextNumber
        }
        self = next
        return made.map(\.id)
    }

    /// Adds work to start as soon as what it waits for allows. Checks everything a start could trip on later.
    @discardableResult
    public mutating func add(_ draft: OrchestratorWork.Draft, at now: Date) throws(OrchestratorRefusal) -> Int {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = draft.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !brief.isEmpty else { throw OrchestratorRefusal("Give the work a title and a brief.") }
        for id in draft.after where self[id] == nil { throw OrchestratorRefusal("There is no W\(id) to wait for.") }
        var baseBranch: String?
        if let asked = draft.baseBranch {
            guard let valid = OrchestratorWork.validatedBaseBranch(asked) else {
                throw OrchestratorRefusal("“\(asked)” isn’t a branch to start from. Name an existing branch, without options or revision syntax.")
            }
            baseBranch = valid
        }
        if baseBranch != nil, !draft.after.isEmpty {
            throw OrchestratorRefusal("Give “\(title)” either after or baseBranch, not both: after builds on other work here, baseBranch starts from an existing branch.")
        }
        if baseBranch != nil, draft.reviews != nil {
            throw OrchestratorRefusal("“\(title)” reviews W\(draft.reviews!), so it already starts from the change under review: leave baseBranch out.")
        }
        if let target = draft.reviews {
            guard let index = work.firstIndex(where: { $0.id == target }) else { throw OrchestratorRefusal("There is no W\(target) to review.") }
            guard work[index].state == .inReview else { throw OrchestratorRefusal("W\(target) is already settled, so there is nothing to review. A review can only follow work that finished a turn.") }
            guard work[index].branch != nil || work[index].placement?.remote?.head != nil else { throw OrchestratorRefusal("W\(target) has no branch to review yet.") }
            guard work[index].spaceID == draft.spaceID else { throw OrchestratorRefusal("Review W\(target) in its own project.") }
            if let pull = work[index].pullRequest, pull.head == nil || pull.availability == .closed {
                throw OrchestratorRefusal("W\(target) needs an open pull request with a known head.")
            }
            guard pendingReviewer(for: target) == nil else {
                throw OrchestratorRefusal("W\(target) is already being reviewed. Wait for that result.")
            }
            guard work[index].reviewRounds < Self.reviewLimit else {
                throw OrchestratorRefusal("W\(target) has had \(Self.reviewLimit) reviews. No more reviews. Use needs_you and ask the person to decide how to handle the known gaps.")
            }
            retireWaitingReviews(of: target, at: now)
            work[index].reviewMark = nil
            work[index].reminded = false
            work[index].reviewRounds += 1
            work[index].updatedAt = now
        }
        if let oid = draft.objectiveID {
            try validateObjectiveForLink(oid)
        }
        guard nextNumber < Int.max - 1 else { throw OrchestratorRefusal("Invalid work number.") }
        let id = nextNumber
        nextNumber += 1
        var item = OrchestratorWork(id: id, title: String(title.prefix(200)), kind: draft.reviews == nil ? draft.kind : .review, spaceID: draft.spaceID, at: now)
        item.brief = brief
        item.requestedHost = draft.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "auto"
        item.model = draft.model
        item.thinking = draft.thinking
        item.speed = draft.speed
        item.after = Array(Set(draft.after)).sorted()
        item.baseBranch = baseBranch
        item.reviews = draft.reviews
        item.objectiveID = draft.objectiveID
        item.reviewingHead = draft.reviews.flatMap { self[$0]?.pullRequest?.head }
        if let target = draft.reviews, let producer = self[target], producer.placement?.remote == nil {
            item.reviewingPullRequest = producer.pullRequest
        }
        work.append(item)
        if let oid = draft.objectiveID {
            attachWork(id, toObjective: oid, at: now)
        }
        return id
    }

    /// Waiting work that nothing holds back, in the order it was asked for. There is no limit on how much runs at once.
    public var startable: [OrchestratorWork] {
        stopped ? [] : work.filter { $0.state == .waiting && $0.placement?.remote == nil && $0.threadID == nil && blocker(of: $0) == nil }
    }

    /// The first thing `item` waits for, in words, or nil. Work it follows need not be merged, but a turn that ended on
    /// an error or before committing holds everything built on it: only a branch with a verified commit releases dependents.
    public func blocker(of item: OrchestratorWork) -> String? {
        for id in item.after {
            guard let earlier = self[id] else { continue }
            if earlier.needsOutcomeValidation { return "Verifying W\(id) on Fleet" }
            switch earlier.state {
            case .merged, .done: continue
            case .inReview:
                if earlier.branch != nil, earlier.verifiedCommit == nil { return "Waiting for W\(id) (no verified commit yet)" }
                continue
            case .waiting, .working: return "Waiting for W\(id)"
            case .needsYou:
                if earlier.verifiedCommit != nil, earlier.branch != nil { continue }
                return "Waiting for W\(id), which needs you"
            case .stopped, .failed: return "W\(id) didn’t finish"
            }
        }
        return nil
    }

    /// The latest followed work with a verified commit to build on, if any.
    private func verifiedParent(of item: OrchestratorWork) -> OrchestratorWork? {
        item.after.reversed().compactMap { self[$0] }.first {
            $0.branch != nil && $0.verifiedCommit != nil && ($0.state == .inReview || $0.state == .needsYou)
        }
    }

    /// The branch `item` starts from: its own base, the latest followed work with a verified commit, or the work it
    /// reviews. Nil starts from the project's base.
    public func base(of item: OrchestratorWork) -> String? {
        if let target = item.reviews { return item.reviewingHead ?? self[target]?.branch }
        if let base = item.baseBranch { return base }
        return verifiedParent(of: item)?.branch
    }

    /// The commit a dependent's checkout must still contain when it starts from `base(of:)`: the verified tip of the
    /// parent it builds on. Nil starts from a name alone (an explicit base, or a parent past verifying).
    public func requiredCommit(of item: OrchestratorWork) -> String? {
        guard item.reviews == nil, item.baseBranch == nil else { return nil }
        return verifiedParent(of: item)?.verifiedCommit
    }

    /// Asked again as its thread is about to be made: false when it must not start after all. The thread is recorded before it
    /// exists, so nothing it does can come first; the brief stays until it does.
    public mutating func claim(_ id: Int, thread: AgentID, branch: String?, repository: OrchestratorRepository? = nil, detail: String = "", reviewToken: UUID? = nil, at now: Date) -> Bool {
        guard !stopped, let index = index(id), work[index].state == .waiting, work[index].threadID == nil, work[index].placement?.remote == nil,
              blocker(of: work[index]) == nil else { return false }
        // The host replays this mutation before committing. Reuse the first reviewer's
        // already allocated identity so the archive is stable across replay and new heads.
        if let target = work[index].reviews, let parent = self.index(target) {
            let archive = work[parent].reviewArchive ?? UUID(uuidString: thread.rawValue)
            work[parent].reviewArchive = archive
            work[index].reviewArchive = archive
            work[index].reviewEvidence = [:]
            work[index].reviewOperations = reviewToken.map { [$0] }
        }
        work[index].placement = .local
        work[index].repository = repository
        work[index].threadID = thread
        work[index].branch = branch
        work[index].set(.waiting, detail.isEmpty ? "Starting thread" : detail, at: now)
        return true
    }

    /// The launch admitted this model for the reserved thread. The brief still waits for a confirmed turn.
    public mutating func admitted(_ id: Int, thread: AgentID, model: String?) {
        guard let index = index(id), work[index].threadID == thread, work[index].isPending, let model else { return }
        work[index].model = model
    }

    /// Only a matching first turn consumes the brief. A fast completion must not be reopened.
    public mutating func started(_ id: Int, thread: AgentID, model: String?) -> Bool {
        guard let index = index(id), work[index].threadID == thread else { return false }
        if work[index].state == .waiting || work[index].state == .needsYou {
            work[index].set(.working, "", at: work[index].updatedAt)
            updates.removeAll { $0.work == id }
            rearmVerificationWaiters(of: id, at: work[index].updatedAt)
        }
        if let model { work[index].model = model }
        work[index].brief = nil
        return true
    }

    /// A command may finish without any model turn or transcript to read.
    public mutating func handled(_ thread: AgentID, model: String?, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }),
              [.waiting, .needsYou].contains(work[index].state) else { return }
        work[index].model = model ?? work[index].model
        work[index].brief = nil
        work[index].set(.done, OrchestratorUpdate.commandHandled, at: now)
        noteHandled(work[index].id, at: now)
        recordObjectiveWorkEvent(workID: work[index].id, step: "W\(work[index].id) (\(work[index].kind.rawValue)) completed: \(OrchestratorUpdate.commandHandled)",
                                 completedNonChange: work[index].isCompletedNonChange, rearmReminder: true, at: now)
        tell(work[index].id, .finished, OrchestratorUpdate.commandHandled, at: now)
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    public mutating func couldNotStart(_ id: Int, thread: AgentID, _ reason: String, keepThread: Bool = false, at now: Date) {
        guard let index = index(id), work[index].threadID == thread,
              [.waiting, .working, .needsYou].contains(work[index].state) else { return }
        work[index].reviewOperations = nil
        work[index].reviewSending = nil
        if keepThread {
            // The thread owns any unread opening. A retained failure must never
            // look like a provisioning claim to a later tick or another host.
            work[index].brief = nil
        } else {
            work[index].threadID = nil
            work[index].branch = nil
        }
        work[index].set(.failed, reason, at: now)
        recordObjectiveWorkEvent(workID: id, step: "W\(id) failed to start: \(OrchestratorWork.firstLine(reason))", rearmReminder: true, at: now)
        tell(id, .failed, reason, at: now)
        rearmVerificationWaiters(of: id, at: now)
    }

    public mutating func refusePlacement(_ id: Int, _ reason: String, at now: Date) {
        guard !stopped, let index = index(id), work[index].state == .waiting else { return }
        work[index].set(.failed, reason, at: now)
        recordObjectiveWorkEvent(workID: id, step: "W\(id) placement refused: \(OrchestratorWork.firstLine(reason))", rearmReminder: true, at: now)
        tell(id, .failed, reason, at: now)
        rearmVerificationWaiters(of: id, at: now)
    }

    /// A delivered follow-up is not evidence of a running turn.
    public mutating func pending(_ thread: AgentID, _ detail: String, at now: Date) {
        guard !stopped, let index = work.firstIndex(where: { $0.threadID == thread }),
              work[index].state != .merged else { return }
        if work[index].state == .failed { work[index].brief = nil } // Legacy retained failures.
        work[index].set(.waiting, detail, at: now)
        updates.removeAll { $0.work == work[index].id }
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    /// Confirmed turn activity.
    public mutating func resumed(_ id: Int, at now: Date) throws(OrchestratorRefusal) {
        guard let index = index(id) else { throw OrchestratorRefusal("There is no W\(id).") }
        guard work[index].threadID != nil else { throw OrchestratorRefusal("W\(id) has no thread to write to\(work[index].state == .waiting ? " yet." : ": it was closed. Start new work instead.")") }
        invalidateReview(of: id)
        work[index].brief = nil
        work[index].set(.working, "", at: now)
        noteHandled(id, at: now)
        updates.removeAll { $0.work == id }
        rearmVerificationWaiters(of: id, at: now)
    }

    /// Reserve capture before delivery, without reopening work or discarding earlier news on refusal.
    public mutating func reserveReviewSend(_ thread: AgentID, token: UUID) throws(OrchestratorRefusal) {
        guard !stopped, let i = work.firstIndex(where: { $0.threadID == thread }), work[i].reviews != nil,
              !work[i].reviewProtected else { throw OrchestratorRefusal("The reviewer is unavailable or already receiving work.") }
        work[i].reviewSending = token
    }

    /// Either delivery or an immediate reply can win. A late delivery completion must not
    /// reopen an already settled reply or overwrite a newer send.
    public mutating func resolveReviewSend(_ thread: AgentID, token: UUID, accepted: Bool, at now: Date) {
        guard let i = work.firstIndex(where: { $0.threadID == thread }), work[i].reviewSending == token else { return }
        work[i].reviewSending = nil
        if accepted && !stopped {
            work[i].reviewOperations = (work[i].reviewOperations ?? []) + [token]
            try? resumed(work[i].id, at: now)
        }
    }

    /// Retire only the host dispatch that was withdrawn. A replacement (including an
    /// Undo of a deleted row) never inherits permission to retain its reply.
    public mutating func withdrawReview(_ thread: AgentID, token: UUID, at now: Date) {
        guard let i = work.firstIndex(where: { $0.threadID == thread }), work[i].expectsReview(token) else { return }
        if work[i].reviewSending == token { work[i].reviewSending = nil }
        work[i].reviewOperations?.removeAll { $0 == token }
        guard work[i].reviewOperations?.isEmpty != false, !stopped, work[i].state == .working else { return }
        needsPerson(thread, "Review interrupted or withdrawn. Inspect the thread before requesting a new pass.", tellLead: true, at: now)
    }

    public mutating func recoverInterruptedReviews(at now: Date, existingThreads: Set<AgentID>) {
        for i in work.indices {
            // A claim whose thread was never made (brief still held, no persisted thread) never
            // delivered or captured anything: requeue it silently instead of billing the person or
            // the review budget for a thread that never existed. A persisted thread may be live
            // from a crash between creation and started(): never abandon it for a duplicate.
            // Anything ambiguous still fails closed below.
            if !stopped, work[i].brief != nil, work[i].reviewStorageFailed != true,
               work[i].reviewWrite == nil, work[i].reviewSending == nil, work[i].reviewOperations?.isEmpty == false,
               work[i].threadID.map({ !existingThreads.contains($0) }) ?? true {
                work[i].wait(at: now)
                continue
            }
            let interrupted = work[i].reviewOperations?.isEmpty == false
            work[i].reviewOperations = nil
            guard work[i].reviewWrite != nil || work[i].reviewSending != nil else {
                if interrupted, !stopped, let thread = work[i].threadID {
                    needsPerson(thread, "Review interrupted. Inspect the thread before requesting a new pass.", tellLead: true, at: now)
                }
                continue
            }
            work[i].reviewWrite = nil
            work[i].reviewSending = nil
            work[i].reviewStorageFailed = true
            let warning = "Review capture interrupted. Findings may be missing; inspect the retained reviewer thread."
            work[i].set(.needsYou, warning, at: now)
            if !stopped { tell(work[i].id, .needsYou, warning, at: now) }
        }
    }

    // MARK: What its threads did

    /// The thread's turn ended with `text`, its last message.
    @discardableResult
    public mutating func turnEnded(_ thread: AgentID, text: String?, pullRequest: OrchestratorPullRequest?, at now: Date) -> Bool {
        let wasWorking = work(of: thread)?.state == .working
        if let pullRequest { pullRequestSeen(thread, pullRequest, at: now) }
        guard let index = work.firstIndex(where: { $0.threadID == thread }) else { return false }
        let merged = work[index].state == .merged && (wasWorking || work[index].awaitingMergedTurn == true)
        // A person writing in the thread of work that is already settled changes nothing here.
        guard merged || [.working, .needsYou, .waiting].contains(work[index].state) else { return false }
        let change = work[index].kind == .change
        let missing = "Thread kept: The final reply could not be verified. Inspect the worker thread."
        let result = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if !merged {
            work[index].reviewOperations = nil
            work[index].set(change ? .inReview : .done, result.map(OrchestratorWork.firstLine) ?? missing, at: now)
        }
        guard let result else {
            // A completion stamp confirms the turn ended, never what it said.
            work[index].retirementIssue = missing
            work[index].reportDigests = []
            tell(work[index].id, .needsYou, missing, at: now)
            rearmVerificationWaiters(of: work[index].id, at: now)
            return true
        }
        work[index].awaitingMergedTurn = nil
        noteHandled(work[index].id, at: now)
        recordObjectiveWorkEvent(workID: work[index].id,
                                 step: "W\(work[index].id) (\(work[index].kind.rawValue)) finished: \(OrchestratorWork.firstLine(result))",
                                 completedNonChange: work[index].isCompletedNonChange, rearmReminder: true, at: now)
        tell(work[index].id, .finished, result, at: now)
        rearmVerificationWaiters(of: work[index].id, at: now)
        return true
    }

    public mutating func turnFailed(_ thread: AgentID, _ reason: String, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }) else { return }
        let pendingFollowUp = work[index].state == .waiting && work[index].brief == nil
        guard work[index].state == .working || pendingFollowUp else { return }
        work[index].set(.failed, OrchestratorWork.firstLine(reason), at: now)
        recordObjectiveWorkEvent(workID: work[index].id, step: "W\(work[index].id) failed: \(OrchestratorWork.firstLine(reason))", rearmReminder: true, at: now)
        tell(work[index].id, .failed, reason, at: now)
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    /// The host verified the thread's branch carries `commit` beyond what it started from. What follows it may start.
    /// Only a full commit id is evidence; anything else is ignored.
    public mutating func commitVerified(_ thread: AgentID, commit: String) {
        guard OrchestratorWork.isCommitOID(commit), let index = work.firstIndex(where: { $0.threadID == thread }) else { return }
        work[index].verifiedCommit = commit
        OrchestratorWork.clearVerificationDetail(&work[index])
    }

    /// The thread's branch no longer has its verified commit (reset or replaced): what follows it is held until it
    /// verifies again. The lead hears, with what to do.
    public mutating func invalidateCommit(_ thread: AgentID, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].verifiedCommit != nil else { return }
        work[index].verifiedCommit = nil
        work[index].detail = OrchestratorWork.invalidatedDetail
        work[index].updatedAt = now
        tell(work[index].id, .failed,
             "W\(work[index].id) “\(work[index].title)” no longer has its verified commit on its branch, so work after it is held. Have it commit and push again, or dispatch new work from its branch.", at: now)
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    /// Its branch is really called `name` now (renamed outside Shepherd): the record follows it, so verification and
    /// dependents use the live name. Only a branch-shaped name is taken.
    public mutating func reconcileBranch(_ thread: AgentID, to name: String, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }),
              OrchestratorWork.validatedBaseBranch(name) == name, work[index].branch != name else { return }
        work[index].branch = name
        work[index].updatedAt = now
    }

    /// Only the person can move it on (a question in its thread, or a limit with no approved model left).
    public mutating func needsPerson(_ thread: AgentID, _ reason: String, tellLead: Bool, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), [.working, .waiting, .failed].contains(work[index].state) else { return }
        work[index].set(.needsYou, OrchestratorWork.firstLine(reason), at: now)
        if tellLead { tell(work[index].id, .needsYou, reason, at: now) }
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    /// Its thread works again after a question was answered or a limit passed.
    public mutating func workingAgain(_ thread: AgentID, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }),
              work[index].reviews == nil || work[index].reviewOperations?.isEmpty == false,
              [.waiting, .needsYou, .failed, .inReview].contains(work[index].state) else { return }
        invalidateReview(of: work[index].id)
        work[index].brief = nil
        work[index].set(.working, "", at: now)
        noteHandled(work[index].id, at: now)
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    /// No sign of life for a while. Said once per stretch of work.
    public mutating func quiet(_ thread: AgentID, minutes: Int, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].state == .working, !work[index].reminded else { return }
        work[index].reminded = true
        work[index].detail = "Quiet for \(minutes) min"
        tell(work[index].id, .quiet, "No activity for \(minutes) minutes.", at: now)
    }

    /// What GitHub says of its pull request. Merged is only ever learned here, never taken from an agent's word.
    /// True when this is news of a merge. Only a change has a pull request: what a review or research
    /// checkout's branch leads to is never attached here, whatever the lookup found.
    @discardableResult
    public mutating func pullRequestSeen(_ thread: AgentID, _ seen: OrchestratorPullRequest, at now: Date) -> Bool {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].kind == .change else { return false }
        let before = work[index].pullRequest
        // A head is recorded, never adopted: only the desk verifies one, after checking the
        // live branch still contains it — a cached head must never restore an invalidated commit.
        guard before != seen || (seen.merged && work[index].state != .merged) else { return false }
        guard work[index].state != .merged else { return false }
        let samePR = before?.url == seen.url && before?.number == seen.number
        if !samePR || (before?.head != nil && before?.head != seen.head) {
            work[index].continuation = nil
            invalidateReview(of: work[index].id)
            work[index].checksBeforeGap = nil
        } else {
            if seen.availability == .closed { work[index].continuation = nil }
            if before?.head == nil, seen.head != nil {
                // Learning a legacy PR's first head fences unpinned reviews, not its delivery or budget.
                invalidateReview(of: work[index].id, preserveDelivery: true)
            }
            let previous = before?.checks ?? work[index].checksBeforeGap
            work[index].checksBeforeGap = seen.checks == nil ? previous : nil
            // With no baseline (legacy state), a first failure is news, a first healthy poll isn't.
            let checksChanged = seen.checks != nil && seen.checks != previous
                && (previous != nil || seen.checks == .failed)
            let availabilityChanged = seen.availability != before?.availability
                && (before?.availability != nil || seen.availability != .open)
            if checksChanged || availabilityChanged {
                work[index].reminded = false
            }
            if let mark = work[index].reviewMark, mark.action == .readyToMerge, !seen.allowsReadiness(mark.proof) {
                work[index].reviewMark = nil
            }
        }
        work[index].pullRequest = seen
        if seen.availability == .closed && !seen.merged && before?.availability != .closed {
            recordObjectiveWorkEvent(workID: work[index].id, step: "W\(work[index].id) PR #\(seen.number) closed without merge", rearmReminder: true, at: now)
        }
        rearmVerificationWaiters(of: work[index].id, at: now)
        guard seen.merged, work[index].state != .merged else { return false }
        // A GitHub observation is not a receipt for the worker's final message.
        if work[index].state == .working { work[index].awaitingMergedTurn = true }
        work[index].settledReview = work[index].reviewMark
        work[index].set(.merged, "", at: now)
        noteHandled(work[index].id, at: now)
        recordObjectiveWorkEvent(workID: work[index].id, step: "W\(work[index].id) merged (PR #\(seen.number))", merged: work[index].isVerifiedMergedChange, rearmReminder: true, at: now)
        trim()
        return true
    }

    /// The lead settles work that has no merge to wait for.
    /// Apply a lead-side GitHub read only to the receipt and PR pin it started with.
    /// No synthetic worker turn: keep any report still awaiting delivery, even on merge.
    @discardableResult
    public mutating func observeRemotePull(_ item: OrchestratorWork, _ seen: OrchestratorPullRequest?, at now: Date) -> Bool {
        guard !stopped, !item.needsOutcomeValidation, let i = index(item.id), work[i].placement == item.placement,
              work[i].model == item.model, work[i].thinking == item.thinking,
              work[i].state == .inReview, work[i].kind == .change, work[i].pullRequest == item.pullRequest,
              let remote = item.placement?.remote, let head = remote.head else { return false }
        var next = seen
        if let seen {
            guard seen.head == head, item.pullRequest == nil || item.pullRequest?.url == seen.url else { return false }
        } else {
            // Keep the identity across outages and force pushes, never the green checks.
            next = item.pullRequest
            next?.availability = nil
            next?.checks = nil
        }
        guard next != item.pullRequest else { return false }
        work[i].pullRequest = next
        rearmVerificationWaiters(of: work[i].id, at: now)
        if next?.merged == true {
            work[i].set(.merged, "", at: now)
            noteHandled(work[i].id, at: now)
            let prNumber = next?.number ?? 0
            recordObjectiveWorkEvent(workID: work[i].id, step: "W\(work[i].id) merged (PR #\(prNumber))", merged: work[i].isVerifiedMergedChange, rearmReminder: true, at: now)
            trim()
        } else if next?.availability == .closed, item.pullRequest?.availability != .closed {
            let prNumber = next?.number ?? 0
            recordObjectiveWorkEvent(workID: work[i].id, step: "W\(work[i].id) PR #\(prNumber) closed without merge", rearmReminder: true, at: now)
        } else if next?.availability != nil, item.pullRequest == nil || item.pullRequest?.availability != nil {
            // A recovered lookup isn't another result. Only rearm the existing
            // reminder for discovery or an observed transition.
            work[i].reminded = false
        }
        return true
    }

    public mutating func settle(_ id: Int, _ state: OrchestratorWork.State, note: String, at now: Date) throws(OrchestratorRefusal) {
        guard let index = index(id) else { throw OrchestratorRefusal("There is no W\(id).") }
        // A quarantined merge is not a real merge: the lead can still abandon it.
        // Every other settle of a merge stays refused, verified or not.
        guard work[index].state != .merged || (state == .stopped && work[index].needsOutcomeValidation) else {
            throw OrchestratorRefusal("W\(id) is already merged.")
        }
        guard [.done, .needsYou, .stopped].contains(state) else { throw OrchestratorRefusal("Invalid outcome.") }
        work[index].reviewSending = nil
        work[index].reviewOperations = nil
        retireWaitingReviews(of: id, at: now)
        if case .fleet(var remote) = work[index].placement {
            guard state != .merged, state != .done || work[index].kind != .change else {
                throw OrchestratorRefusal("W\(id) needs a GitHub-confirmed merge. Use stopped to abandon it or needs_you to wait for the person.")
            }
            if work[index].needsOutcomeValidation {
                // Settling out of quarantine drops the unverified claims with it.
                remote.result = nil
                remote.head = nil
                work[index].pullRequest = nil
            }
            remote.uncertain = nil
            work[index].placement = .fleet(remote)
        }
        work[index].set(state, OrchestratorWork.firstLine(note), at: now)
        if state == .done || state == .stopped { noteHandled(id, at: now) }
        let settledNote = OrchestratorWork.firstLine(note)
        let summary = settledNote.isEmpty ? "W\(id) settled as \(state.rawValue)" : "W\(id) settled as \(state.rawValue): \(settledNote)"
        recordObjectiveWorkEvent(workID: id, step: summary, completedNonChange: work[index].isCompletedNonChange, rearmReminder: true, at: now)
        updates.removeAll { $0.work == id && ($0.kind != .finished || work[index].placement?.remote != nil) }
        rearmVerificationWaiters(of: id, at: now)
        trim()
    }

    /// Whether the thread's latest turn still wants the person now the lead has its report: only work that needs them
    /// does. A routine turn (in review, merged, done) is the lead's to read, so it leaves no unread behind; a failure still
    /// surfaces until the lead moves it on. Threads this lead doesn't own are left alone.
    public func reportNeedsPerson(_ thread: AgentID) -> Bool {
        guard let item = work(of: thread) else { return true }
        return item.state == .needsYou || item.state == .failed
    }

    /// The settled history Clear Past Work would drop: merged, done or stopped rows no open work still builds on or
    /// reviews. Never rows the lead hasn't heard yet (pending and stamped in-flight updates stay listed until
    /// acknowledged), nor rows Stop All parked for Resume. The menu and the host both read this, so eligibility never differs.
    public var clearablePastWork: [OrchestratorWork] {
        // Open work pins what it builds on; parked Stop All work is paused-open, so its edges pin too: clearing
        // under it would resume work with severed dependencies. A reserved follow-up pins its own references
        // the same way through capture, and a protected row is never clearable itself.
        let live = work.filter {
            $0.state.isOpen || ($0.state == .stopped && $0.detail == Self.stoppedByPerson)
                || $0.reviewProtected || $0.reviewOperations?.isEmpty == false
        }
        let referenced = Set(live.flatMap { $0.after + ($0.reviews.map { [$0] } ?? []) })
        let unheard = Set(updates.map(\.work))
        return work.filter {
            [.merged, .done, .stopped].contains($0.state) && !referenced.contains($0.id) && !unheard.contains($0.id)
                && !($0.state == .stopped && $0.detail == Self.stoppedByPerson)
                && !$0.reviewProtected && $0.reviewOperations?.isEmpty != false
        }
    }

    /// Drops the settled history `clearablePastWork` names: what the person's Clear Past Work asks for. Open work,
    /// anything it builds on or reviews, unheard news and parked Stop All rows stay. Cleared threads are recorded, so the
    /// sidebar can tell explicit clearing from a merely missing record, and handling is recorded through now, so cleared
    /// cards stay quiet even when their thread was already deleted. Returns how many rows went.
    @discardableResult
    public mutating func clearPastWork(at now: Date = Date()) -> Int {
        let goneWork = Set(clearablePastWork.map(\.id))
        let goneObjectives = Set(clearablePastObjectives.map(\.id))
        guard !goneWork.isEmpty || !goneObjectives.isEmpty else { return 0 }
        for id in goneWork {
            if let thread = self[id]?.threadID { clearedThreads.insert(thread) }
            resolvedThrough[id] = now
        }
        pruneResolvedThrough()
        work.removeAll { goneWork.contains($0.id) }
        for index in work.indices { work[index].after.removeAll { goneWork.contains($0) } }
        objectives.removeAll { goneObjectives.contains($0.id) }
        return goneWork.count + goneObjectives.count
    }

    /// Its thread was closed or deleted. The row stays; unfinished work is stopped, since nobody is doing it.
    public mutating func threadGone(_ thread: AgentID, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }) else { return }
        work[index].threadID = nil
        work[index].reviewOperations = nil
        work[index].reviewSending = nil
        if work[index].state.isOpen {
            work[index].set(.stopped, OrchestratorWork.deletedDetail, at: now)
            recordObjectiveWorkEvent(workID: work[index].id, step: "W\(work[index].id) thread deleted", rearmReminder: true, at: now)
        }
        rearmVerificationWaiters(of: work[index].id, at: now)
    }

    /// Stops everything: waiting work never starts. Returns the threads to stop.
    public mutating func stop(bound: Set<AgentID> = [], at now: Date) -> [AgentID] {
        stopped = true
        disarmObjectivesForStop()
        let completed = Set(work.filter { $0.state == .done || $0.state == .merged }.map(\.id))
        updates.removeAll { $0.kind != .finished || !completed.contains($0.work) }
        var threads: [AgentID] = []
        for index in work.indices where work[index].canStop
            || (work[index].state == .needsYou && work[index].threadID != nil && work[index].brief != nil) || work[index].reviewSending != nil {
            work[index].reviewSending = nil
            work[index].reviewOperations = nil
            // One still being made has nothing to stop: `started` refuses it, and a resume starts it afresh.
            if let thread = work[index].threadID {
                if work[index].brief != nil && !bound.contains(thread) { work[index].threadID = nil }
                else { threads.append(thread) }
            }
            work[index].set(.stopped, Self.stoppedByPerson, at: now)
        }
        return threads
    }

    static let stoppedByPerson = "Stopped by you"

    /// Stop All parked it before it started: Resume puts it back in line. Work a stop interrupted keeps its thread and is
    /// returned instead, for the lead to take up again.
    func requeuesOnResume(_ item: OrchestratorWork) -> Bool {
        item.state == .stopped && item.detail == Self.stoppedByPerson && item.threadID == nil && item.placement?.remote == nil && item.brief != nil
    }

    /// The person lets it go on. Work that never started is back in line; work a stop interrupted is returned, for the lead to take
    /// up again: only it can tell each thread what still holds.
    public mutating func resume(at now: Date) -> [OrchestratorWork] {
        stopped = false
        resumeObjectivesAfterStop()
        for index in work.indices where requeuesOnResume(work[index]) {
            work[index].wait(at: now)
        }
        return work.filter { $0.state == .stopped && $0.detail == Self.stoppedByPerson && $0.threadID != nil }
    }

    /// Finished turns the lead was told of and has done nothing about, each named once.
    public mutating func unattended() -> [OrchestratorWork] {
        let left = unattendedIndices
        for index in left { work[index].reminded = true }
        return left.map { work[$0] }
    }

    /// Threads whose work is over and heard of: closed once the lead rests. Not what the person stopped, which they may resume.
    public var finishedThreads: [AgentID] {
        work.compactMap { item in
            guard !item.reviewProtected, !item.state.isOpen, item.detail != Self.stoppedByPerson, !updates.contains(where: { $0.work == item.id }) else { return nil }
            return item.threadID
        }
    }

    /// Retirement is stricter than manually clearing history. Only a receipt for
    /// this attempt, never the absence of an update, authorizes automatic deletion.
    public var retirementCandidates: [OrchestratorWork] {
        guard !stopped else { return [] }
        let protectedBranches = Set(work.filter { $0.state.isOpen || $0.reviewProtected }.compactMap(\.baseBranch))
        return clearablePastWork.filter { item in
            guard item.threadID != nil, item.placement?.remote == nil, item.brief == nil,
                  item.continuation == nil, item.awaitingMergedTurn != true, !item.needsOutcomeValidation,
                  item.branch.map({ !protectedBranches.contains($0) && !protectedBranches.contains("refs/heads/" + $0) }) ?? true
            else { return false }
            if item.state == .merged { return item.pullRequest?.merged == true }
            if item.kind == .change {
                guard item.branch != nil else { return false }
                if item.state == .done, item.pullRequest == nil { return true }
                // A stopped change is superseded only with independent evidence
                // of the exact commit landing in this project. Never parse prose.
                guard item.pullRequest == nil || item.pullRequest?.availability == .closed,
                      let commit = item.verifiedCommit, OrchestratorWork.isCommitOID(commit) else { return false }
                return work.contains {
                    $0.spaceID == item.spaceID && $0.state == .merged && !$0.needsOutcomeValidation
                        && $0.pullRequest?.merged == true && $0.pullRequest?.head == commit
                }
            }
            guard item.state == .done else { return false }
            return item.reviews == nil || item.reviewArchive != nil
        }
    }

    public var retirableThreads: [AgentID] {
        retirementCandidates.compactMap { $0.reportReceipt == nil || $0.reportedAt == nil ? nil : $0.threadID }
    }

    private func index(_ id: Int) -> Int? { work.firstIndex { $0.id == id } }

    mutating func tell(_ id: Int, _ kind: OrchestratorUpdate.Kind, _ text: String, at now: Date) {
        if let index = index(id) {
            work[index].reportReceipt = nil
            work[index].reportedAt = kind == .finished ? now : nil
        }
        updates.removeAll { $0.work == id }
        let body = text.suffix(OrchestratorUpdate.textLimit)
        // Reserve the archive and its proof in the same save as the clipped news.
        // Even a crash before the host writes the body must keep the worker safe.
        if kind == .finished, body.startIndex != text.startIndex, let i = index(id),
           work[i].reviews == nil, let thread = work[i].threadID {
            work[i].reviewArchive = work[i].reviewArchive ?? UUID(uuidString: thread.rawValue)
            let digest = Data(SHA256.hash(data: Data(text.utf8)))
            if let prior = work[i].reportDigests {
                if !prior.isEmpty, !prior.contains(digest) { work[i].reportDigests?.append(digest) }
            } else {
                work[i].reportDigests = [digest]
            }
        }
        updates.append(OrchestratorUpdate(work: id, kind: kind, text: String(body), at: now,
                                          clippedSummary: body.startIndex == text.startIndex ? nil : OrchestratorWork.firstLine(text)))
    }

    private mutating func trim() {
        let pending = Set(updates.map(\.work))
        // Quarantined merges stay on the board: dropping one would silently unblock its dependents.
        let settled = work.filter {
            !$0.state.isOpen && $0.threadID == nil && !$0.needsOutcomeValidation
                && ($0.placement?.remote == nil || !pending.contains($0.id))
        }
        guard settled.count > Self.settledLimit else {
            trimObjectives()
            return
        }
        let old = Set(settled.prefix(settled.count - Self.settledLimit).map(\.id))
        work.removeAll { old.contains($0.id) }
        trimObjectives()
        // Handling stays: a trim is automatic, never an acknowledgement, but it must not
        // lose a deliberate one from before.
    }

    /// Records deliberate handling for one piece of work, keeping only the newest entries.
    private mutating func noteHandled(_ id: Int, at now: Date) {
        resolvedThrough[id] = now
        pruneResolvedThrough()
    }

    /// Keeps the newest handling entries; the oldest go first. Eviction never hides a
    /// pending issue (which has no entry at or past its delivery); at worst a very old
    /// handled card goes loud again until its work is handled anew.
    private mutating func pruneResolvedThrough() {
        guard resolvedThrough.count > Self.resolvedThroughLimit else { return }
        let keep = Set(resolvedThrough.sorted { $0.value > $1.value }.prefix(Self.resolvedThroughLimit).map(\.key))
        resolvedThrough = resolvedThrough.filter { keep.contains($0.key) }
    }
}

/// A call the lead made that can't be done, in words it can act on.
public struct OrchestratorRefusal: Error, Equatable, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The pull request of a piece of work, as GitHub last said.
public struct OrchestratorPullRequest: Codable, Hashable, Sendable {
    public var number: Int
    public var url: String
    public var merged: Bool

    public var head: String?
    /// Target branch observed with this PR head. Missing on older records or after a failed lookup.
    public var baseRefName: String?
    public var checks: Checks?
    public var availability: Availability?

    public init(number: Int, url: String, merged: Bool, head: String? = nil, checks: Checks? = nil, availability: Availability? = nil,
                baseRefName: String? = nil) {
        self.baseRefName = baseRefName
        self.head = head
        self.checks = checks
        self.availability = availability
        self.number = number
        self.url = url
        self.merged = merged
    }
}

/// Something the lead has to hear: at most one per piece of work, the latest.
public struct OrchestratorUpdate: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case finished, failed, needsYou, quiet }
    /// The end of a long message is what says how it went.
    public static let textLimit = 6000
    public static let commandHandled = "Opening command completed without starting a model turn."

    public var work: Int
    public var kind: Kind
    public var deliveryID: UUID?
    /// Review label offered with this operation, including whether it was stale.
    /// Absent on ordinary news and older reservations.
    public var deliveryRevision: String?
    public var text: String
    public var at: Date
    /// Only when the tail sent to the lead lost the start. Absent in older pending updates.
    public var clippedSummary: String?
}

/// One piece of work an Orchestrator gave out: a thread of its own, and for a change its own branch and pull request.
public struct OrchestratorWork: Identifiable, Codable, Hashable, Sendable {
    /// What it is for. Only a change is expected to end in a merge.
    public enum Kind: String, Codable, Sendable { case change, research, review }

    public enum State: String, Codable, Sendable {
        /// Not started: it follows other work.
        case waiting
        case working
        /// Its thread finished a turn: the lead reads it, has it reviewed, sends it back or merges it.
        case inReview
        /// Only the person can move it on.
        case needsYou
        /// GitHub says so.
        case merged
        /// Finished with nothing to merge.
        case done
        case failed
        case stopped

        public var isOpen: Bool { [.waiting, .working, .inReview, .needsYou, .failed].contains(self) }
    }

    public struct Draft: Sendable {
        public var title: String
        public var brief: String
        public var kind: Kind
        public var spaceID: SpaceID
        public var model: String?
        public var thinking: ThinkingLevel?
        public var speed: ServiceTier?
        /// Work this builds on.
        public var after: [Int]
        public var host: String?
        /// Work this reviews.
        public var reviews: Int?
        /// An existing branch or ref to start from. Never with `after` or `reviews`.
        public var baseBranch: String?
        /// Optional objective this work belongs to (explicit grouping).
        public var objectiveID: Int?

        public init(title: String, brief: String, kind: Kind = .change, spaceID: SpaceID, model: String? = nil,
                    thinking: ThinkingLevel? = nil, speed: ServiceTier? = nil, after: [Int] = [], reviews: Int? = nil, host: String? = nil, baseBranch: String? = nil, objectiveID: Int? = nil) {
            self.title = title
            self.brief = brief
            self.kind = kind
            self.spaceID = spaceID
            self.model = model
            self.thinking = thinking
            self.speed = speed
            self.after = after
            self.host = host
            self.reviews = reviews
            self.baseBranch = baseBranch
            self.objectiveID = objectiveID
        }
    }

    /// Short and per lead, for people and models to say: "W3".
    public let id: Int
    public var title: String
    public var kind: Kind
    public var spaceID: SpaceID
    public private(set) var state: State = .waiting
    /// Compatible with old readers: a reserved thread distinguishes starting from queued.
    public var isPending: Bool { state == .waiting && threadID != nil }
    /// One line on where it is, or how it ended. Empty when the state says it all.
    public var detail = ""
    /// Missing on pre-Fleet work, which stays local. Remote IDs never enter the local thread namespace.
    public var requestedHost: String?
    public var placement: OrchestratorPlacement?
    public internal(set) var repository: OrchestratorRepository?
    public internal(set) var reviewingHead: String?
    /// Source PR identity pinned at review admission, for both local and remote producers.
    public internal(set) var reviewingPullRequest: OrchestratorPullRequest?
    /// Admission snapshot, not a tracked local thread PR.
    public internal(set) var remoteReview: OrchestratorPullRequest?
    public var pinnedReview: OrchestratorPullRequest? { reviewingPullRequest ?? remoteReview }
    /// The thread doing it; nil before it starts and after it is closed.
    public var threadID: AgentID?
    public var branch: String?
    public var model: String?
    public var thinking: ThinkingLevel?
    public var speed: ServiceTier?
    public var after: [Int] = []
    /// An existing branch or ref this started from instead of the project's base. Never with `after`.
    public var baseBranch: String?
    /// The tip its branch verifiably carried beyond what it started from: what releases work after it, and what a
    /// dependent's checkout must still contain when it starts. A name alone is never evidence.
    public var verifiedCommit: String?
    public var reviews: Int?
    /// Optional objective this work belongs to (explicit grouping). Missing on older states.
    public var objectiveID: Int?
    /// Host-only bodies share a namespace with the target, even after one of the work rows ages out.
    public var reviewArchive: UUID?
    /// Host receipt identifying the finished report in the lead transcript.
    public var reportReceipt: UUID?
    public var reportedAt: Date?
    /// Exact bodies required in the lead's paged archive before retiring this worker.
    /// Nil means no clipped replies. Empty means a legacy tail lacks a full-body proof.
    public var reportDigests: [Data]?
    /// Number and digest of each committed review file. Nil means pre-index history.
    public var reviewEvidence: [Int: Data]?
    public var retirementIssue: String?
    /// Exact checkout path kept in place when only disposal was blocked: the settled thread retired from the
    /// sidebar while its checkout and branch stayed untouched. Nil when disposal succeeded or nothing was kept.
    public var retainedCheckoutPath: String?
    public internal(set) var settledReview: OrchestratorReviewMark?
    public var awaitingMergedTurn: Bool?
    public var reviewStorageFailed: Bool?
    /// Tokens, never report text. A cold restart cannot assume an interrupted write or send succeeded.
    public var reviewSending: UUID?
    /// Opening prompt and accepted follow-ups not yet finished. Queued passes have distinct IDs.
    public var reviewOperations: [UUID]?

    public func expectsReview(_ operation: UUID) -> Bool {
        reviews != nil && (reviewSending == operation || reviewOperations?.contains(operation) == true)
    }
    public var reviewWrite: UUID?
    public var reviewProtected: Bool { reviewStorageFailed == true || reviewSending != nil || reviewWrite != nil }
    /// On the target: W numbers are monotonic even after the reviewer row ages out.
    public internal(set) var obsoleteReviewThrough: Int?
    /// Cumulative admissions for this W, independent of revision or outcome.
    public var reviewRounds = 0
    public internal(set) var reviewMark: OrchestratorReviewMark?
    public internal(set) var obsoleteReview: Bool?
    var roundsByHead: [String: Int]?
    /// The host's one recovery offer for an interrupted working attempt. Its ID is also the
    /// operation ID written to the worker queue and transcript, so a restart can detect a send.
    public struct Continuation: Codable, Hashable, Sendable {
        public let operation: UUID
        public let conversation: String

        public init(operation: UUID, conversation: String) {
            self.operation = operation
            self.conversation = conversation
        }
    }
    public var continuation: Continuation?
    public var reminderID: UUID?
    /// Comparison only, never readiness evidence. Survives a restart during an outage.
    var checksBeforeGap: OrchestratorPullRequest.Checks?
    public var pullRequest: OrchestratorPullRequest?
    /// Kept only until its thread has it.
    public var brief: String?
    /// The lead was already reminded of it in this state.
    public var reminded = false {
        didSet { if !reminded { reminderID = nil } }
    }
    public var createdAt: Date
    public var updatedAt: Date

    init(id: Int, title: String, kind: Kind, spaceID: SpaceID, at now: Date) {
        self.id = id
        self.title = title
        self.kind = kind
        self.spaceID = spaceID
        createdAt = now
        updatedAt = now
    }

    mutating func set(_ state: State, _ detail: String, at now: Date) {
        continuation = nil
        reviewMark = nil
        if state == .working || state == .waiting {
            reportReceipt = nil
            reportedAt = nil
            retirementIssue = nil
        }
        self.state = state
        self.detail = detail
        reminded = false
        updatedAt = now
    }

    /// Back in line, after a start that a restart cut short.
    public mutating func wait(at now: Date) {
        threadID = nil
        reviewOperations = nil
        branch = nil
        verifiedCommit = nil
        set(.waiting, "", at: now)
    }

    public static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first { !$0.allSatisfy { $0.isWhitespace } } ?? ""
        return String(line.trimmingCharacters(in: CharacterSet(charactersIn: "#*- ").union(.whitespaces)).prefix(160))
    }

    /// A full commit id (40 or 64 hex): the only shape stored as evidence. Mirrors `GitWorktree.isCommitOID`,
    /// which this module cannot see.
    public static func isCommitOID(_ value: String) -> Bool {
        (value.count == 40 || value.count == 64) && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Row details the host sets when verification comes back negative. Cleared as soon as fresher evidence verifies.
    public static let noCommitsDetail = "Its branch has no commits yet."
    public static let offBranchDetail = "Its worktree is not on its branch — have it switch back."
    public static let unprovableDetail = "No verified commit on its branch — have it push and open a pull request, or dispatch new work from its branch."
    /// A deletion stopped open work: absence, never handling of a prior escalation.
    public static let deletedDetail = "Its thread was deleted"
    /// Its verified commit vanished (reset or replaced): a new failure, never handling of a prior escalation.
    public static let invalidatedDetail = "Its branch no longer has the verified commit"

    /// Drops a verification detail superseded by fresh evidence. Anything else on the row stays.
    static func clearVerificationDetail(_ work: inout OrchestratorWork) {
        if work.detail == noCommitsDetail || work.detail == offBranchDetail || work.detail == unprovableDetail { work.detail = "" }
    }

    /// The trimmed `ref` when it is safe to start a worktree from: shaped like a branch name, never flag-like
    /// (`-...`), traversing (`..`), or carrying revision syntax (`@{`, `~`, `^`, `:`). Git itself stays the final
    /// arbiter — an unknown but well-shaped ref fails safely when the worktree is made — so this only refuses what
    /// no branch could be. Nil refuses.
    public static func validatedBaseBranch(_ ref: String) -> String? {
        let name = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 250, !name.hasPrefix("-"), !name.hasPrefix("/"), !name.hasSuffix("/"),
              !name.hasSuffix("."), !name.hasSuffix(".lock"), name != "@",
              !name.contains("//"), !name.contains(".."), !name.contains("@{") else { return nil }
        guard !name.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        for scalar in name.unicodeScalars {
            guard scalar.value >= 0x20, scalar.value != 0x7F, !"~^:?*[\\".unicodeScalars.contains(scalar) else { return nil }
        }
        guard !name.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        return name
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, kind, spaceID, state, detail, threadID, branch, model, thinking, speed, after, baseBranch, verifiedCommit
        case reviews, reviewRounds, objectiveID
        case reportReceipt, reportedAt, reportDigests, reviewEvidence, retirementIssue, retainedCheckoutPath, settledReview, awaitingMergedTurn
        case reviewMark, reviewingHead, obsoleteReview, roundsByHead, reminderID, checksBeforeGap, reviewArchive, reviewStorageFailed
        case reviewSending, reviewOperations, reviewWrite, obsoleteReviewThrough
        case continuation
        case pullRequest, brief, reminded, createdAt, updatedAt
        case requestedHost, placement, repository, reviewingPullRequest, remoteReview
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestedHost = try c.decodeIfPresent(String.self, forKey: .requestedHost)
        placement = try c.decodeIfPresent(OrchestratorPlacement.self, forKey: .placement)
        repository = try c.decodeIfPresent(OrchestratorRepository.self, forKey: .repository)
        remoteReview = try c.decodeIfPresent(OrchestratorPullRequest.self, forKey: .remoteReview)
        reviewingPullRequest = try c.decodeIfPresent(OrchestratorPullRequest.self, forKey: .reviewingPullRequest)
        id = try c.decode(Int.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        // A kind or state from a newer build must not lose the whole workspace.
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .change
        spaceID = try c.decode(SpaceID.self, forKey: .spaceID)
        state = (try? c.decode(State.self, forKey: .state)) ?? .stopped
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        threadID = try c.decodeIfPresent(AgentID.self, forKey: .threadID)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        thinking = try? c.decodeIfPresent(ThinkingLevel.self, forKey: .thinking)
        speed = try? c.decodeIfPresent(ServiceTier.self, forKey: .speed)
        after = try c.decodeIfPresent([Int].self, forKey: .after) ?? []
        baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
        verifiedCommit = try c.decodeIfPresent(String.self, forKey: .verifiedCommit)
        reviews = try c.decodeIfPresent(Int.self, forKey: .reviews)
        objectiveID = try c.decodeIfPresent(Int.self, forKey: .objectiveID)
        reviewOperations = try c.decodeIfPresent([UUID].self, forKey: .reviewOperations)
        reviewSending = try c.decodeIfPresent(UUID.self, forKey: .reviewSending)
        reviewWrite = try c.decodeIfPresent(UUID.self, forKey: .reviewWrite)
        obsoleteReviewThrough = try c.decodeIfPresent(Int.self, forKey: .obsoleteReviewThrough)
        reviewArchive = try c.decodeIfPresent(UUID.self, forKey: .reviewArchive)
        reportReceipt = try c.decodeIfPresent(UUID.self, forKey: .reportReceipt)
        reviewEvidence = try c.decodeIfPresent([Int: Data].self, forKey: .reviewEvidence)
        reportDigests = try c.decodeIfPresent([Data].self, forKey: .reportDigests)
        reportedAt = try c.decodeIfPresent(Date.self, forKey: .reportedAt)
        retirementIssue = try c.decodeIfPresent(String.self, forKey: .retirementIssue)
        retainedCheckoutPath = try c.decodeIfPresent(String.self, forKey: .retainedCheckoutPath)
        settledReview = try c.decodeIfPresent(OrchestratorReviewMark.self, forKey: .settledReview)
        awaitingMergedTurn = try c.decodeIfPresent(Bool.self, forKey: .awaitingMergedTurn)
        reviewStorageFailed = try c.decodeIfPresent(Bool.self, forKey: .reviewStorageFailed)
        reviewMark = try? c.decodeIfPresent(OrchestratorReviewMark.self, forKey: .reviewMark)
        obsoleteReview = try c.decodeIfPresent(Bool.self, forKey: .obsoleteReview)
        roundsByHead = try c.decodeIfPresent([String: Int].self, forKey: .roundsByHead)
        continuation = try c.decodeIfPresent(Continuation.self, forKey: .continuation)
        reminderID = try c.decodeIfPresent(UUID.self, forKey: .reminderID)
        checksBeforeGap = try? c.decodeIfPresent(OrchestratorPullRequest.Checks.self, forKey: .checksBeforeGap)
        reviewingHead = try? c.decodeIfPresent(String.self, forKey: .reviewingHead)
        reviewRounds = try c.decodeIfPresent(Int.self, forKey: .reviewRounds) ?? 0
        pullRequest = try? c.decodeIfPresent(OrchestratorPullRequest.self, forKey: .pullRequest)
        brief = try c.decodeIfPresent(String.self, forKey: .brief)
        reminded = try c.decodeIfPresent(Bool.self, forKey: .reminded) ?? false
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }
}
