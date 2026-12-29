import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Orchestrator worker model lookup", .mainActorExclusive)
@MainActor
struct OrchestratorModelsIntegrationTests {
    private struct Fixture: AgentHarness {
        let id: AgentEngine
        let name = "Fixture"
        let note = "Stub"
        let reads: Locked<[AgentEngine]>

        func models() -> ModelListing {
            reads.withValue { $0.append(id) }
            return ModelListing(models: ["google/neon-42"], defaultModel: nil,
                                thinkingLevels: ["google/neon-42": ["low", "high"]],
                                names: ["google/neon-42": "Gemini Neon"])
        }

        func runs(_ config: NewAgentConfig) -> Bool { config.sideChatOf == nil && config.coordinatorFor == nil }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            Issue.record("Discovery must never start a thread")
            throw OrchestratorRefusal("Unexpected launch")
        }
    }

    @Test func nativeToolQueriesOnlyTheRequestedHarnessAndReturnsAnAdmissibleID() async throws {
        let s = try await OrchestratorDeskTests.Setup(isolatedPi: true)
        defer { s.stop() }
        let server = s.h.server
        let reads = Locked([AgentEngine]())
        server.harnessOffer.antigravity = AntigravityDiscovery(runtimes: nil, found: .ready(version: "1.0.0", binary: URL(fileURLWithPath: "/usr/bin/true")))
        let other = AgentEngine(rawValue: "other")
        server.harnesses = [.antigravity: Fixture(id: .antigravity, reads: reads), other: Fixture(id: other, reads: reads)]
        _ = server.harnessOffer.set(["pi": false, "antigravity": true, "other": true])
        let before = server.state.agents
        let query = OrchestratorCall.models(harness: "antigravity")
        _ = try await s.desk.perform(.status(work: nil), from: s.lead)
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(query, from: AgentID()) }
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.models(offset: -1), from: s.lead) }
        #expect(reads.current.isEmpty)

        let tools = ShepherdTools.available(environment: ["SHEPHERD_ORCHESTRATOR": "1"])
        let tool = try #require(tools.first { $0.name == "orchestrator_models" })
        let host = HostSocket(path: s.h.socketPath, agentID: s.lead.rawValue)
        defer { host.close() }
        let blocks = try await blocking { try tool.call(["harness": "antigravity"], host) }
        guard case .text(let text) = blocks.first else {
            Issue.record("Missing model page")
            return
        }
        #expect(reads.current == [.antigravity])
        #expect(!text.contains("gemini-4-neon-high"))
        let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("{") })
        let row = try JSONDecoder().decode([String: String].self, from: Data(line.utf8))
        #expect(row["name"] == "Gemini Neon")
        #expect(row["model"] == "antigravity:google/neon-42")
        #expect(row["thinking"] == "low, high")
        let lead = try #require(before.first { $0.id == s.lead })
        let config = NewAgentConfig(spaceID: lead.spaceID, workingDirectory: s.repo.path, model: row["model"],
                                    thinking: nil, requestedThinking: .high)
        let (accepted, engine) = try await server.admittedLaunch(config)
        #expect(engine == .antigravity && accepted.model == "google/neon-42" && accepted.thinking == .high)
        #expect(server.state.agents == before)

        _ = server.harnessOffer.set(["pi": false, "antigravity": false, "other": true])
        let remaining = try await s.desk.perform(.models(), from: s.lead)
        #expect(!remaining.contains("antigravity") && remaining.contains("other:google/neon-42"))
        s.h.useRealPeerCheck()
        let path = s.h.socketPath, id = s.lead
        let refused = try await blocking {
            let client = try ExtensionClient(path: path)
            defer { client.closeConnection() }
            try client.send(.orchestrator(id: 1, agent: id, request: .models()))
            if case .error(1, "wrong_process", _) = try client.readReply() { return true }
            return false
        }
        #expect(refused)
        try await s.desk.stop(s.lead)
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.models(), from: s.lead) }
        #expect(reads.current == [.antigravity, .antigravity, other])
    }
}
