import Foundation

/// A presentation refinement, never a settlement state. `waitingOnWork` presents the lead's own declared
/// verification link, not an automatic dependency: the work stays `inReview` until the lead moves it on.
public enum OrchestratorReviewStage: String, Sendable {
    case awaitingReview, reviewing, changesRequested, verifying, waitingOnWork, readyToMerge, merged
    case noPullRequest, closed, failed, checksFailed
}

extension OrchestratorPullRequest {
    public enum Checks: String, Codable, Sendable { case pending, failed, passed, skipped, absent }
    public enum Availability: String, Codable, Sendable { case open, draft, closed }
    public enum Mergeability: String, Codable, Sendable { case mergeable, conflicting, unknown }

    func allowsReadiness(_ proof: OrchestratorReviewMark.Proof?) -> Bool {
        guard availability == .open, mergeable != .conflicting, let checks, checks != .failed, checks != .pending else { return false }
        return proof == .local || (proof == .github && checks == .passed)
    }
}

/// Only these declarations can come from the lead. Evidence is its report, not an inferred verdict.
public struct OrchestratorReviewMark: Hashable, Codable, Sendable {
    public enum Action: String, Codable, Sendable { case changesRequested, verifying, readyToMerge }
    public enum Proof: String, Codable, Sendable { case local, github }
    public let proof: Proof?
    public let head: String
    public let action: Action
    public let evidence: String
    /// Only with `verifying`: the other work on this lead whose completion the verification waits on.
    /// A declared hold, never approval, and never evidence that anything runs. Missing on older marks.
    public let waitingOn: Int?

    public init(proof: Proof?, head: String, action: Action, evidence: String, waitingOn: Int? = nil) {
        self.proof = proof
        self.head = head
        self.action = action
        self.evidence = evidence
        self.waitingOn = waitingOn
    }
}

extension OrchestratorLead {
    /// Supply the agents from the same state snapshot. A claim, old working record or a review on another
    /// revision isn't evidence that anyone is reading this change now.
    public func reviewStage(for id: Int, agents: [Agent]) -> OrchestratorReviewStage? {
        guard let item = self[id] else { return nil }
        if item.state == .merged { return .merged }
        if item.state == .failed { return .failed }
        guard item.state == .inReview else { return nil }
        guard let pull = item.pullRequest else { return .noPullRequest }
        if pull.availability == .closed { return .closed }
        if !stopped, let head = pull.head, !head.isEmpty,
           work.contains(where: { reviewer in
               reviewer.reviews == id && reviewer.reviewingHead == head && isCurrentReviewer(reviewer) && reviewer.state == .working
                   && reviewer.brief == nil && !reviewer.reminded
                   && agents.contains { $0.id == reviewer.threadID && $0.status == .working
                       && $0.waitingOn == nil && $0.harnessStopped != true && $0.keptQuestion == nil }
           }) { return .reviewing }
        if pull.checks == .failed { return .checksFailed }
        guard let mark = item.reviewMark, mark.head == pull.head else { return .awaitingReview }
        switch mark.action {
        case .changesRequested: return .changesRequested
        case .verifying: return mark.waitingOn == nil ? .verifying : .waitingOnWork
        case .readyToMerge: return pull.allowsReadiness(mark.proof) ? .readyToMerge : .awaitingReview
        }
    }

    public mutating func markReview(_ id: Int, head: String, action: OrchestratorReviewMark.Action,
                                    evidence: String, proof: OrchestratorReviewMark.Proof? = nil, waitingOn: Int? = nil, at now: Date) throws(OrchestratorRefusal) {
        let note = OrchestratorWork.firstLine(evidence)
        guard !stopped, let index = work.firstIndex(where: { $0.id == id }), work[index].state == .inReview,
              let pull = work[index].pullRequest, !pull.merged, pull.availability != .closed,
              !head.isEmpty, pull.head == head, !note.isEmpty else {
            throw OrchestratorRefusal("Read orchestrator_status and supply the current open PR head and concrete evidence.")
        }
        guard pendingReviewer(for: id) == nil else {
            throw OrchestratorRefusal("Resolve the outstanding review first.")
        }
        guard action != .readyToMerge || pull.allowsReadiness(proof) else {
            throw OrchestratorRefusal("Readiness requires a fresh open non-draft PR without merge conflicts, no failed, unknown or pending checks, and proof: github (all passed) or local (name actual passing checks on this head).")
        }
        if let waitingOn {
            guard action == .verifying else {
                throw OrchestratorRefusal("waitingOn links a verifying hold to the work it waits on; changesRequested and readyToMerge stand on their own head.")
            }
            guard waitingOn != id else { throw OrchestratorRefusal("W\(id) cannot wait on itself.") }
            guard self[waitingOn] != nil else { throw OrchestratorRefusal("There is no W\(waitingOn) on this lead to wait on.") }
            var seen: Set<Int> = [id]
            var cursor = waitingOn
            while let next = self[cursor]?.reviewMark?.waitingOn {
                guard seen.insert(next).inserted else {
                    throw OrchestratorRefusal("Waiting on W\(waitingOn) would cycle back to W\(id).")
                }
                cursor = next
            }
        }
        retireWaitingReviews(of: id, at: now)
        let mark = OrchestratorReviewMark(proof: proof, head: head, action: action, evidence: note, waitingOn: waitingOn)
        let unchanged = work[index].reviewMark == mark
        work[index].reviewMark = mark
        if unchanged { return }
        work[index].updatedAt = now
        work[index].reminded = false
        rearmVerificationWaiters(of: id, at: now)
    }

    /// Verification linked to `target` names it, so when it moves its waiters hear again. This only re-arms
    /// the reminder; it never approves, merges or dispatches anything.
    mutating func rearmVerificationWaiters(of target: Int, at now: Date) {
        for i in work.indices where work[i].reviewMark?.waitingOn == target {
            work[i].reminded = false
            work[i].updatedAt = now
        }
    }

    mutating func invalidateReview(of id: Int, preserveDelivery: Bool = false, keepingHead: String? = nil) {
        for index in work.indices {
            if work[index].id == id {
                if work[index].reviews == nil, work[index].reviewArchive != nil,
                   keepingHead == nil || !work.contains(where: { $0.reviews == id && $0.reviewingHead == keepingHead && $0.obsoleteReview != true }) {
                    work[index].obsoleteReviewThrough = nextNumber - 1
                }
                if keepingHead == nil || work[index].reviewMark?.head != keepingHead {
                    work[index].reviewMark = nil
                }
                if !preserveDelivery { work[index].reminded = false }
            }
            if work[index].reviews == id {
                if let keepingHead, work[index].reviewingHead == keepingHead, work[index].obsoleteReview != true {
                    continue
                }
                work[index].obsoleteReview = true
                if work[index].state == .waiting {
                    work[index].set(.stopped, "Review superseded before start", at: work[index].updatedAt)
                }
            }
        }
    }

    public func isCurrentReviewer(_ reviewer: OrchestratorWork) -> Bool {
        guard reviewer.obsoleteReview != true, let target = reviewer.reviews.flatMap({ self[$0] }),
              target.pullRequest?.availability != .closed else { return false }
        if target.state == .working {
            guard !target.needsOutcomeValidation, target.placement?.remote == nil,
                  let pinned = reviewer.reviewingHead, OrchestratorWork.isCommitOID(pinned),
                  let currentHead = target.reviewableCommitHead else { return false }
            return pinned == currentHead
        }
        guard target.state == .inReview else { return false }
        if let remote = target.placement?.remote {
            // A remote producer has no local pull request: the pinned head must match the
            // verified remote head. An unverified outcome or a moved head is stale.
            guard !target.needsOutcomeValidation, let pinned = reviewer.reviewingHead, pinned == remote.head else { return false }
            return true
        }
        if let prHead = target.pullRequest?.head {
            return reviewer.reviewingHead == prHead
        }
        if let pinned = reviewer.reviewingHead {
            return OrchestratorWork.isCommitOID(pinned) && pinned == target.verifiedCommit
        }
        return target.pullRequest == nil
    }

    /// Whether `id` is currently eligible to prompt the lead for landing via the lead's own
    /// merge path and repository rules. Never grants merge authority and never auto-merges:
    /// requires not stopped, inReview, open non-draft non-conflicting PR with exact-head
    /// `readyToMerge` mark passing `allowsReadiness`, and no pending reviewer.
    public func isEligibleForLandingPrompt(_ id: Int) -> Bool {
        guard !stopped, let item = self[id], item.state == .inReview,
              !item.needsOutcomeValidation,
              let pull = item.pullRequest, !pull.merged,
              let head = pull.head, !head.isEmpty,
              let mark = item.reviewMark, mark.action == .readyToMerge,
              mark.head == head, pull.allowsReadiness(mark.proof),
              pendingReviewer(for: id) == nil else { return false }
        return true
    }

    public mutating func lookupUnavailable(_ thread: AgentID) {
        // A fast completion can beat confirmation of the worker's opening.
        guard let index = work.firstIndex(where: { $0.threadID == thread }),
              [.waiting, .working, .needsYou, .inReview].contains(work[index].state) else { return }
        // Losing freshness revokes proof, not an accepted or in-flight delivery.
        work[index].pullRequest?.baseRefName = nil
        work[index].pullRequest?.mergeable = nil
        if let checks = work[index].pullRequest?.checks {
            work[index].checksBeforeGap = checks
            work[index].pullRequest?.checks = nil
        }
        if work[index].reviewMark?.action == .readyToMerge {
            work[index].reviewMark = nil
        }
        rearmVerificationWaiters(of: work[index].id, at: work[index].updatedAt)
    }

    public mutating func pullRequestAbsent(_ thread: AgentID) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].pullRequest != nil,
              work[index].state != .merged else { return }
        invalidateReview(of: work[index].id)
        work[index].checksBeforeGap = nil
        work[index].pullRequest = nil
        rearmVerificationWaiters(of: work[index].id, at: work[index].updatedAt)
    }

    /// Revision identity alone doesn't guarantee that a queued reviewer can ever start.
    private func coversTarget(_ reviewer: OrchestratorWork) -> Bool {
        guard reviewer.state.isOpen, isCurrentReviewer(reviewer) else { return false }
        guard reviewer.state == .waiting else { return true }
        var pending = reviewer.after
        var visited = Set<Int>()
        while let id = pending.popLast() {
            guard visited.insert(id).inserted, let dependency = self[id] else { continue }
            switch dependency.state {
            case .failed, .stopped: return false
            case .waiting: pending += dependency.after
            default: continue
            }
        }
        return true
    }

    public func pendingReviewer(for id: Int) -> OrchestratorWork? {
        work.first { $0.reviews == id && coversTarget($0) }
    }

    /// Dependency recovery and Resume must not launch a superseded review or bypass a person hold.
    /// A parked review keeps its brief, so without this Resume would put it back in line beside its replacement.
    mutating func retireWaitingReviews(of id: Int, at now: Date) {
        for i in work.indices where work[i].reviews == id && (work[i].state == .waiting || requeuesOnResume(work[i])) {
            work[i].obsoleteReview = true
            work[i].set(.stopped, "Review superseded before start", at: now)
        }
    }

    /// A linked reviewer owns the next event (including a failure, user question or quiet warning).
    /// Never issue a second request for its parent while that review remains open.
    var unattendedIndices: [Int] {
        guard !stopped, updates.isEmpty else { return [] }
        let covered = Set(work.filter(coversTarget).compactMap(\.reviews))
        return work.indices.filter {
            let item = work[$0]
            return [.inReview, .failed].contains(item.state) && !item.reminded && !covered.contains(item.id)
                && item.pullRequest?.availability != .closed && (item.reviews == nil || isCurrentReviewer(item)) && !item.needsOutcomeValidation
        }
    }

    public var awaitingAttention: [OrchestratorWork] { unattendedIndices.map { work[$0] } }
}
