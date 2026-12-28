import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing

/// A Goal loop's step placed on another Mac (`fleet.dispatch.loop.v1`): the step rides the create and both Macs' records, its report
/// rides the result back, and each decodes as none from a build that sends neither.
struct FleetDispatchWireTests {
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
