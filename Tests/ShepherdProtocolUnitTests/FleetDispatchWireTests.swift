import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing

/// A Goal loop's step placed on another Mac (`fleet.dispatch.loop.v1`): the step rides the create and both Macs' records, its report
/// rides the result back, and each decodes as none from a build that sends neither.
struct FleetDispatchWireTests {
    @Test func onlyCatalogRepliesAndOpaqueLaunchPinsCrossTheLink() throws {
        let query = WorkerRequest(lead: AgentID(), work: 1, dispatchID: UUID(), worker: AgentID())
        let address = WorkerConsultation.Address(work: 1, questionID: UUID(), attempt: UUID())
        func matches(_ prompt: WorkerConsultation.Prompt) -> Bool {
            WorkerView(dispatchID: query.dispatchID, question: .init(address: address, untrusted: prompt)).matches(query)
        }
        let valid = WorkerConsultation.Routine.order.prompt
        #expect(matches(valid))
        let secret = "accessToken=synthetic"
        #expect(!matches(.init(question: secret, details: nil, options: valid.options, pictures: [])))
        #expect(!matches(.init(question: valid.question, details: secret, options: valid.options, pictures: [])))
        #expect(!matches(.init(question: valid.question, details: nil, options: [secret], pictures: [])))
        #expect(!matches(.init(question: valid.question, details: nil, options: valid.options, pictures: [secret])))
        #expect(!WorkerRequest(lead: .init(rawValue: secret), work: 1, dispatchID: UUID(), worker: AgentID()).fits)
        var pin = FleetDispatchRecord(parentHostID: UUID(), parentHostName: secret, title: secret, task: secret,
                                      repoKey: secret, commitSHA: secret, model: secret, thinking: secret, createdAt: 0)
        pin.workerRevision = 1
        let call = try #require(FleetWorkerCall(query, record: pin))
        let encoded = String(decoding: try JSONEncoder().encode(call), as: UTF8.self)
        #expect(!encoded.contains("synthetic"))
    }

    @Test func assignmentFactsAreMemberOnlyAndBoundToOneIntent() throws {
        let query = WorkerRequest(lead: AgentID(), work: 2, dispatchID: UUID(), worker: AgentID())
        var pin = FleetDispatchRecord(parentHostID: UUID(), parentHostName: "Mac", title: "clientSecret=synthetic",
                                      task: "", repoKey: "repo", commitSHA: "abc", model: "stub/model-a", thinking: "off", createdAt: 0)
        pin.workerRevision = 7
        let call = try #require(FleetWorkerCall(query, record: pin))
        let address = WorkerConsultation.Address(work: 2, questionID: UUID(), attempt: UUID())
        let fact = FleetFactRequest(pin: call, address: address, intent: .review)
        let request = FleetDispatchControl.workerFact(fact)
        let data = try JSONEncoder().encode(request)
        #expect(!String(decoding: data, as: UTF8.self).contains("synthetic"))
        #expect(try JSONDecoder().decode(FleetDispatchControl.self, from: data) == request)
        let response = FleetFactRequest.Response(address: address, answer: .review(1))
        #expect(response.matches(fact))
        #expect(!response.matches(.init(pin: call, address: address, intent: .scope)))
        #expect(!response.matches(.init(pin: call, address: .init(work: 2, questionID: UUID(), attempt: address.attempt), intent: .review)))
        let none = FleetFactRequest.Response(address: address, answer: .noReview)
        #expect(none.matches(fact))
        #expect(!none.matches(.init(pin: call, address: address, intent: .scope)))
        #expect(try JSONDecoder().decode(FleetFactRequest.Response.self, from: JSONEncoder().encode(none)) == none)
        var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(fact)) as? [String: Any])
        old.removeValue(forKey: "acceptsNoReview")
        let legacy = try JSONDecoder().decode(FleetFactRequest.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(!none.matches(legacy))
        #expect(response.matches(legacy))
        let view = WorkerView(dispatchID: query.dispatchID, fact: response)
        #expect(!view.matches(query))
        #expect(try JSONDecoder().decode(WorkerView.self, from: JSONEncoder().encode(view)) == view)
        #expect(!FleetAccess.device.isOffered(RemoteProtocol.workerFactsCapability))
    }

    @Test func workerViewsRoundTrip() throws {
        let query = WorkerRequest(lead: AgentID(rawValue: "lead"), work: 1, dispatchID: UUID(), worker: AgentID(rawValue: "w"),
                                  action: .answer(address: .init(work: 1, questionID: UUID(), attempt: UUID()), option: 0))
        var pin = FleetDispatchRecord(parentHostID: UUID(), parentHostName: "lead", title: "W1", task: "", repoKey: "repo",
                                      commitSHA: "abc", model: "stub/model-a", thinking: "off", createdAt: 0)
        pin.workerRevision = 7
        let call = try #require(FleetWorkerCall(query, record: pin))
        let calls: [RemoteRequest] = [.orchestrators(id: 1, request: .worker(query)),
                                      .fleetDispatchControl(id: 2, dispatchID: query.dispatchID, control: .worker(call))]
        for call in calls {
            #expect(try JSONDecoder().decode(RemoteRequest.self, from: JSONEncoder().encode(call)) == call)
        }
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetWorkerCapability))
        #expect(!RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.workerViewCapability))
    }

    @Test func workerHostAndIdentityRoundTrip() throws {
        let request = OrchestratorCall.dispatch(work: [.init(title: "Ship", brief: "Check", host: "Studio")])
        #expect(try JSONDecoder().decode(OrchestratorCall.self, from: JSONEncoder().encode(request)) == request)
        let old = Data(#"{"dispatch":{"work":[{"title":"Ship","brief":"Check"}]}}"#.utf8)
        #expect(try JSONDecoder().decode(OrchestratorCall.self, from: old) == .dispatch(work: [.init(title: "Ship", brief: "Check")]))
        var create = FleetDispatchCreate(dispatchID: UUID(), task: "Check", title: "Ship", repoKey: "repo",
                                         from: .init(hostID: Self.mac, hostName: "Mac", agentTitle: "Lead"))
        create.orchestratorWork = 7
        var remote = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Mac", repoKey: "repo", commit: String(repeating: "a", count: 40))
        remote.agentID = AgentID()
        remote.branch = "fleet/source"
        remote.head = String(repeating: "b", count: 40)
        remote.revision = 4
        remote.result = "done"
        create.workerDependency = try #require(FleetWorkerDependency(work: 1, remote: remote))
        var record = FleetDispatchRecord(parentHostID: Self.mac, parentHostName: "Mac", title: "t", task: "t", repoKey: "repo", createdAt: 0)
        record.workerDependency = create.workerDependency
        #expect(try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(record)) == record)
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetWorkerAffinityCapability))
        #expect(try JSONDecoder().decode(FleetDispatchCreate.self, from: JSONEncoder().encode(create)) == create)
        #expect(RemoteProtocol.fleetMemberCapabilities.contains(RemoteProtocol.fleetDispatchOrchestratorCapability))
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

    /// What a Mac can start rides its readiness report: the harnesses it couldn't verify are named apart from the models it lists, an
    /// empty list (it checked: nothing starts) stays empty, and a report from an older build says neither.
    @Test func whatAMacCanStartRoundTripsAndAnOlderReportSaysNothingOfIt() throws {
        let report = FleetReadinessReport(model: "Mac mini", models: ["anthropic/claude-x", "kestrel:openai/gpt-y"], unverifiedHarnesses: ["codex"])
        #expect(try JSONDecoder().decode(FleetReadinessReport.self, from: JSONEncoder().encode(report)) == report)
        let none = FleetReadinessReport(models: [])
        #expect(try JSONDecoder().decode(FleetReadinessReport.self, from: JSONEncoder().encode(none)).models == [])
        var older = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        older["unverifiedHarnesses"] = nil
        older["models"] = nil
        let decoded = try JSONDecoder().decode(FleetReadinessReport.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(decoded.models == nil && decoded.unverifiedHarnesses == nil)
        // An older Mac reads the new report as the one it knows: the same models, the field it doesn't know left out.
        struct Older: Decodable { var model: String; var models: [String]? }
        #expect(try JSONDecoder().decode(Older.self, from: JSONEncoder().encode(report)).models == report.models)
    }
}
