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

    @Test func aFailedFollowUpFailsPendingWorkButNotQueuedOrOpeningWork() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        try lead.add(draft("Queued"), at: now)
        try lead.add(draft("Opening"), at: now)
        let pendingThread = AgentID(), openingThread = AgentID()
        _ = lead.claim(1, thread: pendingThread, branch: "fix/badge", at: now)
        _ = lead.started(1, thread: pendingThread, model: nil)
        lead.pending(pendingThread, "Waiting for the continuation", at: now)
        #expect(lead[1]?.state == .waiting && lead[1]?.brief == nil)
        _ = lead.claim(3, thread: openingThread, branch: "fix/opening", at: now)
        #expect(lead[3]?.brief != nil)
        lead.turnFailed(pendingThread, "The follow-up turn errored", at: now)
        #expect(lead[1]?.state == .failed)
        #expect(lead.updates.map(\.work) == [1])
        lead.turnFailed(openingThread, "The opening never ran", at: now)
        #expect(lead[3]?.state == .waiting && lead[3]?.brief != nil)
        lead.turnFailed(AgentID(), "No such thread", at: now)
        #expect(lead[2]?.state == .waiting && lead[2]?.threadID == nil)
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

    @Test func aPullRequestHeadAloneVerifiesNothing() throws {
        var (lead, thread) = try inReview()
        _ = try lead.add(draft("Then this", after: [1]), at: now)
        #expect(lead.startable.isEmpty)
        // The head is recorded, but only the desk adopts heads, after checking the branch
        // still contains them — a cached head never restores an invalidated commit by itself.
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: false, head: Self.tip), at: now)
        #expect(lead[1]?.pullRequest?.head == Self.tip)
        #expect(lead[1]?.verifiedCommit == nil)
        #expect(lead.startable.isEmpty)
        lead.commitVerified(thread, commit: Self.tip)
        lead.invalidateCommit(thread, at: now)
        lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: false, head: Self.tip), at: now)
        #expect(lead[1]?.verifiedCommit == nil)
        #expect(lead.startable.isEmpty)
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

    @Test func claimedWorkRoundTripsAsPendingAndCannotBeDispatchedTwice() throws {
        var lead = OrchestratorLead()
        try lead.add(draft(), at: now)
        let thread = AgentID()
        let claimed = lead.claim(1, thread: thread, branch: "a", at: now)
        #expect(claimed)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored == lead)
        #expect(restored[1]?.isPending == true && restored.startable.isEmpty)
        let duplicate = restored.claim(1, thread: AgentID(), branch: "b", at: now)
        #expect(!duplicate)
        restored.needsPerson(thread, "Approve startup", tellLead: true, at: now)
        #expect(restored.updates.map(\.kind) == [.needsYou])
        restored.pending(thread, "Waiting", at: now)
        #expect(restored.updates.isEmpty && restored[1]?.isPending == true)
        restored.couldNotStart(1, thread: thread, "Failed", keepThread: true, at: now)
        #expect(restored[1]?.threadID == thread && restored[1]?.state == .failed)
        #expect(restored[1]?.brief == nil)
        #expect(restored.updates.map(\.kind) == [.failed])
        restored.work[0].brief = "Legacy retained brief"
        var direct = restored
        direct.workingAgain(thread, at: now)
        #expect(direct[1]?.state == .working && direct[1]?.brief == nil)
        restored.pending(thread, "Waiting for follow-up", at: now)
        #expect(restored[1]?.isPending == true && restored[1]?.brief == nil)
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
        #expect(lead.finishedThreads.isEmpty)
        #expect(lead.updates.map(\.work) == [1])
        lead.updates.removeAll()
        #expect(lead.finishedThreads == [thread])
        #expect(lead.retirableThreads.isEmpty)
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

    @Test func onlyAChangeAttachesAPullRequest() throws {
        var lead = OrchestratorLead()
        let research = try lead.add(draft("Look into it", kind: .research), at: now)
        let thread = AgentID()
        _ = lead.claim(research, thread: thread, branch: "research", at: now)
        _ = lead.started(research, thread: thread, model: nil)
        let seen = lead.pullRequestSeen(thread, .init(number: 4, url: "u", merged: true), at: now)
        #expect(!seen)
        #expect(lead[research]?.pullRequest == nil && lead[research]?.state == .working)

        var lead2 = OrchestratorLead()
        let change = try lead2.add(draft(), at: now)
        let worker = AgentID()
        _ = lead2.claim(change, thread: worker, branch: "fix/badge", at: now)
        _ = lead2.started(change, thread: worker, model: nil)
        lead2.turnEnded(worker, text: "Opened the pull request", pullRequest: nil, at: now)
        let review = try lead2.add(draft("Review", reviews: 1), at: now)
        let reader = AgentID()
        _ = lead2.claim(review, thread: reader, branch: "review", at: now)
        _ = lead2.started(review, thread: reader, model: nil)
        let read = lead2.pullRequestSeen(reader, .init(number: 4, url: "u", merged: true), at: now)
        #expect(!read)
        #expect(lead2[review]?.pullRequest == nil && lead2[review]?.state == .working)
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

    @Test func aRoutineTurnLeavesNoUnreadWhileWorkNeedingThePersonStillDoes() throws {
        var (lead, thread) = try inReview()
        #expect(!lead.reportNeedsPerson(thread))
        // A research turn settles as done: also routine.
        var research = OrchestratorLead()
        let found = try research.add(draft("Look", kind: .research), at: now), foundThread = AgentID()
        _ = research.claim(found, thread: foundThread, branch: "look", at: now)
        _ = research.started(found, thread: foundThread, model: nil)
        research.turnEnded(foundThread, text: "Found it", pullRequest: nil, at: now)
        #expect(!research.reportNeedsPerson(foundThread))
        // A failure still surfaces until the lead moves it on; so does work that needs the person.
        var failed = OrchestratorLead()
        let bad = try failed.add(draft("Bad"), at: now), badThread = AgentID()
        _ = failed.claim(bad, thread: badThread, branch: "bad", at: now)
        _ = failed.started(bad, thread: badThread, model: nil)
        failed.turnFailed(badThread, "It broke", at: now)
        #expect(failed.reportNeedsPerson(badThread))
        var needy = OrchestratorLead()
        let stuck = try needy.add(draft("Stuck"), at: now), stuckThread = AgentID()
        _ = needy.claim(stuck, thread: stuckThread, branch: "stuck", at: now)
        _ = needy.started(stuck, thread: stuckThread, model: nil)
        needy.needsPerson(stuckThread, "Pick one", tellLead: true, at: now)
        #expect(needy.reportNeedsPerson(stuckThread))
        // Threads no lead owns are left alone.
        #expect(lead.reportNeedsPerson(AgentID()))
    }

    @Test func clearPastWorkDropsOnlySettledRowsNoOpenWorkReferences() throws {
        var lead = OrchestratorLead()
        let merged = try lead.add(draft("Merged"), at: now), mergedThread = AgentID()
        _ = lead.claim(merged, thread: mergedThread, branch: "merged", at: now)
        _ = lead.started(merged, thread: mergedThread, model: nil)
        lead.turnEnded(mergedThread, text: "Opened the pull request", pullRequest: nil, at: now)
        lead.pullRequestSeen(mergedThread, .init(number: 4, url: "u", merged: true), at: now)
        #expect(lead.updates.map(\.work) == [merged])
        lead.updates.removeAll { $0.work == merged }
        let done = try lead.add(draft("Done", kind: .research), at: now), doneThread = AgentID()
        _ = lead.claim(done, thread: doneThread, branch: "done", at: now)
        _ = lead.started(done, thread: doneThread, model: nil)
        lead.turnEnded(doneThread, text: "Found it", pullRequest: nil, at: now)
        lead.updates.removeAll { $0.work == done } // Report acknowledged.
        try lead.settle(done, .done, note: "", at: now)
        let stopped = try lead.add(draft("Stopped"), at: now)
        try lead.settle(stopped, .stopped, note: "No longer wanted", at: now)
        // Settled, but open work still builds on it: kept.
        let kept = try lead.add(draft("Kept", kind: .research), at: now), keptThread = AgentID()
        _ = lead.claim(kept, thread: keptThread, branch: "kept", at: now)
        _ = lead.started(kept, thread: keptThread, model: nil)
        lead.turnEnded(keptThread, text: "Found it", pullRequest: nil, at: now)
        let next = try lead.add(draft("Next", after: [kept]), at: now)
        // Open rows stay, whatever their state.
        let stuck = try lead.add(draft("Stuck"), at: now), stuckThread = AgentID()
        _ = lead.claim(stuck, thread: stuckThread, branch: "stuck", at: now)
        _ = lead.started(stuck, thread: stuckThread, model: nil)
        lead.needsPerson(stuckThread, "Pick one", tellLead: true, at: now)
        let bad = try lead.add(draft("Bad"), at: now), badThread = AgentID()
        _ = lead.claim(bad, thread: badThread, branch: "bad", at: now)
        _ = lead.started(bad, thread: badThread, model: nil)
        lead.turnFailed(badThread, "It broke", at: now)
        // Settled, kept by open work, still naming a row that goes: its edge is scrubbed.
        let scrubbed = try lead.add(draft("Scrubbed", kind: .research, after: [merged]), at: now), scrubbedThread = AgentID()
        _ = lead.claim(scrubbed, thread: scrubbedThread, branch: "scrubbed", at: now)
        _ = lead.started(scrubbed, thread: scrubbedThread, model: nil)
        lead.turnEnded(scrubbedThread, text: "Found it", pullRequest: nil, at: now)
        let last = try lead.add(draft("Last", after: [scrubbed]), at: now)

        #expect(lead.clearablePastWork.map(\.id) == [merged, done, stopped])
        #expect(lead.clearPastWork() == 3)
        #expect(lead.work.map(\.id) == [kept, next, stuck, bad, scrubbed, last])
        #expect(lead[scrubbed]?.after == [])
        #expect(lead.updates.contains { $0.work == scrubbed }, "a kept row's unheard news survives")
        #expect(lead.clearedThreads == [mergedThread, doneThread])
        #expect(lead.clearPastWork() == 0, "clearing twice clears once")
    }

    @Test func clearPastWorkNeverDropsUnheardNewsPendingOrInFlight() throws {
        var lead = OrchestratorLead()
        let heard = try lead.add(draft("Heard", kind: .research), at: now), heardThread = AgentID()
        _ = lead.claim(heard, thread: heardThread, branch: "heard", at: now)
        _ = lead.started(heard, thread: heardThread, model: nil)
        lead.turnEnded(heardThread, text: "Found it", pullRequest: nil, at: now)
        lead.updates.removeAll { $0.work == heard } // Report acknowledged.
        try lead.settle(heard, .done, note: "", at: now)
        let pending = try lead.add(draft("Pending", kind: .research), at: now), pendingThread = AgentID()
        _ = lead.claim(pending, thread: pendingThread, branch: "pending", at: now)
        _ = lead.started(pending, thread: pendingThread, model: nil)
        lead.turnEnded(pendingThread, text: "Found it", pullRequest: nil, at: now)
        // Still listed after a failed delivery stamped it in flight.
        let at = try #require(lead.updates.firstIndex { $0.work == pending })
        lead.updates[at].deliveryID = UUID()
        #expect(lead.clearablePastWork.map(\.id) == [heard])
        #expect(lead.clearPastWork() == 1)
        #expect(lead.work.map(\.id) == [pending])
        #expect(lead.updates.map(\.work) == [pending], "the unheard update is never dropped")
        // Once the lead acknowledges it, the row is eligible.
        lead.updates.removeAll { $0.work == pending }
        #expect(lead.clearablePastWork.map(\.id) == [pending])
        #expect(lead.clearPastWork() == 1)
        #expect(lead.work.isEmpty)
        #expect(lead.clearedThreads == [heardThread, pendingThread])
    }

    @Test func acceptedReplySurvivesClearAndEligibilityReturnsWhenSafe() throws {
        var (lead, targetThread) = try inReview()
        let reviewer = try lead.add(draft("Read", reviews: 1), at: now), reader = AgentID()
        _ = lead.claim(reviewer, thread: reader, branch: "review", at: now)
        _ = lead.started(reviewer, thread: reader, model: nil)
        lead.turnEnded(reader, text: "Findings", pullRequest: nil, at: now)
        try lead.settle(1, .done, note: "", at: now)
        lead.updates.removeAll()
        #expect(lead.clearablePastWork.map(\.id) == [1, reviewer])
        // A reserved follow-up protects the reviewer and pins its target through capture.
        let reserved = UUID()
        try lead.reserveReviewSend(reader, token: reserved)
        #expect(lead.clearablePastWork.isEmpty)
        #expect(lead.clearPastWork() == 0)
        #expect(lead[reviewer]?.reviewSending == reserved && lead[1] != nil)
        lead.resolveReviewSend(reader, token: reserved, accepted: false, at: now)
        #expect(lead.clearablePastWork.map(\.id) == [1, reviewer])
        let followUp = UUID()
        try lead.reserveReviewSend(reader, token: followUp)
        lead.resolveReviewSend(reader, token: followUp, accepted: true, at: now)
        #expect(lead[reviewer]?.state == .working && lead.clearablePastWork.isEmpty)
        lead.turnEnded(reader, text: "Reply", pullRequest: nil, at: now)
        lead.updates.removeAll { $0.work == reviewer }
        #expect(lead.clearablePastWork.map(\.id) == [1, reviewer])
        #expect(lead.clearPastWork() == 2)
        #expect(lead.work.isEmpty)
        #expect(lead.clearedThreads == [targetThread, reader])
    }

    @Test func stopAllClearReloadResumePreservesParkedWorkAndEdges() throws {
        var lead = OrchestratorLead()
        let old = try lead.add(draft("Old", kind: .research), at: now), oldThread = AgentID()
        _ = lead.claim(old, thread: oldThread, branch: "old", at: now)
        _ = lead.started(old, thread: oldThread, model: nil)
        lead.turnEnded(oldThread, text: "Found it", pullRequest: nil, at: now)
        lead.updates.removeAll { $0.work == old } // Report acknowledged.
        try lead.settle(old, .done, note: "", at: now)
        let base = try lead.add(draft("Base"), at: now), baseThread = AgentID()
        _ = lead.claim(base, thread: baseThread, branch: "base", at: now)
        _ = lead.started(base, thread: baseThread, model: nil)
        lead.turnEnded(baseThread, text: "Opened the pull request", pullRequest: nil, at: now)
        lead.pullRequestSeen(baseThread, .init(number: 1, url: "u", merged: true), at: now)
        let failed = try lead.add(draft("Failed"), at: now), failedThread = AgentID()
        _ = lead.claim(failed, thread: failedThread, branch: "failed", at: now)
        _ = lead.started(failed, thread: failedThread, model: nil)
        lead.turnFailed(failedThread, "It broke", at: now)
        let running = try lead.add(draft("Running", after: [base]), at: now), runningThread = AgentID()
        let claimed = lead.claim(running, thread: runningThread, branch: "running", at: now)
        #expect(claimed)
        _ = lead.started(running, thread: runningThread, model: nil)
        let waiting = try lead.add(draft("Waiting", after: [failed]), at: now)
        // Stop All parks running and waiting work, resumably.
        lead.stop(at: now)
        #expect(lead.work.map(\.state) == [.done, .merged, .failed, .stopped, .stopped])
        // Clearing drops only settled history; parked rows stay, and so does what they build on.
        #expect(lead.clearablePastWork.map(\.id) == [old])
        #expect(lead.clearPastWork() == 1)
        #expect(lead.work.map(\.id) == [base, failed, running, waiting])
        #expect(lead.clearedThreads == [oldThread])
        #expect(lead.clearablePastWork.isEmpty && lead.clearPastWork() == 0, "menu and host agree: nothing left to clear")
        // Across a reload, Resume restores the parked work with its edges.
        let reloaded = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(reloaded.clearedThreads == [oldThread])
        var restored = reloaded
        #expect(restored.resume(at: now).map(\.id) == [running])
        #expect(restored[running]?.state == .stopped, "interrupted work waits for its thread's go-on")
        #expect(restored[base]?.state == .merged, "parked edges pin their settled dependencies")
        #expect(restored[waiting]?.state == .waiting)
        #expect(restored[waiting]?.after == [failed])
        #expect(restored[running]?.after == [base])
        #expect(restored.work.map(\.id) == [base, failed, running, waiting])
    }

    @Test func onlyParkedStopsAreExcludedFromClear() throws {
        var lead = OrchestratorLead()
        let unwanted = try lead.add(draft("Unwanted"), at: now)
        try lead.settle(unwanted, .stopped, note: "No longer wanted", at: now)
        let deleted = try lead.add(draft("Deleted"), at: now), deletedThread = AgentID()
        _ = lead.claim(deleted, thread: deletedThread, branch: "deleted", at: now)
        _ = lead.started(deleted, thread: deletedThread, model: nil)
        lead.threadGone(deletedThread, at: now)
        let parked = try lead.add(draft("Parked"), at: now), parkedThread = AgentID()
        _ = lead.claim(parked, thread: parkedThread, branch: "parked", at: now)
        _ = lead.started(parked, thread: parkedThread, model: nil)
        lead.stop(at: now)
        #expect(lead.clearablePastWork.map(\.id) == [unwanted, deleted])
        #expect(lead.clearPastWork() == 2)
        #expect(lead.work.map(\.id) == [parked])
        #expect(lead.clearedThreads.isEmpty, "threadless rows record no thread")
    }

    @Test func clearPastWorkRecordsClearedThreadsAndLegacyStatesHideNothing() throws {
        var lead = OrchestratorLead()
        let done = try lead.add(draft("Done", kind: .research), at: now), doneThread = AgentID()
        _ = lead.claim(done, thread: doneThread, branch: "done", at: now)
        _ = lead.started(done, thread: doneThread, model: nil)
        lead.turnEnded(doneThread, text: "Found it", pullRequest: nil, at: now)
        lead.updates.removeAll { $0.work == done } // Report acknowledged.
        try lead.settle(done, .done, note: "", at: now)
        let threadless = try lead.add(draft("Threadless", kind: .research), at: now)
        try lead.settle(threadless, .done, note: "", at: now)
        #expect(lead.clearPastWork() == 2)
        #expect(lead.clearedThreads == [doneThread])
        // The mark survives a reload.
        let reloaded = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(reloaded.clearedThreads == [doneThread])
        // Legacy states without the key hide nothing.
        let encoded = try JSONEncoder().encode(lead)
        var legacy = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(legacy["clearedThreads"] != nil)
        legacy.removeValue(forKey: "clearedThreads")
        #expect(legacy["clearedThreads"] == nil)
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        #expect(try JSONDecoder().decode(OrchestratorLead.self, from: legacyData).clearedThreads.isEmpty)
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
