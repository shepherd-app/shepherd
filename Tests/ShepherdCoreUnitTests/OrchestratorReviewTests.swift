import Foundation
import Testing
@testable import ShepherdCore

@Suite struct OrchestratorReviewTests {
    let now = Date(timeIntervalSince1970: 1000)
    let space = SpaceID()
    let a = AgentID(), b = AgentID(), reviewer = AgentID()
    let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc", checks: .absent, availability: .open)

    func fixture() throws -> OrchestratorLead {
        var lead = OrchestratorLead()
        for (name, thread) in [("A", a), ("B", b), ("Unrelated", AgentID())] {
            let id = try lead.add(.init(title: name, brief: "Do it", spaceID: space), at: now)
            _ = lead.claim(id, thread: thread, branch: name, at: now)
            _ = lead.started(id, thread: thread, model: nil)
        }
        lead.turnEnded(a, text: "Merged", pullRequest: pull, at: now)
        lead.turnEnded(b, text: "Ready to merge", pullRequest: .init(number: 2, url: "b", merged: false, head: "def"), at: now)
        return lead
    }

    @Test func onlyActiveLinkedReviewerCountsAndUnrelatedWorkNeverSuppressesB() throws {
        var lead = try fixture()
        let review = try lead.add(.init(title: "Review A", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(review, thread: reviewer, branch: "review", at: now)
        _ = lead.started(review, thread: reviewer, model: nil)
        var agent = Agent(id: reviewer, name: "Reader", spaceID: space, tabID: TabID())
        agent.status = .working
        #expect(lead.reviewStage(for: 1, agents: [agent]) == .reviewing)
        #expect(lead.reviewStage(for: 2, agents: [agent]) == .awaitingReview)
        #expect(lead.awaitingAttention.isEmpty)
        lead.updates.removeAll()
        let reminded = lead.unattended()
        #expect(reminded.map(\.id) == [2])
        agent.status = .blocked
        #expect(lead.reviewStage(for: 1, agents: [agent]) == .awaitingReview)
        agent.status = .working
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored.awaitingAttention.isEmpty)
        #expect(restored.reviewStage(for: 1, agents: []) == .awaitingReview)
        lead.quiet(reviewer, minutes: 20, at: now)
        #expect(lead.reviewStage(for: 1, agents: [agent]) == .awaitingReview)
        #expect(lead.updates.map(\.kind) == [.quiet])
        lead.turnEnded(reviewer, text: "Ready to merge", pullRequest: nil, at: now)
        lead.updates.removeAll()
        #expect(lead.awaitingAttention.map(\.id) == [1])
        _ = lead.stop(at: now)
        #expect(lead.awaitingAttention.isEmpty)
    }

    @Test func reviewerCoverageAndBudgetFollowTheExactRevision() throws {
        var lead = try fixture()
        let draft = OrchestratorWork.Draft(title: "Review", brief: "Read", spaceID: space, reviews: 1)
        let old = try lead.add(draft, at: now)
        _ = lead.claim(old, thread: reviewer, branch: "reader", at: now)
        _ = lead.started(old, thread: reviewer, model: nil)
        #expect(lead.base(of: lead[old]!) == "abc")
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
        lead.updates.removeAll()
        var next = pull
        next.head = "def"
        lead.pullRequestSeen(a, next, at: now)
        #expect(lead.awaitingAttention.map(\.id).contains(1))
        #expect(lead[1]?.reviewRounds == 0)
        let replacement = try lead.add(draft, at: now)
        #expect(lead[replacement]?.reviewingHead == "def")
        #expect(lead[old]?.reviewingHead == "abc")
        #expect(!lead.isCurrentReviewer(lead[old]!))
        lead.turnEnded(reviewer, text: "Approved", pullRequest: nil, at: now)
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
        lead.pullRequestSeen(a, pull, at: now)
        #expect(lead[replacement]?.state == .stopped)
        #expect(lead[1]?.reviewRounds == 1)
        #expect(!lead.isCurrentReviewer(lead[old]!))
        let last = try lead.add(draft, at: now)
        try lead.settle(last, .done, note: "Read", at: now)
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
    }

    @Test func reviewerSendReservationFencesRefusalAndImmediateSettlement() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        let claimed = lead.claim(id, thread: reviewer, branch: "r", at: now)
        let started = lead.started(id, thread: reviewer, model: nil)
        #expect(claimed && started)
        lead.turnEnded(reviewer, text: "Findings", pullRequest: nil, at: now)
        let prior = lead, refused = UUID()
        try lead.reserveReviewSend(reviewer, token: refused)
        #expect(throws: OrchestratorRefusal.self) { try lead.reserveReviewSend(reviewer, token: UUID()) }
        lead.resolveReviewSend(reviewer, token: refused, accepted: false, at: now)
        #expect(lead == prior)
        let sent = UUID()
        try lead.reserveReviewSend(reviewer, token: sent)
        lead.resolveReviewSend(reviewer, token: sent, accepted: true, at: now)
        lead.turnEnded(reviewer, text: "Tests passed", pullRequest: nil, at: now)
        lead.resolveReviewSend(reviewer, token: sent, accepted: true, at: now)
        #expect(lead[id]?.state == .done)
        #expect(lead.updates.last?.text == "Tests passed")
    }

    @Test func coldRestartRetiresOnlyPendingReviewsAndDoesNotResumeThem() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        let opening = UUID(), queued = UUID(), replacement = UUID()
        _ = lead.claim(id, thread: reviewer, branch: "r", reviewToken: opening, at: now)
        _ = lead.started(id, thread: reviewer, model: nil)
        try lead.reserveReviewSend(reviewer, token: queued)
        lead.resolveReviewSend(reviewer, token: queued, accepted: true, at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(lead[id]?.reviewOperations == [opening, queued])
        lead.recoverInterruptedReviews(at: now)
        lead.workingAgain(reviewer, at: now)
        #expect(lead[id]?.state == .needsYou && lead[id]?.reviewOperations == nil)
        try lead.reserveReviewSend(reviewer, token: replacement)
        lead.resolveReviewSend(reviewer, token: replacement, accepted: true, at: now)
        lead.withdrawReview(reviewer, token: opening, at: now)
        #expect(lead[id]?.reviewOperations == [replacement])
        _ = lead.stop(at: now)
        lead.recoverInterruptedReviews(at: now)
        #expect(lead.stopped && lead[id]?.state == .stopped && lead[id]?.reviewOperations == nil)
    }

    @Test func obsoleteWatermarkSurvivesReviewerEvictionBeforeHeadChange() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        let claimed = lead.claim(id, thread: reviewer, branch: "r", at: now)
        let started = lead.started(id, thread: reviewer, model: nil)
        #expect(claimed && started)
        lead.turnEnded(reviewer, text: "Findings", pullRequest: nil, at: now)
        lead.threadGone(reviewer, at: now)
        for n in 0..<OrchestratorLead.settledLimit {
            let later = try lead.add(.init(title: String(n), brief: "Work", spaceID: space), at: now)
            try lead.settle(later, .done, note: "Done", at: now)
        }
        #expect(lead[id] == nil)
        var changed = pull
        changed.head = "new"
        lead.pullRequestSeen(a, changed, at: now)
        lead.pullRequestSeen(a, pull, at: now)
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect((restored[1]?.obsoleteReviewThrough ?? 0) >= id)
        #expect(restored.reviewStage(for: 1, agents: []) == .awaitingReview)
    }

    @Test func unknownIsNotAbsentAndSkippedIsNotProof() throws {
        var lead = try fixture()
        var seen = pull
        for checks: OrchestratorPullRequest.Checks? in [nil, .absent, .skipped, .pending, .failed, .passed] {
            seen.checks = checks
            lead.pullRequestSeen(a, seen, at: now)
            let local = try? lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "Smoke suite passed", proof: .local, at: now)
            #expect((local != nil) == (checks == .absent || checks == .skipped || checks == .passed))
            let ci = try? lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI", proof: .github, at: now)
            #expect((ci != nil) == (checks == .passed))
            lead.lookupUnavailable(a)
            #expect(lead[1]?.pullRequest?.checks == nil)
            #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
        }
    }

    @Test func decisionsAreFencedAndNeverImplyMerged() throws {
        var lead = try fixture()
        for action in [OrchestratorReviewMark.Action.changesRequested, .verifying, .readyToMerge] {
            try lead.markReview(1, head: "abc", action: action, evidence: "Unit suite 10 passed", proof: .local, at: now)
            #expect(lead.reviewStage(for: 1, agents: [])?.rawValue == action.rawValue)
            #expect(lead[1]?.state == .inReview)
        }
        #expect(try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead)) == lead)
        var seen = pull
        seen.checks = .failed
        lead.pullRequestSeen(a, seen, at: now)
        #expect(lead.reviewStage(for: 1, agents: []) == .checksFailed)
        #expect(throws: OrchestratorRefusal.self) { try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "OK", at: now) }
        seen.checks = .skipped
        lead.pullRequestSeen(a, seen, at: now)
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
        try lead.markReview(1, head: "abc", action: .verifying, evidence: "Build", at: now)
        seen.head = "xyz"
        lead.pullRequestSeen(a, seen, at: now)
        #expect(lead[1]?.reviewMark == nil)
        #expect(throws: OrchestratorRefusal.self) { try lead.markReview(1, head: "abc", action: .verifying, evidence: "Build", at: now) }
        try lead.markReview(1, head: "xyz", action: .changesRequested, evidence: "Fix crash", at: now)
        try lead.resumed(1, at: now)
        #expect(lead[1]?.reviewMark == nil)
        lead.pullRequestAbsent(a)
        lead.turnEnded(a, text: "Merged", pullRequest: nil, at: now)
        #expect(lead.reviewStage(for: 1, agents: []) == .noPullRequest)
        #expect(throws: OrchestratorRefusal.self) { try lead.settle(1, .merged, note: "", at: now) }
        seen.merged = true
        lead.pullRequestSeen(a, seen, at: now)
        #expect(lead.reviewStage(for: 1, agents: []) == .merged)
        try lead.settle(2, .needsYou, note: "Hold", at: now)
        lead.updates.removeAll()
        #expect(lead.awaitingAttention.isEmpty)
    }
}
