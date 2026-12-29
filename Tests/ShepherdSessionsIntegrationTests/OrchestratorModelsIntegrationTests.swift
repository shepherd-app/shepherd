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
        var launches: Locked<[AgentID: AgentHarnessLaunch]>?
        var model: String {
            switch id {
            case .codex: "openai/fixture"
            case .claude: "anthropic/fixture"
            case .muse: "meta/fixture"
            default: "google/neon-42"
            }
        }

        func models() -> ModelListing {
            reads.withValue { $0.append(id) }
            return ModelListing(models: [model, model + "-unknown"], defaultModel: nil,
                                thinkingLevels: [model: ["off", "low", "high"]],
                                names: [model: id == .antigravity ? "Gemini Neon" : "Fixture"])
        }

        func runs(_ config: NewAgentConfig) -> Bool { config.sideChatOf == nil && config.coordinatorFor == nil }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            guard let launches else {
                Issue.record("Discovery must never start a thread")
                throw OrchestratorRefusal("Unexpected launch")
            }
            launches.withValue { $0[agent.id] = launch }
            return SessionCommand(argv: StubPi.command, env: ["SHEPHERD_AGENT_ID": agent.id.rawValue])
        }
    }

    @Test func nativeToolQueriesOnlyTheRequestedHarnessWithoutLaunching() async throws {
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
        #expect(row["thinking"] == "off, low, high")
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
        #expect(reads.current == [.antigravity, other])
    }

    @Test(arguments: [AgentEngine.antigravity, .codex, .claude, .muse])
    func listedModelAndExplicitEffortReachWorkerLaunch(engine: AgentEngine) async throws {
        let s = try await OrchestratorDeskTests.Setup(isolatedPi: true)
        defer { s.stop() }
        let server = s.h.server
        if engine == .claude || engine == .muse { try RefusedStartTests.install(engine, in: s.h.dir) }
        let ready = URL(fileURLWithPath: "/usr/bin/true")
        server.harnessOffer.antigravity = AntigravityDiscovery(runtimes: nil, found: .ready(version: "1.0.0", binary: ready))
        server.harnessOffer.codex = CodexDiscovery(runtimes: nil, found: .ready(version: "0.154.0", binary: ready))
        let launches = Locked([AgentID: AgentHarnessLaunch]())
        let fixture = Fixture(id: engine, reads: Locked([]), launches: launches)
        server.harnesses = [engine: fixture]
        _ = server.harnessOffer.set(["pi": false, engine.rawValue: true])
        let create = try #require(server.onRemoteCreateAgent)
        var requests: [RemoteCreateAgentRequest] = []
        server.onRemoteCreateAgent = { request, done in
            requests.append(request)
            create(request, done)
        }

        let tools = ShepherdTools.available(environment: ["SHEPHERD_ORCHESTRATOR": "1"])
        let models = try #require(tools.first { $0.name == "orchestrator_models" })
        let dispatch = try #require(tools.first { $0.name == "orchestrator_dispatch" })
        let host = HostSocket(path: s.h.socketPath, agentID: s.lead.rawValue)
        defer { host.close() }
        let blocks = try await blocking { try models.call(["harness": engine.rawValue], host) }
        guard case .text(let page) = blocks.first else {
            Issue.record("Missing model page")
            return
        }
        let rows = try page.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
            try JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        }
        let known = try #require(rows.first { $0["thinking"] == "off, low, high" }?["model"])
        let unknown = try #require(rows.first { $0["thinking"] == "unknown" }?["model"])
        #expect(known == engine.qualified(fixture.model))
        #expect(launches.current.isEmpty && requests.isEmpty)

        func check(_ model: String, _ pick: ThinkingLevel?, refused: Bool = false) async throws {
            let number = requests.count + 1
            let item = ["title": "Check \(number)", "brief": "Hold", "kind": "research",
                        "model": model, "thinking": pick?.rawValue].compactMapValues { $0 }
            _ = try await blocking { try dispatch.call(["work": [item]], host) }
            try await eventuallyOnMain("W\(number) admission or launch") {
                guard let work = s.record[number] else { return false }
                return work.state == .failed || work.threadID.flatMap { launches.current[$0] } != nil
            }
            let request = try #require(requests.last)
            #expect(requests.count == number)
            #expect(request.model == model)
            #expect(request.thinking == (pick ?? .medium))
            #expect(request.thinkingPicked == (pick != nil))
            #expect(request.serviceTier == nil)
            let id = try #require(request.agentID)
            if refused {
                #expect(s.record[number]?.state == .failed)
                #expect(launches.current[id] == nil)
                #expect(!server.state.agents.contains { $0.id == id })
            } else {
                let launch = try #require(launches.current[id])
                #expect(launch.model == AgentEngine.parse(model).model)
                #expect(launch.thinking == (pick ?? (engine == .antigravity ? .medium : nil)))
            }
        }
        try await check(known, .high)
        try await check(known, .off)
        try await check(unknown, nil)
        try await check(known, .max, refused: true)
        try await check(unknown, .off, refused: true)
    }
}
