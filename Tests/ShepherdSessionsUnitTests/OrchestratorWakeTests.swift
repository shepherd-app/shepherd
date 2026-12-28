import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite struct OrchestratorWakeTests {
    let now = Date(timeIntervalSince1970: 100)
    let worker = AgentID()
    let space = SpaceID()

    func fixture() throws -> OrchestratorLead {
        var lead = OrchestratorLead()
        try lead.add(.init(title: "A", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "a", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Done", pullRequest: .init(number: 1, url: "a", merged: false, head: "abc"), at: now)
        return lead
    }

    @Test func durableOperationsNeverAbsorbNewerNewsOrRevisions() throws {
        var lead = try fixture()
        let news = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        #expect(news.reminders.isEmpty)
        let other = AgentID()
        try lead.add(.init(title: "B", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(2, thread: other, branch: "b", at: now)
        lead.turnFailed(other, "Failed", at: now)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let replay = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        #expect(replay.operation == news.operation)
        #expect(replay.news == news.news)
        #expect(replay.report?.batch == news.report?.batch)
        #expect(replay.report?.batch.id == news.operation)
        var stale = restored
        stale.threadGone(worker, at: now)
        #expect(!replay.matches(stale))
        var stopped = restored
        _ = stopped.stop(at: now)
        #expect(!replay.matches(stopped))
        restored.updates.removeAll { replay.news.contains($0) }
        let next = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        #expect(next.operation != replay.operation)
        #expect(next.news.map(\.work) == [2])
        restored.updates.removeAll()
        let reminder = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        var rebooted = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(restored))
        #expect(reminder.matches(rebooted))
        rebooted.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "next"), at: now)
        #expect(!reminder.matches(rebooted))
        #expect(rebooted[1]?.reminderID == nil)
        _ = rebooted.stop(at: now)
        #expect(OrchestratorWake.reserve(&rebooted, reconcile: true, newID: UUID()) == nil)
    }

    @Test func interruptedWorkKeepsItsOperationAndRejectsChangedAssignments() throws {
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Change", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "change", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.work[0].pullRequest = .init(number: 7, url: "pr", merged: false, head: nil, checks: .pending, availability: .open)

        let pane = LeafPane(cwd: "/", agentID: worker)
        let tab = Tab(spaceID: space, order: 0, layout: .leaf(pane))
        var owner = Agent(id: AgentID(), name: "Owner", spaceID: space, tabID: TabID(), paneID: PaneID())
        owner.orchestrator = lead
        var agent = Agent(id: worker, name: "Worker", spaceID: space, tabID: tab.id, paneID: pane.id)
        agent.piSessionID = "conversation"
        var state = ShepherdState(tabs: [tab], agents: [owner, agent])
        let item = try #require(lead[1])
        var attempt = try #require(InterruptedWork(leadID: owner.id, item: item, state: state))

        let operation = UUID()
        let reserved = try #require(attempt.reserve(in: &lead, operation: operation))
        attempt.item = reserved
        state.agents[0].orchestrator = lead
        let wake = try #require(OrchestratorWake.continuation(attempt))
        #expect(wake.operation == operation)
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored[1]?.continuation?.operation == operation)

        var checksOnly = restored
        _ = checksOnly.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: nil, checks: .passed, availability: .open), at: now)
        #expect(attempt.matches(checksOnly), "A checks refresh does not replace the worker assignment.")

        var firstHead = restored
        _ = firstHead.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: "abc", availability: .open), at: now)
        #expect(attempt.matches(firstHead), "Learning the first head for the same legacy PR preserves its send fence.")
        #expect(firstHead[1]?.continuation?.operation == operation)

        var staleHead = firstHead
        _ = staleHead.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: "def", availability: .open), at: now)
        #expect(!attempt.matches(staleHead))
        var closed = firstHead
        _ = closed.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: "abc", availability: .closed), at: now)
        #expect(!attempt.matches(closed))

        var moved = state
        moved.agents[1].spaceID = SpaceID()
        #expect(!attempt.matches(moved))
        var newConversation = state
        newConversation.agents[1].piSessionID = "replacement"
        #expect(!attempt.matches(newConversation))

        var stopped = restored
        _ = stopped.stop(at: now)
        #expect(!attempt.matches(stopped))
        _ = stopped.resume(at: now)
        #expect(!attempt.matches(stopped))
    }

    @Test func exhaustedReminderNamesHumanDecisionInsteadOfStrandedReviewer() throws {
        var lead = try fixture()
        let draft = OrchestratorWork.Draft(title: "Reader", brief: "Read", spaceID: space, reviews: 1)
        let first = try lead.add(draft, at: now)
        try lead.settle(first, .stopped, note: "Stopped", at: now)
        var queued = draft
        queued.after = [first]
        try lead.add(queued, at: now)
        lead.updates.removeAll()
        let line = OrchestratorText.line(try #require(lead.awaitingAttention.first), in: lead, agents: [])
        #expect(line.contains("Review limit reached") && line.contains("needs_you"))
        #expect(!line.contains("linked reviewer"))
    }

    @Test func lateAcknowledgementRetiresOnlyUnchangedReports() throws {
        var lead = try fixture()
        let reader = AgentID()
        let id = try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reader, branch: nil, at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let old = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        #expect(old.news.map(\.work) == [1, id])
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        #expect(!old.matches(lead))
        var late = lead
        old.acknowledgeNews(in: &late)
        #expect(late.updates.map(\.work) == [id])
        let stale = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        #expect(stale.operation != old.operation)
        #expect(stale.news.map(\.work) == [id])
        #expect(stale.report?.text.contains("STALE") == true)
        #expect(lead.updates.first?.deliveryID == old.operation)
        old.acknowledgeNews(in: &lead)
        #expect(lead.updates == stale.news)
        var saved = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let retry = try #require(OrchestratorWake.reserve(&saved, reconcile: false, newID: UUID()))
        #expect(retry.operation == stale.operation)
        #expect(retry.report?.batch == stale.report?.batch)
        retry.acknowledgeNews(in: &saved)
        #expect(saved.updates.isEmpty)
    }

    @Test(arguments: [false, true])
    func legacyReviewKeepsOnlyACurrentReservation(moved: Bool) throws {
        var lead = try fixture()
        let reader = AgentID()
        let id = try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reader, branch: nil, at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let original = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        lead.updates[1].deliveryRevision = nil
        if moved {
            lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        }
        var saved = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let upgraded = try #require(OrchestratorWake.reserve(&saved, reconcile: false, newID: UUID()))
        #expect(upgraded.matches(saved))
        if moved {
            #expect(upgraded.operation != original.operation)
            #expect(upgraded.news.map(\.work) == [id])
            #expect(upgraded.report?.text.contains("STALE") == true)
            #expect(saved.updates.first?.deliveryID == original.operation)
        } else {
            #expect(upgraded.operation == original.operation)
            #expect(upgraded.news == original.news)
            #expect(upgraded.report?.batch == original.report?.batch)
        }
        let replay = try #require(OrchestratorWake.reserve(&saved, reconcile: false, newID: UUID()))
        #expect(replay.operation == original.operation)
        upgraded.acknowledgeNews(in: &saved)
        original.acknowledgeNews(in: &saved)
        #expect(saved.updates.isEmpty)
    }

    @Test func legacyAcknowledgmentWithoutOperationOrChecksSurvivesRefresh() throws {
        var lead = try fixture()
        lead.updates.removeAll()
        let legacy = Data(#"{"number":1,"url":"a","merged":false}"#.utf8)
        lead.work[0].pullRequest = try JSONDecoder().decode(OrchestratorPullRequest.self, from: legacy)
        lead.work[0].reminded = true
        lead.work[0].reviewRounds = 1
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored[1]?.pullRequest?.head == nil)
        #expect(restored[1]?.reminderID == nil)
        let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc",
                                           checks: .passed, availability: .open)
        restored.pullRequestSeen(worker, pull, at: now)
        #expect(restored[1]?.reminded == true)
        #expect(restored[1]?.reviewRounds == 1)
        #expect(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()) == nil)

        var next = pull
        next.head = "def"
        restored.pullRequestSeen(worker, next, at: now)
        #expect(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()) != nil)

        var replacement = pull
        replacement.number = 2
        replacement.url = "b"
        lead.pullRequestSeen(worker, replacement, at: now)
        #expect(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()) != nil)
    }

    @Test func freshnessLossPreservesAcceptedAndPendingReminderIDs() throws {
        let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc",
                                           checks: .passed, availability: .open)
        var lead = try fixture()
        lead.updates.removeAll()
        lead.pullRequestSeen(worker, pull, at: now)
        try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI", proof: .github, at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        var pending = lead
        pending.lookupUnavailable(worker)
        #expect(OrchestratorWake.reserve(&pending, reconcile: true, newID: UUID())?.operation == wake.operation)
        pending.pullRequestSeen(worker, pull, at: now)
        #expect(OrchestratorWake.reserve(&pending, reconcile: true, newID: UUID())?.operation == wake.operation)

        lead.work[0].reminded = true
        var startup = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        // SessionServer startup revokes ready marks before the first poll.
        startup.lookupUnavailable(worker)
        #expect(startup[1]?.reviewMark == nil)
        #expect(startup[1]?.pullRequest?.checks == nil)
        #expect(startup[1]?.reminderID == wake.operation)
        #expect(OrchestratorWake.reserve(&startup, reconcile: true, newID: UUID()) == nil)
        startup.lookupUnavailable(worker)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(startup))
        restored.pullRequestSeen(worker, pull, at: now)
        #expect(restored.reviewStage(for: 1, agents: []) == .awaitingReview)
        #expect(restored[1]?.reminderID == wake.operation)
        #expect(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()) == nil)

        for head in ["abc", "new"] {
            var changed = startup
            var next = pull
            next.head = head
            if head == "abc" { next.checks = .failed }
            changed.pullRequestSeen(worker, next, at: now)
            let fresh = try #require(OrchestratorWake.reserve(&changed, reconcile: true, newID: UUID()))
            #expect(fresh.operation != wake.operation)
            changed.work[0].reminded = true
            changed.pullRequestSeen(worker, next, at: now)
            #expect(OrchestratorWake.reserve(&changed, reconcile: true, newID: UUID()) == nil)
        }
    }

    @Test func firstHeadDiscardsUnpinnedApprovalButKeepsReceipt() throws {
        var lead = try fixture()
        lead.updates.removeAll()
        let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc",
                                           checks: .passed, availability: .open)
        lead.pullRequestSeen(worker, pull, at: now)
        try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI", proof: .github, at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        lead.work[0].reminded = true
        lead.work[0].pullRequest?.head = nil
        lead.pullRequestSeen(worker, pull, at: now)
        #expect(lead[1]?.reviewMark == nil)
        #expect(lead[1]?.reminderID == wake.operation)
        #expect(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()) == nil)
    }

    @Test func delayedVerdictIdentifiesTheSupersededCommit() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Reader", brief: "Read", spaceID: space, reviews: 1), at: now)
        let reader = AgentID()
        _ = lead.claim(id, thread: reader, branch: "read", at: now)
        _ = lead.started(id, thread: reader, model: nil)
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let report = OrchestratorText.updates(lead.updates, in: lead)
        #expect(report.text.contains("STALE") && report.text.contains("W1 at abc"))
        #expect(report.batch.reports(in: report.text).last?.body == "Approved")
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
    }
}
