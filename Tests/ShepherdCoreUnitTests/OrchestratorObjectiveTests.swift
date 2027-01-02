import Foundation
import Testing
@testable import ShepherdCore

@Suite("Orchestrator objectives")
struct OrchestratorObjectiveTests {
    let space = SpaceID()
    let now = Date(timeIntervalSince1970: 10_000)

    private func draft(_ title: String, kind: OrchestratorWork.Kind = .change, objectiveID: Int? = nil, after: [Int] = []) -> OrchestratorWork.Draft {
        .init(title: title, brief: "Do \(title)", kind: kind, spaceID: space, after: after, objectiveID: objectiveID)
    }

    @Test func researchOnlyCannotResolveAFixObjectiveButCanResolveAResearchObjective() throws {
        var lead = OrchestratorLead()
        let fixID = try lead.createObjective(title: "Fix launch crash", goal: "Stop app crashing on cold launch", kind: .fix, at: now)
        let researchID = try lead.createObjective(title: "Audit launch path", goal: "Find why launch is slow", kind: .research, at: now)

        let w1 = try lead.add(draft("Investigate crash", kind: .research, objectiveID: fixID), at: now)
        let t1 = AgentID()
        let claimed1 = lead.claim(w1, thread: t1, branch: nil, at: now)
        #expect(claimed1)
        let started1 = lead.started(w1, thread: t1, model: nil)
        #expect(started1)
        lead.turnEnded(t1, text: "Found nil unwrap in Startup.swift:42", pullRequest: nil, at: now)
        #expect(lead[w1]?.state == .done)

        // A finished research thread alone cannot resolve a fix objective.
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(fixID, .done, note: "Research finished", at: now)
        }
        #expect(lead.objective(fixID)?.state == .open)
        #expect(lead.objective(fixID)?.attemptedSteps.contains(where: { $0.contains("W\(w1)") }) == true)

        // The same research outcome resolves a research-only objective.
        let w2 = try lead.add(draft("Profile launch", kind: .research, objectiveID: researchID), at: now)
        let t2 = AgentID()
        let claimed2 = lead.claim(w2, thread: t2, branch: nil, at: now)
        #expect(claimed2)
        let started2 = lead.started(w2, thread: t2, model: nil)
        #expect(started2)
        lead.turnEnded(t2, text: "Font loading takes 800ms", pullRequest: nil, at: now)
        try lead.finishObjective(researchID, .done, note: "Delivered findings", at: now)
        #expect(lead.objective(researchID)?.state == .done)
    }

    @Test func closedUnmergedPullRequestCannotResolveAFixObjective() throws {
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Fix badge count", goal: "Badge count matches unread threads", kind: .fix, at: now)
        let w1 = try lead.add(draft("Badge fix attempt 1", kind: .change, objectiveID: oid), at: now)
        let t1 = AgentID()
        let claimed1 = lead.claim(w1, thread: t1, branch: "fix/badge-1", at: now)
        #expect(claimed1)
        let started1 = lead.started(w1, thread: t1, model: nil)
        #expect(started1)
        let closedPR = OrchestratorPullRequest(number: 12, url: "https://github.com/org/repo/pull/12", merged: false,
                                               head: String(repeating: "a", count: 40), checks: .passed, availability: .closed)
        lead.turnEnded(t1, text: "Opened PR #12", pullRequest: closedPR, at: now)
        try lead.settle(w1, .stopped, note: "PR closed without merge", at: now)

        // Closed PR + stopped work cannot resolve a fix objective as done.
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(oid, .done, note: "PR closed", at: now)
        }
        #expect(lead.objective(oid)?.state == .open)
        #expect(lead.objective(oid)?.attemptedSteps.contains(where: { $0.contains("PR #12 closed without merge") }) == true)

        // A real merged follow-up resolves the fix objective.
        let w2 = try lead.add(draft("Badge fix attempt 2", kind: .change, objectiveID: oid), at: now)
        let t2 = AgentID()
        let claimed2 = lead.claim(w2, thread: t2, branch: "fix/badge-2", at: now)
        #expect(claimed2)
        let started2 = lead.started(w2, thread: t2, model: nil)
        #expect(started2)
        let mergedPR = OrchestratorPullRequest(number: 13, url: "https://github.com/org/repo/pull/13", merged: true,
                                               head: String(repeating: "b", count: 40), checks: .passed, availability: .open)
        lead.turnEnded(t2, text: "Opened PR #13", pullRequest: mergedPR, at: now)
        #expect(lead[w2]?.state == .merged)

        try lead.finishObjective(oid, .done, note: "Merged in PR #13", at: now)
        #expect(lead.objective(oid)?.state == .done)
        #expect(lead.objective(oid)?.mergedWorkIDs == [w2])
    }

    @Test func multiWorkerPartialFailureBlocksCompletionUntilSettled() throws {
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Sync overhaul", goal: "Fix both client and host sync", kind: .fix,
                                           blockers: ["Needs host and client changes"], nextAction: "Dispatch both slices", at: now)
        let ids = try lead.dispatch([
            (draft("Host sync", kind: .change, objectiveID: oid), []),
            (draft("Client sync", kind: .change, objectiveID: oid), []),
        ], at: now)
        #expect(ids == [1, 2])
        #expect(lead.objective(oid)?.workIDs == [1, 2])

        let t1 = AgentID(), t2 = AgentID()
        let claimed1 = lead.claim(1, thread: t1, branch: "sync/host", at: now)
        #expect(claimed1)
        let started1 = lead.started(1, thread: t1, model: nil)
        #expect(started1)
        let claimed2 = lead.claim(2, thread: t2, branch: "sync/client", at: now)
        #expect(claimed2)
        let started2 = lead.started(2, thread: t2, model: nil)
        #expect(started2)

        // W1 merges, W2 fails.
        lead.pullRequestSeen(t1, .init(number: 20, url: "u20", merged: true, head: String(repeating: "c", count: 40)), at: now)
        lead.turnFailed(t2, "Build failed on iOS target", at: now)
        #expect(lead[1]?.state == .merged)
        #expect(lead[2]?.state == .failed)

        // Partial failure: W2 is still open (.failed), so O1 cannot be marked done yet.
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(oid, .done, note: "Host merged", at: now)
        }
        // Lead can mark it needs_you or settle W2 and continue.
        try lead.finishObjective(oid, .needsYou, note: "Client slice failed; decide whether to defer", at: now)
        #expect(lead.objective(oid)?.state == .needsYou)

        // Reopen, settle W2 as stopped, and verify completion works once no work is open and W1 merged.
        try lead.updateObjective(oid, blockers: [], nextAction: "Confirm host-only merge", reopen: true, at: now)
        #expect(lead.objective(oid)?.state == .open)
        try lead.settle(2, .stopped, note: "Deferred to separate task", at: now)
        try lead.finishObjective(oid, .done, note: "Host sync landed in PR #20", at: now)
        #expect(lead.objective(oid)?.state == .done)
    }

    @Test func objectiveSurvivesWorkTrimAndRestartAndLegacyStateDecodesCleanly() throws {
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Long-running fix", goal: "Keep goal across trims and restarts", kind: .fix,
                                           attemptedSteps: ["Initial triage"], blockers: ["Flaky test"], nextAction: "Ship follow-up", at: now)
        let w1 = try lead.add(draft("First merged fix", kind: .change, objectiveID: oid), at: now)
        let t1 = AgentID()
        let claimed1 = lead.claim(w1, thread: t1, branch: "fix/first", at: now)
        #expect(claimed1)
        let started1 = lead.started(w1, thread: t1, model: nil)
        #expect(started1)
        lead.pullRequestSeen(t1, .init(number: 100, url: "u100", merged: true, head: String(repeating: "d", count: 40)), at: now)
        lead.threadGone(t1, at: now)

        // Push past OrchestratorLead.settledLimit so W1 is trimmed out of lead.work.
        for i in 0..<(OrchestratorLead.settledLimit + 5) {
            let wid = try lead.add(draft("Filler \(i)", kind: .research), at: now)
            try lead.settle(wid, .done, note: "Done", at: now)
        }
        #expect(lead[w1] == nil, "W1 should be trimmed from lead.work")

        // Round-trip through JSON (simulating restart).
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        var afterRestart = restored
        let obj = try #require(afterRestart.objective(oid))
        #expect(obj.goal == "Keep goal across trims and restarts")
        #expect(obj.workIDs == [w1])
        #expect(obj.mergedWorkIDs == [w1])
        #expect(obj.attemptedSteps.contains("Initial triage"))
        #expect(obj.attemptedSteps.contains(where: { $0.contains("W\(w1) merged (PR #100)") }))
        #expect(obj.blockers == ["Flaky test"])
        #expect(obj.nextAction == "Ship follow-up")

        // Even after W1 trimmed out of lead.work, the objective remembers W1 merged and can finish done.
        try afterRestart.finishObjective(oid, .done, note: "Completed after restart", at: now)
        #expect(afterRestart.objective(oid)?.state == .done)

        // Legacy state.json without objectives or nextObjectiveNumber decodes cleanly.
        let legacyJSON = #"{"stopped":false,"work":[],"fallbackModels":[],"updates":[],"nextNumber":1}"#
        let legacyLead = try JSONDecoder().decode(OrchestratorLead.self, from: Data(legacyJSON.utf8))
        #expect(legacyLead.objectives.isEmpty)
        #expect(legacyLead.nextObjectiveNumber == 1)

        // Unknown future kind/state on an objective does not drop the lead.
        var futureLead = OrchestratorLead()
        _ = try futureLead.createObjective(title: "Future", goal: "Test decode", kind: .research, at: now)
        let encoded = try String(decoding: JSONEncoder().encode(futureLead), as: UTF8.self)
        let mutated = encoded
            .replacingOccurrences(of: #""kind":"research""#, with: #""kind":"experiment""#)
            .replacingOccurrences(of: #""state":"open""#, with: #""state":"archived""#)
        let decodedFuture = try JSONDecoder().decode(OrchestratorLead.self, from: Data(mutated.utf8))
        #expect(decodedFuture.objectives.count == 1)
        #expect(decodedFuture.objectives[0].kind == .fix)
        #expect(decodedFuture.objectives[0].state == .stopped)
    }

    @Test func clearPastWorkClearsSettledObjectivesAndPreservesOpenAndNeedsYou() throws {
        var lead = OrchestratorLead()
        let openID = try lead.createObjective(title: "Open", goal: "Stay open", kind: .fix, at: now)
        let needsID = try lead.createObjective(title: "Needs person", goal: "Wait for person", kind: .fix, at: now)
        let doneID = try lead.createObjective(title: "Done", goal: "Finished research", kind: .research, at: now)
        let stoppedID = try lead.createObjective(title: "Stopped", goal: "Abandoned", kind: .fix, at: now)

        let w = try lead.add(draft("Research", kind: .research, objectiveID: doneID), at: now)
        try lead.settle(w, .done, note: "Found answer", at: now)
        try lead.finishObjective(doneID, .done, note: "All set", at: now)
        try lead.finishObjective(needsID, .needsYou, note: "Need decision", at: now)
        try lead.finishObjective(stoppedID, .stopped, note: "No longer needed", at: now)

        _ = lead.clearPastWork(at: now)
        #expect(lead.objective(openID) != nil)
        #expect(lead.objective(needsID) != nil)
        #expect(lead.objective(doneID) == nil)
        #expect(lead.objective(stoppedID) == nil)
    }

    @Test func fixToResearchDowngradeIsRefused() throws {
        var lead = OrchestratorLead()
        let fixID = try lead.createObjective(title: "Fix bug", goal: "Fix the bug", kind: .fix, at: now)
        let w = try lead.add(draft("Investigate", kind: .research, objectiveID: fixID), at: now)
        try lead.settle(w, .done, note: "Found cause", at: now)

        #expect(throws: OrchestratorRefusal.self) {
            try lead.updateObjective(fixID, kind: .research, at: now)
        }
        #expect(lead.objective(fixID)?.kind == .fix)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(fixID, .done, note: "Tried to bypass", at: now)
        }

        // Upgrading research -> fix is allowed and enforces fix rules.
        let researchID = try lead.createObjective(title: "Audit", goal: "Audit path", kind: .research, at: now)
        try lead.updateObjective(researchID, kind: .fix, at: now)
        #expect(lead.objective(researchID)?.kind == .fix)
    }

    @Test func retroactivelyLinkedAlreadyMergedWorkCannotCountAsDelivery() throws {
        var lead = OrchestratorLead()
        // W1 merges before O1 exists.
        let w1 = try lead.add(draft("Unrelated prior fix", kind: .change), at: now)
        let t1 = AgentID()
        let c1 = lead.claim(w1, thread: t1, branch: "fix/prior", at: now)
        #expect(c1)
        _ = lead.started(w1, thread: t1, model: nil)
        lead.pullRequestSeen(t1, .init(number: 50, url: "u50", merged: true, head: String(repeating: "e", count: 40)), at: now)
        #expect(lead[w1]?.state == .merged)

        // Retroactively linking W1 at creation or update cannot resolve a fix objective.
        let o1 = try lead.createObjective(title: "New fix", goal: "Fix another bug", kind: .fix, workIDs: [w1], at: now)
        #expect(lead.objective(o1)?.workIDs == [w1])
        #expect(lead.objective(o1)?.mergedWorkIDs.isEmpty == true)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(o1, .done, note: "Claiming unrelated merge", at: now)
        }

        let w2 = try lead.add(draft("Prior research", kind: .research), at: now)
        try lead.settle(w2, .done, note: "Old research", at: now)
        let o2 = try lead.createObjective(title: "New research", goal: "Fresh research", kind: .research, at: now)
        try lead.updateObjective(o2, linkWork: [w2], at: now)
        #expect(lead.objective(o2)?.completedWorkIDs.isEmpty == true)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(o2, .done, note: "Claiming old research", at: now)
        }

        // Linking an OPEN work item that subsequently merges DOES earn delivery credit.
        let w3 = try lead.add(draft("Live fix", kind: .change), at: now)
        let t3 = AgentID()
        let c3 = lead.claim(w3, thread: t3, branch: "fix/live", at: now)
        #expect(c3)
        _ = lead.started(w3, thread: t3, model: nil)
        try lead.updateObjective(o1, linkWork: [w3], at: now)
        lead.pullRequestSeen(t3, .init(number: 51, url: "u51", merged: true, head: String(repeating: "f", count: 40)), at: now)
        try lead.finishObjective(o1, .done, note: "Delivered in PR #51", at: now)
        #expect(lead.objective(o1)?.state == .done)
        #expect(lead.objective(o1)?.mergedWorkIDs == [w3])
    }

    @Test func fleetObserveRemoteAndValidatedOutcomesRecordEvidenceAndRejectQuarantine() throws {
        let hostID = UUID()
        let parentHostID = UUID()
        let head = String(repeating: "a", count: 40)
        let commit = String(repeating: "1", count: 40)
        let repo = OrchestratorRepository(key: "github.com/org/repo", path: "/tmp/repo")

        func makeRemote(dispatch: UUID, attempt: UUID) -> OrchestratorRemote {
            var remote = OrchestratorRemote(dispatchID: dispatch, hostID: hostID, name: "Studio", repoKey: repo.key, commit: commit)
            remote.assignmentAttempt = attempt
            return remote
        }

        func makeRecord(dispatch: UUID, attempt: UUID, work: Int, state: FleetDispatchState, resultText: String? = nil, branch: String? = "fleet/w", head: String? = nil) -> FleetDispatchRecord {
            var record = FleetDispatchRecord(id: dispatch, parentHostID: parentHostID, parentHostName: "sender", targetHostID: hostID,
                                             state: state, title: "Work", task: "Do it", repoKey: repo.key, commitSHA: commit,
                                             branch: branch, model: "stub/m", thinking: "medium", remoteAgentID: AgentID(),
                                             resultText: resultText, createdAt: 0)
            record.orchestratorWork = work
            record.assignmentAttempt = attempt
            record.workerStarted = true
            record.workerRevision = 1
            if let branch { record.resultBranchFacts = .init(branch: branch, head: head) }
            return record
        }

        // 1. observeRemote failure and cancellation record steps and rearm reminder.
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Remote fix", goal: "Land via Fleet", kind: .fix, at: now)
        let wFail = try lead.add(draft("Remote attempt 1", kind: .change, objectiveID: oid), at: now)
        let d1 = UUID(), a1 = UUID()
        let claimed1 = lead.claimRemote(wFail, remote: makeRemote(dispatch: d1, attempt: a1), model: "stub/m", thinking: .medium, repository: repo, at: now)
        #expect(claimed1)
        lead.objectives[0].reminded = true
        var failedRecord = makeRecord(dispatch: d1, attempt: a1, work: wFail, state: .cancelled)
        failedRecord.failureDetail = "Stopped remotely"
        let obs1 = lead.observeRemote(wFail, dispatch: d1, record: failedRecord, at: now)
        #expect(obs1)
        #expect(lead.objective(oid)?.reminded == false)
        #expect(lead.objective(oid)?.attemptedSteps.contains(where: { $0.contains("cancelled on Fleet") }) == true)
        try lead.settle(wFail, .stopped, note: "Cancelled", at: now)

        // 2. observeRemote done for research credits research objective; quarantine does not.
        let rID = try lead.createObjective(title: "Remote research", goal: "Check logs", kind: .research, at: now)
        let wRes = try lead.add(draft("Read logs", kind: .research, objectiveID: rID), at: now)
        let d2 = UUID(), a2 = UUID()
        let claimed2 = lead.claimRemote(wRes, remote: makeRemote(dispatch: d2, attempt: a2), model: "stub/m", thinking: .medium, repository: repo, at: now)
        #expect(claimed2)
        let doneRecord = makeRecord(dispatch: d2, attempt: a2, work: wRes, state: .done, resultText: "Found bottleneck", branch: "fleet/w", head: nil)
        let obs2 = lead.observeRemote(wRes, dispatch: d2, record: doneRecord, at: now)
        #expect(obs2)
        #expect(lead.objective(rID)?.completedWorkIDs == [wRes])
        try lead.finishObjective(rID, .done, note: "Research complete", at: now)
        #expect(lead.objective(rID)?.state == .done)

        // 3. Quarantined remote merge gets NO credit until validateOutcome confirms it; failed validation revokes/rearms.
        let wChange = try lead.add(draft("Remote change", kind: .change, objectiveID: oid), at: now)
        let d3 = UUID(), a3 = UUID()
        let remoteAgent = AgentID()
        var quarantined = makeRemote(dispatch: d3, attempt: a3)
        quarantined.agentID = remoteAgent
        quarantined.branch = "fleet/w"
        quarantined.head = head
        quarantined.result = "Opened PR #88"
        quarantined.revision = 2
        // verifiedLaunch is nil -> needsOutcomeValidation == true
        let claimed3 = lead.claimRemote(wChange, remote: quarantined, model: "stub/m", thinking: .medium, repository: repo, at: now)
        #expect(claimed3)
        lead.work[lead.work.count - 1].placement = .fleet(quarantined)
        lead.work[lead.work.count - 1].pullRequest = .init(number: 88, url: "u88", merged: true, head: head, checks: .passed, availability: .open)
        lead.work[lead.work.count - 1].set(.merged, "", at: now)
        #expect(lead[wChange]?.needsOutcomeValidation == true)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.finishObjective(oid, .done, note: "Quarantined merge", at: now)
        }

        // Failed validation transitions to failed, revokes credit, and rearms reminder.
        var failedLead = lead
        failedLead.objectives[0].reminded = true
        failedLead.validateOutcome(try #require(failedLead[wChange]), record: nil, at: now)
        #expect(failedLead[wChange]?.state == .failed)
        #expect(failedLead.objective(oid)?.mergedWorkIDs.isEmpty == true)
        #expect(failedLead.objective(oid)?.reminded == false)
        #expect(failedLead.objective(oid)?.attemptedSteps.contains(where: { $0.contains("failed Fleet verification") }) == true)

        // Successful validation credits verified merge and retains it across trim/clear.
        var matchRecord = makeRecord(dispatch: d3, attempt: a3, work: wChange, state: .done, resultText: "Opened PR #88", branch: "fleet/w", head: head)
        matchRecord.remoteAgentID = remoteAgent
        matchRecord.workerRevision = 2
        lead.validateOutcome(try #require(lead[wChange]), record: matchRecord, at: now)
        #expect(lead[wChange]?.needsOutcomeValidation == false)
        #expect(lead.objective(oid)?.mergedWorkIDs == [wChange])
        lead.updates.removeAll()
        _ = lead.clearPastWork(at: now)
        #expect(lead[wChange] == nil, "Cleared settled work row")
        #expect(lead.objective(oid)?.mergedWorkIDs == [wChange], "Verified Fleet evidence survives clear")
        try lead.finishObjective(oid, .done, note: "Verified Fleet merge", at: now)
        #expect(lead.objective(oid)?.state == .done)
    }

    @Test func stopAllDisarmsObjectiveRemindersAcrossPersonWroteRestartAndReauthorizesOnResume() throws {
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Fix crash", goal: "Stop crash", kind: .fix, at: now)
        let w1 = try lead.add(draft("Research", kind: .research, objectiveID: oid), at: now)
        try lead.settle(w1, .done, note: "Found it", at: now)
        lead.updates.removeAll()
        #expect(lead.objectivesAwaitingAttention.map(\.id) == [oid])

        // Stop All disarms the objective.
        _ = lead.stop(at: now)
        #expect(lead.objective(oid)?.stoppedByPerson == true)
        #expect(lead.objective(oid)?.reminded == true)
        #expect(lead.objectivesAwaitingAttention.isEmpty)

        // Survives restart and unrelated personWrote (which only clears lead.stopped = false).
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        restored.stopped = false
        #expect(restored.objectivesAwaitingAttention.isEmpty)

        // Metadata-only update still keeps it disarmed.
        try restored.updateObjective(oid, nextAction: "Wait", at: now)
        #expect(restored.objectivesAwaitingAttention.isEmpty)

        // Explicit person Resume re-authorizes reminders.
        _ = restored.resume(at: now)
        #expect(restored.objective(oid)?.stoppedByPerson == nil)
        #expect(restored.objectivesAwaitingAttention.map(\.id) == [oid])
    }

    @Test func objectiveCreationIsIdempotentAcrossCallIDReplayAndRestart() throws {
        var lead = OrchestratorLead()
        let first = try lead.createObjective(title: "Fix login", goal: "Prevent sign-out", kind: .fix,
                                             addStep: "Started triage", callID: "call-1", at: now)
        let replay = try lead.createObjective(title: "Fix login", goal: "Prevent sign-out", kind: .fix,
                                              addStep: "Started triage", callID: "call-1", at: now)
        #expect(first == replay)
        #expect(lead.objectives.count == 1)
        #expect(lead.objective(first)?.attemptedSteps == ["Started triage"])

        // Survives restart and remains idempotent even after the objective is cleared.
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        try restored.finishObjective(first, .stopped, note: "Done", at: now)
        #expect(restored.clearPastWork(at: now) == 1)
        #expect(restored.objectives.isEmpty)
        let afterClear = try restored.createObjective(title: "Fix login", goal: "Prevent sign-out", kind: .fix,
                                                      callID: "call-1", at: now)
        #expect(afterClear == first)
        #expect(restored.objectives.isEmpty)
    }

    @Test func clearPastWorkEnablesWhenOnlySettledObjectivesRemainAndPreservesPending() throws {
        var lead = OrchestratorLead()
        let settledID = try lead.createObjective(title: "Old", goal: "Stopped goal", kind: .fix, at: now)
        try lead.finishObjective(settledID, .stopped, note: "No longer needed", at: now)

        // No work rows at all, only a settled objective -> Clear Past Work must be enabled and count accurately.
        #expect(lead.clearablePastWork.isEmpty)
        #expect(lead.hasClearablePastWork)
        #expect(lead.clearablePastCount == 1)
        #expect(lead.clearPastWork(at: now) == 1)
        #expect(!lead.hasClearablePastWork)
        #expect(lead.clearPastWork(at: now) == 0)

        // A settled objective whose linked work still has unheard news is preserved until heard.
        let pendingID = try lead.createObjective(title: "With unheard", goal: "Check", kind: .research, at: now)
        let w = try lead.add(draft("Read", kind: .research, objectiveID: pendingID), at: now)
        let t = AgentID()
        let claimed = lead.claim(w, thread: t, branch: nil, at: now)
        #expect(claimed)
        _ = lead.started(w, thread: t, model: nil)
        lead.turnEnded(t, text: "Findings", pullRequest: nil, at: now)
        try lead.finishObjective(pendingID, .done, note: "Done", at: now)
        #expect(!lead.hasClearablePastWork, "Unheard news pins both work and its settled objective")
        #expect(lead.clearPastWork(at: now) == 0)

        lead.updates.removeAll()
        #expect(lead.hasClearablePastWork)
        #expect(lead.clearablePastCount == 2)
        #expect(lead.clearPastWork(at: now) == 2)
    }

    @Test func unresolvedObjectivesSurfaceOnceDeduplicateHonorStopAndAvoidLoops() throws {
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Fix crash", goal: "Eliminate startup crash", kind: .fix, at: now)
        let w1 = try lead.add(draft("Research crash", kind: .research, objectiveID: oid), at: now)
        let t1 = AgentID()
        let claimed1 = lead.claim(w1, thread: t1, branch: nil, at: now)
        #expect(claimed1)
        let started1 = lead.started(w1, thread: t1, model: nil)
        #expect(started1)

        // While W1 is actively working, O1 must not nag.
        #expect(lead.objectivesAwaitingAttention.isEmpty)

        // W1 finishes research: news is pending, so objectivesAwaitingAttention waits until news clears.
        lead.turnEnded(t1, text: "Root cause identified", pullRequest: nil, at: now)
        #expect(lead.objectivesAwaitingAttention.isEmpty)

        // Once news is delivered, O1 is open with only finished research -> surfaces for follow-through.
        lead.updates.removeAll()
        #expect(lead.objectivesAwaitingAttention.map(\.id) == [oid])

        // Mark reminded: must NOT surface again (deduplicated, no loop).
        lead.objectives[0].reminded = true
        #expect(lead.objectivesAwaitingAttention.isEmpty)

        // Metadata-only update must NOT re-arm the reminder (prevents metadata-edit loops).
        try lead.updateObjective(oid, blockers: ["Need repro"], nextAction: "Write patch", at: now)
        #expect(lead.objectives[0].reminded == true)
        #expect(lead.objectivesAwaitingAttention.isEmpty)

        // Linking/dispatching new work clears reminded and keeps it quiet while running.
        let w2 = try lead.add(draft("Patch crash", kind: .change, objectiveID: oid), at: now)
        #expect(lead.objectives[0].reminded == false)
        #expect(lead.objectivesAwaitingAttention.isEmpty, "W2 is waiting/active")

        // Stop All honors stop: nothing surfaces while stopped.
        _ = lead.stop(at: now)
        #expect(lead.objectivesAwaitingAttention.isEmpty)
        #expect(lead[w2]?.state == .stopped)
    }

    @Test func linkingExistingWorkRejectsCrossObjectiveStealing() throws {
        var lead = OrchestratorLead()
        let o1 = try lead.createObjective(title: "First", goal: "Goal 1", kind: .fix, at: now)
        let o2 = try lead.createObjective(title: "Second", goal: "Goal 2", kind: .fix, at: now)
        let w1 = try lead.add(draft("Unlinked"), at: now)
        try lead.updateObjective(o1, linkWork: [w1], at: now)
        #expect(lead[w1]?.objectiveID == o1)
        #expect(lead.objective(o1)?.workIDs == [w1])
        #expect(throws: OrchestratorRefusal.self) {
            try lead.updateObjective(o2, linkWork: [w1], at: now)
        }
    }
}
