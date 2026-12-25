import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A Claude Code turn cut off by a restart or crash continues by itself (with a note in the thread),
/// while open questions, user-stopped turns, and crash loops do not.
@Suite("A Claude turn cut off by a restart or crash", .integrationTimeLimit)
struct CutOffTurnTests {
    private static let claude = ["SHEPHERD_HARNESS_ENGINE": "claude"]

    @Test func openQuestionCutOffByRestartWaitsForUser() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, env: Self.claude, engine: .claude)
        #expect(try await pi.send("ask", from: try await pi.ready()).failureCode == nil)
        _ = try await pi.snapshot("the question to open") { !$0.dialogs.isEmpty }
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let said = try await restored.snapshot("the thread to say the question was cut off") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text == RPCThreadState.questionCutOff }
        }
        #expect(!said.running && said.dialogs.isEmpty)
        #expect(restored.stdin("resume_session").isEmpty && restored.stdin("get_restart_recovery").isEmpty)
    }

    @Test func turnCutOffByRestartContinuesWithNote() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, env: Self.claude, engine: .claude)
        #expect(try await pi.send("slow", from: try await pi.ready()).failureCode == nil)
        _ = try await pi.snapshot("the turn to run") { $0.running && !$0.provisional.isEmpty }
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        _ = try await restored.waitForStdin("resume_session")
        let noted = try await restored.snapshot("the thread to note continuation") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text == RPCThreadState.turnContinuing }
        }
        #expect((noted.messages + noted.provisional).contains { $0.blocks.first?.text == RPCThreadState.turnContinuing })
    }

    @Test func turnStoppedByUserDoesNotContinueAfterRestart() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, env: Self.claude, engine: .claude)
        let ready = try await pi.ready()
        #expect(try await pi.send("stall", from: ready).failureCode == nil)
        let running = try await pi.snapshot("the turn to run") { $0.running }
        _ = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        _ = try await pi.snapshot("the turn to stop") { !$0.running }
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let settled = try await restored.ready()
        #expect(!settled.running)
        #expect(restored.stdin("resume_session").isEmpty)
        #expect(!(settled.messages + settled.provisional).contains { $0.blocks.first?.text == RPCThreadState.turnContinuing })
    }

    @Test func repeatedCrashRestartsStopAfterAttemptLimit() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, env: Self.claude, engine: .claude)
        #expect(try await pi.send("stall", from: try await pi.ready()).failureCode == nil)
        _ = try await pi.snapshot("the turn to run") { $0.running }
        h.stop(keepFiles: true)

        // Pre-seed checkpoint at attemptLimit so the next restart exceeds the cap and stops looping.
        let store = AgentRecoveryStore(directory: h.dir.appendingPathComponent("agent-recovery", isDirectory: true))
        var checkpoint = try #require(try store.checkpoint(for: pi.agent.id))
        checkpoint.attempts = AgentRecoveryStore.attemptLimit
        try store.save(checkpoint, for: pi.agent.id, force: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let paused = try await restored.snapshot("recovery to stop after repeated interruptions") { s in
            (s.messages + s.provisional).contains { ($0.blocks.first?.text ?? "").contains("Automatic recovery stopped") }
        }
        #expect(!paused.running)
        #expect(restored.stdin("resume_session").isEmpty)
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
