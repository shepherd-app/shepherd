import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite struct OrchestratorSchedulingTests {
    @Test func quietBuildOrCheckWaitIsNotFlaggedAsStuckAtQuietAfter() {
        let activity = OrchestratorWorkerActivity(
            sessionAlive: true,
            running: true,
            awakeSilence: 25 * 60,
            hasRunningTools: true,
            hasActiveWait: false
        )
        let ordinary = OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: false,
            wallElapsed: 25 * 60,
            activity: activity
        )
        let reviewer = OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: true,
            wallElapsed: 25 * 60,
            activity: activity
        )
        #expect(ordinary == .quietBuildOrCheckWait(minutes: 25))
        #expect(reviewer == .quietBuildOrCheckWait(minutes: 25))
    }

    @Test func activeHostWaitCompactionOrRetryIsNotFlaggedAsStuckAtQuietAfter() {
        let activity = OrchestratorWorkerActivity(
            sessionAlive: true,
            running: true,
            awakeSilence: 30 * 60,
            hasRunningTools: false,
            hasActiveWait: true
        )
        let decision = OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: false,
            wallElapsed: 30 * 60,
            activity: activity
        )
        #expect(decision == .quietBuildOrCheckWait(minutes: 30))
    }

    @Test func wedgedToolSurfacesAfterToolQuietBound() {
        let activity = OrchestratorWorkerActivity(
            sessionAlive: true,
            running: true,
            awakeSilence: 65 * 60,
            hasRunningTools: true,
            hasActiveWait: false
        )
        let decision = OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: false,
            wallElapsed: 65 * 60,
            activity: activity
        )
        #expect(decision == .stalled(minutes: 65))
    }

    @Test func silentWorkingWorkerWithNoRunningToolsSurfacesAsRealStall() {
        let activity = OrchestratorWorkerActivity(
            sessionAlive: true,
            running: true,
            awakeSilence: 22 * 60,
            hasRunningTools: false,
            hasActiveWait: false
        )
        let ordinary = OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: false,
            wallElapsed: 22 * 60,
            activity: activity
        )
        let reviewer = OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: true,
            wallElapsed: 22 * 60,
            activity: activity
        )
        #expect(ordinary == .stalled(minutes: 22))
        #expect(reviewer == .stalled(minutes: 22))
    }

    @Test func deadOrStoppedSessionSurfacesAsStallPastQuietAfter() {
        let dead = OrchestratorWorkerActivity(
            sessionAlive: false,
            running: false,
            awakeSilence: 21 * 60,
            hasRunningTools: true,
            hasActiveWait: false
        )
        #expect(OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: false,
            wallElapsed: 21 * 60,
            activity: dead
        ) == .stalled(minutes: 21))
    }

    @Test func recentAwakeTrafficOrSleepPreventsFalseStall() {
        let active = OrchestratorWorkerActivity(
            sessionAlive: true,
            running: true,
            awakeSilence: 90,
            hasRunningTools: false,
            hasActiveWait: false
        )
        #expect(OrchestratorDesk.assessWorkerStall(
            agentStatus: .working,
            isReview: false,
            wallElapsed: 40 * 60,
            activity: active
        ) == .active)
    }

    @Test func deliveryRetryDelayStartsFastAndCapsAt500ms() {
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 0) == .milliseconds(25))
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 1) == .milliseconds(50))
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 2) == .milliseconds(100))
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 3) == .milliseconds(200))
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 4) == .milliseconds(400))
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 5) == .milliseconds(500))
        #expect(OrchestratorDesk.deliveryRetryDelay(attempt: 20) == .milliseconds(500))
    }

    @Test func realStallSurfacesStrictlyOncePerWorkingStretch() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let space = SpaceID()
        let worker = AgentID()
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Build", brief: "Run", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "b", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.quiet(worker, minutes: 21, at: now.addingTimeInterval(21 * 60))
        #expect(lead[1]?.reminded == true)
        #expect(lead.updates.count == 1)
        #expect(lead.updates[0].kind == .quiet)
        // A second quiet report during the same working stretch is ignored.
        lead.quiet(worker, minutes: 25, at: now.addingTimeInterval(25 * 60))
        #expect(lead.updates.count == 1)
        #expect(lead[1]?.detail == "Quiet for 21 min")
    }
}
