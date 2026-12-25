// What a thread on another harness says of an MCP server it can't use.

import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("MCP servers a harness can't use", .integrationTimeLimit)
struct HarnessMCPNoticeTests {
    @Test(arguments: [AgentEngine.muse, .claude, .codex, .antigravity])
    func theThreadNamesEachWithTheReason(_ engine: AgentEngine) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses = [engine: StubbedHarness(id: engine)]
        h.server.setHarnesses([engine.rawValue: true])
        try RefusedStartTests.install(engine, in: h.server.pi.home.deletingLastPathComponent())
        let home = h.server.pi.home
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // Codex holds a list of exact names, so only a pattern is past it.
        try Data(#"""
            {"mcpServers":{"tracker":{"command":"/usr/bin/true","exposure":"hidden","toolExposure":{"read*":"direct"}},
             "docs":{"url":"https://docs.example.invalid/mcp"},
             "open":{"url":"https://open.example.invalid/mcp"}}}
            """#.utf8).write(to: home.appendingPathComponent("mcp.json"))
        try Data(#"{"mcp__docs|https://docs.example.invalid/mcp":{"tokens":{"access_token":"fixture"}}}"#.utf8)
            .write(to: home.appendingPathComponent("mcp-auth.json"))
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let id = AgentID()
        let pane = LeafPane(cwd: h.dir.path, agentID: id)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: "Idle", spaceID: space.id, tabID: tab.id, paneID: pane.id, model: "fixture/fixture")
        agent.engine = engine
        try await h.server.addAgent(agent, withTab: tab)
        var spawn = AgentSpawn(agent: agent, cwd: "", settings: AgentLaunchSettings())
        spawn.mcp = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        let info = try #require(try await h.server.respawnAgent(spawn))
        let thread = PiAgent(host: h, agent: agent, sessionID: info.id, log: h.dir.appendingPathComponent("stdin.log"))

        let snapshot = try await thread.snapshot("the notices") { $0.messages.filter { $0.role == "custom" }.count >= 2 }
        let notes = snapshot.messages.filter { $0.role == "custom" }.compactMap { $0.blocks.first?.text }
        let name = h.server.harnessName(engine)
        #expect(notes.sorted() == [
            "The MCP server tracker is off in this thread: \(name) can’t hold it to the tools chosen for it.",
            "\(name) can’t use Shepherd’s sign-in for the MCP server docs, so its tools may be missing here.",
        ].sorted())
    }
}
