import Foundation
import Testing
import ShepherdCore
import ShepherdTestSupport
@testable import ShepherdSessions

/// What Fork Thread, `/btw`, Copy Transcript and search read of a Muse Code thread: its transcript, which is not where pi keeps a session.
@Suite("A Muse Code thread's conversation", .integrationTimeLimit)
struct MuseConversationTests {
    private func transcript(_ texts: [String], sessionID: String, home: URL) throws {
        let directory = home.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = texts.enumerated().map { index, text in
            #"{"role":"\#(index.isMultiple(of: 2) ? "user" : "assistant")","content":[{"type":"text","text":"\#(text)"}],"timestamp":\#(2_000_000_000_000 + index)}"#
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: directory.appendingPathComponent(sessionID + ".harness-transcript"))
    }

    /// A thread born on Muse has no pi session; one that began on pi has a stale one.
    @Test(arguments: [false, true]) func aForkCarriesWhatWasSaidOnMuse(beganOnPi: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let home = h.dir.appendingPathComponent("muse", isDirectory: true)
        h.server.harnesses[.muse] = MuseHarness(home: home)
        let session = UUID().uuidString.lowercased(), cwd = h.dir.path, root = h.server.pi.sessionsRoot
        if beganOnPi { #expect(PiSessionFile.seedIfMissing(sessionID: session, cwd: cwd, sessionsRoot: root)) }
        try transcript(["pick a day", "Friday it is"], sessionID: session, home: home)
        var agent = Agent(name: "Muse", spaceID: SpaceID(), tabID: TabID(), piSessionID: session)
        agent.engine = .muse

        let forked = try #require(try await h.server.forkConversation(of: agent, cwd: cwd))
        #expect(forked != session)
        let file = try #require(PiSessionFile.file(sessionID: forked, cwd: cwd, sessionsRoot: root))
        #expect(PiSessionFile.transcript(file: file, sessionID: "s", origins: nil) == "user: pick a day\n\nassistant: Friday it is")
    }

    @Test func copyAndSearchReadWhatWasSaidOnMuse() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let home = h.dir.appendingPathComponent("muse", isDirectory: true)
        let session = UUID().uuidString.lowercased(), cwd = h.dir.path, agentID = AgentID()
        try transcript(["pick a day", "Friday it is"], sessionID: session, home: home)

        let file = MuseSessionFile.transcript(sessionID: session, cwd: cwd, home: home)
        #expect(KestrelSessionFile.transcriptText(file: file, sessionID: "s", origins: nil) == "user: pick a day\n\nassistant: Friday it is")
        let found = await PaletteContentSearch.search(query: "friday", agents: [(agentID, session, cwd)],
                                                      sessionsRoot: h.server.pi.sessionsRoot, adapters: [(home, [agentID])])
        #expect(found.map(\.agentID) == [agentID])
        #expect(found.first?.snippet.contains("Friday it is") == true)
    }

    @Test func aThreadThatSaidNothingHasNothingToFork() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let home = h.dir.appendingPathComponent("muse", isDirectory: true)
        h.server.harnesses[.muse] = MuseHarness(home: home)
        let session = UUID().uuidString.lowercased()
        try transcript([], sessionID: session, home: home)
        var agent = Agent(name: "Muse", spaceID: SpaceID(), tabID: TabID(), piSessionID: session)
        agent.engine = .muse

        #expect(try await h.server.forkConversation(of: agent, cwd: h.dir.path) == nil)
    }
}
