import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// What the lead reads for a verification hold: the board line, the work details and the
/// reminder all name the actual dependency and its state. A hold without a link reads as before.
struct OrchestratorVerificationHoldTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let space = SpaceID()

    func fixture() throws -> (OrchestratorLead, Int, Int, AgentID) {
        var lead = OrchestratorLead()
        let waiterThread = AgentID()
        let waiter = try lead.add(.init(title: "Change", brief: "Do it", spaceID: space), at: now)
        _ = lead.claim(waiter, thread: waiterThread, branch: "change", at: now)
        _ = lead.started(waiter, thread: waiterThread, model: nil)
        lead.turnEnded(waiterThread, text: "Opened", pullRequest: .init(
            number: 4, url: "change", merged: false, head: "abc", checks: .absent, availability: .open), at: now)
        let workerThread = AgentID()
        let worker = try lead.add(.init(title: "Worker", brief: "Do it", spaceID: space), at: now)
        _ = lead.claim(worker, thread: workerThread, branch: "worker", at: now)
        _ = lead.started(worker, thread: workerThread, model: nil)
        try lead.markReview(waiter, head: "abc", action: .verifying, evidence: "Waiting on integration", waitingOn: worker, at: now)
        return (lead, waiter, worker, workerThread)
    }

    @Test func statusDetailAndBoardNameTheDependencyAndItsState() throws {
        let (lead, waiter, worker, _) = try fixture()
        let item = try #require(lead[waiter])
        let line = OrchestratorText.line(item, in: lead, agents: [])
        #expect(line.contains("waitingOnWork"))
        #expect(line.contains("Waiting on W\(worker) (working)"))
        #expect(line.contains("Lead: verifying: Waiting on integration"))
        let detail = OrchestratorText.detail(item, in: lead, agents: [], lastMessage: nil)
        #expect(detail.contains("Verification waits on W\(worker) (working). Re-mark when it settles; nothing continues on its own."))
        let board = OrchestratorText.board(lead, agents: [], spaces: [], home: nil)
        #expect(board.contains("Waiting on W\(worker) (working)"))
        #expect(!board.contains("1 verifying"), "a hold is not counted as running verification")
    }

    @Test func settledAndFailedDependenciesReadAsSuch() throws {
        var (lead, waiter, worker, workerThread) = try fixture()
        lead.turnFailed(workerThread, "Host lost", at: now)
        #expect(OrchestratorText.line(try #require(lead[waiter]), in: lead, agents: []).contains("Waiting on W\(worker) (failed)"))
        var seen = OrchestratorPullRequest(number: 9, url: "worker", merged: false, head: "whead", checks: .passed, availability: .open)
        try lead.resumed(worker, at: now)
        lead.turnEnded(workerThread, text: "Opened", pullRequest: seen, at: now)
        seen.merged = true
        lead.pullRequestSeen(workerThread, seen, at: now)
        let line = OrchestratorText.line(try #require(lead[waiter]), in: lead, agents: [])
        #expect(line.contains("Waiting on W\(worker) (merged)"))
    }

    @Test func legacyHoldWithoutALinkReadsAsBefore() throws {
        var (lead, waiter, _, _) = try fixture()
        try lead.markReview(waiter, head: "abc", action: .verifying, evidence: "Running suite", at: now)
        let item = try #require(lead[waiter])
        #expect(lead.reviewStage(for: waiter, agents: []) == .verifying)
        #expect(!OrchestratorText.line(item, in: lead, agents: []).contains("Waiting on W"))
        #expect(!OrchestratorText.detail(item, in: lead, agents: [], lastMessage: nil).contains("Verification waits on"))
    }
}
