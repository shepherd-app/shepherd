import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct MatchesWorkerIdentityTests {
    func engine() -> (FleetDispatch, UUID) {
        let host = UUID()
        let pressure = FleetPressure(queue: DispatchQueue(label: "test"), clock: Date.init)
        let engine = FleetDispatch(queue: DispatchQueue(label: "test"),
            directory: URL(fileURLWithPath: "/nonexistent-fleet-test"), hostID: host, pressure: pressure)
        return (engine, host)
    }

    func records(host: UUID, model: String?, thinking: String?) -> (FleetDispatchRecord, FleetDispatchRecord) {
        let id = UUID()
        var ours = FleetDispatchRecord(id: id, parentAgentID: AgentID(), parentHostID: host, parentHostName: "sender",
            targetHostID: UUID(), state: .running, title: "W", task: "t", repoKey: "github.com/acme/web", commitSHA: "abc",
            branch: "fleet/w", model: model, thinking: thinking, remoteAgentID: AgentID(), createdAt: 0)
        ours.orchestratorWork = 1
        ours.workerRevision = 3
        ours.workerStarted = true
        var theirs = ours
        theirs.workerRevision = 4
        return (theirs, ours)
    }

    @Test func workerPushesRequireLaunchIdentityOnBothSides() {
        let (engine, host) = engine()
        let (_, valid) = records(host: host, model: "m", thinking: "off")
        var advanced = valid
        advanced.workerRevision = 4
        #expect(engine.matchesWorker(advanced, valid))
        // Absent or empty identity never matches, even when both sides agree.
        for (model, thinking) in [(nil, nil), ("", "off"), ("m", nil), ("m", "")] as [(String?, String?)] {
            let (theirs, ours) = records(host: host, model: model, thinking: thinking)
            #expect(!engine.matchesWorker(theirs, ours))
            // A valid ledger never accepts an identity-stripped push.
            #expect(!engine.matchesWorker(theirs, valid))
        }
    }
}
