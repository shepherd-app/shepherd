import Foundation

/// A presentation refinement, never a dependency or settlement state.
public enum OrchestratorReviewStage: String, Sendable {
    case awaitingReview, reviewing, changesRequested, verifying, readyToMerge, merged
    case noPullRequest, closed, failed, checksFailed
}

extension OrchestratorPullRequest {
    public enum Checks: String, Codable, Sendable { case pending, failed, passed, skipped, absent }
    public enum Availability: String, Codable, Sendable { case open, draft, closed }

    var allowsReadiness: Bool {
        availability == .open && checks != .failed && checks != .pending
    }
}

/// Only these declarations can come from the lead. Evidence is its report, not an inferred verdict.
public struct OrchestratorReviewMark: Hashable, Codable, Sendable {
    public enum Action: String, Codable, Sendable { case changesRequested, verifying, readyToMerge }
    public let head: String
    public let action: Action
    public let evidence: String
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
               reviewer.reviews == id && reviewer.reviewingHead == head && reviewer.state == .working
                   && reviewer.brief == nil && !reviewer.reminded
                   && agents.contains { $0.id == reviewer.threadID && $0.status == .working
                       && $0.waitingOn == nil && $0.harnessStopped != true && $0.keptQuestion == nil }
           }) { return .reviewing }
        if pull.checks == .failed { return .checksFailed }
        guard let mark = item.reviewMark, mark.head == pull.head else { return .awaitingReview }
        switch mark.action {
        case .changesRequested: return .changesRequested
        case .verifying: return .verifying
        case .readyToMerge: return pull.allowsReadiness ? .readyToMerge : .awaitingReview
        }
    }

    public mutating func markReview(_ id: Int, head: String, action: OrchestratorReviewMark.Action,
                                    evidence: String, at now: Date) throws(OrchestratorRefusal) {
        let note = OrchestratorWork.firstLine(evidence)
        guard !stopped, let index = work.firstIndex(where: { $0.id == id }), work[index].state == .inReview,
              let pull = work[index].pullRequest, !pull.merged, pull.availability != .closed,
              !head.isEmpty, pull.head == head, !note.isEmpty else {
            throw OrchestratorRefusal("Read orchestrator_status and supply the current open PR head and concrete evidence.")
        }
        guard !work.contains(where: { $0.reviews == id && $0.state.isOpen }) else {
            throw OrchestratorRefusal("Resolve the outstanding review first.")
        }
        guard action != .readyToMerge || pull.allowsReadiness else {
            throw OrchestratorRefusal("Readiness requires a non-draft open PR without pending or failed checks.")
        }
        guard work[index].reviewMark?.action != action else { return }
        work[index].reviewMark = .init(head: head, action: action, evidence: note)
        work[index].updatedAt = now
        work[index].reminded = false
    }

    mutating func invalidateReview(of id: Int) {
        for index in work.indices {
            if work[index].id == id {
                work[index].reviewMark = nil
                work[index].reminded = false
            }
            if work[index].reviews == id { work[index].reviewingHead = nil }
        }
    }

    public mutating func pullRequestAbsent(_ thread: AgentID) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].pullRequest != nil,
              work[index].state != .merged else { return }
        invalidateReview(of: work[index].id)
        work[index].pullRequest = nil
    }

    /// A linked reviewer owns the next event (including a failure, user question or quiet warning).
    /// Never issue a second request for its parent while that review remains open.
    var unattendedIndices: [Int] {
        guard !stopped, updates.isEmpty else { return [] }
        let covered = Set(work.filter(\.state.isOpen).compactMap(\.reviews))
        return work.indices.filter {
            let item = work[$0]
            return [.inReview, .failed].contains(item.state) && !item.reminded && !covered.contains(item.id)
                && item.pullRequest?.availability != .closed
        }
    }

    public var awaitingAttention: [OrchestratorWork] { unattendedIndices.map { work[$0] } }
}
