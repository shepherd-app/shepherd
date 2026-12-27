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

    @Test func interruptedReviewCannotFollowANewHeadSessionOrAttempt() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Reader", brief: "Read", spaceID: space, reviews: 1), at: now)
        let reader = AgentID()
        _ = lead.claim(id, thread: reader, branch: "read", at: now)
        _ = lead.started(id, thread: reader, model: nil)
        lead.pullRequestSeen(reader, .init(number: 2, url: "b", merged: false, head: "reader", checks: .pending), at: now)
        let pane = LeafPane(cwd: "/", agentID: reader)
        let tab = Tab(spaceID: space, order: 0, layout: .leaf(pane))
        var owner = Agent(id: AgentID(), name: "Owner", spaceID: space, tabID: TabID(), paneID: PaneID())
        owner.orchestrator = lead
        let agent = Agent(id: reader, name: "Reader", spaceID: space, tabID: tab.id, paneID: pane.id)
        var state = ShepherdState(tabs: [tab], agents: [owner, agent])
        let row = try #require(lead[id])
        var attempt = try #require(InterruptedWork(leadID: owner.id, item: row, state: state))
        let operation = UUID()
        lead.pullRequestSeen(reader, .init(number: 2, url: "b", merged: false, head: "reader", checks: .passed), at: now)
        attempt.item = try #require(attempt.reserve(in: &lead, operation: operation))
        state.agents[0].orchestrator = lead
        #expect(attempt.matches(state))
        state.agents[1].piSessionID = "replacement"
        #expect(!attempt.matches(state))
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(attempt.reserve(in: &restored, operation: UUID())?.continuation?.operation == operation)
        restored.pullRequestSeen(reader, .init(number: 2, url: "b", merged: false, head: "reader", checks: .failed), at: now)
        restored.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "abc", checks: .passed), at: now)
        #expect(attempt.matches(restored), "checks alone do not invalidate a reserved operation")
        restored.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "next"), at: now)
        #expect(!attempt.matches(restored))
        _ = lead.stop(at: now)
        #expect(!attempt.matches(lead))
        _ = lead.resume(at: now)
        try lead.resumed(id, at: now)
        #expect(!attempt.matches(lead))
        #expect(lead[id]?.continuation == nil)
    }

    @Test func interruptedWorkCannotFollowAClosedPullOrANewSpace() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Cut short", brief: "Make", spaceID: space), at: now)
        let cutter = AgentID()
        _ = lead.claim(id, thread: cutter, branch: "cut", at: now)
        _ = lead.started(id, thread: cutter, model: nil)
        lead.pullRequestSeen(cutter, .init(number: 3, url: "c", merged: false, head: "cut", availability: .open), at: now)
        let pane = LeafPane(cwd: "/", agentID: cutter)
        let tab = Tab(spaceID: space, order: 0, layout: .leaf(pane))
        var owner = Agent(id: AgentID(), name: "Owner", spaceID: space, tabID: TabID(), paneID: PaneID())
        owner.orchestrator = lead
        let agent = Agent(id: cutter, name: "Cutter", spaceID: space, tabID: tab.id, paneID: pane.id)
        var state = ShepherdState(tabs: [tab], agents: [owner, agent])
        let row = try #require(lead[id])
        var attempt = try #require(InterruptedWork(leadID: owner.id, item: row, state: state))
        attempt.item = try #require(attempt.reserve(in: &lead, operation: UUID()))
        state.agents[0].orchestrator = lead
        #expect(attempt.matches(state))
        var closed = lead
        closed.pullRequestSeen(cutter, .init(number: 3, url: "c", merged: false, head: "cut", availability: .closed), at: now)
        #expect(!attempt.matches(closed))
        state.agents[1].spaceID = SpaceID()
        #expect(!attempt.matches(state))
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
        #expect(report.contains("STALE") && report.contains("W1 at abc"))
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
    }
}
