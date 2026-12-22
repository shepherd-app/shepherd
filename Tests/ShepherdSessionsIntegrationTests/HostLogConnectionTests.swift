import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A short-lived extension connection writes nothing to the host log: the log rotates at 256 KiB, and
/// while several pi processes republished every five seconds it held minutes of history. The sentinel
/// warning after it proves the log was being written and the disconnect had been processed (one queue,
/// in order) by the time the log is read. Process-wide log state, so this is an exit test.
@Suite("Host log connections")
struct HostLogConnectionTests {
    @Test func aShortLivedConnectionLeavesNoLogLines() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.check() }
        }
    }

    /// The name in a `hello` is the client's to choose, up to a whole frame.
    @Test func aRejectedClientsNameIsBoundedInTheLog() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.checkRejectedName() }
        }
    }

    private static func checkRejectedName() async throws {
        let dir = try makeScratchDirectory("hostlog")
        defer { try? FileManager.default.removeItem(at: dir) }
        ShepherdLog.persistHostLog(in: dir)
        let log = dir.appendingPathComponent("host.log")
        let r = try RemoteHost()
        defer { r.stop() }
        let client = try await r.raw(authenticated: false)
        let name = String(repeating: "n", count: 5000) + "\nforged line"
        try client.send(.hello(id: 1, token: "wrong", clientName: name, protocolVersion: RemoteProtocol.version))
        #expect(try await client.disconnected())

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let rejection = try #require(lines.first { $0.contains("rejected: no token of its own") })
        #expect(rejection.contains(String(repeating: "n", count: 100) + "'"), "\(rejection)")
        #expect(!lines.contains { $0.contains("forged line") })
    }

    private static func check() async throws {
        let dir = try makeScratchDirectory("hostlog")
        defer { try? FileManager.default.removeItem(at: dir) }
        ShepherdLog.persistHostLog(in: dir)
        let log = dir.appendingPathComponent("host.log")
        let host = try ScratchServer(dir: dir.appendingPathComponent("srv", isDirectory: true))
        defer { host.server.stop() }

        // A one-shot publisher: connect, close, nothing said.
        let visitor = try ExtensionClient(path: host.socketPath)
        visitor.closeConnection()

        // The sentinel: a status report for an agent that does not exist is warned about, on the same queue.
        let reporter = try ExtensionClient(path: host.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: AgentID(), status: .working))

        try await eventually("the sentinel warning to reach the log") {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("setAgentStatus for unknown agent")
        }
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        #expect(!lines.contains { $0.contains("status extension connected") }, "\(lines)")
        #expect(!lines.contains { $0.contains("status extension disconnected") }, "\(lines)")
    }
}
