import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Host launch receipts", .integrationTimeLimit)
struct AgentStartupTests {
    typealias Status = AgentStartupReceipt.Status

    // A concurrent launch mutating settings must not invalidate another test's live inventory.
    private func isolatedHost() throws -> ScratchServer {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("launch")
        let setup = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        return try ScratchServer(dir: dir, pi: setup)
    }

    @Test @MainActor func admissionBeforeCheckoutAndVerifiedReady() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path, thinking: .low)
        for model in [nil, "pi:", "pi:missing/model"] {
            config.model = model
            await #expect(throws: AgentStartFailure.self) {
                _ = try await host.server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard,
                                                        prepare: { _ in Issue.record("checkout before admission") })
            }
            #expect(host.server.state.agents.isEmpty && host.server.state.tabs.isEmpty)
        }
        config.model = "pi:anthropic/claude-opus-4-5"
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        #expect(receipt.openingID == nil)
        #expect(await statuses(receipt.updates) == [.pending, .ready])
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.id == receipt.agentID && agent.engine == nil && agent.model == "anthropic/claude-opus-4-5")
    }

    @Test @MainActor func onlyAnExistingPiConversationCanOmitItsModel() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let setup = host.server.pi
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let id = UUID().uuidString
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, thinking: .low, piSessionID: id)
        await #expect(throws: AgentStartFailure.self) {
            _ = try await host.server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard)
        }
        try #require(PiSessionFile.seedIfMissing(sessionID: id, cwd: space.path, sessionsRoot: setup.sessionsRoot))
        let file = try #require(PiSessionFile.file(sessionID: id, cwd: space.path, sessionsRoot: setup.sessionsRoot))
        let header = try Data(contentsOf: file)
        try (header + Data("{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"low\"}\n".utf8)).write(to: file)
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        #expect(await statuses(receipt.updates) == [.pending, .ready])
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.piSessionID == id && agent.engine == nil && agent.model == nil)
    }

    @Test @MainActor func retryTransfersOnlyUnreadOpeningOnce() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:anthropic/claude-opus-4-5", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        guard case .failed = await statuses(receipt.updates).last else { Issue.record("missed exit"); return }
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let retry = try #require(try await host.server.retryStartup(receipt, launch: launch))
        #expect(retry.sessionID != receipt.sessionID && retry.openingID == receipt.openingID)
        #expect(await statuses(retry.updates) == [.pending, .working])
        #expect(try await host.server.retryStartup(receipt, launch: launch) == nil)
        #expect(try await host.server.retryStartup(retry, launch: launch) == nil)
        let pi = PiAgent(host: host, agent: try #require(host.server.state.agents.first), sessionID: retry.sessionID, log: log)
        // The host also configures goals through a control prompt.
        let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
        #expect(prompts.filter { !$0.hasPrefix(#"/shepherd-goal {"action":"configure","#) } == ["tools:0 first"])
    }

    private func statuses(_ updates: AsyncStream<Status>) async -> [Status] {
        var values: [Status] = []
        for await value in updates { values.append(value) }
        return values
    }

    private func launch(_ host: ScratchServer, _ prompt: String?, env: [String: String] = [:],
                        timeout: TimeInterval = 10) async throws -> (PiAgent, AsyncStream<Status>) {
        let (stream, events) = AsyncStream<Status>.makeStream()
        let opening = OpeningPrompt(prompt, agentID: AgentID())
        let pi = try await PiAgent.launch(on: host, env: env, startup: AgentStartup(opening: opening, events: events, timeout: timeout))
        return (pi, stream)
    }

    @Test func onlyMatchingFirstTurnCounts() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let (pi, events) = try await launch(host, "tools:0 first", env: ["STUB_PI_PROMPT_GATE": "wait"])
        _ = try await pi.waitForStdin("prompt")
        try await pi.thread { thread in
            thread.onUserMessageConsumed?(UUID(), "stale")
            thread.onUserMessageConsumed?(nil, "unknown")
            #expect(thread.startup != nil)
        }
        try Data().write(to: host.dir.appendingPathComponent("wait"))
        #expect(await statuses(events) == [.pending, .working])
        #expect(pi.stdin("prompt").count == 1)
    }

    @Test(arguments: ["exit", "boot", "refuse", "delivery"])
    func failsClosed(_ mode: String) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let env: [String: String] = switch mode {
        case "exit": ["STUB_PI_STARTUP_EXIT": "1"]
        case "boot": ["STUB_PI_STARTUP_GATE": "wait"]
        case "delivery": ["STUB_PI_PROMPT_GATE": "wait"]
        default: [:]
        }
        let (pi, events) = try await launch(host, mode, env: env, timeout: 2)
        let values = await statuses(events)
        guard case .failed(let reason) = values.last else { Issue.record("unexpected \(values)"); return }
        #expect(values == [.pending, .failed(reason)])
        #expect(!reason.isEmpty)
        if mode == "delivery" { #expect(reason.contains("uncertain")) }
        if mode == "refuse" { #expect(reason.contains("refused")) }
        #expect(pi.stdin("prompt").count == (mode == "delivery" || mode == "refuse" ? 1 : 0))
    }

    @Test func startupDialogPausesAndRearmsDeadline() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let (pi, events) = try await launch(host, nil, env: ["STUB_PI_STARTUP_CARD": "1", "STUB_PI_STARTUP_GATE": "wait"], timeout: 1)
        var observer = events.makeAsyncIterator()
        #expect(await observer.next() == .pending)
        #expect(await observer.next() == .needsInput)
        try await Task.sleep(for: .milliseconds(1200))
        try await pi.thread { thread in
            #expect(thread.session.isAlive && thread.startup != nil)
            thread.withdrawDialog(id: "uuid-startup")
        }
        #expect(await observer.next() == .pending)
        guard case .failed = await observer.next() else { Issue.record("deadline did not restart"); return }
        #expect(await observer.next() == nil)
    }

    @Test(arguments: [true, false])
    func stopOrDisconnectEndsObservation(_ shutdown: Bool) async throws {
        let host = try ScratchServer.fresh()
        defer { if !shutdown { host.stop() } }
        let (pi, events) = try await launch(host, "first", env: ["STUB_PI_STARTUP_GATE": "wait"])
        if shutdown { host.stop() } else { host.server.killSession(pi.sessionID) }
        #expect(await statuses(events) == [.pending, .cancelled])
    }
}
