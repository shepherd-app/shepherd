import Foundation
import Testing
import ShepherdCore
import ShepherdTestSupport
@testable import ShepherdSessions

/// What Fork Thread, `/btw`, search and Delete do with a Codex thread's files (`MuseConversationTests`).
@Suite("A Codex thread's records", .integrationTimeLimit)
struct CodexThreadRecordsTests {
    private func write(_ text: String, sessionID: String, home: URL) throws {
        let directory = home.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let line = #"{"role":"user","content":[{"type":"text","text":"\#(text)"}],"timestamp":2000000000000}"#
        try Data((line + "\n").utf8).write(to: directory.appendingPathComponent(sessionID + ".harness-transcript"))
    }

    @Test func forkAndSearchReadWhatWasSaidOnCodex() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let home = h.dir.appendingPathComponent("codex", isDirectory: true)
        h.server.harnesses[.codex] = CodexHarness(home: home, discovery: CodexDiscovery(found: .missing))
        let session = UUID().uuidString.lowercased(), cwd = h.dir.path, root = h.server.pi.sessionsRoot, agentID = AgentID()
        try write("pick a day", sessionID: session, home: home)
        var agent = Agent(name: "Codex", spaceID: SpaceID(), tabID: TabID(), piSessionID: session)
        agent.engine = .codex

        let forked = try #require(try await h.server.forkConversation(of: agent, cwd: cwd))
        #expect(forked != session)
        let file = try #require(PiSessionFile.file(sessionID: forked, cwd: cwd, sessionsRoot: root))
        #expect(PiSessionFile.transcript(file: file, sessionID: "s", origins: nil) == "user: pick a day")

        let muse = h.dir.appendingPathComponent("muse", isDirectory: true)
        let found = await PaletteContentSearch.search(query: "pick a", agents: [(agentID, session, cwd)], sessionsRoot: root,
                                                      adapters: [(muse, []), (home, [agentID])])
        #expect(found.map(\.agentID) == [agentID])
    }

    /// Only the deleted thread's launch file goes. Every conversation stays.
    @Test func deletingAThreadLeavesEveryConversationAndTheOthersFiles() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let home = h.dir.appendingPathComponent("codex", isDirectory: true)
        h.server.harnesses[.codex] = CodexHarness(home: home, discovery: CodexDiscovery(found: .missing))
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let prompts = home.appendingPathComponent("prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        var agents: [Agent] = []
        for index in 0..<2 {
            let id = AgentID(), session = UUID().uuidString.lowercased()
            let pane = LeafPane(cwd: h.dir.path, agentID: id)
            let tab = Tab(spaceID: space.id, order: index, layout: .leaf(pane))
            var agent = Agent(id: id, name: "codex \(index)", spaceID: space.id, tabID: tab.id, paneID: pane.id, piSessionID: session)
            agent.engine = .codex
            try await h.server.addAgent(agent, withTab: tab)
            try write("said \(index)", sessionID: session, home: home)
            try Data("rules".utf8).write(to: prompts.appendingPathComponent(session + ".md"))
            agents.append(agent)
        }

        try await h.server.deleteAgent(agents[0].id)

        let gone = agents[0].effectivePiSessionID, kept = agents[1].effectivePiSessionID
        #expect(!FileManager.default.fileExists(atPath: prompts.appendingPathComponent(gone + ".md").path))
        #expect(FileManager.default.fileExists(atPath: prompts.appendingPathComponent(kept + ".md").path))
        #expect(CodexSessionFile.transcript(sessionID: gone, home: home) != nil)
        #expect(CodexSessionFile.transcript(sessionID: kept, home: home) != nil)
    }
}
