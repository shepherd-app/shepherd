import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Pull request observation schedule and readiness timeline")
struct PullRequestObservationScheduleTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let space = SpaceID()
    let tab = TabID()

    @Test func adaptiveScheduleStartsFastBacksOffSmoothlyAndResetsOnChangeOrNudge() {
        var schedule = PullRequestObservationSchedule()
        #expect(schedule.nextInterval(hasUrgentWork: false) == 180)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 15)

        // First 4 unchanged polls stay at active 15s cadence, then warm 30s, then steady 60s.
        for expected in [15.0, 15.0, 15.0, 30.0, 30.0, 30.0, 30.0, 60.0, 60.0] {
            schedule.recordObservation(changed: false, failed: false)
            #expect(schedule.nextInterval(hasUrgentWork: true) == expected)
        }

        // Any observed PR change resets immediately to 15s.
        schedule.recordObservation(changed: true, failed: false)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 15)

        // Consecutive failures back off exponentially up to 180s.
        schedule.recordObservation(changed: false, failed: true)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 30)
        schedule.recordObservation(changed: false, failed: true)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 60)
        schedule.recordObservation(changed: false, failed: true)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 120)
        schedule.recordObservation(changed: false, failed: true)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 180)
        schedule.recordObservation(changed: false, failed: true)
        #expect(schedule.nextInterval(hasUrgentWork: true) == 180)

        // Nudge resets both unchanged and failure backoff.
        schedule.nudge()
        #expect(schedule.nextInterval(hasUrgentWork: true) == 15)
    }

    @Test func urgentTargetsIncludeActiveReadinessStatesAndExcludeStoppedDraftAndHeldWork() throws {
        var lead = OrchestratorLead()
        let pendingThread = AgentID()
        let readyThread = AgentID()
        let draftSettledThread = AgentID()
        let waitingOnThread = AgentID()
        let conflictThread = AgentID()
        let workingPendingThread = AgentID()
        let ordinaryThread = AgentID()

        func makeWorker(_ title: String, thread: AgentID, branch: String) throws -> Int {
            let id = try lead.add(.init(title: title, brief: "Do it", spaceID: space), at: now)
            _ = lead.claim(id, thread: thread, branch: branch, at: now)
            _ = lead.started(id, thread: thread, model: nil)
            return id
        }

        let wPending = try makeWorker("Pending CI", thread: pendingThread, branch: "orchestrator/w1-pending")
        lead.turnEnded(pendingThread, text: "Opened", pullRequest: .init(
            number: 1, url: "https://github.com/acme/repo/pull/1", merged: false,
            head: String(repeating: "1", count: 40), checks: .pending, availability: .open), at: now)

        let wReady = try makeWorker("Ready to land", thread: readyThread, branch: "orchestrator/w2-ready")
        let readyHead = String(repeating: "2", count: 40)
        lead.turnEnded(readyThread, text: "Opened", pullRequest: .init(
            number: 2, url: "https://github.com/acme/repo/pull/2", merged: false,
            head: readyHead, checks: .passed, availability: .open, mergeable: .mergeable), at: now)
        try lead.markReview(wReady, head: readyHead, action: .readyToMerge, evidence: "CI passed", proof: .github, at: now)

        _ = try makeWorker("Settled draft", thread: draftSettledThread, branch: "orchestrator/w3-draft")
        lead.turnEnded(draftSettledThread, text: "Draft", pullRequest: .init(
            number: 3, url: "https://github.com/acme/repo/pull/3", merged: false,
            head: String(repeating: "3", count: 40), checks: .passed, availability: .draft, mergeable: .mergeable), at: now)

        let wWaitingOn = try makeWorker("Held on W1", thread: waitingOnThread, branch: "orchestrator/w4-held")
        let holdHead = String(repeating: "4", count: 40)
        lead.turnEnded(waitingOnThread, text: "Waiting", pullRequest: .init(
            number: 4, url: "https://github.com/acme/repo/pull/4", merged: false,
            head: holdHead, checks: .passed, availability: .open, mergeable: .mergeable), at: now)
        try lead.markReview(wWaitingOn, head: holdHead, action: .verifying, evidence: "Waiting", waitingOn: wPending, at: now)

        _ = try makeWorker("Conflicting", thread: conflictThread, branch: "orchestrator/w5-conflict")
        lead.turnEnded(conflictThread, text: "Conflict", pullRequest: .init(
            number: 5, url: "https://github.com/acme/repo/pull/5", merged: false,
            head: String(repeating: "5", count: 40), checks: .passed, availability: .open, mergeable: .conflicting), at: now)

        _ = try makeWorker("Working with CI", thread: workingPendingThread, branch: "orchestrator/w6-working")
        lead.pullRequestSeen(workingPendingThread, .init(
            number: 6, url: "https://github.com/acme/repo/pull/6", merged: false,
            head: String(repeating: "6", count: 40), checks: .pending, availability: .open), at: now)

        func workerAgent(_ id: AgentID, branch: String) -> Agent {
            Agent(id: id, name: branch, spaceID: space, tabID: tab,
                  worktreeBranch: branch, worktreeBase: "origin/main", worktreePath: "/worktrees/repo/\(branch)")
        }
        var leadAgent = Agent(id: AgentID(), name: "Lead", spaceID: space, tabID: tab)
        leadAgent.orchestrator = lead
        let state = ShepherdState(agents: [
            leadAgent,
            workerAgent(pendingThread, branch: "orchestrator/w1-pending"),
            workerAgent(readyThread, branch: "orchestrator/w2-ready"),
            workerAgent(draftSettledThread, branch: "orchestrator/w3-draft"),
            workerAgent(waitingOnThread, branch: "orchestrator/w4-held"),
            workerAgent(conflictThread, branch: "orchestrator/w5-conflict"),
            workerAgent(workingPendingThread, branch: "orchestrator/w6-working"),
            Agent(id: ordinaryThread, name: "Ordinary", spaceID: space, tabID: tab),
        ])

        let targets = PullRequestLinks.urgentOrchestratorTargets(in: state, links: [:])
        #expect(targets.local == Set([pendingThread, readyThread, workingPendingThread]))
        #expect(!targets.local.contains(draftSettledThread))
        #expect(!targets.local.contains(waitingOnThread))
        #expect(!targets.local.contains(conflictThread))
        #expect(!targets.local.contains(ordinaryThread))

        // Stopped lead yields no urgent targets.
        var stoppedState = state
        stoppedState.agents[0].orchestrator?.stopped = true
        let stoppedTargets = PullRequestLinks.urgentOrchestratorTargets(in: stoppedState, links: [:])
        #expect(stoppedTargets.local.isEmpty && stoppedTargets.remote.isEmpty)
    }

    @Test func landingPromptIsExplicitNonAuthorizingAndDeliveredOncePerReadyHead() throws {
        var lead = OrchestratorLead()
        let worker = AgentID()
        let head = String(repeating: "a", count: 40)
        let id = try lead.add(.init(title: "Ship fix", brief: "Fix it", spaceID: space), at: now)
        _ = lead.claim(id, thread: worker, branch: "orchestrator/w1-ship", at: now)
        _ = lead.started(id, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Opened PR", pullRequest: .init(
            number: 42, url: "https://github.com/acme/repo/pull/42", merged: false,
            head: head, checks: .passed, availability: .open, mergeable: .mergeable), at: now)
        lead.updates.removeAll()

        // Before readyToMerge: reminder does not claim landing eligibility.
        let initialReminder = OrchestratorText.reminder(lead.awaitingAttention, in: lead, agents: [])
        #expect(!initialReminder.contains("Eligible for landing:"))

        // Mark readyToMerge: reminder explicitly prompts lead via lead-owned merge path, without granting authority.
        try lead.markReview(id, head: head, action: .readyToMerge, evidence: "CI passed", proof: .github, at: now)
        let wake1 = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        #expect(wake1.reminders.map(\.id) == [id])
        let landingPrompt = OrchestratorText.reminder(wake1.reminders, in: lead, agents: [])
        #expect(landingPrompt.contains("Eligible for landing: W\(id)."))
        #expect(landingPrompt.contains("merge via your merge path"))
        #expect(landingPrompt.contains("This prompt grants no merge authority."))

        // Acknowledge once: subsequent reserve produces nil (no duplicate prompt for the same head).
        for i in lead.work.indices where wake1.reminders.contains(lead.work[i]) {
            lead.work[i].reminded = true
        }
        #expect(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()) == nil)

        // If a conflict appears on the same head, readyToMerge is revoked and the line flags conflicts.
        lead.pullRequestSeen(worker, .init(
            number: 42, url: "https://github.com/acme/repo/pull/42", merged: false,
            head: head, checks: .passed, availability: .open, mergeable: .conflicting), at: now)
        let conflictWake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        let conflictPrompt = OrchestratorText.reminder(conflictWake.reminders, in: lead, agents: [])
        #expect(conflictPrompt.contains("conflicts"))
        #expect(!conflictPrompt.contains("Eligible for landing:"))
    }

    @Test func syntheticTimelineQuantifiesTimeSavedAcrossEarlyReviewObservationAndLandingPrompt() throws {
        // Synthetic scenario (deterministic clock, seconds from t = 0):
        // - t = 0:   Worker W1 finishes committing stable portion H1 (verifiedCommit = H1) and continues
        //            90s of further wrap-up/docs work (finishing its turn at t = 90 with PR #1 at H1, CI pending).
        // - Review R1 takes 75s once started.
        // - CI completes at t = 110 (20s after PR opens at t = 90).
        // - Lead merges at 10s after being prompted that CI passed and review is ready.
        //
        // Baseline (legacy):
        // - Review cannot start until W1 finishes turn at t = 90 -> R1 finishes at t = 165.
        // - PR poll runs on flat 180s interval (next poll after t = 90 is t = 180, or worst-case t = 270;
        //   here assume poll started at t = 0, so polls at 180, 360 -> CI pass at t = 110 is first seen at t = 180).
        // - Desk does not wake lead from pullRequestSeen; waits for 60s tick (ticks at 60, 120, 180, 240 ->
        //   after observation at t = 180, next tick wakes lead at t = 240).
        // - Lead lands at t = 240 + 10 = 250s.
        let ciPassesAt: TimeInterval = 110
        let workerTurnEndsAt: TimeInterval = 90
        let reviewDuration: TimeInterval = 75
        let leadMergeDuration: TimeInterval = 10

        let baselineReviewDoneAt = workerTurnEndsAt + reviewDuration // 165s
        let baselinePollInterval: TimeInterval = PullRequestLinks.pollIntervalSeconds // 180s
        let baselineObservedCIAt = ceil(ciPassesAt / baselinePollInterval) * baselinePollInterval // 180s
        let baselineTickInterval: TimeInterval = 60
        // Observation at 180s misses or waits for next 60s desk tick (180 + 60 = 240s, worst-case full tick wait;
        // even with an average half-tick wait it's 210s; use conservative half-tick 30s -> 210s).
        let baselineLeadPromptedAt = max(baselineReviewDoneAt, baselineObservedCIAt) + baselineTickInterval / 2 // 210s
        let baselineLandedAt = baselineLeadPromptedAt + leadMergeDuration // 220s

        // New scheduled path (driven through actual OrchestratorLead + PullRequestObservationSchedule):
        var lead = OrchestratorLead()
        let worker = AgentID()
        let reviewer = AgentID()
        let h1 = String(repeating: "d", count: 40)
        let w1 = try lead.add(.init(title: "Core slice", brief: "Build it", spaceID: space), at: now)
        _ = lead.claim(w1, thread: worker, branch: "orchestrator/w1-core", at: now)
        _ = lead.started(w1, thread: worker, model: nil)

        // t = 0: stable committed portion H1 verified while W1 continues working -> early review R1 starts immediately!
        lead.commitVerified(worker, commit: h1)
        let r1 = try lead.add(.init(title: "Early review", brief: "Review H1", spaceID: space, reviews: w1), at: now)
        _ = lead.claim(r1, thread: reviewer, branch: "orchestrator/w2-review", at: now)
        _ = lead.started(r1, thread: reviewer, model: nil)
        #expect(lead.isCurrentReviewer(try #require(lead[r1])))

        // t = 75: early review finishes while W1 is still wrapping up!
        let earlyReviewDoneAt = reviewDuration // 75s
        lead.turnEnded(reviewer, text: "Ready to merge", pullRequest: nil, at: now.addingTimeInterval(earlyReviewDoneAt))
        lead.updates.removeAll()

        // t = 90: W1 finishes turn at the same head H1 with PR #1 (checks: pending).
        let prPending = OrchestratorPullRequest(
            number: 1, url: "https://github.com/acme/repo/pull/1", merged: false,
            head: h1, checks: .pending, availability: .open, mergeable: .mergeable)
        lead.turnEnded(worker, text: "Opened PR #1", pullRequest: prPending, at: now.addingTimeInterval(workerTurnEndsAt))
        lead.updates.removeAll()
        // Early review at H1 was NOT invalidated because head stayed H1.
        #expect(lead[r1]?.obsoleteReview != true)
        // Lead marks verifying while CI runs, then rests (reminded = true).
        try lead.markReview(w1, head: h1, action: .verifying, evidence: "Waiting on CI", at: now.addingTimeInterval(workerTurnEndsAt))
        _ = lead.unattended()

        // Adaptive PR observation loop starts at t = 90 (nudged at turn end).
        var schedule = PullRequestObservationSchedule()
        schedule.nudge()
        var clock = workerTurnEndsAt
        var polls = 0
        while clock < ciPassesAt {
            let step = schedule.nextInterval(hasUrgentWork: true)
            clock += step
            polls += 1
            if clock < ciPassesAt {
                schedule.recordObservation(changed: false, failed: false)
            }
        }
        let scheduledObservedCIAt = clock // 90 + 15 + 15 = 120s (2 polls!)
        #expect(polls == 2)
        #expect(scheduledObservedCIAt == 120)

        // At t = 120: pullRequestSeen observes checks: .passed -> re-arms reminded immediately -> 0s wake delay!
        var prPassed = prPending
        prPassed.checks = .passed
        lead.pullRequestSeen(worker, prPassed, at: now.addingTimeInterval(scheduledObservedCIAt))
        schedule.recordObservation(changed: true, failed: false)
        #expect(lead.awaitingAttention.map(\.id) == [w1])
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        #expect(wake.reminders.map(\.id) == [w1])

        // Lead marks readyToMerge and lands via its merge path (0s tick wait!).
        let scheduledLeadPromptedAt = scheduledObservedCIAt // 120s
        try lead.markReview(w1, head: h1, action: .readyToMerge, evidence: "CI green + early review", proof: .github,
                            at: now.addingTimeInterval(scheduledLeadPromptedAt))
        #expect(lead.isEligibleForLandingPrompt(w1))
        let scheduledLandedAt = scheduledLeadPromptedAt + leadMergeDuration // 130s

        let reviewTimeSaved = baselineReviewDoneAt - earlyReviewDoneAt // 165 - 75 = 90s
        let observationAndWakeSaved = baselineLeadPromptedAt - scheduledLeadPromptedAt // 210 - 120 = 90s
        let totalTimeSaved = baselineLandedAt - scheduledLandedAt // 220 - 130 = 90s
        #expect(reviewTimeSaved == 90)
        #expect(observationAndWakeSaved == 90)
        #expect(totalTimeSaved == 90)
        #expect(scheduledLandedAt < baselineLandedAt)
    }

    @MainActor private final class SleepGate {
        var durations: [TimeInterval] = []
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var sleepers: [CheckedContinuation<Void, Never>] = []

        func sleep(_ duration: TimeInterval) async {
            durations.append(duration)
            while !enteredWaiters.isEmpty { enteredWaiters.removeFirst().resume() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    sleepers.append(c)
                }
            } onCancel: {
                Task { @MainActor in self.releaseAll() }
            }
        }

        func waitUntilEntered(count: Int = 1) async {
            while durations.count < count {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    enteredWaiters.append(c)
                }
            }
        }

        func releaseFirst() {
            guard !sleepers.isEmpty else { return }
            sleepers.removeFirst().resume()
        }

        func releaseAll() {
            while !sleepers.isEmpty { sleepers.removeFirst().resume() }
        }
    }

    @Test @MainActor func waitForNextPollExitsOnCancellationAndFencesStaleTimers() async {
        let links = PullRequestLinks(server: nil, hosting: .init(
            closeOnMerge: { false },
            lookup: { _ in nil },
            removeWorktreeAgent: { _ in nil }
        ))

        // 1. Pre-cancelled wait exits immediately without hanging.
        let preCancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await links.waitForNextPoll(180)
        }
        await preCancelled.value

        // 2. Mid-wait cancellation exits promptly and cancels its timer.
        let midGate = SleepGate()
        links.pollSleep = { await midGate.sleep($0) }
        let midWait = Task { @MainActor in
            await links.waitForNextPoll(180)
        }
        await midGate.waitUntilEntered(count: 1)
        midWait.cancel()
        await midWait.value

        // 3. Stale timer from an earlier nudged wait cannot resume a later wait.
        let fenceGate = SleepGate()
        links.pollSleep = { await fenceGate.sleep($0) }
        // Provide an urgent workspace so nudge wakes wait #1.
        let worker = AgentID()
        var lead = OrchestratorLead()
        let w1 = try! lead.add(.init(title: "Pending", brief: "Work", spaceID: space), at: now)
        _ = lead.claim(w1, thread: worker, branch: "orchestrator/w1-p", at: now)
        _ = lead.started(w1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "PR", pullRequest: .init(
            number: 1, url: "https://github.com/acme/repo/pull/1", merged: false,
            head: String(repeating: "1", count: 40), checks: .pending, availability: .open), at: now)
        var leadAgent = Agent(id: AgentID(), name: "Lead", spaceID: space, tabID: tab)
        leadAgent.orchestrator = lead
        let workerAgent = Agent(id: worker, name: "W1", spaceID: space, tabID: tab,
                                worktreeBranch: "orchestrator/w1-p", worktreeBase: "origin/main",
                                worktreePath: "/worktrees/repo/w1")
        links.workspaceOverride = { ShepherdState(agents: [leadAgent, workerAgent]) }

        let firstWait = Task { @MainActor in await links.waitForNextPoll(180) }
        await fenceGate.waitUntilEntered(count: 1)
        links.nudgeOrchestratorObservation()
        await firstWait.value

        var secondWaitFinished = false
        let secondWait = Task { @MainActor in
            await links.waitForNextPoll(15)
            secondWaitFinished = true
        }
        await fenceGate.waitUntilEntered(count: 2)
        // Fire stale timer #1: must NOT resume wait #2.
        fenceGate.releaseFirst()
        await Task.yield()
        await Task.yield()
        #expect(!secondWaitFinished, "stale timer from earlier wait must not wake a new wait")

        // Now fire timer #2: wait #2 completes cleanly.
        fenceGate.releaseAll()
        await secondWait.value
        #expect(secondWaitFinished)
    }

    @Test @MainActor func startPollingWithEmptyTargetsDoesNotSpinOrHammerLookupAndExitsOnCancel() async {
        var lookupCount = 0
        let gate = SleepGate()
        let links = PullRequestLinks(server: nil, hosting: .init(
            closeOnMerge: { false },
            lookup: { _ in lookupCount += 1; return nil },
            removeWorktreeAgent: { _ in nil }
        ))
        links.workspaceOverride = { ShepherdState(agents: []) }
        links.pollSleep = { await gate.sleep($0) }
        let task = links.startPolling()
        await gate.waitUntilEntered(count: 1)
        // Nudging with empty targets must not wake the idle 180s wait or spin.
        links.nudgeOrchestratorObservation()
        await Task.yield()
        await Task.yield()
        #expect(gate.durations == [180])
        #expect(lookupCount == 0)

        task.cancel()
        await task.value
        #expect(lookupCount == 0)
    }

    @Test @MainActor func remoteOnlyFailuresBackOffObservationSchedule() async throws {
        var lead = OrchestratorLead()
        let leadID = AgentID()
        let dispatch = UUID(), host = UUID()
        let commit = String(repeating: "a", count: 40), head = String(repeating: "b", count: 40)
        let w1 = try lead.add(.init(title: "Remote", brief: "Ship", spaceID: space, host: "Studio"), at: now)
        let placement = OrchestratorRemote(dispatchID: dispatch, hostID: host, name: "Studio",
                                           repoKey: "github.com/acme/repo", commit: commit)
        _ = lead.claimRemote(w1, remote: placement, model: "m", thinking: .off, at: now)
        var record = FleetDispatchRecord(
            id: dispatch, parentHostID: UUID(), parentHostName: "sender", targetHostID: host,
            state: .delivering, title: "Remote", task: "Ship", repoKey: placement.repoKey,
            commitSHA: commit, branch: "fleet/remote", model: "m", thinking: "off",
            remoteAgentID: AgentID(), resultText: "done", createdAt: 0)
        record.orchestratorWork = w1
        record.workerRevision = 1
        record.workerStarted = true
        record.resultBranchFacts = .init(branch: "fleet/remote", head: head)
        lead.observeRemote(w1, dispatch: dispatch, record: record, at: now)
        var leadAgent = Agent(id: leadID, name: "Lead", spaceID: space, tabID: tab)
        leadAgent.orchestrator = lead

        var remoteCalls = 0
        let links = PullRequestLinks(server: nil, hosting: .init(
            closeOnMerge: { false },
            lookup: { _ in nil },
            removeWorktreeAgent: { _ in nil }
        ))
        links.workspaceOverride = { ShepherdState(agents: [leadAgent]) }
        links.remotePullRefresher = { _, _ in
            remoteCalls += 1
            return (changed: false, failed: true)
        }

        await links.pollOrchestratorActive()
        #expect(remoteCalls == 1)
        #expect(links.observationSchedule.consecutiveFailures == 1)
        #expect(links.observationSchedule.nextInterval(hasUrgentWork: true) == 30)

        await links.pollOrchestratorActive()
        #expect(remoteCalls == 2)
        #expect(links.observationSchedule.consecutiveFailures == 2)
        #expect(links.observationSchedule.nextInterval(hasUrgentWork: true) == 60)

        // A successful changed remote observation resets backoff immediately.
        links.remotePullRefresher = { _, _ in
            remoteCalls += 1
            return (changed: true, failed: false)
        }
        await links.pollOrchestratorActive()
        #expect(remoteCalls == 3)
        #expect(links.observationSchedule.consecutiveFailures == 0)
        #expect(links.observationSchedule.nextInterval(hasUrgentWork: true) == 15)
    }

    @Test func earlyReviewReportIsLabeledCurrentWhileValidAndStaleAfterHeadMovement() throws {
        var lead = OrchestratorLead()
        let worker = AgentID()
        let reviewer = AgentID()
        let h1 = String(repeating: "a", count: 40)
        let h2 = String(repeating: "b", count: 40)
        let w1 = try lead.add(.init(title: "Feature", brief: "Implement", spaceID: space), at: now)
        _ = lead.claim(w1, thread: worker, branch: "orchestrator/w1-feature", at: now)
        _ = lead.started(w1, thread: worker, model: nil)
        lead.commitVerified(worker, commit: h1)

        let r1 = try lead.add(.init(title: "Early review", brief: "Check H1", spaceID: space, reviews: w1), at: now)
        _ = lead.claim(r1, thread: reviewer, branch: "orchestrator/w2-review", at: now)
        _ = lead.started(r1, thread: reviewer, model: nil)

        let report = OrchestratorReports.Report(
            reviewer: r1, thread: reviewer, target: w1, head: h1, status: .finished, length: 14)
        let page = OrchestratorReports.Page(
            report: report, text: "Ready to merge", number: 1, count: 1,
            nextReport: nil, nextOffset: nil, digest: nil)

        // Valid early review report while target is still working at H1 is NOT stale.
        let workingRender = page.render(in: lead)
        #expect(!workingRender.contains("STALE"))
        #expect(workingRender.contains("head \(h1)"))

        // Once target moves verifiedCommit to H2, the report is labeled STALE with the new head.
        lead.commitVerified(worker, commit: h2)
        let movedRender = page.render(in: lead)
        #expect(movedRender.contains("STALE or unverified; current head \(h2)."))
    }

    @Test @MainActor func pollResultDoesNotFeedbackNudgeAndNewsGuardEnforcesOnceOnlyDelivery() async throws {
        // 1. A changed remote poll result resets schedule to 15s without setting a feedback nudge
        //    that would bypass the next wait and hammer lookups.
        var lead = OrchestratorLead()
        let leadID = AgentID()
        let dispatch = UUID(), host = UUID()
        let commit = String(repeating: "c", count: 40), head = String(repeating: "d", count: 40)
        let w1 = try lead.add(.init(title: "Remote", brief: "Ship", spaceID: space, host: "Studio"), at: now)
        let placement = OrchestratorRemote(dispatchID: dispatch, hostID: host, name: "Studio",
                                           repoKey: "github.com/acme/repo", commit: commit)
        _ = lead.claimRemote(w1, remote: placement, model: "m", thinking: .off, at: now)
        var record = FleetDispatchRecord(
            id: dispatch, parentHostID: UUID(), parentHostName: "sender", targetHostID: host,
            state: .delivering, title: "Remote", task: "Ship", repoKey: placement.repoKey,
            commitSHA: commit, branch: "fleet/remote", model: "m", thinking: "off",
            remoteAgentID: AgentID(), resultText: "done", createdAt: 0)
        record.orchestratorWork = w1
        record.workerRevision = 1
        record.workerStarted = true
        record.resultBranchFacts = .init(branch: "fleet/remote", head: head)
        lead.observeRemote(w1, dispatch: dispatch, record: record, at: now)
        var leadAgent = Agent(id: leadID, name: "Lead", spaceID: space, tabID: tab)
        leadAgent.orchestrator = lead

        let gate = SleepGate()
        let links = PullRequestLinks(server: nil, hosting: .init(
            closeOnMerge: { false },
            lookup: { _ in nil },
            removeWorktreeAgent: { _ in nil }
        ))
        links.workspaceOverride = { ShepherdState(agents: [leadAgent]) }
        links.remotePullRefresher = { _, _ in (changed: true, failed: false) }
        links.pollSleep = { await gate.sleep($0) }

        await links.pollOrchestratorActive()
        #expect(links.observationSchedule.nextInterval(hasUrgentWork: true) == 15)
        // Next wait must actually suspend on pollSleep (not return immediately from a feedback nudge).
        var waitDone = false
        let nextWait = Task { @MainActor in
            await links.waitForNextPoll(15)
            waitDone = true
        }
        await gate.waitUntilEntered(count: 1)
        #expect(gate.durations == [15])
        #expect(!waitDone, "poll result must not trigger a feedback nudge that skips the next wait")
        gate.releaseAll()
        await nextWait.value
        #expect(waitDone)

        // 2. While pending news exists (hadNews), reserve delivers news only; after ACK, reconcile fires once.
        var localLead = OrchestratorLead()
        let worker = AgentID()
        let localID = try localLead.add(.init(title: "Fix", brief: "Fix it", spaceID: space), at: now)
        _ = localLead.claim(localID, thread: worker, branch: "orchestrator/w1-fix", at: now)
        _ = localLead.started(localID, thread: worker, model: nil)
        localLead.turnEnded(worker, text: "Done", pullRequest: .init(
            number: 5, url: "https://github.com/acme/repo/pull/5", merged: false,
            head: head, checks: .passed, availability: .open, mergeable: .mergeable), at: now)

        let newsWake = try #require(OrchestratorWake.reserve(&localLead, reconcile: true, newID: UUID()))
        #expect(newsWake.news.count == 1 && newsWake.reminders.isEmpty)
        newsWake.acknowledgeNews(in: &localLead)

        let reminderWake = try #require(OrchestratorWake.reserve(&localLead, reconcile: true, newID: UUID()))
        #expect(reminderWake.news.isEmpty && reminderWake.reminders.map(\.id) == [localID])
        for i in localLead.work.indices where reminderWake.reminders.contains(localLead.work[i]) {
            localLead.work[i].reminded = true
        }
        #expect(OrchestratorWake.reserve(&localLead, reconcile: true, newID: UUID()) == nil)
    }
}
