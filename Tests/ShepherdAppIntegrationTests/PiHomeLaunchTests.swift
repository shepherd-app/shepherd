import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Shepherd's own pi, launched the way the app launches it, through the stub engine: every agent
/// starts its launcher in Shepherd's home whatever the (decoy) startup files say, and a restored
/// agent resumes only a conversation that home holds, never one of standalone pi's.
@Suite("Shepherd's pi home, launched", .mainActorExclusive)
@MainActor
struct PiHomeLaunchTests {
    /// The stub engine's record of the launch for `sessionID`.
    static func launch(of sessionID: String) -> StubPi.Launch? {
        StubPi.launches().last { $0.argv.contains("--session-id") && $0.argv.contains(sessionID) }
    }

    @Test func anAgentStartsShepherdsPiInItsOwnHomeDespiteTheStartupFiles() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: []))

        let id = try await vm.startAgent(NewAgentConfig(spaceID: space.id, workingDirectory: app.dir.path, model: "anthropic/claude-opus-4-5",
                                                        thinking: .high, initialPrompt: "hello"), selectAfter: false)
        let agent = try #require(vm.state.agents.first { $0.id == id })
        let sessionID = agent.effectivePiSessionID
        try await eventuallyAsync("the stub engine to record the launch") { Self.launch(of: sessionID) != nil }
        let launch = try #require(Self.launch(of: sessionID))
        let home = app.server.pi.files

        // The launcher's line: pi in the agent's folder, its sessions in Shepherd's home.
        #expect(launch.cwd == PiSessionFolder.realPath(app.dir.path), "the startup files' cd / never moved pi")
        let sessionDir = try #require(launch.argv.firstIndex(of: "--session-dir").map { launch.argv[$0 + 1] })
        #expect(sessionDir == home.sessionDirectory(forCwd: app.dir.path).path)
        #expect(launch.argv.starts(with: ["--mode", "rpc"]) && launch.argv.contains("--model"))

        // Every pin wins over the decoys, which pi never sees; they wait for its shell commands.
        for (key, value) in home.pins where key != "PI_PACKAGE_DIR" { #expect(launch.env[key] == value, "\(key)") }
        #expect(launch.env["PI_CODING_AGENT_DIR"] == home.directory.standardizedFileURL.path)
        for key in ["PI_PACKAGE_DIR", "NODE_OPTIONS", "JITI_ALIAS", "PI_EXPERIMENTAL"] { #expect(launch.env[key] == nil, "\(key) reached pi") }
        let decoy = TestProcess.piDecoyDirectory.path
        #expect(launch.env["_SHEPHERD_STASH_NODE_OPTIONS"] == "--require=\(decoy)/node-options.cjs")
        #expect(launch.env["_SHEPHERD_STASH_PI_CODING_AGENT_DIR"] == decoy + "/agent")

        // Shepherd's files are in its home; your pi has none of them.
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any])
        #expect(settings["shellCommandPrefix"] as? String == home.shellCommandPrefix)
        #expect(FileManager.default.fileExists(atPath: home.marker.path))
        #expect(!FileManager.default.fileExists(atPath: TestProcess.piAgentDirectory.appendingPathComponent(PiHome.markerName).path))
    }

    /// A restored agent resumes the conversation Shepherd's home holds, byte for byte; one held as a
    /// link into "your pi" becomes a file of Shepherd's own before pi starts. A conversation only
    /// "your pi" holds (a plain file, or one reached through a symlink) is never read: that agent
    /// starts afresh. "Your pi" is byte-identical afterwards, with no lock left in it.
    @Test func aRestoredAgentResumesFromShepherdsHomeAndLeavesYourPiUntouched() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let home = app.server.pi.files
        let plainDir = app.dir.appendingPathComponent("plain", isDirectory: true)
        let linkedDir = app.dir.appendingPathComponent("linked", isDirectory: true)
        let outside = app.dir.appendingPathComponent("outside", isDirectory: true)
        let keptDir = app.dir.appendingPathComponent("kept", isDirectory: true)
        let sharedDir = app.dir.appendingPathComponent("shared", isDirectory: true)
        for dir in [plainDir, linkedDir, outside, keptDir, sharedDir] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let space = Fixture.space(path: app.dir.path)
        var plain = Fixture.agent("plain", in: space, order: 0, cwd: plainDir.path, piSession: SessionID())
        var linked = Fixture.agent("linked", in: space, order: 1, cwd: linkedDir.path, piSession: SessionID())
        var kept = Fixture.agent("kept", in: space, order: 2, cwd: keptDir.path, piSession: SessionID())
        var shared = Fixture.agent("shared", in: space, order: 3, cwd: sharedDir.path, piSession: SessionID())
        plain.agent.model = "anthropic/claude-opus-4-5"
        linked.agent.model = "anthropic/claude-opus-4-5"
        kept.agent.model = "anthropic/claude-opus-4-5"
        shared.agent.model = "anthropic/claude-opus-4-5"

        // "Your pi", as the user's terminal pi left it: one file, one symlink to a file elsewhere.
        let yours = TestProcess.piAgentDirectory
        let plainFolder = yours.appendingPathComponent("sessions/\(PiSessionFolder.name(forCwd: plainDir.path))", isDirectory: true)
        let linkedFolder = yours.appendingPathComponent("sessions/\(PiSessionFolder.name(forCwd: linkedDir.path))", isDirectory: true)
        for folder in [plainFolder, linkedFolder] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let plainName = "2026-09-20T00-00-00-000Z_\(plain.agent.effectivePiSessionID).jsonl"
        let linkedName = "2026-09-20T00-00-00-000Z_\(linked.agent.effectivePiSessionID).jsonl"
        let plainBytes = Data(Self.history(plain.agent.effectivePiSessionID, cwd: plainDir.path).utf8)
        let linkedBytes = Data(Self.history(linked.agent.effectivePiSessionID, cwd: linkedDir.path).utf8)
        try plainBytes.write(to: plainFolder.appendingPathComponent(plainName))
        try linkedBytes.write(to: outside.appendingPathComponent("real.jsonl"))
        try FileManager.default.createSymbolicLink(at: linkedFolder.appendingPathComponent(linkedName),
                                                   withDestinationURL: outside.appendingPathComponent("real.jsonl"))

        // Shepherd's home, as earlier runs left it: one file, one link to a file in "your pi".
        let sharedFolder = yours.appendingPathComponent("sessions/\(PiSessionFolder.name(forCwd: sharedDir.path))", isDirectory: true)
        let keptHome = home.sessionDirectory(forCwd: keptDir.path), sharedHome = home.sessionDirectory(forCwd: sharedDir.path)
        for folder in [sharedFolder, keptHome, sharedHome] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let keptName = "2026-09-20T00-00-00-000Z_\(kept.agent.effectivePiSessionID).jsonl"
        let sharedName = "2026-09-20T00-00-00-000Z_\(shared.agent.effectivePiSessionID).jsonl"
        let keptBytes = Data(Self.history(kept.agent.effectivePiSessionID, cwd: keptDir.path).utf8)
        let sharedBytes = Data(Self.history(shared.agent.effectivePiSessionID, cwd: sharedDir.path).utf8)
        try keptBytes.write(to: keptHome.appendingPathComponent(keptName))
        try sharedBytes.write(to: sharedFolder.appendingPathComponent(sharedName))
        try FileManager.default.createSymbolicLink(at: sharedHome.appendingPathComponent(sharedName),
                                                   withDestinationURL: sharedFolder.appendingPathComponent(sharedName))
        let before = try Self.tree(yours)

        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [plain, linked, kept, shared]), restoringAgents: true)

        // The bytes each agent resumes; nil for one that starts afresh.
        let expected: [(agent: AgentFixture, resumed: Data?)] = [(plain, nil), (linked, nil), (kept, keptBytes), (shared, sharedBytes)]
        for (agent, resumed) in expected {
            let sessionID = agent.agent.effectivePiSessionID
            // The host starts a settled thread's pi when it is asked for.
            _ = try? await app.server.nativeThread(agentID: agent.agent.id, request: .snapshot())
            try await eventuallyAsync("\(agent.agent.name)'s pi to start") { Self.launch(of: sessionID) != nil }
            let session = try #require(PiSessionFile.file(sessionID: sessionID, cwd: agent.piPane.cwd, sessionsRoot: home.sessions))
            #expect(PiSessionFile.isOwnFile(session), "\(agent.agent.name): a file of Shepherd's own, never a link")
            if let resumed {
                #expect(try Data(contentsOf: session) == resumed, "\(agent.agent.name): its conversation, as it was")
            } else {
                #expect(!PiSessionFile.hasRuntimeState(at: session), "\(agent.agent.name): a header alone, nothing of your pi's")
            }
            let launch = try #require(Self.launch(of: sessionID))
            #expect(launch.argv.contains("--model") == (resumed == nil), "\(agent.agent.name): launch flags go only to a fresh conversation")
            #expect(!vm.cannotStart.contains(agent.agent.id))
        }
        #expect(try Self.tree(yours) == before, "your pi is byte-identical")
        #expect(!(try Self.tree(yours).keys.contains { $0.hasSuffix(".lock") }), "no lock was taken in your pi")
        #expect(try Data(contentsOf: outside.appendingPathComponent("real.jsonl")) == linkedBytes)
    }

    /// A session file as pi writes one: its header and two entries.
    static func history(_ sessionID: String, cwd: String) -> String {
        [
            #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-09-20T00:00:00.000Z","cwd":"\#(PiSessionFolder.realPath(cwd))"}"#,
            #"{"type":"message","id":"e0","parentId":null,"timestamp":"2026-09-20T00:00:01.000Z","message":{"role":"user","content":"Hello!","timestamp":1}}"#,
            #"{"type":"message","id":"e1","parentId":"e0","timestamp":"2026-09-20T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Hi."}],"stopReason":"stop","timestamp":2}}"#,
        ].joined(separator: "\n") + "\n"
    }

    /// Every path under `root` (links as links), with its bytes.
    static func tree(_ root: URL) throws -> [String: Data] {
        var tree: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            let url = root.appendingPathComponent(path)
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
                tree[path] = Data(("link:" + target).utf8)
            } else {
                tree[path] = FileManager.default.contents(atPath: url.path) ?? Data()
            }
        }
        return tree
    }
}
