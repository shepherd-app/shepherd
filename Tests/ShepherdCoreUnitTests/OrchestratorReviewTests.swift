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

    @Test(arguments: [OrchestratorWork.State.stopped, .failed])
    func strandedReviewerDoesNotOwnTheTarget(_ outcome: OrchestratorWork.State) throws {
        var lead = try fixture()
        let draft = OrchestratorWork.Draft(title: "Read", brief: "Check", spaceID: space, reviews: 1)
        var queued = draft
        queued.after = [3]
        let old = try lead.add(queued, at: now)
        lead.updates.removeAll()
        #expect(!lead.awaitingAttention.contains { $0.id == 1 })
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
        if outcome == .failed {
            lead.turnFailed(lead[3]!.threadID!, "Failed", at: now)
        } else {
            try lead.settle(3, .stopped, note: "Stopped", at: now)
        }
        lead.updates.removeAll()
        #expect(lead.unattended().contains { $0.id == 1 })
        var decided = lead
        try decided.markReview(1, head: "abc", action: .verifying, evidence: "Build", at: now)
        #expect(decided[old]?.state == .stopped)
        let replacement = try lead.add(draft, at: now)
        try lead.settle(3, .done, note: "Recovered", at: now)
        #expect(lead.startable.map(\.id) == [replacement])
        #expect(lead[old]?.state == .stopped)
        #expect(!lead.awaitingAttention.contains { $0.id == 1 })
        try lead.settle(replacement, .done, note: "Read", at: now)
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
        lead.recoverInterruptedReviews(at: now, existingThreads: [reviewer])
        lead.workingAgain(reviewer, at: now)
        #expect(lead[id]?.state == .needsYou && lead[id]?.reviewOperations == nil)
        try lead.reserveReviewSend(reviewer, token: replacement)
        lead.resolveReviewSend(reviewer, token: replacement, accepted: true, at: now)
        lead.withdrawReview(reviewer, token: opening, at: now)
        #expect(lead[id]?.reviewOperations == [replacement])
        _ = lead.stop(at: now)
        lead.recoverInterruptedReviews(at: now, existingThreads: [reviewer])
        #expect(lead.stopped && lead[id]?.state == .stopped && lead[id]?.reviewOperations == nil)
    }

    @Test func preCreationClaimRequeuesOnceAfterReload() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        let opening = UUID()
        _ = lead.claim(id, thread: reviewer, branch: "r", reviewToken: opening, at: now)
        // Persist/reload before creation: the thread never existed.
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let rounds = lead[1]?.reviewRounds
        lead.recoverInterruptedReviews(at: now, existingThreads: [])
        #expect(lead[id]?.state == .waiting && lead[id]?.threadID == nil)
        #expect(lead[id]?.reviewOperations == nil && lead[id]?.brief != nil)
        #expect(!lead.updates.contains { $0.work == id } && lead[1]?.reviewRounds == rounds)
        lead.recoverInterruptedReviews(at: now, existingThreads: [])
        #expect(lead[id]?.state == .waiting && !lead.updates.contains { $0.work == id })
        // The requeued review starts normally with a stable archive and no new charge.
        let archive = lead[id]?.reviewArchive
        _ = lead.claim(id, thread: reviewer, branch: "r", reviewToken: UUID(), at: now)
        #expect(lead[id]?.reviewArchive == archive && lead[id]?.reviewOperations?.count == 1)
        #expect(lead[1]?.reviewRounds == rounds)
    }

    @Test func createdButUnstartedThreadIsNeverAbandonedForADuplicate() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reviewer, branch: "r", reviewToken: UUID(), at: now)
        // Crash between creation and started(): brief still held, but the thread record exists.
        lead.recoverInterruptedReviews(at: now, existingThreads: [reviewer])
        #expect(lead[id]?.state == .needsYou && lead[id]?.threadID == reviewer)
        #expect(lead[id]?.reviewOperations == nil)
        #expect(lead.updates.contains { $0.work == id })
    }

    @Test func ambiguousStartedSendStillFailsClosedBeforeCreation() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reviewer, branch: "r", reviewToken: UUID(), at: now)
        try lead.reserveReviewSend(reviewer, token: UUID())
        lead.recoverInterruptedReviews(at: now, existingThreads: [])
        #expect(lead[id]?.reviewStorageFailed == true && lead[id]?.state == .needsYou)
        #expect(lead.updates.contains { $0.work == id })
    }

    @Test func stoppedPreCreationClaimClearsQuietlyWithoutRequeue() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Read", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reviewer, branch: "r", reviewToken: UUID(), at: now)
        _ = lead.stop(at: now)
        lead.recoverInterruptedReviews(at: now, existingThreads: [])
        #expect(lead[id]?.state == .stopped && lead[id]?.threadID == nil)
        #expect(lead[id]?.reviewOperations == nil && lead.updates.isEmpty)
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

    @Test func upgradeAddsBranchOnlyReviewsToTrimmedPinnedChargesExactlyOnce() throws {
        var lead = try fixture()
        lead.pullRequestAbsent(a)
        let draft = OrchestratorWork.Draft(title: "Read", brief: "Check", spaceID: space, reviews: 1)
        let local = try lead.add(draft, at: now)
        try lead.settle(local, .done, note: "Read branch", at: now)
        lead.work[0].roundsByHead = ["abc": 1] // Older pinned row already trimmed.
        let pinned = try lead.add(.init(title: "Read B", brief: "Check", spaceID: space, reviews: 2), at: now)
        try lead.settle(pinned, .done, note: "Read def", at: now)
        lead.work[1].roundsByHead = ["def": 1] // Same admission as the retained row.
        for _ in 0..<2 {
            lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
            #expect(lead[1]?.reviewRounds == 2)
            #expect(lead[2]?.reviewRounds == 1)
            #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
            lead.pullRequestSeen(a, pull, at: now)
        }
    }

    @Test(arguments: [true, false])
    func personHoldRetiresQueuedReviewAcrossRecovery(pinned: Bool) throws {
        var lead = try fixture()
        if !pinned { lead.pullRequestAbsent(a) }
        let queued = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, after: [3], reviews: 1), at: now)
        lead.turnFailed(lead[3]!.threadID!, "Failed", at: now)
        try lead.settle(1, .needsYou, note: "Decide", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        try lead.settle(3, .done, note: "Recovered", at: now)
        #expect(lead[1]?.state == .needsYou)
        #expect(lead[queued]?.state == .stopped)
        #expect(lead.startable.isEmpty)
        let claimed = lead.claim(queued, thread: reviewer, branch: "reader", at: now)
        #expect(!claimed)
    }

    @Test func parkedReviewDoesNotRelaunchBesideItsReplacement() throws {
        var lead = try fixture()
        let draft = OrchestratorWork.Draft(title: "Read", brief: "Check", spaceID: space, reviews: 1)
        let old = try lead.add(draft, at: now)
        let unrelated = try lead.add(.init(title: "Other", brief: "Do it", spaceID: space), at: now)
        _ = lead.stop(at: now)
        #expect(lead[old]?.state == .stopped)
        lead.stopped = false // The person wrote to the lead: parked work stays parked.
        let replacement = try lead.add(draft, at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let interrupted = lead.resume(at: now)
        #expect(interrupted.map(\.id) == [3], "only the interrupted thread is returned")
        #expect(lead[old]?.state == .stopped)
        #expect(lead[old]?.obsoleteReview == true)
        #expect(!lead.isCurrentReviewer(lead[old]!))
        #expect(lead[replacement]?.state == .waiting)
        #expect(lead.startable.map(\.id) == [unrelated, replacement])
        let relaunched = lead.claim(old, thread: reviewer, branch: "reader", at: now)
        #expect(!relaunched)
        #expect(lead[unrelated]?.state == .waiting, "unrelated queued work still requeues")
        #expect(lead[1]?.reviewRounds == 2)
        try lead.settle(replacement, .done, note: "Read", at: now)
        let error = #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
        #expect(error?.description.contains("needs_you") == true)
    }

    @Test func resumeWithoutReplacementRequeuesParkedReview() throws {
        var lead = try fixture()
        let queued = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        let started = try lead.add(.init(title: "Read B", brief: "Check", spaceID: space, reviews: 2), at: now)
        let worker = AgentID()
        _ = lead.claim(started, thread: worker, branch: "reader", at: now)
        _ = lead.started(started, thread: worker, model: nil)
        _ = lead.stop(at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let interrupted = lead.resume(at: now)
        #expect(lead[queued]?.state == .waiting)
        #expect(lead[queued]?.reviewingHead == "abc")
        #expect(lead.isCurrentReviewer(lead[queued]!))
        #expect(lead.startable.map(\.id) == [queued])
        let claimed = lead.claim(queued, thread: reviewer, branch: "reader", at: now)
        #expect(claimed)
        #expect(interrupted.map(\.id).sorted() == [3, started], "interrupted threads are returned, not requeued")
        #expect(lead[started]?.state == .stopped)
        #expect(lead[1]?.reviewRounds == 1)
    }

    @Test(arguments: [OrchestratorWork.State.needsYou, .done])
    func settlementRetiresParkedReviewAcrossResume(_ outcome: OrchestratorWork.State) throws {
        var lead = try fixture()
        let queued = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.stop(at: now)
        lead.stopped = false // The person wrote to the lead: parked work stays parked.
        try lead.settle(1, outcome, note: outcome == .needsYou ? "Decide" : "Read", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        _ = lead.resume(at: now)
        #expect(lead[1]?.state == outcome)
        #expect(lead[queued]?.state == .stopped)
        #expect(lead[queued]?.obsoleteReview == true)
        #expect(lead.startable.isEmpty)
        let claimed = lead.claim(queued, thread: reviewer, branch: "reader", at: now)
        #expect(!claimed)
    }

    @Test func upgradePreservesLegacyAndPerHeadCharges() throws {
        var lead = try fixture()
        lead.work[0].pullRequest?.head = nil
        lead.work[0].reviewRounds = 2
        lead.work[1].roundsByHead = ["old": 1, "def": 1]
        lead.work[1].reviewRounds = 1
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        restored.pullRequestSeen(a, pull, at: now)
        restored.pullRequestAbsent(b)
        restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(restored))
        for id in [1, 2] {
            #expect(restored[id]?.reviewRounds == 2)
            let draft = OrchestratorWork.Draft(title: "Read", brief: "Check", spaceID: space, reviews: id)
            let error = #expect(throws: OrchestratorRefusal.self) { try restored.add(draft, at: now) }
            #expect(error?.description.contains("needs_you") == true)
        }
    }

    @Test func reviewerCoverageFollowsRevisionButBudgetFollowsWork() throws {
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
        #expect(lead[1]?.reviewRounds == 1)
        let replacement = try lead.add(draft, at: now)
        #expect(lead[replacement]?.reviewingHead == "def")
        #expect(lead[old]?.reviewingHead == "abc")
        #expect(!lead.isCurrentReviewer(lead[old]!))
        lead.turnEnded(reviewer, text: "Approved", pullRequest: nil, at: now)
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
        lead.pullRequestSeen(a, pull, at: now)
        #expect(lead[replacement]?.state == .stopped)
        #expect(lead[1]?.reviewRounds == 2)
        #expect(!lead.isCurrentReviewer(lead[old]!))
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
        next.head = "ghi"
        lead.pullRequestSeen(a, next, at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
    }

    @Test func offlineCompletionCannotCarryChecksFromThePreviousTurnIntoReview() throws {
        var lead = try fixture()
        try lead.resumed(1, at: now)
        #expect(lead[1]?.pullRequest?.checks == .absent)
        lead.lookupUnavailable(a)
        lead.turnEnded(a, text: "Finished", pullRequest: nil, at: now)
        #expect(lead[1]?.state == .inReview)
        #expect(lead[1]?.pullRequest?.head == "abc")
        #expect(lead[1]?.pullRequest?.checks == nil)
        #expect(lead[1]?.checksBeforeGap == .absent, "the gap receipt survives for recovery")
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "Old suite", proof: .local, at: now)
        }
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

    func holdFixture() throws -> (OrchestratorLead, [Int], Int, AgentID) {
        var lead = OrchestratorLead()
        var dependents: [Int] = []
        for (index, name) in ["A", "B", "C"].enumerated() {
            let thread = AgentID()
            let id = try lead.add(.init(title: name, brief: "Do it", spaceID: space), at: now)
            _ = lead.claim(id, thread: thread, branch: name, at: now)
            _ = lead.started(id, thread: thread, model: nil)
            lead.turnEnded(thread, text: "Opened", pullRequest: .init(
                number: index + 1, url: name, merged: false, head: "head\(index)", checks: .absent, availability: .open), at: now)
            dependents.append(id)
        }
        let workerThread = AgentID()
        let worker = try lead.add(.init(title: "Worker", brief: "Do it", spaceID: space), at: now)
        _ = lead.claim(worker, thread: workerThread, branch: "worker", at: now)
        return (lead, dependents, worker, workerThread)
    }

    @Test func verificationHoldLinksThreeDependentsToOnePendingWorker() throws {
        var (lead, dependents, worker, _) = try holdFixture()
        #expect(lead[worker]?.isPending == true)
        for (offset, id) in dependents.enumerated() {
            try lead.markReview(id, head: "head\(offset)", action: .verifying,
                                evidence: "Waiting on integration", waitingOn: worker, at: now)
            #expect(lead.reviewStage(for: id, agents: []) == .waitingOnWork)
            #expect(lead[id]?.state == .inReview)
        }
        // Re-marking moves or clears the link; the hold never settles the work itself.
        try lead.markReview(dependents[0], head: "head0", action: .verifying, evidence: "Waiting on integration",
                            waitingOn: dependents[1], at: now)
        #expect(lead[dependents[0]]?.reviewMark?.waitingOn == dependents[1])
        try lead.markReview(dependents[0], head: "head0", action: .verifying, evidence: "Running suite", at: now)
        #expect(lead[dependents[0]]?.reviewMark?.waitingOn == nil)
        #expect(lead.reviewStage(for: dependents[0], agents: []) == .verifying)
    }

    @Test func verificationHoldValidationRejectsSelfUnknownCyclesAndOtherActions() throws {
        var (lead, dependents, worker, _) = try holdFixture()
        let (a, b, c) = (dependents[0], dependents[1], dependents[2])
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(a, head: "head0", action: .verifying, evidence: "Hold", waitingOn: a, at: now)
        }
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(a, head: "head0", action: .verifying, evidence: "Hold", waitingOn: 99, at: now)
        }
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(a, head: "stale", action: .verifying, evidence: "Hold", waitingOn: worker, at: now)
        }
        for action in [OrchestratorReviewMark.Action.changesRequested, .readyToMerge] {
            #expect(throws: OrchestratorRefusal.self) {
                try lead.markReview(a, head: "head0", action: action, evidence: "Hold", proof: .local, waitingOn: worker, at: now)
            }
        }
        try lead.markReview(a, head: "head0", action: .verifying, evidence: "Hold", waitingOn: b, at: now)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(b, head: "head1", action: .verifying, evidence: "Hold", waitingOn: a, at: now)
        }
        try lead.markReview(b, head: "head1", action: .verifying, evidence: "Hold", waitingOn: c, at: now)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(c, head: "head2", action: .verifying, evidence: "Hold", waitingOn: a, at: now)
        }
        #expect(lead[a]?.reviewMark?.waitingOn == b && lead[b]?.reviewMark?.waitingOn == c)
        #expect(lead[c]?.reviewMark == nil)
    }

    @Test func workerFailureResurfacesHoldsWithoutSettlingThem() throws {
        var (lead, dependents, worker, workerThread) = try holdFixture()
        for (offset, id) in dependents.enumerated() {
            try lead.markReview(id, head: "head\(offset)", action: .verifying, evidence: "Waiting on integration", waitingOn: worker, at: now)
        }
        lead.updates.removeAll()
        #expect(lead.unattended().map(\.id).sorted() == dependents)
        lead.couldNotStart(worker, thread: workerThread, "Host lost", at: now)
        for id in dependents {
            #expect(lead[id]?.state == .inReview)
            #expect(lead[id]?.reviewMark?.waitingOn == worker)
            #expect(lead[id]?.reminded == false)
        }
        lead.updates.removeAll()
        #expect(Set(lead.awaitingAttention.map(\.id)).isSuperset(of: dependents))
    }

    @Test func workerCompletionResurfacesHoldsWithoutApprovingThem() throws {
        var (lead, dependents, worker, workerThread) = try holdFixture()
        for (offset, id) in dependents.enumerated() {
            try lead.markReview(id, head: "head\(offset)", action: .verifying, evidence: "Waiting on integration", waitingOn: worker, at: now)
        }
        lead.updates.removeAll()
        _ = lead.unattended()
        _ = lead.started(worker, thread: workerThread, model: nil)
        lead.turnEnded(workerThread, text: "Opened", pullRequest: .init(
            number: 9, url: "worker", merged: false, head: "whead", checks: .absent, availability: .open), at: now)
        for id in dependents {
            #expect(lead[id]?.state == .inReview)
            #expect(lead.reviewStage(for: id, agents: []) == .waitingOnWork)
            #expect(lead[id]?.reminded == false)
        }
        lead.updates.removeAll()
        _ = lead.unattended()
        var seen = OrchestratorPullRequest(number: 9, url: "worker", merged: false, head: "whead", checks: .passed, availability: .open)
        lead.pullRequestSeen(workerThread, seen, at: now)
        seen.merged = true
        let mergedNews = lead.pullRequestSeen(workerThread, seen, at: now)
        #expect(mergedNews)
        for id in dependents {
            #expect(lead[id]?.state == .inReview, "a settled dependency never merges its waiters")
            #expect(lead[id]?.reviewMark?.action == .verifying)
            #expect(lead[id]?.reminded == false)
        }
    }

    @Test func verificationHoldSurvivesRestartButNotStaleHeads() throws {
        var (lead, dependents, worker, workerThread) = try holdFixture()
        _ = lead.started(worker, thread: workerThread, model: nil)
        lead.turnEnded(workerThread, text: "Opened", pullRequest: .init(
            number: 9, url: "worker", merged: false, head: "whead", checks: .absent, availability: .open), at: now)
        for (offset, id) in dependents.enumerated() {
            try lead.markReview(id, head: "head\(offset)", action: .verifying, evidence: "Waiting on integration", waitingOn: worker, at: now)
        }
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        for id in dependents {
            #expect(lead[id]?.reviewMark?.waitingOn == worker)
            #expect(lead.reviewStage(for: id, agents: []) == .waitingOnWork)
        }
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored == lead)
        // The worker moves on: the link stays, and the waiters hear again.
        lead.updates.removeAll()
        _ = lead.unattended()
        lead.pullRequestSeen(workerThread, .init(number: 9, url: "worker", merged: false, head: "whead2",
                                                checks: .absent, availability: .open), at: now)
        for id in dependents {
            #expect(lead[id]?.reviewMark?.waitingOn == worker)
            #expect(lead[id]?.reminded == false)
        }
        // A waiter's own new head clears its hold like any other mark.
        let waiter = try #require(lead[dependents[0]]?.threadID)
        lead.pullRequestSeen(waiter, .init(number: 1, url: "A", merged: false, head: "head0b",
                                          checks: .absent, availability: .open), at: now)
        #expect(lead[dependents[0]]?.reviewMark == nil)
        #expect(lead.reviewStage(for: dependents[0], agents: []) == .awaitingReview)
    }

    @Test func remoteReviewerIsCurrentForVerifiedPinnedHead() throws {
        var lead = OrchestratorLead()
        let producer = try lead.add(.init(title: "Ship", brief: "Run", spaceID: space, host: "Studio"), at: now)
        let dispatch = UUID(), host = UUID()
        let commit = String(repeating: "a", count: 40), head = String(repeating: "b", count: 40)
        let placement = OrchestratorRemote(dispatchID: dispatch, hostID: host, name: "Studio", repoKey: "example.org/team/web", commit: commit)
        let claimed = lead.claimRemote(producer, remote: placement, model: "m", thinking: .off, at: now)
        #expect(claimed)
        var record = FleetDispatchRecord(id: dispatch, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: host, state: .delivering, title: "Ship", task: "Run", repoKey: placement.repoKey,
            commitSHA: commit, branch: "fleet/ship", model: "m", thinking: "off", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = producer
        record.workerRevision = 1
        record.workerStarted = true
        record.resultBranchFacts = .init(branch: "fleet/ship", head: head)
        lead.observeRemote(producer, dispatch: dispatch, record: record, at: now)
        #expect(lead[producer]?.state == .inReview)
        #expect(lead[producer]?.needsOutcomeValidation == false)
        // add() cannot pin a remote head; dispatch pins the published review head.
        let draft = OrchestratorWork.Draft(title: "Read", brief: "Check", spaceID: space, reviews: producer)
        let review = try lead.add(draft, at: now)
        let reviewIndex = try #require(lead.work.firstIndex { $0.id == review })
        lead.work[reviewIndex].remoteReview = OrchestratorPullRequest(number: 8, url: "https://github.com/team/web/pull/8", merged: false, head: head)
        lead.work[reviewIndex].reviewingHead = head
        #expect(lead.isCurrentReviewer(lead[review]!))
        #expect(lead.pendingReviewer(for: producer)?.id == review)
        let duplicate = #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
        #expect(duplicate?.description.contains("already being reviewed") == true)
        let seen = OrchestratorPullRequest(number: 8, url: "https://github.com/team/web/pull/8", merged: false, head: head, checks: .passed, availability: .open)
        #expect(lead.observeRemotePull(try #require(lead[producer]), seen, at: now))
        let blocked = #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(producer, head: head, action: .verifying, evidence: "Build", at: now)
        }
        #expect(blocked?.description.contains("outstanding review") == true)
        // A newer worker revision moves the head: the pinned review is stale.
        let producerIndex = try #require(lead.work.firstIndex { $0.id == producer })
        var moved = try #require(lead.work[producerIndex].placement?.remote)
        moved.head = String(repeating: "c", count: 40)
        moved.revision = 2
        lead.work[producerIndex].placement = .fleet(moved)
        #expect(!lead.isCurrentReviewer(lead[review]!))
        #expect(lead.pendingReviewer(for: producer) == nil)
        // An unverified outcome authorizes no review currency either.
        moved.head = head
        moved.verifiedLaunch = nil
        lead.work[producerIndex].placement = .fleet(moved)
        #expect(lead[producer]?.needsOutcomeValidation == true)
        #expect(!lead.isCurrentReviewer(lead[review]!))
    }

    @Test func earlyReviewAllowsStableCommittedPortionAndInvalidatesOnHeadMovement() throws {
        var lead = OrchestratorLead()
        let worker = AgentID()
        let commit1 = String(repeating: "1", count: 40)
        let commit2 = String(repeating: "2", count: 40)
        let workID = try lead.add(.init(title: "Feature", brief: "Implement", spaceID: space), at: now)
        _ = lead.claim(workID, thread: worker, branch: "orchestrator/w1-feature", at: now)
        _ = lead.started(workID, thread: worker, model: nil)

        // Working change with no verified commit or PR head cannot be reviewed early.
        let draft = OrchestratorWork.Draft(title: "Early review", brief: "Check commit", spaceID: space, reviews: workID)
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }

        // Once a verified commit exists, early review is admitted and pinned to that exact OID.
        lead.commitVerified(worker, commit: commit1)
        let ids = try lead.dispatch([(draft, [])], at: now)
        let r1 = try #require(ids.first)
        #expect(lead[r1]?.reviewingHead == commit1)
        #expect(lead[r1]?.requestedHost == "local")
        #expect(lead.base(of: try #require(lead[r1])) == commit1)
        #expect(lead.isCurrentReviewer(try #require(lead[r1])))
        #expect(lead.pendingReviewer(for: workID)?.id == r1)
        #expect(lead[workID]?.reviewRounds == 1)

        // Duplicate concurrent early review is refused.
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }

        // Opening a PR at the exact same commit preserves the in-flight early review.
        _ = lead.claim(r1, thread: reviewer, branch: "orchestrator/w2-review", at: now)
        _ = lead.started(r1, thread: reviewer, model: nil)
        let pr1 = OrchestratorPullRequest(number: 10, url: "https://github.com/acme/repo/pull/10",
                                          merged: false, head: commit1, checks: .pending, availability: .open)
        lead.pullRequestSeen(worker, pr1, at: now)
        #expect(lead.isCurrentReviewer(try #require(lead[r1])))

        // Moving the PR head to commit2 invalidates the stale early review immediately.
        var pr2 = pr1
        pr2.head = commit2
        lead.pullRequestSeen(worker, pr2, at: now)
        #expect(lead[r1]?.obsoleteReview == true)
        #expect(!lead.isCurrentReviewer(try #require(lead[r1])))
        #expect(lead.pendingReviewer(for: workID) == nil)

        // Second early review at commit2 is admitted (respecting the 2-review cap).
        let r2 = try lead.add(draft, at: now)
        #expect(lead[r2]?.reviewingHead == commit2)
        #expect(lead[workID]?.reviewRounds == 2)
        #expect(lead.isCurrentReviewer(try #require(lead[r2])))

        // Moving verifiedCommit invalidates a waiting early review and stops it before start.
        lead.commitVerified(worker, commit: String(repeating: "3", count: 40))
        #expect(lead[r2]?.obsoleteReview == true)
        #expect(lead[r2]?.state == .stopped)

        // 2-review cap is still enforced after early reviews.
        let capError = #expect(throws: OrchestratorRefusal.self) { try lead.add(draft, at: now) }
        #expect(capError?.description.contains("needs_you") == true)
    }

    @Test func commitInvalidationInvalidatesEarlyReview() throws {
        var lead = OrchestratorLead()
        let worker = AgentID()
        let commit1 = String(repeating: "a", count: 40)
        let workID = try lead.add(.init(title: "Feature", brief: "Implement", spaceID: space), at: now)
        _ = lead.claim(workID, thread: worker, branch: "orchestrator/w1-feature", at: now)
        _ = lead.started(workID, thread: worker, model: nil)
        lead.commitVerified(worker, commit: commit1)
        let r1 = try lead.add(.init(title: "Early review", brief: "Check", spaceID: space, reviews: workID), at: now)
        #expect(lead.isCurrentReviewer(try #require(lead[r1])))
        lead.invalidateCommit(worker, at: now)
        #expect(lead[r1]?.obsoleteReview == true)
        #expect(lead[r1]?.state == .stopped)
        #expect(!lead.isCurrentReviewer(try #require(lead[r1])))
    }

    @Test func conflictsBlockReadinessAndRevokeExistingMark() throws {
        var lead = try fixture()
        var conflicting = pull
        conflicting.checks = .passed
        conflicting.mergeable = .conflicting
        lead.pullRequestSeen(a, conflicting, at: now)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI green", proof: .github, at: now)
        }
        #expect(!lead.isEligibleForLandingPrompt(1))

        // Resolving conflicts allows readiness and landing prompt eligibility.
        var clean = conflicting
        clean.mergeable = .mergeable
        lead.pullRequestSeen(a, clean, at: now)
        try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI green", proof: .github, at: now)
        #expect(lead.isEligibleForLandingPrompt(1))

        // A newly appearing conflict revokes readyToMerge and re-arms the reminder.
        lead.updates.removeAll()
        _ = lead.unattended()
        #expect(lead[1]?.reminded == true)
        lead.pullRequestSeen(a, conflicting, at: now)
        #expect(lead[1]?.reviewMark == nil)
        #expect(lead[1]?.reminded == false)
        #expect(!lead.isEligibleForLandingPrompt(1))
    }

    @Test func landingPromptEligibilityPreservesAllGuardsAndBackwardsCompatibility() throws {
        var lead = try fixture()
        var ready = pull
        ready.checks = .passed
        ready.mergeable = .mergeable
        lead.pullRequestSeen(a, ready, at: now)
        try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI passed", proof: .github, at: now)
        #expect(lead.isEligibleForLandingPrompt(1))

        // Stopped lead is never eligible.
        var stopped = lead
        _ = stopped.stop(at: now)
        #expect(!stopped.isEligibleForLandingPrompt(1))

        // Draft PR revokes readiness.
        var draftLead = lead
        var draftPR = ready
        draftPR.availability = .draft
        draftLead.pullRequestSeen(a, draftPR, at: now)
        #expect(!draftLead.isEligibleForLandingPrompt(1))

        // Pending checks revoke readiness.
        var pendingLead = lead
        var pendingPR = ready
        pendingPR.checks = .pending
        pendingLead.pullRequestSeen(a, pendingPR, at: now)
        #expect(!pendingLead.isEligibleForLandingPrompt(1))

        // Verifying hold and waitingOn hold are not eligible for landing.
        var heldLead = lead
        try heldLead.markReview(1, head: "abc", action: .verifying, evidence: "Running smoke", waitingOn: 2, at: now)
        #expect(!heldLead.isEligibleForLandingPrompt(1))

        // Pending reviewer blocks eligibility.
        var reviewedLead = lead
        _ = try reviewedLead.add(.init(title: "Review", brief: "Check", spaceID: space, reviews: 1), at: now)
        #expect(!reviewedLead.isEligibleForLandingPrompt(1))

        // Backwards compatibility: legacy JSON without `mergeable` decodes cleanly with mergeable == nil.
        let legacyJSON = #"{"number":1,"url":"a","merged":false,"head":"abc","checks":"passed","availability":"open"}"#
        let decoded = try JSONDecoder().decode(OrchestratorPullRequest.self, from: Data(legacyJSON.utf8))
        #expect(decoded.mergeable == nil)
        #expect(decoded.checks == .passed)
    }

    @Test func explicitlyLocalReviewerWorksForAutoPlacedLocalProducerWithVerifiedUnpushedCommit() throws {
        var lead = OrchestratorLead()
        let worker = AgentID()
        let commit = String(repeating: "f", count: 40)
        // Producer uses default "auto" host, starts locally, and has a verified unpushed commit (no PR).
        let workID = try lead.add(.init(title: "Local slice", brief: "Implement", spaceID: space, host: "auto"), at: now)
        _ = lead.claim(workID, thread: worker, branch: "orchestrator/w1-local", at: now)
        _ = lead.started(workID, thread: worker, model: nil)
        lead.commitVerified(worker, commit: commit)

        // Explicit local reviewer succeeds while producer is working.
        let localDraft = OrchestratorWork.Draft(title: "Local review", brief: "Check", spaceID: space, reviews: workID, host: "local")
        let ids = try lead.dispatch([(localDraft, [])], at: now)
        let r1 = try #require(ids.first)
        #expect(lead[r1]?.requestedHost == "local")
        #expect(lead[r1]?.reviewingHead == commit)
        #expect(lead.isCurrentReviewer(try #require(lead[r1])))

        // Explicit remote host is still refused (no verified PR head).
        try lead.settle(r1, .done, note: "Done", at: now)
        let remoteDraft = OrchestratorWork.Draft(title: "Remote review", brief: "Check", spaceID: space, reviews: workID, host: "Studio")
        #expect(throws: OrchestratorRefusal.self) { try lead.dispatch([(remoteDraft, [])], at: now) }

        // Also works once producer transitions to inReview with an unpushed verified commit.
        lead.turnEnded(worker, text: "Committed locally", pullRequest: nil, at: now)
        let ids2 = try lead.dispatch([(localDraft, [])], at: now)
        let r2 = try #require(ids2.first)
        #expect(lead[r2]?.requestedHost == "local")
        #expect(lead[r2]?.reviewingHead == commit)
        #expect(lead.isCurrentReviewer(try #require(lead[r2])))
    }
}
