import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing

/// A Goal loop's step placed on another Mac (`fleet.dispatch.loop.v1`): the step rides the create and both Macs' records, its report
/// rides the result back, and each decodes as none from a build that sends neither.
struct FleetDispatchWireTests {
    @Test func absenceConfirmationIsDistinctFromUnknownDispatch() throws {
        let reply = RemoteReply.error(id: 4, code: FleetDispatchProtocol.Code.cancelAbsent, message: "No dispatch to cancel.")
        let decoded = try NDJSON.decode(RemoteReply.self, from: NDJSON.encode(reply).dropLast())
        #expect(decoded == reply)
        #expect(FleetDispatchProtocol.Code.cancelAbsent != FleetDispatchProtocol.Code.unknownDispatch)
    }

    @Test func scopedWorkerTurnRoundTripsSeparatelyFromMessage() throws {
        let turn = FleetWorkerTurn(operation: UUID(), previous: UUID(), revision: 12,
                                   parent: AgentID(), work: 4, thread: AgentID(), text: "Check again")
        let request = RemoteRequest.fleetDispatchControl(id: 1, dispatchID: UUID(), control: .workerTurn(turn))
        #expect(try NDJSON.decode(RemoteRequest.self, from: NDJSON.encode(request).dropLast()) == request)
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetWorkerTurnCapability))
        #expect(RemoteProtocol.fleetLinkClientCapabilities.contains(RemoteProtocol.fleetWorkerTurnCapability))
        let legacy = Data(#"{"send":{"work":4,"text":"Check again"}}"#.utf8)
        #expect(try JSONDecoder().decode(OrchestratorCall.self, from: legacy) == .send(work: 4, text: "Check again"))
    }

    @Test func workerHostAndIdentityRoundTrip() throws {
        let request = OrchestratorCall.dispatch(work: [.init(title: "Ship", brief: "Check", host: "Studio")])
        #expect(try JSONDecoder().decode(OrchestratorCall.self, from: JSONEncoder().encode(request)) == request)
        let old = Data(#"{"dispatch":{"work":[{"title":"Ship","brief":"Check"}]}}"#.utf8)
        #expect(try JSONDecoder().decode(OrchestratorCall.self, from: old) == .dispatch(work: [.init(title: "Ship", brief: "Check")]))
        var create = FleetDispatchCreate(dispatchID: UUID(), task: "Check", title: "Ship", repoKey: "repo",
                                         from: .init(hostID: Self.mac, hostName: "Mac", agentTitle: "Lead"))
        create.orchestratorWork = 7
        #expect(try JSONDecoder().decode(FleetDispatchCreate.self, from: JSONEncoder().encode(create)) == create)
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetDispatchOrchestratorCapability))
        let v2 = RemoteProtocol.fleetDispatchOrchestratorV2Capability
        #expect(v2 == "fleet.dispatch.orchestrator.v2")
        #expect(RemoteProtocol.fleetDispatchOrchestratorCapability == "fleet.dispatch.orchestrator.v1")
        #expect(RemoteProtocol.fleetLinkClientCapabilities.contains(v2))
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(v2))
        var record = FleetDispatchRecord(parentHostID: Self.mac, parentHostName: "Mac", title: "Ship", task: "Check", repoKey: "repo", createdAt: 0)
        record.orchestratorWork = 7
        let legacy = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(FleetDispatchRecord.self, from: legacy) == record)
        record.workerRevision = 3
        record.workerReceiptHash = FleetHash(of: legacy)
        #expect(try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(record)) == record)
    }

    @Test func onlyRevisionedSettledWorkersHaveACloseControl() throws {
        var record = FleetDispatchRecord(parentAgentID: AgentID(), parentHostID: Self.mac, parentHostName: "lead",
            targetHostID: UUID(), state: .done, title: "Read", task: "Run", repoKey: "repo", commitSHA: "pin",
            branch: "fleet/read", resultText: "Ready", createdAt: 0)
        record.orchestratorWork = 3
        record.remoteAgentID = AgentID()
        record.workerStarted = true
        record.workerRevision = 5
        #expect(FleetWorkerClose(record) == nil)
        record.workerResultRevision = 4
        #expect(FleetWorkerClose(record) == nil, "missing branch facts must refuse close key")
        record.resultBranchFacts = .init(branch: "fleet/other")
        #expect(FleetWorkerClose(record) == nil, "mismatched branch facts must refuse close key")
        record.resultBranchFacts = .init(branch: "fleet/read")
        let key = try #require(FleetWorkerClose(record))
        for command in [FleetDispatchControl.closeWorker(key), .authorizeWorkerClose(key)] {
            #expect(try JSONDecoder().decode(FleetDispatchControl.self, from: JSONEncoder().encode(command)) == command)
        }
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetWorkerCloseCapability))
        var bad = record
        bad.failure = "turn_failed"
        #expect(FleetWorkerClose(bad) == nil)
        bad = record
        bad.orchestratorWork = 0
        #expect(FleetWorkerClose(bad) == nil)
        bad = record
        bad.repoKey = ""
        #expect(FleetWorkerClose(bad) == nil)
        record.state = .delivering
        #expect(FleetWorkerClose(record) == nil)
    }

    static let mac = UUID(uuidString: "9b2f6c1e-4a7d-4e0b-8c3a-2d5f7a9b1c0e")!
    static let step = FleetLoopStep(automationID: AutomationID(rawValue: "loop-1"), cycleID: UUID(uuidString: "1f0c9a52-6b3e-4d1a-9e8f-2c7b5a4d3e10")!,
                                    step: .solutions, suggestionID: "s1", agentID: AgentID(rawValue: "step-agent"))
    static let report = LoopStepReport(options: [LoopOption(id: "a", suggestionID: "s1", letter: "A", title: "Cache per region", recommended: true),
                                                 LoopOption(id: "b", suggestionID: "s1", letter: "B", title: "Precompute at deploy")],
                                       notes: ["The tax service p95 is 240 ms on its own."])

    @Test func aLoopStepAndItsReportRoundTripAndDecodeAsNoneFromAnOlderBuild() throws {
        let sender = FleetDispatchSender(hostID: Self.mac, hostName: "MacBook Pro", agentTitle: "Checkout latency")
        let create = FleetDispatchCreate(dispatchID: UUID(), kind: .loopStep, task: "Solve it", title: "Checkout latency · Solutions · Cycle 3",
                                         repoKey: "github.com/acme/web", from: sender, loopStep: Self.step)
        #expect(try JSONDecoder().decode(FleetDispatchCreate.self, from: JSONEncoder().encode(create)) == create)
        var older = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(create)) as? [String: Any])
        older["loopStep"] = nil
        #expect(try JSONDecoder().decode(FleetDispatchCreate.self, from: JSONSerialization.data(withJSONObject: older)).loopStep == nil)

        var record = FleetDispatchRecord(kind: .loopStep, parentHostID: Self.mac, parentHostName: "MacBook Pro", title: "t", task: "t",
                                         repoKey: "k", createdAt: 1)
        record.loopStep = Self.step
        record.loopReport = Self.report
        #expect(try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(record)) == record)
        var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        stored["loopStep"] = nil
        stored["loopReport"] = nil
        let plain = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONSerialization.data(withJSONObject: stored))
        #expect(plain.loopStep == nil && plain.loopReport == nil)

        let result = RemoteRequest.fleetDispatchResult(id: 7, dispatchID: record.id, text: "Two options.", branchFacts: nil, loopReport: Self.report)
        #expect(try NDJSON.decode(RemoteRequest.self, from: NDJSON.encode(result).dropLast()) == result)
        // Any other dispatch's result is what it was: no report on the wire.
        let other = RemoteRequest.fleetDispatchResult(id: 8, dispatchID: record.id, text: "Fixed.", branchFacts: nil)
        #expect(!String(decoding: try NDJSON.encode(other), as: UTF8.self).contains("loopReport"))
    }

    /// A Mac on an older Shepherd isn't chosen for a loop's step, and one named is refused with why.
    @Test func aMacThatDoesntRunLoopStepsIsntReadyForOne() {
        let older = FleetPlacement.Mac(hostID: Self.mac, name: "Mac mini", isLocal: false, connected: true, hasRepo: true, lacks: [.loopSteps])
        #expect(older.problems(needsXcode: false) == ["a Shepherd that runs loop steps"])
        #expect(FleetPlacement.place(host: "Mac mini", macs: [older]) == .refuse(code: FleetDispatchCode.hostNotReady, detail: "a Shepherd that runs loop steps"))
    }
}
