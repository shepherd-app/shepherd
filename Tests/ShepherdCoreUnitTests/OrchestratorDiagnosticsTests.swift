import Foundation
import Testing
@testable import ShepherdCore

/// Pure unit tests verifying the `OrchestratorLead` lifecycle invariants and evidence boundaries
/// that `scripts/orchestrator_bench.py` models (no processes, sockets, git, or persisted state).
@Suite struct OrchestratorDiagnosticsTests {
    let space = SpaceID()
    let t0 = Date(timeIntervalSince1970: 10_000)
    static let commitA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    static let commitB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    private func draft(_ title: String, kind: OrchestratorWork.Kind = .change, after: [Int] = [], reviews: Int? = nil) -> OrchestratorWork.Draft {
        .init(title: title, brief: "Brief for \(title)", kind: kind, spaceID: space, after: after, reviews: reviews)
    }

    @Test func persistedWorkTimestampsOverwriteUpdatedAtAcrossPhases() throws {
        var lead = OrchestratorLead()
        let id = try lead.add(draft("Feature A"), at: t0)
        let worker = AgentID()
        let tClaim = t0.addingTimeInterval(2)
        let tEnd = t0.addingTimeInterval(40)
        let tMerge = t0.addingTimeInterval(95)

        let claimed = lead.claim(id, thread: worker, branch: "orchestrator/w1-a", at: tClaim)
        #expect(claimed)
        #expect(lead[id]?.createdAt == t0)
        #expect(lead[id]?.updatedAt == tClaim)

        // started() keeps claim's updatedAt rather than recording a distinct startedAt timestamp.
        let started = lead.started(id, thread: worker, model: "openai/gpt-5")
        #expect(started)
        #expect(lead[id]?.updatedAt == tClaim)

        // turnEnded() overwrites updatedAt and records reportedAt.
        let ended = lead.turnEnded(worker, text: "Opened PR #1", pullRequest: .init(number: 1, url: "https://example.test/1", merged: false, head: Self.commitA, checks: .passed, availability: .open), at: tEnd)
        #expect(ended)
        #expect(lead[id]?.updatedAt == tEnd)
        #expect(lead[id]?.reportedAt == tEnd)

        // pullRequestSeen(merged: true) overwrites updatedAt again; intermediate phase timings are not persisted.
        let merged = lead.pullRequestSeen(worker, .init(number: 1, url: "https://example.test/1", merged: true, head: Self.commitA, checks: .passed, availability: .open), at: tMerge)
        #expect(merged)
        #expect(lead[id]?.createdAt == t0)
        #expect(lead[id]?.reportedAt == tEnd)
        #expect(lead[id]?.updatedAt == tMerge)
    }

    @Test func workerCompletionDiffersFromVerifiedObjectiveDelivery() throws {
        var lead = OrchestratorLead()
        let changeID = try lead.add(draft("Ship fix"), at: t0)
        let unverifiedID = try lead.add(draft("Unverified change"), at: t0)
        let researchID = try lead.add(draft("Investigate latency", kind: .research), at: t0)

        let w1 = AgentID(), w2 = AgentID(), w3 = AgentID()
        let c1 = lead.claim(changeID, thread: w1, branch: "b1", at: t0)
        let c2 = lead.claim(unverifiedID, thread: w2, branch: "b2", at: t0)
        let c3 = lead.claim(researchID, thread: w3, branch: nil, at: t0)
        #expect(c1 && c2 && c3)
        let s1 = lead.started(changeID, thread: w1, model: nil)
        let s2 = lead.started(unverifiedID, thread: w2, model: nil)
        let s3 = lead.started(researchID, thread: w3, model: nil)
        #expect(s1 && s2 && s3)

        let tDone = t0.addingTimeInterval(30)
        let e1 = lead.turnEnded(w1, text: "PR ready", pullRequest: .init(number: 10, url: "https://example.test/10", merged: false, head: Self.commitA, checks: .passed, availability: .open), at: tDone)
        let e2 = lead.turnEnded(w2, text: "Finished locally, forgot to push", pullRequest: nil, at: tDone)
        let e3 = lead.turnEnded(w3, text: "Findings attached", pullRequest: nil, at: tDone)
        #expect(e1 && e2 && e3)

        // All 3 workers completed turns, yet 0 objectives are merged/retirable before receipts and merge observation.
        #expect(lead[changeID]?.state == .inReview)
        #expect(lead[unverifiedID]?.state == .inReview)
        #expect(lead[researchID]?.state == .done)
        #expect(lead.retirableThreads.isEmpty)

        // Dependent on unverified change stays blocked until commitVerified().
        let followerID = try lead.add(draft("Follow-up", after: [unverifiedID]), at: tDone)
        #expect(lead.blocker(of: lead[followerID]!) == "Waiting for W\(unverifiedID) (no verified commit yet)")
        lead.commitVerified(w2, commit: Self.commitB)
        #expect(lead.blocker(of: lead[followerID]!) == nil)

        // Only GitHub-observed merge delivers the change; research delivers only once reportReceipt is acknowledged.
        let tMerge = t0.addingTimeInterval(60)
        let merged = lead.pullRequestSeen(w1, .init(number: 10, url: "https://example.test/10", merged: true, head: Self.commitA, checks: .passed, availability: .open), at: tMerge)
        #expect(merged)
        #expect(lead[changeID]?.state == .merged)
        #expect(lead[unverifiedID]?.state == .inReview)
    }

    @Test func preservedSafetyInvariantsHoldUnderDiagnosticLifecycle() throws {
        var lead = OrchestratorLead()
        let changeID = try lead.add(draft("Core change"), at: t0)
        let worker = AgentID()
        let claimed = lead.claim(changeID, thread: worker, branch: "feat/core", at: t0)
        let started = lead.started(changeID, thread: worker, model: nil)
        #expect(claimed && started)
        let pr = OrchestratorPullRequest(number: 7, url: "https://example.test/7", merged: false, head: Self.commitA, checks: .passed, availability: .open)
        let ended = lead.turnEnded(worker, text: "PR #7", pullRequest: pr, at: t0.addingTimeInterval(20))
        #expect(ended)

        // Verifying hold linked to another work stays inReview (never auto-approves or merges).
        let siblingID = try lead.add(draft("Sibling check", kind: .research), at: t0.addingTimeInterval(21))
        try lead.markReview(changeID, head: Self.commitA, action: .verifying, evidence: "Waiting on sibling check", waitingOn: siblingID, at: t0.addingTimeInterval(22))
        #expect(lead[changeID]?.state == .inReview)
        #expect(lead.reviewStage(for: changeID, agents: []) == .waitingOnWork)

        // Exact-head check rejects stale head on markReview.
        #expect(throws: OrchestratorRefusal.self) {
            try lead.markReview(changeID, head: Self.commitB, action: .readyToMerge, evidence: "Checked", proof: .github, at: t0.addingTimeInterval(23))
        }

        // 2-review cap is preserved.
        for round in 1...OrchestratorLead.reviewLimit {
            let revID = try lead.add(draft("Review \(round)", kind: .review, reviews: changeID), at: t0.addingTimeInterval(Double(25 + round)))
            let revThread = AgentID()
            let revClaimed = lead.claim(revID, thread: revThread, branch: nil, at: t0.addingTimeInterval(Double(26 + round)))
            let revStarted = lead.started(revID, thread: revThread, model: nil)
            let revEnded = lead.turnEnded(revThread, text: "Needs changes", pullRequest: nil, at: t0.addingTimeInterval(Double(30 + round)))
            #expect(revClaimed && revStarted && revEnded)
        }
        #expect(lead[changeID]?.reviewRounds == OrchestratorLead.reviewLimit)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.add(draft("Review 3", kind: .review, reviews: changeID), at: t0.addingTimeInterval(40))
        }

        // Human Stop halts startable work and awaitingAttention immediately.
        lead.stopped = true
        #expect(lead.startable.isEmpty)
        #expect(lead.awaitingAttention.isEmpty)
    }
}
