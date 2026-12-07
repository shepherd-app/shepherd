import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// What a server must let go of when its run ends or an agent goes: each test names the fix it guards.
@Suite("Server lifecycle regressions", .integrationTimeLimit)
struct ServerLifecycleRegressionTests {
    /// #1054: `stopOnQueue` kept `drainingForUpdate`, so a server stopped and started again in the same process answered
    /// every status connection "draining" and parked its agents for an update nobody was installing.
    @Test func aServerRestartedInTheSameProcessIsNotStillDraining() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space("acme-web")
        let state = Fixture.workspace([Fixture.agent(in: space, name: "Fix the checkout", status: .working)], space: space)
        try await h.seed(state)
        let agentID = state.agents[0].id
        let drain = await HostDrain(server: h.server, poll: .seconds(60)) {}
        await drain.begin("bundle version 1 is now 2")
        let before = try ExtensionClient(path: h.socketPath)
        try before.send(.setAgentStatus(agentID: agentID, status: .working))
        #expect(try before.readReply() == .drainingForUpdate, "the first run drains")
        before.closeConnection()

        h.server.stop()
        try h.server.start()
        let after = try ExtensionClient(path: h.socketPath)
        defer { after.closeConnection() }
        try after.send(.setAgentStatus(agentID: agentID, status: .working))
        try after.send(.parkForUpdate(id: 1, agentID: agentID, piSessionID: "s1"))
        #expect(try after.readReply() == .ok(id: 1), "the next run neither says it drains nor holds the park")
    }

    /// 6496847a4: deleting an agent kept its Changes turn records and capture queue in memory until the next launch.
    @Test func aDeletedAgentsTurnRecordsAndCaptureQueueAreForgotten() async throws {
        let t = try await ChangesTurnTests.agentTurn()
        defer { t.host.stop() }
        #expect(!t.turns().isEmpty && t.changes.captureQueueCount > 0)
        try await t.host.server.deleteAgent(t.agent)
        try await eventually("the deleted agent's turns to go") { t.turns().isEmpty && t.changes.turnStore.all(t.agent).isEmpty }
        try await eventually("its capture queue to go") { t.changes.captureQueueCount == 0 }
    }
}
