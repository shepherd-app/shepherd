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
