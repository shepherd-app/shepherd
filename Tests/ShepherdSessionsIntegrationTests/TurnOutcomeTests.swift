import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// The `done` that ends a turn says whether pi's turn failed, so the app never announces a
/// failed turn as finished. The status extension's report can reach the server before pi's own
/// settle on stdout, so the server waits for the settle to know.
@Suite("Turn outcome", .integrationTimeLimit)
struct TurnOutcomeTests {
    private struct Watched {
        let pi: PiAgent
        let callbacks: Callbacks
        let status: ExtensionClient

        var id: AgentID { pi.agent.id }
        var current: AgentStatus? { pi.server.state.agents.first { $0.id == id }?.status }
        func reports() -> [AgentStatus] { callbacks.statuses.current.filter { $0.0 == id }.map(\.1) }
        func dones() -> [TurnFailure?] { callbacks.dones.current.filter { $0.0 == id }.map(\.1) }

        func report(_ status: AgentStatus) throws {
            try self.status.send(.setAgentStatus(agentID: id, status: status))
        }
    }

    private func launch(_ h: ScratchServer) async throws -> Watched {
        let callbacks = Callbacks(h.server)
        let pi = try await PiAgent.launch(on: h)
        let agent = Watched(pi: pi, callbacks: callbacks, status: try ExtensionClient(path: h.socketPath))
        _ = try await pi.ready()
        try agent.report(.working)
        try await eventually("working") { agent.current == .working }
        return agent
    }

    @Test func aTurnThatFailsIsReportedDoneWithItsError() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let pi = agent.pi
        _ = try await pi.send("provider-error", from: try await pi.snapshot())
        _ = try await pi.snapshot("the failing turn to start") { $0.running }

        // The extension reports done before pi's settle reaches the server.
        let seen = agent.reports().count
        try agent.report(.done)
        // Behind it on the same connection: once this one is reported, the one above was read.
        try agent.report(.working)
        try await eventually("the reports to be read") { agent.reports().count > seen }
        #expect(Array(agent.reports()[seen...]) == [.working], "done waits for pi to settle")
        #expect(agent.dones().isEmpty)

        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("fail-turn").path, contents: nil)
        try await eventually("the held done once pi settles") { !agent.dones().isEmpty }
        #expect(agent.dones() == [TurnFailure(message: "529 overloaded")])
        #expect(agent.current == .done)
    }

    @Test func quotaEvidenceIsBoundToEachDoneAndDoesNotRetainDeletedText() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let completions = Locked<[(AgentID, OrchestratorTurnCompletion)]>([])
        h.server.onOrchestratorTurnCompleted = { id, completion in
            completions.withValue { $0.append((id, completion)) }
        }

        for expectedCount in 1...2 {
            if expectedCount > 1 {
                try agent.report(.working)
                try await eventually("the next quota turn to start") { agent.current == .working }
            }
            let before = try await agent.pi.snapshot()
            _ = try await agent.pi.send("quota-text", from: before)
            _ = try await agent.pi.snapshot("quota turn \(expectedCount) to settle") {
                !$0.running && $0.messages.count > before.messages.count
            }
            let settledText = try await agent.pi.thread { $0.settledAssistantText }
            #expect(settledText?.contains("Individual quota reached.") == true)
            #expect(settledText.map { ProviderLimit.isQuotaExhaustion($0) } == true)
            let settledSequence = try await agent.pi.thread { $0.turnSequence }
            try agent.report(.done)
            try await eventually("quota completion \(expectedCount) to be captured") {
                completions.current.count == expectedCount
            }
            #expect(completions.current.last?.1.turnSequence == settledSequence)
        }

        let captured = completions.current.map(\.1)
        #expect(captured.count == 2)
        #expect(captured.allSatisfy { $0.quotaExhaustion && $0.failure == nil })
        #expect(captured.allSatisfy { $0.assistantText == nil }, "quota wording is reduced to its classification")
        #expect(captured[0].turnSequence != captured[1].turnSequence)
        #expect(!String(reflecting: completions.current).contains("Individual quota reached"))

        try await h.server.deleteAgent(agent.id)
        #expect(h.server.state.agents.first { $0.id == agent.id } == nil)
        let persisted = try Data(contentsOf: h.dir.appendingPathComponent("state.json"))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("Individual quota reached"))
        #expect(completions.current.map(\.1).map(\.quotaExhaustion) == [true, true])
    }

    /// The failure outlives the relaunch along with its done, and is how the thread still says it
    /// failed. The next good turn clears it.
    @Test func aFailedTurnIsRememberedAcrossARelaunchUntilATurnEndsWell() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let pi = agent.pi
        _ = try await pi.send("provider-error", from: try await pi.snapshot())
        _ = try await pi.snapshot("the failing turn to start") { $0.running }
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("fail-turn").path, contents: nil)
        try agent.report(.done)
        try await eventually("the failure to be recorded") { h.server.state.agents.first { $0.id == agent.id }?.lastFailure == "529 overloaded" }
        try await eventually("the failure to reach state.json") {
            let data = try Data(contentsOf: h.dir.appendingPathComponent("state.json"))
            return try JSONDecoder().decode(ShepherdState.self, from: data).agents.first { $0.id == agent.id }?.lastFailure == "529 overloaded"
        }
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = restarted.server.state.agents.first { $0.id == agent.id }
        #expect(restored?.status == .done && restored?.lastFailure == "529 overloaded")

        let status = try ExtensionClient(path: restarted.socketPath)
        defer { status.closeConnection() }
        try status.send(.setAgentStatus(agentID: agent.id, status: .working))
        try await eventually("a new turn to clear it") { restarted.server.state.agents.first { $0.id == agent.id }?.lastFailure == nil }
    }

    @Test func aTurnThatFinishesIsReportedDoneWithoutAFailure() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let agentID = agent.id
        let completions = Locked<[OrchestratorTurnCompletion]>([])
        h.server.onOrchestratorTurnCompleted = { id, completion in
            if id == agentID { completions.withValue { $0.append(completion) } }
        }
        let pi = agent.pi
        let before = try await pi.snapshot()
        _ = try await pi.send("stream", from: before)
        _ = try await pi.snapshot("the turn to settle") { !$0.running && $0.messages.count > before.messages.count }

        try agent.report(.done)
        try await eventually("done") { !agent.dones().isEmpty }
        #expect(agent.dones() == [nil])
        let expected = " " + (0..<40).map { "word\($0)" }.joined(separator: " ")
        #expect(completions.current.last?.assistantText == expected)
    }

    /// pi ends a run the user stopped with an error reply; that turn was stopped, not failed.
    @Test func aStoppedTurnIsNotAFailure() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let pi = agent.pi
        _ = try await pi.send("tools:1 build", from: try await pi.snapshot())
        let running = try await pi.snapshot("the tool call to run") { s in
            s.running && s.provisional.contains { $0.toolCallID != nil && $0.status == "running" }
        }
        _ = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        _ = try await pi.snapshot("the run to end in its reply to the stop") { s in
            !s.running && s.messages.last { $0.role == "assistant" }?.status == "aborted"
        }

        try agent.report(.done)
        try await eventually("done") { !agent.dones().isEmpty }
        #expect(agent.dones() == [nil])
    }

    /// The thread says the same: the call the Stop interrupted and pi's error reply to it read as
    /// stopped (`aborted`), live and once they are history, and the reply carries no error text.
    @Test func aStoppedTurnReadsAsStoppedInTheThread() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let pi = agent.pi
        _ = try await pi.send("tools:1 build", from: try await pi.snapshot())
        let running = try await pi.snapshot("the tool call to run") { s in
            s.running && s.provisional.contains { $0.toolCallID != nil && $0.status == "running" }
        }
        let callID = try #require(running.provisional.first { $0.toolCallID != nil }?.toolCallID)
        let abort = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        #expect(abort.failureCode == nil, "The stopped turn must accept its abort")
        let settled: NativeThreadSnapshot
        do {
            settled = try await pi.snapshot("the stopped run to settle into history") { s in
                !s.running && s.provisional.isEmpty && s.messages.contains { $0.toolCallID == callID }
            }
        } catch {
            let state = try await pi.thread { thread in
                (thread.running, thread.paused, thread.stopRequested, thread.inputOutcomeUnknown,
                 thread.isServable, thread.session.isAlive, thread.dispatches.count, thread.live.count, thread.history.count)
            }
            Issue.record("Stopped turn after abort: result=\(abort), state=\(state)")
            throw error
        }
        let call = try #require(settled.messages.first { $0.toolCallID == callID })
        #expect(call.status == "aborted" && call.isError == true)
        let reply = try #require(settled.messages.last { $0.role == "assistant" })
        #expect(reply.status == "aborted")
        #expect(reply.blocks.allSatisfy { !$0.text.contains("aborted") })
        #expect(!settled.messages.contains { $0.status == "error" })
    }

    /// A provider error in a turn nobody stopped is still an error.
    @Test func anUnstoppedFailureStaysAnError() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let agent = try await launch(h)
        defer { agent.status.closeConnection() }
        let pi = agent.pi
        _ = try await pi.send("provider-error", from: try await pi.snapshot())
        _ = try await pi.snapshot("the failing turn to start") { $0.running }
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("fail-turn").path, contents: nil)
        let settled = try await pi.snapshot("the failed turn to settle") { s in
            !s.running && s.messages.last { $0.role == "assistant" }?.status == "error"
        }
        #expect(settled.messages.last { $0.role == "assistant" }?.blocks.map(\.text) == ["529 overloaded"])
    }
}
