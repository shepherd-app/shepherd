import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
@testable import ShepherdSessions

/// The adapter on a thread of its own, between a test's pipes and the stub agy.
private final class RunningAdapter: @unchecked Sendable {
    let input = Pipe()
    private let output = Pipe()
    /// Stands in for the pipe a stop signal writes to.
    private let stop = Pipe()
    private let received = Locked(Data())
    /// Nil while it runs; then why it ended, "" for the host closing.
    let ended = Locked<String?>(nil)

    init(_ stub: StubAgy, home: URL, full: Bool = false, stopTimeout: Duration = .seconds(10), grace: TimeInterval = 0.5,
         marker: String? = nil, servers: String? = nil) {
        var environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "",
                           "SHEPHERD_ANTIGRAVITY_BINARY": stub.executable.path, "SHEPHERD_ANTIGRAVITY_HOME": home.path,
                           "SHEPHERD_ANTIGRAVITY_SESSION": "thread", "SHEPHERD_ANTIGRAVITY_MODEL": "gemini-pro"]
        if full { environment["SHEPHERD_ANTIGRAVITY_FULL_ACCESS"] = "1" }
        environment[ThreadProcessSweep.threadKey] = marker
        environment["SHEPHERD_ANTIGRAVITY_MCP"] = servers
        output.fileHandleForReading.readabilityHandler = { [received] handle in
            let data = handle.availableData
            received.withValue { $0.append(data) }
        }
        let host = input.fileHandleForReading, out = output.fileHandleForWriting, cwd = home.deletingLastPathComponent().path
        let launch = environment, stopping = stop.fileHandleForReading.fileDescriptor
        Thread.detachNewThread { [ended] in
            do {
                try AntigravityAdapter.run(environment: launch, cwd: cwd, host: host, output: out, stop: stopping,
                                           verify: { _ in },
                                           stopTimeout: stopTimeout, grace: grace)
                ended.withValue { $0 = "" }
            } catch {
                ended.withValue { $0 = (error as? AntigravityFailure)?.message ?? "\(error)" }
            }
        }
    }

    deinit { output.fileHandleForReading.readabilityHandler = nil }

    func send(_ frame: [String: Any]) throws {
        try AdapterLines.write(frame, to: input.fileHandleForWriting)
    }

    func prompt(_ words: String) throws {
        try send(["type": "prompt", "id": words, "message": words, "streamingBehavior": "followUp"])
    }

    var text: String { String(decoding: received.current, as: UTF8.self) }

    func count(_ type: String) -> Int { text.components(separatedBy: "\"type\":\"\(type)\"").count - 1 }

    func signalStop() async throws {
        try stop.fileHandleForWriting.write(contentsOf: Data([1]))
        try await eventually("the adapter to end") { self.ended.current != nil }
    }

    func close() async throws {
        try input.fileHandleForWriting.close()
        try await eventually("the adapter to end") { self.ended.current != nil }
    }
}

@Suite("Antigravity conversations with the stub agy", .integrationTimeLimit)
struct AntigravityConversationTests {
    private func fixture() throws -> (StubAgy, URL) {
        let root = try makeScratchDirectory("agy-acp")
        return (try StubAgy(in: root.appendingPathComponent("bin")), root.appendingPathComponent("home"))
    }

    @Test func aTurnRunsAndTheConversationResumesAfterARestart() async throws {
        let (stub, home) = try fixture()
        let first = RunningAdapter(stub, home: home)
        try first.prompt("hello")
        try await eventually("the first turn") { first.count("agent_settled") == 1 }
        #expect(first.text.contains("working"))
        try await first.close()
        #expect(first.ended.current == "")

        let second = RunningAdapter(stub, home: home)
        try second.prompt("again")
        try await eventually("the second turn") { second.count("agent_settled") == 1 }
        try await second.close()
        let sent = stub.received().joined()
        #expect(sent.contains("session/resume"))
        #expect(!sent.contains("authenticate"))
        #expect(stub.launches().filter { $0.argv.first == "acp" }.map(\.argv) == [["acp"], ["acp"]])
        #expect(!(stub.launches().last?.env.contains { $0.hasPrefix("SHEPHERD_") } ?? true))
    }

    /// `ThreadProcessSweep` finds a command that outlived its shell by these alone.
    @Test func agyCarriesItsThreadsMarkersAndNothingElseOfShepherds() async throws {
        let (stub, home) = try fixture()
        let adapter = RunningAdapter(stub, home: home, marker: UUID().uuidString)
        try adapter.prompt("hello")
        try await eventually("the turn") { adapter.count("agent_settled") == 1 }
        try await adapter.close()
        func shepherds(_ argument: String) -> [String]? {
            stub.launches().first { $0.argv.first == argument }?.env.filter { $0.hasPrefix("SHEPHERD_") }
        }
        #expect(shepherds("acp") == [ThreadProcessSweep.bashKey, ThreadProcessSweep.threadKey])
        #expect(shepherds("--version") == [])
    }

    /// What an updated host asks before it moves an idle thread to its own engine, which ends what agy runs.
    @Test func aCommandLeftRunningCountsAsOneAndAgyAndItsServersDoNot() async throws {
        let (stub, home) = try fixture()
        try stub.script(acp: ["startsServers": "yes"])
        let started = stub.directory.appendingPathComponent("server.pid")
        let source = "import os, sys, time; open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(60)"
        let command: AntigravityFrame = ["command": "/usr/bin/env", "args": ["python3", "-c", source, started.path]]
        let server = try #require(AntigravityTools.acp("docs", command))
        let servers = String(decoding: try JSONSerialization.data(withJSONObject: [server]), as: UTF8.self)
        let marker = UUID().uuidString
        let adapter = RunningAdapter(stub, home: home, marker: marker, servers: servers)
        try adapter.prompt("hello")
        try await eventually("the turn") { adapter.count("agent_settled") == 1 }
        func serverPID() -> Int32? { (try? String(contentsOf: started, encoding: .utf8)).flatMap { Int32($0) } }
        try await eventually("the server") { serverPID() != nil }
        let running = try #require(serverPID())
        #expect(!ThreadProcessSweep.runsCommand(markers: [marker]))
        #expect(kill(running, 0) == 0)

        try adapter.prompt("background")
        try await eventually("the second turn") { adapter.count("agent_settled") == 2 }
        let left = try #require(stub.grandchild)
        var ended = false
        defer { if !ended { kill(left, SIGKILL) } }
        try await eventually("the command to count") { ThreadProcessSweep.runsCommand(markers: [marker]) }
        #expect(!ThreadProcessSweep.runsCommand(markers: [UUID().uuidString]))
        kill(left, SIGKILL)
        ended = true
        try await eventually("only agy to be left") { !ThreadProcessSweep.runsCommand(markers: [marker]) }
        try await adapter.close()
    }

    @Test func stopEndsAWaitingTurnAndAFullAccessThreadHasTheFlag() async throws {
        let (stub, home) = try fixture()
        let adapter = RunningAdapter(stub, home: home, full: true)
        try adapter.prompt("wait")
        try await eventually("the turn") { adapter.text.contains("working") }
        try adapter.send(["type": "abort", "id": "stop"])
        try await eventually("the stop") { adapter.count("agent_settled") == 1 }
        try await adapter.close()
        #expect(stub.launches().contains { $0.argv == ["acp", "--dangerously-skip-permissions"] })
    }

    @Test func aStuckStopEndsAgyAndWhatItStarted() async throws {
        let (stub, home) = try fixture()
        let adapter = RunningAdapter(stub, home: home, stopTimeout: .seconds(1))
        try adapter.prompt("stick")
        try await eventually("the child") { stub.grandchild != nil }
        let child = try #require(stub.grandchild)
        try adapter.send(["type": "abort", "id": "stop"])
        try await eventually("the adapter to give up") { adapter.ended.current != nil }
        #expect(adapter.ended.current?.hasPrefix("Antigravity didn't stop.") == true)
        try await eventually("the grandchild to go") { kill(child, 0) != 0 }
        #expect(adapter.count("agent_settled") == 1)
    }

    @Test func agyDyingPartWayFailsTheTurnOnce() async throws {
        let (stub, home) = try fixture()
        let adapter = RunningAdapter(stub, home: home)
        try adapter.prompt("die")
        try await eventually("the adapter to end") { adapter.ended.current != nil }
        #expect(adapter.ended.current == "Antigravity disconnected. Retry to resume the thread.")
        try await eventually("the settle") { adapter.count("agent_settled") == 1 }
        #expect(stub.received().filter { $0.contains("session/prompt") }.count == 1)
    }

    /// Closing a thread signals its adapter; the host going away closes its input.
    @Test(arguments: [true, false]) func endingPartWayClosesAgysInputFirstAndKeepsWhatWasSaid(signalled: Bool) async throws {
        let (stub, home) = try fixture()
        let adapter = RunningAdapter(stub, home: home, grace: 10)
        try adapter.prompt("tool")
        try await eventually("the turn") { adapter.text.contains("still going") }
        if signalled { try await adapter.signalStop() } else { try await adapter.close() }
        #expect(adapter.ended.current == "")
        #expect(stub.endings() == ["input closed"])

        let file = home.appendingPathComponent("sessions/thread.harness-transcript")
        let saved = try Data(contentsOf: file).split(separator: 10).map {
            try #require(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
        let blocks = saved.compactMap { ($0["content"] as? [[String: Any]])?.first }
        #expect(blocks.compactMap { $0["text"] as? String }.prefix(3) == ["tool", "working", "still going"])
        #expect(blocks.contains { ($0["arguments"] as? [String: Any])?["command"] as? String == "make" })
        #expect(saved.last?["role"] as? String == "toolResult" && saved.last?["isError"] as? Bool == true)
    }

    @Test func modelsAreReadOnceFromOneReusedConversation() throws {
        let (stub, home) = try fixture()
        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""]
        let listing = try AntigravityModels.probe(binary: stub.executable, home: home, environment: environment)
        #expect(listing.models == ["google/gemini-pro", "google/gemini-flash"])
        #expect(listing.defaultModel == "google/gemini-pro")
        // Only the current model's levels are known without selecting another.
        #expect(listing.thinkingLevels == ["google/gemini-pro": ["low", "high"]])
        #expect(listing.withoutThinking == [])
        #expect(try AntigravityModels.probe(binary: stub.executable, home: home, environment: environment) == listing)
        let sent = stub.received()
        #expect(sent.filter { $0.contains("session/new") }.count == 1)
        for method in ["session/prompt", "session/set_config_option", "session/set_mode"] { #expect(!sent.joined().contains(method)) }
    }

    @Test func aModelIsListedByAgysNameAndByItsIdSpelledOutWhereAgyNamesNone() throws {
        let (stub, home) = try fixture()
        try stub.script(acp: ["name:gemini-pro": "Gemini 4 Pro", "name:gemini-flash": " "])
        let listing = try AntigravityModels.probe(binary: stub.executable, home: home,
                                                  environment: ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""])
        #expect(listing.names == ["google/gemini-pro": "Gemini 4 Pro", "google/gemini-flash": "Gemini Flash"])

        // A name that only repeats the id is none.
        try stub.script(acp: ["name:gemini-pro": "gemini-pro", "name:gemini-flash": "gemini-flash"])
        let plain = try AntigravityModels.probe(binary: stub.executable, home: home,
                                                environment: ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""])
        #expect(plain.names == ["google/gemini-pro": "Gemini Pro", "google/gemini-flash": "Gemini Flash"])
        #expect(plain.models == listing.models)
    }

    @Test func aProbeWhoseConversationResumesWithoutOptionsOpensOneNewOne() throws {
        let (stub, home) = try fixture()
        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""]
        let listing = try AntigravityModels.probe(binary: stub.executable, home: home, environment: environment)
        try stub.script(acp: ["bareResume": "yes"])
        #expect(try AntigravityModels.probe(binary: stub.executable, home: home, environment: environment) == listing)
        let sent = stub.received()
        #expect(sent.filter { $0.contains("session/resume") }.count == 1 && sent.filter { $0.contains("session/new") }.count == 2)
    }

    @Test func aProbeThatHangsOrIsSignedOutSaysSo() throws {
        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""]
        let (hung, hungHome) = try fixture()
        try hung.script(acp: ["probeHangs": "yes"])
        #expect(throws: (any Error).self) {
            try AntigravityModels.probe(binary: hung.executable, home: hungHome, environment: environment, timeout: 2)
        }
        let (out, outHome) = try fixture()
        try out.script(signedIn: false, acp: ["signedOut": "yes"])
        #expect(throws: AntigravityModels.Failure.signedOut) {
            try AntigravityModels.probe(binary: out.executable, home: outHome, environment: environment)
        }
        #expect(AntigravityModels.signedIn(binary: out.executable, environment: environment) == false)
    }
}

/// What Fork Thread, Copy Transcript and search read of an Antigravity thread, and what it refuses.
@Suite("An Antigravity thread's conversation", .integrationTimeLimit)
struct AntigravityThreadTests {
    @Test func forkCopyAndSearchReadShepherdsCopy() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let home = h.dir.appendingPathComponent("antigravity", isDirectory: true)
        h.server.harnesses[.antigravity] = AntigravityHarness(home: home)
        let session = UUID().uuidString.lowercased(), cwd = h.dir.path, root = h.server.pi.sessionsRoot
        let directory = home.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = #"{"role":"user","content":[{"type":"text","text":"pick a day"}],"timestamp":2000000000000}"# + "\n"
            + #"{"role":"assistant","content":[{"type":"text","text":"Friday it is"}],"timestamp":2000000000001}"# + "\n"
        try Data(lines.utf8).write(to: directory.appendingPathComponent(session + ".harness-transcript"))
        var agent = Agent(name: "Antigravity", spaceID: SpaceID(), tabID: TabID(), piSessionID: session)
        agent.engine = .antigravity

        let forked = try #require(try await h.server.forkConversation(of: agent, cwd: cwd))
        #expect(forked != session)
        let file = try #require(PiSessionFile.file(sessionID: forked, cwd: cwd, sessionsRoot: root))
        #expect(PiSessionFile.transcript(file: file, sessionID: "s", origins: nil) == "user: pick a day\n\nassistant: Friday it is")
        let kept = AntigravitySessionFile.transcript(sessionID: session, cwd: cwd, home: home)
        #expect(KestrelSessionFile.transcriptText(file: kept, sessionID: "s", origins: nil) == "user: pick a day\n\nassistant: Friday it is")
        let found = await PaletteContentSearch.search(query: "friday", agents: [(agent.id, session, cwd)],
                                                      sessionsRoot: root, adapters: [(home, [agent.id])])
        #expect(found.map(\.agentID) == [agent.id])
    }

    @Test @MainActor func aSideChatIsRefusedAndTheEarlierOneStays() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        func add(_ name: String, _ change: (inout Agent) -> Void) async throws -> Agent {
            let pane = LeafPane(cwd: space.path)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            var agent = Agent(name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
            change(&agent)
            try await h.server.addAgent(agent, withTab: tab)
            return agent
        }
        let thread = try await add("lead") { $0.engine = .antigravity }
        _ = try await add("Side chat") { $0.sideChatOf = thread.id }
        let before = h.server.state.agents.map(\.id)
        let hosting = ThreadHosting(defaults: { fatalError() }, launch: { AgentLaunchSettings() },
                                    shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })

        let refusal = await #expect(throws: RemoteCreateAgentError.self) {
            _ = try await h.server.startSideChat(of: thread.id, question: "why?", hosting: hosting)
        }
        #expect(refusal?.message == "Side chats don't work on Antigravity yet.")
        #expect(h.server.state.agents.map(\.id) == before)
    }
}
