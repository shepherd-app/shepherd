import Foundation
import Testing
import ShepherdCore

struct OrchestratorPlacementTests {
    let now = Date()
    let remote = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Studio", repoKey: "example.org/team/web", commit: String(repeating: "a", count: 40))

    func claimed() throws -> OrchestratorLead {
        var lead = OrchestratorLead()
        let number = try lead.add(.init(title: "Ship", brief: "Run", spaceID: SpaceID(), host: "Studio"), at: now)
        let accepted = lead.claimRemote(number, remote: remote, model: "codex:openai/gpt", thinking: .high, at: now)
        #expect(accepted)
        return try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
    }

    @Test func restartAndLateReceiptCannotStartOrReportTwice() throws {
        var lead = try claimed()
        #expect(lead[1]?.requestedHost == "Studio" && lead[1]?.placement?.remote == remote)
        #expect(lead[1]?.threadID == nil && lead[1]?.brief == nil)
        lead.observeRemote(1, dispatch: remote.dispatchID, record: nil, at: now)
        #expect(lead.startable.isEmpty && lead.updates.isEmpty)
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender", targetHostID: UUID(),
            state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/ship",
            resultText: "Open PR", createdAt: 0)
        record.orchestratorWork = 1
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead.updates.isEmpty, "wrong destination")
        record.targetHostID = remote.hostID
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead[1]?.state == .inReview && lead.updates.map(\.work) == [1])
        #expect(lead[1]?.branch == nil && lead[1]?.placement?.remote?.branch == "fleet/ship")
        lead.updates.removeAll()
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead.updates.isEmpty)
    }

    @Test func explicitFinishPersistsStopIntentButHeldRestartDoesNot() throws {
        var lead = try claimed()
        var held = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .heldRestart, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, createdAt: 0)
        held.orchestratorWork = 1
        lead.observeRemote(1, dispatch: remote.dispatchID, record: held, at: now)
        #expect(lead[1]?.state == .needsYou && lead[1]?.placement?.remote?.stopRequested == nil)
        try lead.settle(1, .stopped, note: "Stop", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(lead[1]?.placement?.remote?.stopRequested == true && lead.startable.isEmpty)

        lead = try claimed()
        try lead.settle(1, .done, note: "Enough", at: now)
        #expect(lead[1]?.placement?.remote?.stopRequested == true)
    }

    @Test(arguments: [true, false])
    func oldStopSurvivesTrimAndRestartUntilMatchingSettlement(person: Bool) throws {
        var lead = try claimed()
        for _ in 0...OrchestratorLead.settledLimit {
            let id = try lead.add(.init(title: "Later", brief: "Done", spaceID: SpaceID()), at: now)
            try lead.settle(id, .done, note: "Finished", at: now)
        }
        if person { _ = lead.stop(at: now) }
        else { try lead.settle(1, .done, note: "Enough", at: now) }
        let last = try #require(lead.work.last?.id)
        try lead.settle(last, .done, note: "Trim", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        lead.confirmRemoteStop(1, dispatch: UUID())
        #expect(lead[1]?.awaitsRemoteStop == true)
        lead.confirmRemoteStop(1, dispatch: remote.dispatchID)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(lead[1]?.awaitsRemoteStop == false)
        try lead.settle(last, .done, note: "Trim again", at: now)
        #expect(lead[1] == nil)
    }

    @Test func stopThenResumeDoesNotRedispatch() throws {
        var lead = try claimed()
        _ = lead.stop(at: now)
        _ = lead.resume(at: now)
        lead.observeRemote(1, dispatch: remote.dispatchID, record: nil, at: now)
        #expect(lead.startable.isEmpty && lead.updates.isEmpty && lead[1]?.state == .stopped)
    }

    @Test func replayingAHarnessCallKeepsTheBatchNumbers() throws {
        var lead = OrchestratorLead()
        let draft = OrchestratorWork.Draft(title: "Ship", brief: "Run", spaceID: SpaceID())
        _ = try lead.dispatch([(draft, [])], callID: "c1", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let replay = try lead.dispatch([(draft, [])], callID: "c1", at: now)
        #expect(replay == [1] && lead.work.count == 1)
    }

    @Test func automaticPrerequisitesStayHereAndNamedChainsRefuseAtomically() throws {
        let space = SpaceID()
        var first = OrchestratorWork.Draft(title: "First", brief: "Run", spaceID: space)
        let second = OrchestratorWork.Draft(title: "Second", brief: "Run", spaceID: space)
        var lead = OrchestratorLead()
        _ = try lead.dispatch([(first, []), (second, ["First"])], at: now)
        #expect(lead.work.map(\.requestedHost) == ["local", "local"])
        let stalePlan = lead.claimRemote(1, remote: remote, model: "m", thinking: .high, at: now)
        #expect(!stalePlan)
        first.host = "Studio"
        let saved = lead
        #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(first, []), (second, ["First"])], at: now)
        }
        #expect(lead == saved)
    }

    @Test func checkingIsReservedAndAConfirmedTurnCanResolveUncertainty() throws {
        var lead = try claimed()
        var report = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender", targetHostID: remote.hostID,
            state: .preparing, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, createdAt: 0)
        report.orchestratorWork = 1
        report.checkingDelivery = true
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .waiting && lead.startable.isEmpty && lead[1]?.detail.contains("Checking") == true)
        report.state = .heldRestart
        report.checkingDelivery = nil
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .needsYou)
        var stopped = lead
        _ = stopped.stop(at: now)
        _ = stopped.resume(at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        report.state = .running
        report.workerRevision = 3
        report.remoteAgentID = AgentID()
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .waiting && lead.updates.isEmpty)
        report.workerStarted = true
        report.workerRevision = 4
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .working)
        report.state = .delivering
        report.resultText = "Complete"
        report.workerRevision = 2
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .working)
        report.workerRevision = 5
        for _ in 0..<2 {
            lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
            stopped.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        }
        #expect(lead.updates.map(\.text) == ["Complete"])
        #expect(stopped.updates.isEmpty && stopped[1]?.state == .stopped)
    }

    @Test func retirementRequiresDeliveryAndSettlementOfThisExactAttempt() throws {
        var lead = try claimed()
        var record = FleetDispatchRecord(id: remote.dispatchID, parentAgentID: AgentID(), parentHostID: UUID(),
            parentHostName: "Lead", targetHostID: remote.hostID, state: .done, title: "Ship", task: "Run",
            repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/ship", resultText: "PR ready",
            resultBranchFacts: .init(branch: "fleet/ship"), createdAt: 0)
        record.orchestratorWork = 1
        record.remoteAgentID = AgentID()
        record.workerStarted = true
        record.workerRevision = 8
        record.workerResultRevision = 8
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        var unheard = lead
        try unheard.settle(1, .done, note: "", at: now)
        #expect(!unheard.canRetire(record))
        let owner = try #require(record.parentAgentID)
        let operation = UUID()
        lead.offerReports(lead.updates, owner: owner, operation: operation)
        lead.updates.removeAll()
        var queued = lead
        try queued.settle(1, .done, note: "", at: now)
        queued.consumedReport(owner: AgentID(), operation: operation)
        queued.consumedReport(owner: owner, operation: UUID())
        #expect(!queued.canRetire(record), "enqueue, wrong owner and wrong operation are not consumption")
        lead.consumedReport(owner: owner, operation: operation)
        #expect(!lead.canRetire(record), "still in review")
        try lead.settle(1, .done, note: "", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(lead.canRetire(record))
        var invalid = record
        invalid.workerStarted = false
        #expect(!lead.canRetire(invalid))
        invalid = record
        invalid.workerResultRevision = nil
        #expect(!lead.canRetire(invalid))
        invalid = record
        invalid.workerResultRevision = 9
        #expect(!lead.canRetire(invalid))
        invalid = record
        invalid.resultBranchFacts = nil
        #expect(!lead.canRetire(invalid))
        invalid = record
        invalid.resultBranchFacts = .init(branch: "fleet/other")
        #expect(!lead.canRetire(invalid))
        invalid = record
        invalid.closeReport = "already closed"
        #expect(!lead.canRetire(invalid))
        invalid = record
        invalid.failure = "turn_failed"
        #expect(!lead.canRetire(invalid))
        for state in [OrchestratorWork.State.stopped, .failed, .needsYou, .working, .waiting] {
            var other = lead
            try other.settle(1, state, note: "", at: now)
            #expect(!other.canRetire(record))
        }
        var stopped = lead
        _ = stopped.stop(at: now)
        #expect(!stopped.canRetire(record))
        var stale = record
        stale.workerRevision = 9
        #expect(!lead.canRetire(stale))
        stale = record
        stale.remoteAgentID = AgentID()
        #expect(!lead.canRetire(stale))
        var receipt = try #require(lead[1]?.placement?.remote)
        receipt.uncertain = true
        var uncertain = lead
        uncertain.work[0].placement = .fleet(receipt)
        #expect(!uncertain.canRetire(record))
        try lead.add(.init(title: "After", brief: "Read", spaceID: SpaceID(), after: [1]), at: now)
        #expect(!lead.canRetire(record))
        lead.work[1].after = []
        lead.work[1].reviews = 1
        #expect(!lead.canRetire(record))
    }

    @Test func olderWaitingWorkStaysLocal() throws {
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Old", brief: "Run", spaceID: SpaceID()), at: now)
        let item = try #require(lead[1])
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        old["requestedHost"] = nil
        let restored = try JSONDecoder().decode(OrchestratorWork.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(restored.requestedHost == nil && restored.placement == nil)
    }
}
