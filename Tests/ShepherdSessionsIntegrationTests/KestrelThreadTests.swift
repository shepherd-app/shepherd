import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A thread on Kestrel (Settings ▸ Experiments ▸ Kestrel engine), run for real: the real `SessionServer` starts
/// Kestrel's RPC server (`shepherd-kestrel-engine`, the server the app serves from its own executable) against the
/// scripted provider the pi engine's thread tests use (`Tests/Extensions/engine-provider.mjs`), so every record the
/// thread reads is one Kestrel wrote. Needs the staged engine's node for that provider, as CI stages it.
@Suite("A thread on Kestrel", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct KestrelThreadTests {
    @Test func aThreadStartedWhileKestrelIsOnRunsItsTurnsOnKestrel() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        #expect(thread.agent.engine == .kestrel)
        let ready = try await thread.ready()
        #expect(ready.model == "fixture/fixture", "the model reads as the catalog names it")

        _ = try await thread.send("hello", from: ready)
        var settled = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }
        // With no status extension, the sidebar's Done comes from the engine's own settle.
        try await eventually("the thread to read as done") { kestrel.host.server.state.agents.first { $0.id == thread.agent.id }?.status == .done }
        #expect(settled.messages.map(\.role) == ["user", "assistant"])
        #expect(settled.stats?.contextTokens == 100, "the context the provider reported")

        _ = try await thread.send("think about it", from: settled)
        settled = try await thread.settled("the reasoned reply") { $0.messages.last?.blocks.last?.text == "thought about it" }
        #expect(settled.messages.last?.blocks.map(\.kind) == [.thinking, .text])
        #expect(settled.messages.last?.blocks.first?.text == "weighing it")

        // The scripted provider calls pi's `bash`, which Kestrel has no tool by that name for: the call still gets
        // its row and a result, and the run goes on to its answer.
        _ = try await thread.send("tool run", from: settled)
        settled = try await thread.settled("the reply after a tool call") { $0.messages.last?.blocks.last?.text == "tool done" }
        #expect(settled.messages.suffix(4).map(\.role) == ["user", "assistant", "toolResult", "assistant"])
        #expect(settled.messages.suffix(2).first?.toolCallID == "call_1")
    }

    @Test func stopKeepsWhatHadArrivedAndTheThreadTakesTheNextMessage() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("slow please", from: try await thread.ready())
        let running = try await thread.snapshot("the reply streaming") { s in
            s.running && s.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        let stop = try await thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        #expect(stop.failureCode == nil)
        let stopped = try await thread.settled("the stopped reply") { $0.messages.last?.role == "assistant" }
        #expect(stopped.messages.last?.status == "aborted")
        #expect(stopped.messages.last?.blocks.first?.text.hasPrefix("word0") == true, "what had streamed stays in the thread")

        _ = try await thread.send("hello", from: stopped)
        let next = try await thread.settled("the next reply") { $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.messages.filter { $0.role == "user" }.count == 2)
    }

    @Test func itsConversationIsThereAfterTheHostRestarts() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("think about it", from: try await thread.ready())
        let before = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "thought about it" }

        let restarted = try await kestrel.restart()
        defer { restarted.stop() }
        let reopened = try await restarted.respawn(thread.agent)
        let after = try await reopened.settled("the saved conversation") { $0.messages.count == 2 }
        #expect(after.messages.map(\.entryID) == before.messages.map(\.entryID), "each message keeps its identity")
        #expect(after.messages.last?.blocks.map(\.kind) == [.thinking, .text])

        _ = try await reopened.send("hello", from: after)
        let next = try await reopened.settled("a reply in the reopened thread") { $0.messages.last?.blocks.last?.text == "ok" }
        #expect(next.messages.count == 4)
    }

    @Test func aThreadStartedWhileKestrelIsOffStaysOnPi() async throws {
        let kestrel = try await KestrelHost.launch(enabled: false)
        defer { kestrel.stop() }
        let id = try await kestrel.host.server.startNewAgent(kestrel.config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        #expect(kestrel.host.server.state.agents.first { $0.id == id }?.engine == nil)
    }

    @Test func aModelKestrelCannotRunKeepsTheThreadWithTheReason() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread(model: "github-copilot/some-model")
        let problem = try await thread.snapshot("why it can't start") { $0.startProblem != nil }
        #expect(problem.startProblem?.lines.contains { $0.contains("Kestrel can't use github-copilot models yet") } == true)
    }
}

/// A scratch host whose Kestrel engine is the built test engine, pointed at the scripted provider.
struct KestrelHost {
    let host: ScratchServer
    let engine: KestrelEngine
    let project: URL
    let provider: Process?
    let providerInput: Pipe?

    static let binary: URL? = {
        // SwiftPM builds an executable target beside the test bundle.
        let url = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("shepherd-kestrel-engine")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    static func launch(enabled: Bool = true) async throws -> KestrelHost {
        let directory = try makeScratchDirectory("kestrel")
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let node = try #require(StagedPiEngine.found).node
        let provider = Process()
        provider.executableURL = node
        provider.arguments = [StagedPiEngine.repository.appendingPathComponent("Tests/Extensions/engine-provider.mjs").path]
        provider.currentDirectoryURL = project
        let input = Pipe(), output = Pipe()
        provider.standardInput = input
        provider.standardOutput = output
        try provider.run()
        let first = try #require(String(data: output.fileHandleForReading.availableData, encoding: .utf8)?.split(separator: "\n").first)
        let port = try #require((try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])?["port"] as? Int)

        var engine = KestrelEngine(command: [try #require(binary, "shepherd-kestrel-engine was not built beside the tests").path],
                                   home: directory.appendingPathComponent("kestrel", isDirectory: true))
        engine.endpointProviders = ["fixture"]
        engine.environment = ["HARNESS_BASE_URL": "http://127.0.0.1:\(port)/v1", "HARNESS_API_KEY": "fixture-key",
                              "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let host = try ScratchServer(dir: directory)
        host.server.harnesses[.kestrel] = KestrelHarness(engine)
        host.server.setNewThreadEngine(enabled ? .kestrel : .pi)
        try await host.server.addSpace(Space(name: "kestrel", path: project.path))
        return KestrelHost(host: host, engine: engine, project: project, provider: provider, providerInput: input)
    }

    func stop() {
        host.stop()
        try? providerInput?.fileHandleForWriting.close()
        if provider?.isRunning == true { provider?.terminate() }
    }

    func config(model: String = "fixture/fixture") -> NewAgentConfig {
        NewAgentConfig(spaceID: host.server.state.spaces[0].id, workingDirectory: project.path, model: model, thinking: .off)
    }

    func startThread(model: String = "fixture/fixture") async throws -> KestrelThread {
        let id = try await host.server.startNewAgent(config(model: model), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        return try thread(id)
    }

    private func thread(_ id: AgentID) throws -> KestrelThread {
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        let tab = try #require(host.server.state.tabs.first { $0.id == agent.tabID })
        let session = try #require(agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.sessionID })
        return KestrelThread(pi: PiAgent(host: host, agent: agent, sessionID: session, log: host.dir.appendingPathComponent("unused.log")))
    }

    /// The same files under a new server, as the host's next launch finds them. The provider keeps running.
    func restart() async throws -> KestrelHost {
        host.stop(keepFiles: true)
        let next = try ScratchServer(dir: host.dir)
        next.server.harnesses[.kestrel] = KestrelHarness(engine)
        next.server.setNewThreadEngine(.kestrel)
        return KestrelHost(host: next, engine: engine, project: project, provider: provider, providerInput: providerInput)
    }

    /// Starts `agent`'s engine again in its pane, as opening its thread after a relaunch does.
    @MainActor
    func respawn(_ agent: Agent) async throws -> KestrelThread {
        let current = try #require(host.server.state.agents.first { $0.id == agent.id })
        #expect(current.engine == .kestrel, "the engine is saved with the thread")
        _ = try #require(try await host.server.respawnAgent(AgentSpawn(agent: current, cwd: project.path, settings: AgentLaunchSettings())))
        return try thread(agent.id)
    }
}

/// Names this test bundle, whose folder holds the built engine.
private final class BundleMarker {}

struct KestrelThread {
    let pi: PiAgent
    var agent: Agent { pi.agent }

    func request(_ request: NativeThreadRequest) async throws -> NativeThreadResult { try await pi.request(request) }

    func send(_ text: String, from snapshot: NativeThreadSnapshot) async throws -> NativeThreadResult {
        try await pi.send(text, from: snapshot)
    }

    func snapshot(_ what: String, where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        try await pi.snapshot(what, timeout: .seconds(30), where: condition)
    }

    /// Kestrel's state, history, stats and commands have all landed.
    func ready() async throws -> NativeThreadSnapshot {
        try await snapshot("the bootstrap to land") { s in
            !s.piSessionID.isEmpty && s.stats != nil && s.commands != nil && s.thinkingLevels != nil && s.model != nil
        }
    }

    /// The first snapshot with the engine idle, nothing in flight, and `condition` true.
    func settled(_ what: String, where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        try await snapshot(what) { !$0.running && $0.provisional.isEmpty && condition($0) }
    }
}
