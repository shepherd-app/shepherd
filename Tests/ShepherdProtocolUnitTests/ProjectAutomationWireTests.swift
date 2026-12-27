import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol

@Suite("Project automation compatibility")
struct ProjectAutomationWireTests {
    @Test func anOldAutomationDecodesUnscopedAndNewAssociationRoundTrips() throws {
        let automation = Automation(name: "Watch", prompt: "Inspect", cwd: "/tmp")
        let encoded = try JSONEncoder().encode(automation)
        #expect(String(decoding: encoded, as: UTF8.self).contains("projectID") == false)
        #expect(try JSONDecoder().decode(Automation.self, from: encoded).projectID == nil)
        var scoped = automation
        scoped.projectID = ProjectID()
        #expect(try JSONDecoder().decode(Automation.self, from: JSONEncoder().encode(scoped)) == scoped)
    }

    static let startupReplies: [RemoteReply] = {
        let id = Wire.projectKey.operationID
        let startup = AutomationStartup(phase: .admissionFailed, delivery: .notSent, recovery: .enableHarness, engine: .codex)
        let run = AutomationRun(id: id, startedAt: 1, result: .failed, startup: startup)
        let step = LoopStepRecord(step: .suggest, state: .failed, startedAt: 1, startup: startup)
        let cycle = LoopCycle(id: id, number: 1, startedAt: 1, steps: [step])
        return [RemoteAutomationResult.runs([run]), .cycles([cycle]), .cycle(cycle)].map {
            .automationResult(id: 7, result: $0)
        }
    }()

    @Test func startupEvidenceSurvivesRunAndCycleReplies() throws {
        for reply in Self.startupReplies {
            #expect(try Wire.roundTrip(reply) == reply)
        }
        let oldRun = Data(#"{"id":"00000000-0000-4000-8000-000000000001","startedAt":0,"result":"running"}"#.utf8)
        let oldStep = Data(#"{"step":"suggest","startedAt":0,"state":"running"}"#.utf8)
        var legacy = try JSONDecoder().decode(AutomationRun.self, from: oldRun)
        #expect(legacy.startup == nil && legacy.deliveryID == nil)
        legacy.deliveryID = UUID()
        legacy.startup = AutomationStartup(phase: .pending)
        #expect(try Wire.roundTrip(legacy) == legacy)
        #expect(try JSONDecoder().decode(LoopStepRecord.self, from: oldStep).startup == nil)
        let future = Data(#"{"phase":"future","delivery":"future","recovery":"future"}"#.utf8)
        let decoded = try JSONDecoder().decode(AutomationStartup.self, from: future)
        #expect(decoded.phase == .unknown && decoded.delivery == .uncertain && decoded.recovery == .unknown)
    }

    private static let actions: [ProjectAutomationAction] = [
        .create(draft: .init(name: "Watch", prompt: "Inspect", cwd: "/tmp", enabled: true)),
        .update(draft: .init(name: "Edit", prompt: "Inspect again", cwd: "/tmp", enabled: false)),
        .setEnabled(false), .link, .delete,
    ]
    static let wireRequests = actions.map {
        RemoteRequest.logicalProjects(id: 4, request: .automation(projectID: LogicalProjectsSamples.id,
            expectedRevision: 7, automationID: AutomationID(rawValue: "00000000-0000-4000-8000-000000000007"), action: $0))
    }

    @Test(arguments: wireRequests)
    func everyScopedActionRoundTripsWithItsFence(_ wire: RemoteRequest) throws {
        #expect(try Wire.roundTrip(wire) == wire)
        guard case .logicalProjects(_, let request) = wire else {
            Issue.record("Expected a logicalProjects request")
            return
        }
        #expect(request.requiresProjectAutomations)
        #expect(request.projectID == LogicalProjectsSamples.id && request.expectedRevision == 7)
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.logicalProjectAutomationsCapability))
        #expect(!LogicalProjectsRequest.list.requiresProjectAutomations)
    }
}
