import Foundation
import Testing
@testable import ShepherdCore

@Suite struct OrchestratorLeadTests {
    let space = SpaceID(), now = Date(timeIntervalSince1970: 1_000)
    static let tip = "0123456789abcdef0123456789abcdef01234567"

    private func draft(_ title: String = "Fix the badge", kind: OrchestratorWork.Kind = .change, after: [Int] = [], reviews: Int? = nil) -> OrchestratorWork.Draft {
        .init(title: title, brief: "Do it", kind: kind, spaceID: space, after: after, reviews: reviews)
    }

    /// A lead with one change whose thread finished a turn on `branch`.
    private func inReview() throws -> (OrchestratorLead, AgentID) {
        var lead = OrchestratorLead()
        let id = try lead.add(draft(), at: now), thread = AgentID()
        let r1 = lead.claim(id, thread: thread, branch: "fix/badge", at: now)
        #expect(r1)
        _ = lead.started(id, thread: thread, model: nil)
        lead.turnEnded(thread, text: "Opened the pull request", pullRequest: nil, at: now)
        return (lead, thread)
    }

    @Test func speedSurvivesPendingReviewAndInterruptedStart() throws {
        var (lead, _) = try inReview()
        var review = draft("Review", reviews: 1)
        review.speed = .standard
        var later = draft("Next", after: [2])
        later.speed = .fast
        later.thinking = .high
        try lead.add(review, at: now)
        try lead.add(later, at: now)
        _ = lead.claim(2, thread: AgentID(), branch: nil, at: now)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        restored.work[1].wait(at: now)
        #expect(restored[1]?.speed == nil)
        #expect(restored.startable.first?.speed == .standard)
        #expect(restored[3]?.speed == .fast)
        #expect(restored[3]?.thinking == .high)
    }

    @Test func unknownPersistedSpeedDoesNotDropTheLead() throws {
        var (lead, _) = try inReview()
        var known = draft("Known")
        known.speed = .standard
        var future = draft("Future")
        future.speed = .fast
        try lead.add(known, at: now)
        try lead.add(future, at: now)
        var agent = Agent(name: "lead", spaceID: space, tabID: TabID())
        agent.orchestrator = lead
        let encoded = try JSONEncoder().encode(agent)
        let json = try #require(String(data: encoded, encoding: .utf8))
        let mutated = json.replacingOccurrences(of: #""speed":"fast""#, with: #""speed":"turbo""#)
        #expect(mutated != json)
        let restored = try JSONDecoder().decode(Agent.self, from: Data(mutated.utf8))
        let restoredLead = try #require(restored.orchestrator)
        #expect(restoredLead.work.count == 3)
        #expect(restoredLead[1]?.speed == nil)
        #expect(restoredLead[2]?.speed == .standard)
        #expect(restoredLead[3]?.speed == nil)
    }

    @Test func independentWorkAllStartsTogether() throws {
        var lead = OrchestratorLead()
        for index in 1...100 { try lead.add(draft("Piece \(index)"), at: now) }
        #expect(lead.startable.map(\.id) == Array(1...100))
    }

    @Test func dependentWorkStartsFromTheEarlierBranchOnceItCarriesACommit() throws {
        var (lead, thread) = try inReview()
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        // A turn that ended before committing holds everything built on it.
        #expect(lead.startable.isEmpty)
        #expect(lead.blocker(of: lead[next]!) == "Waiting for W1 (no verified commit yet)")
        #expect(lead.base(of: lead[next]!) == nil)
        #expect(lead.requiredCommit(of: lead[next]!) == nil)
        lead.commitVerified(thread, commit: Self.tip)
        #expect(lead.startable.map(\.id) == [next])
        #expect(lead.base(of: lead[next]!) == "fix/badge")
        #expect(lead.requiredCommit(of: lead[next]!) == Self.tip)
        // Only a full commit id is evidence.
        lead.commitVerified(thread, commit: "head2")
        #expect(lead[1]?.verifiedCommit == Self.tip)
        // Once merged, the project's own base has it.
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: true), at: now)
        #expect(lead.base(of: lead[next]!) == nil)
        #expect(lead.requiredCommit(of: lead[next]!) == nil)
        #expect(lead.startable.map(\.id) == [next])
    }

    @Test func aFailedParentHoldsItsDependents() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        let thread = AgentID()
        let claimed = lead.claim(1, thread: thread, branch: "fix/badge", at: now)
        #expect(claimed)
        _ = lead.started(1, thread: thread, model: nil)
        lead.turnFailed(thread, "The provider errored before anything was committed", at: now)
        #expect(lead.startable.isEmpty)
        #expect(lead.blocker(of: lead[next]!) == "W1 didn’t finish")
    }

    @Test func workStuckOnAPersonStillReleasesDependentsOnceItsBranchHasCommits() throws {
        var (lead, thread) = try inReview()
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        try lead.resumed(1, at: now)
        lead.needsPerson(thread, "Which address?", tellLead: true, at: now)
        #expect(lead.startable.isEmpty)
        #expect(lead.blocker(of: lead[next]!) == "Waiting for W1, which needs you")
        lead.commitVerified(thread, commit: Self.tip)
        #expect(lead.startable.map(\.id) == [next])
        #expect(lead.base(of: lead[next]!) == "fix/badge")
    }

    @Test func aPullRequestHeadIsAVerifiedCommit() throws {
        var (lead, thread) = try inReview()
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        #expect(lead.startable.isEmpty)
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: false, head: Self.tip), at: now)
        #expect(lead[1]?.verifiedCommit == Self.tip)
        #expect(lead.startable.map(\.id) == [next])
        // A head that is no commit id is no evidence.
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: false, head: "head2"), at: now)
        lead.invalidateCommit(thread, at: now)
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: false, head: "head2"), at: now)
        #expect(lead[1]?.verifiedCommit == nil)
        #expect(lead.startable.isEmpty)
    }

    @Test func anUnchangedPullRequestStillReconcilesLegacyWork() throws {
        var (lead, thread) = try inReview()
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        let seen = OrchestratorPullRequest(number: 4, url: "u", merged: false, head: Self.tip)
        let first = lead.pullRequestSeen(thread, seen, at: now)
        #expect(!first)
        #expect(lead[1]?.verifiedCommit == Self.tip)
        // Seen again with nothing changed: still evidence, still no merge news.
        lead.invalidateCommit(thread, at: now)
        #expect(lead.startable.isEmpty)
        let again = lead.pullRequestSeen(thread, seen, at: now)
        #expect(!again)
        #expect(lead[1]?.verifiedCommit == Self.tip)
        #expect(lead.startable.map(\.id) == [next])
    }

    @Test func invalidatingAClearedBranchHoldsDependentsAndTellsTheLead() throws {
        var (lead, thread) = try inReview()
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        lead.commitVerified(thread, commit: Self.tip)
        #expect(lead.startable.map(\.id) == [next])
        lead.updates.removeAll()
        lead.invalidateCommit(thread, at: now)
        #expect(lead[1]?.verifiedCommit == nil)
        #expect(lead.startable.isEmpty)
        #expect(lead.blocker(of: lead[next]!) == "Waiting for W1 (no verified commit yet)")
        #expect(lead[1]?.detail.contains("no longer has the verified commit") == true)
        #expect(lead.updates.map(\.kind) == [.failed])
        #expect(lead.updates.first?.text.contains("commit and push again") == true)
        // Nothing verified, nothing told.
        lead.updates.removeAll()
        lead.invalidateCommit(thread, at: now)
        #expect(lead.updates.isEmpty)
    }

    @Test func theRecordFollowsARenamedBranch() throws {
        var (lead, thread) = try inReview()
        lead.commitVerified(thread, commit: Self.tip)
        lead.reconcileBranch(thread, to: "fix/renamed", at: now)
        #expect(lead[1]?.branch == "fix/renamed")
        #expect(lead[1]?.verifiedCommit == Self.tip, "a rename keeps the evidence")
        lead.reconcileBranch(thread, to: "../escape", at: now)
        #expect(lead[1]?.branch == "fix/renamed")
    }

    @Test func freshEvidenceClearsVerificationDetailsAndKeepsAnythingElse() throws {
        var (lead, thread) = try inReview()
        for detail in [OrchestratorWork.noCommitsDetail, OrchestratorWork.offBranchDetail, OrchestratorWork.unprovableDetail] {
            lead.work[0].detail = detail
            lead.commitVerified(thread, commit: Self.tip)
            #expect(lead[1]?.detail == "")
        }
        lead.work[0].detail = "Asked you a question in its thread"
        lead.commitVerified(thread, commit: Self.tip)
        #expect(lead[1]?.detail == "Asked you a question in its thread")
    }

    @Test func anExplicitBaseNeedsNoRequiredCommit() throws {
        var lead = OrchestratorLead()
        var asked = draft("From the branch")
        asked.baseBranch = "nightly"
        let id = try lead.add(asked, at: now)
        #expect(lead.base(of: lead[id]!) == "nightly")
        #expect(lead.requiredCommit(of: lead[id]!) == nil)
    }

    @Test func changeWorkWithoutABranchReleasesAsBefore() throws {
        var lead = OrchestratorLead()
        try lead.add(draft("No repo here"), at: now)
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        let thread = AgentID()
        let claimed = lead.claim(1, thread: thread, branch: nil, at: now)
        #expect(claimed)
        _ = lead.started(1, thread: thread, model: nil)
        lead.turnEnded(thread, text: "Done", pullRequest: nil, at: now)
        #expect(lead[1]?.state == .inReview)
        #expect(lead.startable.map(\.id) == [next])
    }

    @Test func workStartsFromAnExplicitBaseBranch() throws {
        var lead = OrchestratorLead()
        var asked = draft("From the branch")
        asked.baseBranch = "orchestrator/w31-agent/calm-stone-3831"
        let id = try lead.add(asked, at: now)
        #expect(lead[id]?.baseBranch == "orchestrator/w31-agent/calm-stone-3831")
        #expect(lead.startable.map(\.id) == [id])
        #expect(lead.base(of: lead[id]!) == "orchestrator/w31-agent/calm-stone-3831")
    }

    @Test func aBaseBranchIsTrimmedAndRefusesWhatNoBranchCouldBe() throws {
        var lead = OrchestratorLead()
        var asked = draft("Padded")
        asked.baseBranch = "  nightly  "
        #expect(try lead.add(asked, at: now) == 1)
        #expect(lead[1]?.baseBranch == "nightly")
        for bad in ["", "   ", "--force", "-x", "..", "a..b", "../x", "a b", "a~1", "a^", "a:b", "a?b", "a*b", "a[0]",
                    "a\\b", "@", "a@{1}", "/a", "a/", "a//b", ".a", "a/.b", "a.", "a.lock"] {
            var refused = draft("Bad \(bad)")
            refused.baseBranch = bad
            let refusal = #expect(throws: OrchestratorRefusal.self) { try lead.add(refused, at: now) }
            #expect(refusal?.description.contains("isn’t a branch") == true, "for \(bad)")
        }
        for good in ["nightly", "origin/nightly", "orchestrator/w31-agent/calm-stone-3831", "feat/x-y_z.1",
                     "0123456789abcdef0123456789abcdef01234567", "v1.2.3"] {
            var ok = draft("Good \(good)")
            ok.baseBranch = good
            _ = try lead.add(ok, at: now)
        }
    }

    @Test func aBaseBranchConflictsWithAfterAndReviews() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        var both = draft("Both", after: [1])
        both.baseBranch = "nightly"
        let conflict = #expect(throws: OrchestratorRefusal.self) { try lead.add(both, at: now) }
        #expect(conflict?.description.contains("either after or baseBranch") == true)
        let made = try lead.dispatch([(draft("First"), []), (draft("Second"), ["First"])], at: now)
        #expect(lead[made[1]]?.after == [made[0]])
        var titled = draft("Second")
        titled.baseBranch = "nightly"
        let titledConflict = #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(draft("First"), []), (titled, ["First"])], at: now)
        }
        #expect(titledConflict?.description.contains("either after or baseBranch") == true)
        var reviewed = draft("Review", reviews: 1)
        reviewed.baseBranch = "nightly"
        let reviewConflict = #expect(throws: OrchestratorRefusal.self) { try lead.add(reviewed, at: now) }
        #expect(reviewConflict?.description.contains("baseBranch") == true)
    }

    /// What a real model wrote for "the first in this list" was W1, merged long before, so both pieces started at once.
    @Test func aDependencyIsNamedByTitleOrWNumberAndNeverByABareNumber() throws {
        var (lead, thread) = try inReview()
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: true), at: now)
        let before = lead
        let bare = #expect(throws: OrchestratorRefusal.self) { try lead.dispatch([(draft("Delivery"), []), (draft("Total"), ["1"])], at: now) }
        #expect(bare?.description.contains("exact title") == true)
        #expect(lead == before, "all or nothing")
        let late = #expect(throws: OrchestratorRefusal.self) { try lead.dispatch([(draft("Total"), ["Delivery"]), (draft("Delivery"), [])], at: now) }
        #expect(late?.description.contains("before") == true)
        let made = try lead.dispatch([(draft("Delivery"), []), (draft("Total"), ["delivery"]), (draft("Later"), ["W1"])], at: now)
        #expect(made == [2, 3, 4])
        #expect(lead[3]?.after == [2])
        #expect(lead.startable.map(\.id) == [2, 4])
    }

    @Test func settledWorkIsNotReviewed() throws {
        var (lead, thread) = try inReview()
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: true), at: now)
        #expect(throws: OrchestratorRefusal.self) { try lead.add(draft("Review", reviews: 1), at: now) }
    }

    @Test func dependentWorkWaitsWhileTheEarlierThreadIsStillWriting() throws {
        var (lead, _) = try inReview()
        let next = try lead.add(draft("Then this", after: [1]), at: now)
        try lead.resumed(1, at: now)
        #expect(lead.startable.isEmpty)
        #expect(lead.blocker(of: lead[next]!) == "Waiting for W1")
    }

    @Test func aThirdReviewIsRefusedWithWhatToDoInstead() throws {
        var (lead, _) = try inReview()
        for _ in 0..<OrchestratorLead.reviewLimit {
            let review = try lead.add(draft("Review", reviews: 1), at: now), thread = AgentID()
            #expect(lead[review]?.kind == .review)
            let r2 = lead.claim(review, thread: thread, branch: "review", at: now)
            #expect(r2)
            _ = lead.started(review, thread: thread, model: nil)
            lead.turnEnded(thread, text: "Two findings", pullRequest: nil, at: now)
            #expect(lead[review]?.state == .done)
        }
        let refusal = #expect(throws: OrchestratorRefusal.self) { try lead.add(draft("Review", reviews: 1), at: now) }
        #expect(refusal?.description.contains("known gaps") == true)
        #expect(lead[1]?.reviewRounds == OrchestratorLead.reviewLimit)
    }

    @Test func onlyGitHubMakesWorkMerged() throws {
        var (lead, thread) = try inReview()
        let open = lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: false), at: now)
        #expect(!open)
        #expect(lead[1]?.state == .inReview)
        let merged = lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: true), at: now)
        #expect(merged)
        #expect(lead[1]?.state == .merged)
        let again = lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: true), at: now)
        #expect(!again)
    }

    @Test func theLeadHearsTheLatestOfEachPieceOfWorkOnce() throws {
        var (lead, thread) = try inReview()
        #expect(lead.updates.map(\.kind) == [.finished])
        try lead.resumed(1, at: now)
        #expect(lead.updates.isEmpty)
        lead.turnFailed(thread, "It crashed", at: now)
        #expect(lead.updates.map(\.text) == ["It crashed"])
    }

    @Test func stoppingKeepsWaitingWorkFromStartingAndNamesTheThreadsToStop() throws {
        var lead = OrchestratorLead()
        try lead.add(draft("One"), at: now); try lead.add(draft("Two", after: [1]), at: now)
        let thread = AgentID()
        let r3 = lead.claim(1, thread: thread, branch: "a", at: now)
        #expect(r3)
        _ = lead.started(1, thread: thread, model: nil)
        let threads = lead.stop(at: now)
        #expect(threads == [thread])
        #expect(lead.work.map(\.state) == [.stopped, .stopped])
        // The turn it interrupted ends after the stop, and changes nothing.
        lead.turnEnded(thread, text: "half", pullRequest: nil, at: now)
        #expect(lead[1]?.state == .stopped)
        #expect(lead.updates.isEmpty)
    }

    @Test func resumingPutsUnstartedWorkBackAndNamesWhatWasInterrupted() throws {
        var lead = OrchestratorLead()
        try lead.add(draft("Runs"), at: now); try lead.add(draft("Waits"), at: now); try lead.add(draft("Dropped"), at: now)
        try lead.settle(3, .stopped, note: "No longer wanted", at: now)
        let thread = AgentID()
        let r4 = lead.claim(1, thread: thread, branch: "a", at: now)
        #expect(r4)
        _ = lead.started(1, thread: thread, model: nil)
        _ = lead.stop(at: now)
        let interrupted = lead.resume(at: now)
        #expect(interrupted.map(\.id) == [1])
        #expect(lead.work.map(\.state) == [.stopped, .waiting, .stopped])
        #expect(!lead.stopped)
    }

    @Test func aStopWhileAThreadIsBeingMadeWins() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        _ = lead.stop(at: now)
        let r5 = lead.claim(1, thread: AgentID(), branch: nil, at: now)
        #expect(!r5)
    }

    @Test func aStopBetweenTheClaimAndTheThreadRefusesThatThreadAndAResumeStartsAfresh() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        let thread = AgentID()
        let claimed = lead.claim(1, thread: thread, branch: "a", at: now)
        #expect(claimed)
        let toStop = lead.stop(at: now)
        #expect(toStop.isEmpty, "there is no thread yet")
        let started = lead.started(1, thread: thread, model: nil)
        #expect(!started)
        _ = lead.resume(at: now)
        #expect(lead.startable.map(\.id) == [1])
    }

    @Test func aTurnThatEndsBeforeItsStartIsRecordedStillCounts() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        let thread = AgentID()
        _ = lead.claim(1, thread: thread, branch: "a", at: now)
        lead.turnEnded(thread, text: "Done already", pullRequest: nil, at: now)
        _ = lead.started(1, thread: thread, model: nil)
        #expect(lead[1]?.state == .inReview)
        #expect(lead.updates.map(\.text) == ["Done already"])
    }

    @Test func onlyThreadsWhoseWorkIsOverAndHeardOfAreClosed() throws {
        var (lead, thread) = try inReview()
        #expect(lead.finishedThreads.isEmpty)
        try lead.settle(1, .done, note: "Nothing to merge", at: now)
        #expect(lead.finishedThreads == [thread])
    }

    @Test func workLeftUnattendedIsMentionedOncePerState() throws {
        var (lead, _) = try inReview()
        lead.updates.removeAll()
        let r6 = lead.unattended()
        #expect(r6.map(\.id) == [1])
        let r7 = lead.unattended()
        #expect(r7.isEmpty)
    }

    @Test func aDeletedThreadLeavesItsRow() throws {
        var (lead, thread) = try inReview()
        lead.threadGone(thread, at: now)
        #expect(lead[1]?.state == .stopped)
        #expect(lead[1]?.threadID == nil)
    }

    @Test func anOlderOrNewerRecordStillLoads() throws {
        let empty = try JSONDecoder().decode(OrchestratorLead.self, from: Data("{}".utf8))
        #expect(empty == OrchestratorLead())
        var (lead, _) = try inReview()
        var json = String(decoding: try JSONEncoder().encode(lead), as: UTF8.self)
        #expect(try JSONDecoder().decode(OrchestratorLead.self, from: Data(json.utf8)) == lead)
        json = json.replacingOccurrences(of: "\"inReview\"", with: "\"orbiting\"")
        #expect(try JSONDecoder().decode(OrchestratorLead.self, from: Data(json.utf8))[1]?.state == .stopped)
        let next = try lead.add(draft("Next"), at: now)
        #expect(next == 2)
    }

    @Test func baseBranchAndCommitVerificationRoundTripAndDefaultFromOldRecords() throws {
        var (lead, thread) = try inReview()
        lead.commitVerified(thread, commit: Self.tip)
        var asked = draft("From the branch")
        asked.baseBranch = "orchestrator/w31-agent/calm-stone-3831"
        _ = try lead.add(asked, at: now)
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored == lead)
        #expect(restored[1]?.verifiedCommit == Self.tip)
        #expect(restored[2]?.baseBranch == "orchestrator/w31-agent/calm-stone-3831")
        let old = try JSONDecoder().decode(OrchestratorLead.self, from: Data(
            #"{"work":[{"id":1,"title":"Old","kind":"change","spaceID":"s1","createdAt":0,"updatedAt":0}]}"#.utf8))
        #expect(old[1]?.baseBranch == nil)
        #expect(old[1]?.verifiedCommit == nil)
    }
}
