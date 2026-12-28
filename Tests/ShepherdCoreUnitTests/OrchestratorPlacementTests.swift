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

    @Test func stopThenResumeDoesNotRedispatch() throws {
        var lead = try claimed()
        _ = lead.stop(at: now)
        _ = lead.resume(at: now)
        lead.observeRemote(1, dispatch: remote.dispatchID, record: nil, at: now)
        #expect(lead.startable.isEmpty && lead.updates.isEmpty && lead[1]?.state == .stopped)
    }

    @Test func trimmedDispatchStillBelongsToItsLeadAfterRestart() throws {
        let draft = OrchestratorWork.Draft(title: "Old title", brief: "Old payload", spaceID: SpaceID())
        var lead = OrchestratorLead()
        let batch = try lead.dispatch([(draft, []), (draft, [])], callID: "opaque-call", at: now)
        for id in batch { try lead.settle(id, .done, note: "", at: now) }
        for _ in 0...OrchestratorLead.settledLimit {
            let id = try lead.add(.init(title: "Later", brief: "Work", spaceID: SpaceID()), at: now)
            try lead.settle(id, .done, note: "", at: now)
        }
        #expect(lead.work.count == OrchestratorLead.settledLimit && lead[2] == nil)
        let data = try JSONEncoder().encode(lead)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("Old payload") && !json.contains("Old title") && !json.contains("opaque-call"))
        let restarted = try JSONDecoder().decode(OrchestratorLead.self, from: data)
        for original in [lead, restarted] {
            var copy = original
            let numbers = try copy.dispatch([(draft, [])], callID: "opaque-call", at: now)
            #expect(numbers == [1, 2] && copy == original)
        }
        var other = OrchestratorLead()
        let independent = try other.dispatch([(draft, [])], callID: "opaque-call", at: now)
        #expect(independent == [1] && other.work.count == 1)
    }

    @Test func legacyDispatchNumbersSurviveMigration() throws {
        let legacy = Data(#"{"dispatchCalls":{"legacy":[1,2,3]}}"#.utf8)
        let lead = try JSONDecoder().decode(OrchestratorLead.self, from: legacy)
        var restarted = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let numbers = try restarted.dispatch([], callID: "legacy", at: now)
        #expect(numbers == [1, 2, 3] && restarted == lead)
        let fresh = try restarted.add(.init(title: "Later", brief: "Run", spaceID: SpaceID()), at: now)
        #expect(fresh == 4)
    }

    @Test func invalidReceiptRangesAreRejectedBeforeExpansion() throws {
        let key = FleetHash(of: Data("call".utf8)).hex
        for bounds in [[0, 2], [-1, 2], [1, 1], [1, Int.max], [1, 65538], [3, 5]] {
            let data = try JSONSerialization.data(withJSONObject: ["nextNumber": 4, "dispatchReceipts": [key: bounds]])
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(OrchestratorLead.self, from: data) }
        }
    }

    @Test func oldDispatchBoundaryAllowsFreshCallsWithoutEvictingOldOnes() throws {
        let calls = Dictionary(uniqueKeysWithValues: (1...4096).map { ("call-\($0)", [$0]) })
        let legacy = try JSONEncoder().encode(["dispatchCalls": calls])
        var lead = try JSONDecoder().decode(OrchestratorLead.self, from: legacy)
        let draft = OrchestratorWork.Draft(title: "Ship", brief: "Run", spaceID: SpaceID())
        let fresh = try lead.dispatch([(draft, [])], callID: "new", at: now)
        let replay = try lead.dispatch([(draft, [])], callID: "call-1", at: now)
        #expect(fresh == [4097] && replay == [1] && lead.work.count == 1)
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
        #expect(lead.isBusy && lead.startable.isEmpty)
        var held = lead
        try held.settle(1, .needsYou, note: "Wait for approval", at: now)
        #expect(!held.isBusy)
        var stopped = lead
        for state in [OrchestratorWork.State.done, .failed, .inReview, .needsYou] {
            let id = try stopped.add(.init(title: state.rawValue, brief: "Run", spaceID: SpaceID()), at: now)
            switch state {
            case .done, .needsYou:
                try stopped.settle(id, state, note: "Keep", at: now)
            case .failed:
                stopped.refusePlacement(id, "Keep", at: now)
            case .inReview:
                let thread = AgentID()
                let claimed = stopped.claim(id, thread: thread, branch: "fleet/\(id)", at: now)
                #expect(claimed)
                let started = stopped.started(id, thread: thread, model: nil)
                #expect(started)
                stopped.turnEnded(thread, text: "Keep", pullRequest: nil, at: now)
            default:
                Issue.record("Unsupported state in the settled-work fixture: \(state.rawValue)")
            }
        }
        let settled = Array(stopped.work.dropFirst())
        _ = stopped.stop(at: now)
        #expect(!stopped.isBusy && stopped[1]?.state == .stopped)
        stopped = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(stopped))
        let interrupted = stopped.resume(at: now)
        #expect(interrupted.isEmpty && stopped.startable.isEmpty)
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
            held.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
            stopped.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        }
        #expect(lead.updates.map(\.text) == ["Complete"])
        #expect(held[1]?.state == .needsYou && held[1]?.detail == "Wait for approval" && held.updates.isEmpty)
        #expect(Array(stopped.work.dropFirst()) == settled && !stopped.isBusy)
        #expect(stopped.updates.isEmpty && stopped[1]?.state == .stopped)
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
