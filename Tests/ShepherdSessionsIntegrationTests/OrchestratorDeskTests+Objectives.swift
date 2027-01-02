import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

extension OrchestratorDeskTests {
    @Test func objectiveCreateStatusFinishReplayAndClearOnScratchServer() async throws {
        let s = try await Setup()
        let created = try await s.desk.perform(
            .objective(title: "Fix crash", goal: "Stop launch crash", kind: .fix,
                       blockers: ["Needs repro"], nextAction: "Investigate", callID: "obj-call-1"),
            from: s.lead
        )
        #expect(created.contains("Created O1 [fix] Fix crash"))

        // Replaying the same callID before and after a cold restart is idempotent.
        let replayBefore = try await s.desk.perform(
            .objective(title: "Fix crash", goal: "Stop launch crash", kind: .fix,
                       addStep: "Should not duplicate", callID: "obj-call-1"),
            from: s.lead
        )
        #expect(replayBefore.contains("O1 [fix] Fix crash"))
        #expect(s.desk.lead(s.lead)?.objectives.count == 1)
        #expect(s.desk.lead(s.lead)?.objective(1)?.attemptedSteps.isEmpty == true)

        try s.restart()
        let replayAfter = try await s.desk.perform(
            .objective(title: "Fix crash", goal: "Stop launch crash", kind: .fix, callID: "obj-call-1"),
            from: s.lead
        )
        #expect(replayAfter.contains("O1 [fix] Fix crash"))
        #expect(s.desk.lead(s.lead)?.objectives.count == 1)

        // Status shows full objective detail including goal, blockers and next action.
        let detail = try await s.desk.perform(.status(work: nil, objective: 1), from: s.lead)
        #expect(detail.contains("O1 [fix] Fix crash"))
        #expect(detail.contains("Goal: Stop launch crash"))
        #expect(detail.contains("Needs repro"))
        #expect(detail.contains("Next action: Investigate"))

        // Downgrading fix -> research is refused.
        await #expect(throws: OrchestratorRefusal.self) {
            _ = try await s.desk.perform(.objective(objective: 1, kind: .research), from: s.lead)
        }

        // Finishing a fix objective as done without a merged change is refused.
        await #expect(throws: OrchestratorRefusal.self) {
            _ = try await s.desk.perform(.finish(objective: 1, outcome: .done, note: "No merge"), from: s.lead)
        }

        // Finishing as stopped succeeds and enables Clear Past Work even with zero work rows.
        let stopped = try await s.desk.perform(.finish(objective: 1, outcome: .stopped, note: "Cancelled"), from: s.lead)
        #expect(stopped == "O1 is stopped.")
        #expect(s.desk.lead(s.lead)?.hasClearablePastWork == true)
        try await s.desk.clearPastWork(s.lead)
        #expect(s.desk.lead(s.lead)?.objectives.isEmpty == true)
        #expect(s.desk.lead(s.lead)?.hasClearablePastWork == false)

        // Replaying callID after clear returns already-created notice instead of recreating.
        let afterClear = try await s.desk.perform(
            .objective(title: "Fix crash", goal: "Stop launch crash", kind: .fix, callID: "obj-call-1"),
            from: s.lead
        )
        #expect(afterClear.contains("Already created O1"))
        #expect(s.desk.lead(s.lead)?.objectives.isEmpty == true)
    }

    @Test func objectiveCallsRecheckStoppedAtCommitAndStopDisarmsAcrossPersonWrote() async throws {
        let s = try await Setup(seed: { lead, space in
            let oid = try lead.createObjective(title: "Fix badge", goal: "Keep badge accurate", kind: .fix, at: Date(timeIntervalSince1970: 100))
            let wid = try lead.add(.init(title: "Research", brief: "Check", kind: .research, spaceID: space, objectiveID: oid), at: Date(timeIntervalSince1970: 100))
            try lead.settle(wid, .done, note: "Found bug", at: Date(timeIntervalSince1970: 100))
            lead.updates.removeAll()
        })

        // Inject Stop right before change(id) commits an in-flight objective update and finish.
        let entered = Gate()
        let release = Gate()
        s.desk.leadSaveCheckpoint = { (_: AgentID) in
            entered.open()
            await release.wait()
        }
        let updateTask = Task { @MainActor in
            try await s.desk.perform(.objective(objective: 1, nextAction: "Should fail"), from: s.lead)
        }
        await entered.wait()
        s.desk.leadSaveCheckpoint = nil
        try await s.h.server.commitStateOffQueue { state in
            if let i = state.agents.firstIndex(where: { $0.id == s.lead }) {
                _ = state.agents[i].orchestrator?.stop(at: Date())
            }
        }
        release.open()
        await #expect(throws: OrchestratorRefusal.self) {
            _ = try await updateTask.value
        }

        // Stop All disarmed O1; unrelated personWrote lifts lead.stopped but keeps O1 disarmed across restart.
        #expect(s.desk.lead(s.lead)?.objective(1)?.stoppedByPerson == true)
        #expect(s.desk.lead(s.lead)?.objectivesAwaitingAttention.isEmpty == true)
        s.desk.personWrote(to: s.lead)
        try await bounded("personWrote clears lead.stopped", timeout: .seconds(5)) {
            while await MainActor.run(body: { s.desk.lead(s.lead)?.stopped != false }) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        #expect(s.desk.lead(s.lead)?.objectivesAwaitingAttention.isEmpty == true)

        try s.restart()
        #expect(s.desk.lead(s.lead)?.objectivesAwaitingAttention.isEmpty == true)

        // Explicit Resume re-authorizes O1.
        try await s.desk.resume(s.lead)
        #expect(s.desk.lead(s.lead)?.objective(1)?.stoppedByPerson == nil)
        #expect(s.desk.lead(s.lead)?.objectivesAwaitingAttention.map(\.id) == [1])
    }
}
