import Foundation
import Testing
import ShepherdCore
import ShepherdTestSupport

@Suite("Session retention", .integrationTimeLimit)
struct SessionRetentionTests {
    /// Regression: a deleted agent's dead pi session stayed in the server's session table for
    /// the host's life (nothing called `retireSession`), retaining its whole thread history.
    /// Cycles of create/delete must leave no sessions behind.
    @Test func deletingAgentsRetiresTheirDeadSessions() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        for cycle in 0..<3 {
            let pi = try await PiAgent.launch(on: h)
            _ = try await pi.snapshot("cycle \(cycle)'s pi to serve") { !$0.piSessionID.isEmpty }
            try await h.server.deleteAgent(pi.agent.id)
            try await eventually("cycle \(cycle)'s pi to stop") {
                await h.server.sessionInfo(sessionID: pi.sessionID).map { !$0.isAlive } ?? true
            }
        }
        // One more commit sweeps dead sessions nobody binds any more (the delete's own commit
        // precedes its kill, while the pi is still alive).
        try await h.server.addSpace(Space(name: "sweep", path: h.dir.path))
        try await eventually("every dead session to be retired") { await h.server.listSessions().isEmpty }
    }
}
