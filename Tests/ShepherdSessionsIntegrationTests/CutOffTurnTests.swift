import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A Claude Code turn or question a restart cuts off can't be continued, so the thread says so and waits.
@Suite("A Claude turn cut off by a restart", .integrationTimeLimit)
struct CutOffTurnTests {
    private static let claude = ["SHEPHERD_HARNESS_ENGINE": "claude"]

    @Test(arguments: [("stall", RPCThreadState.turnCutOff), ("ask", RPCThreadState.questionCutOff)])
    func theThreadSaysWhatWasCutOff(message: String, notice: String) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, env: Self.claude, engine: .claude)
        #expect(try await pi.send(message, from: try await pi.ready()).failureCode == nil)
        _ = try await pi.snapshot("the turn to wait") { message == "ask" ? !$0.dialogs.isEmpty : $0.running }
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let said = try await restored.snapshot("the thread to say it was cut off") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text == notice }
        }
        #expect(!said.running && said.dialogs.isEmpty)
        #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty && restored.stdin("get_restart_recovery").isEmpty)

        // The next message goes straight through, and the line stays.
        #expect(try await restored.send("go on", from: said).failureCode == nil)
        #expect(try await restored.waitForStdin("prompt")["message"] as? String == "go on")
        let after = try await restored.snapshot { !$0.running && ($0.messages + $0.provisional).contains { $0.role == "user" && $0.blocks.first?.text == "go on" } }
        #expect((after.messages + after.provisional).filter { $0.blocks.first?.text == notice }.count == 1)
    }

    private func resume(_ original: PiAgent, on host: ScratchServer) async throws -> PiAgent {
        let log = host.dir.appendingPathComponent("resumed.log")
        let session = try await host.server.createSession(params: CreateSessionParams(
            cwd: host.dir.path, command: StubPi.command,
            env: Self.claude.merging(["STUB_PI_LOG": log.path, "SHEPHERD_AGENT_ID": original.agent.id.rawValue]) { $1 }, runtime: .rpc),
            resuming: "stub-session")
        var tab = try #require(host.server.state.tabs.first { $0.id == original.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(try #require(original.agent.paneID)) { $0.sessionID = session.id }
        try await host.server.updateTab(tab)
        return PiAgent(host: host, agent: original.agent, sessionID: session.id, log: log)
    }
}
