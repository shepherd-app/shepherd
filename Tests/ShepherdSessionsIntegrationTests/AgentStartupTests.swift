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

    private struct Catalog: AgentHarness {
        let id = AgentEngine.kestrel
        let name = "Kestrel"
        let note = "scripted"
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing {
            ModelListing(models: ["fixture/fixture", "other/same", "third/same", "only/plain"], defaultModel: nil, withoutThinking: ["only/plain"])
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: StubPi.command, env: [:])
        }
    }

    @Test @MainActor func validateOnlyExplicitIntentAndPreserveIdentity() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        var parent = Fixture.agent(in: space)
        parent.agent.model = "fixture/fixture"
        try await host.seed(Fixture.workspace([parent], space: space))
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "kestrel:only/plain", thinking: .high)
        let fallback = try await server.admittedLaunch(config)
        #expect(fallback.0.thinking == .off)
        config.requestedThinking = .high
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        config.model = "kestrel:fixture/fixture"
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        config.requestedThinking = nil
        config.model = "kestrel:same"
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        config.model = "fixture/fixture"
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        config.launchEngine = .pi
        #expect(try await server.admittedLaunch(config).1 == .pi)
        config.launchEngine = nil
        config.sideChatOf = parent.agent.id
        config.model = "kestrel:other/same"
        let chat = try await server.admittedLaunch(config)
        #expect(chat.1 == .pi && chat.0.model == parent.agent.model)
    }

    /// A client's picked level is held to; its default is fitted to the model, as an older client's level is.
    @Test @MainActor func onlyAPickedLevelCanRefuseAClientsThread() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: Catalog()]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let threads = hosting { AgentLaunchSettings() }
        var request = RemoteCreateAgentRequest(spaceID: space.id, cwd: nil, model: "kestrel:only/plain", thinking: .high, initialPrompt: "first")
        request.thinkingPicked = true
        await #expect(throws: AgentStartFailure.self) { try await host.server.startRequestedAgent(request, hosting: threads) }
        #expect(host.server.state.agents.isEmpty, "the prompt stays with the client alone")
        request.thinkingPicked = false
        let id = try await host.server.startRequestedAgent(request, hosting: threads)
        #expect(host.server.state.agents.first { $0.id == id }?.thinkingLevel == .off)
    }

    /// Pi and Kestrel both offer the model. The picker's "pi:" row and the level picked beside it reach the launch as chosen.
    @Test @MainActor func anExplicitPiRowAndLevelSurviveADuplicateModelName() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: Catalog()]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let threads = hosting { AgentLaunchSettings() }
        var request = RemoteCreateAgentRequest(spaceID: space.id, cwd: nil, model: "fixture/fixture", thinking: .high, initialPrompt: "first")
        request.thinkingPicked = true
        await #expect(throws: AgentStartFailure.self, "the bare name is either's") {
            try await host.server.startRequestedAgent(request, hosting: threads)
        }
        #expect(host.server.state.agents.isEmpty)
        request.model = "pi:fixture/fixture"
        let id = try await host.server.startRequestedAgent(request, hosting: threads)
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        #expect(agent.runsOnPi && agent.model == "fixture/fixture" && agent.thinkingLevel == .high)
    }

    @Test @MainActor func routeBeforeValidatingEffort() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        var config = NewAgentConfig(spaceID: SpaceID(), workingDirectory: host.dir.path,
                                    model: "fixture/fixture", thinking: .high, launchParent: .pi)
        #expect(try await server.admittedLaunch(config).1 == .pi)
        config.launchPreference = .kestrel
        let (chosen, engine) = try await server.admittedLaunch(config)
        #expect(engine == .kestrel && chosen.requestedThinking == nil)
        config.requestedThinking = .high
        // Pi supports high; Kestrel has unknown levels. Never change accounts to satisfy high.
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        config.launchEngine = .pi
        #expect(try await server.admittedLaunch(config).1 == .pi)
        config.launchEngine = nil
        config.requestedThinking = nil
        config.model = "stub/model-a"
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        config.launchPreference = nil
        config.launchParent = .kestrel
        #expect(try await server.admittedLaunch(config).1 == .pi)
        config.model = "fixture"
        #expect(try await server.admittedLaunch(config).1 == .kestrel)
    }

    @Test @MainActor func provisioningThrowsLeaveNoEmptyRetryOrDuplicate() async throws {
        struct Refused: Error {}
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let id = AgentID()
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: id,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 once")
        await #expect(throws: Refused.self) {
            _ = try await host.server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard,
                                                    mcp: { _, _, _, _, _ in throw Refused() })
        }
        #expect(host.server.state.agents.isEmpty && host.server.state.tabs.isEmpty)
        let cancelled = Task { @MainActor in
            try await host.server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard,
                                                prepare: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(host.server.state.agents.isEmpty && host.server.state.tabs.isEmpty)
        let log = host.dir.appendingPathComponent("opening.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        #expect(await statuses(receipt.updates) == [.pending, .working])
        await #expect(throws: SessionServerError.self) {
            _ = try await host.server.startNewAgent(config, launch: launch, defaultServiceTier: .standard)
        }
        #expect(host.server.state.agents.map(\.id) == [id])
        let pi = PiAgent(host: host, agent: try #require(host.server.state.agents.first), sessionID: receipt.sessionID, log: log)
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == config.initialPrompt }.count == 1)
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

    @Test @MainActor func concurrentRetryStartupClaimsOnce() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("concurrent-retry.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:anthropic/claude-opus-4-5", thinking: .low, initialPrompt: "tools:0 once")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        guard case .failed = await statuses(receipt.updates).last else { Issue.record("missed exit"); return }
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let server = host.server
        async let first = server.retryStartup(receipt, launch: launch)
        async let second = server.retryStartup(receipt, launch: launch)
        let (firstResult, secondResult) = try await (first, second)
        let results = [firstResult, secondResult].compactMap { $0 }
        #expect(results.count == 1, "only one concurrent retry may claim the stopped attempt")
        let winner = try #require(results.first)
        #expect(await statuses(winner.updates) == [.pending, .working])
        let pi = PiAgent(host: host, agent: try #require(host.server.state.agents.first), sessionID: winner.sessionID, log: log)
        let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
        #expect(prompts.filter { !$0.hasPrefix(#"/shepherd-goal {"action":"configure","#) } == ["tools:0 once"])
    }

    /// The kept start's problem, once the attempt is over.
    @MainActor private func problem(_ host: ScratchServer, _ id: AgentID) async throws -> NativeStartProblem {
        try await eventuallyOnMain("can’t start") { host.server.state.agents.first { $0.id == id }?.startPhase == .cantStart }
        guard case .snapshot(let snapshot) = try await host.server.nativeThread(agentID: id, request: .snapshot()) else {
            throw AgentStartFailure(message: "no snapshot")
        }
        return try #require(snapshot.startProblem)
    }

    @MainActor private func hosting(_ launch: @escaping @MainActor () -> AgentLaunchSettings) -> ThreadHosting {
        ThreadHosting(defaults: {
            .init(model: nil, thinking: .low, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: launch, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
    }

    /// A start that fails waits under Needs you with its message; only Retry sends it, once.
    @Test @MainActor func failedStartWaitsForADeliberateRetry() async throws {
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
        let failed = try await problem(host, receipt.agentID)
        #expect(failed.cause == NativeStartCause(reason: .exited, harness: "pi", model: "anthropic/claude-opus-4-5"))
        #expect(failed.holdsMessage == true && failed.exitCode == 1)
        #expect(host.server.state.persisted.agents.allSatisfy { $0.startPhase == nil })

        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        let threads = hosting { settings }
        // Neither a sign-in nor an install sends it.
        await host.server.restartThreadsAwaitingSignIn(hosting: threads) { _, _ in true }
        host.server.harnessInstallationChanged()
        #expect(try await problem(host, receipt.agentID) == failed)

        try await host.server.perform(.restartPi(newConversation: false), on: receipt.agentID, hosting: threads)
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        // A second Retry, as from another client, starts and sends nothing.
        try await host.server.perform(.restartPi(newConversation: false), on: receipt.agentID, hosting: threads)
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        _ = try await pi.waitForStdin("prompt")
        let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }.filter { !$0.hasPrefix("/shepherd-goal ") }
        #expect(prompts == ["tools:0 first"])
    }

    /// The failed start also saved the message for a crash. Retry sends the one it holds, and that copy is not a second
    /// message, whether the new harness is ready before its pane is bound to it or after.
    @Test(arguments: [true, false]) @MainActor
    func aRetriedMessageGoesOnceAndLeavesNoQueuedCopy(readyBeforeBinding: Bool) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        let gate = host.dir.appendingPathComponent("release-pi")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:anthropic/claude-opus-4-5", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        _ = try await problem(host, receipt.agentID)
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.lastPathComponent
        if readyBeforeBinding { try Data().write(to: gate) }

        // Retry's own two steps, with a hold between them.
        let agent = try #require(host.server.state.agents.first), pane = try #require(agent.paneID)
        let (updates, events) = AsyncStream<Status>.makeStream()
        var spawn = AgentSpawn(agent: agent, cwd: host.dir.path, settings: launch)
        spawn.startup = AgentStartup(opening: nil, events: events, waitsForBinding: true, transferredOpeningID: receipt.openingID)
        let info = try #require(try await host.server.spawnAgent(spawn))
        if readyBeforeBinding {
            try await eventually("pi to be ready") { @Sendable [server = host.server] in await server.threadWaitsOnlyForBinding(sessionID: info.id) }
        }
        try await host.server.updatePaneSession(tabID: agent.tabID, paneID: pane, sessionID: info.id)
        if !readyBeforeBinding { try Data().write(to: gate) }

        #expect(await statuses(updates) == [.pending, .working])
        let pi = PiAgent(host: host, agent: agent, sessionID: info.id, log: log)
        let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }.filter { !$0.hasPrefix("/shepherd-goal ") }
        #expect(prompts == ["tools:0 first"])
        let left = try await pi.thread { @Sendable in ($0.items.map(\.entry.text), $0.paused) }
        #expect(left.0 == [], "a queued copy would go again on Resume")
        #expect(!left.1)
    }

    @Test @MainActor func retryChecksTheHarnessBeforeItStarts() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:anthropic/claude-opus-4-5", thinking: .low, initialPrompt: "first")
        let id = try await host.server.startNewAgent(config, launch: launch, defaultServiceTier: .standard)
        _ = try await problem(host, id)
        _ = host.server.harnessOffer.set(["pi": false])
        let threads = hosting { AgentLaunchSettings() }
        try await host.server.perform(.restartPi(newConversation: false), on: id, hosting: threads)
        let off = try await problem(host, id)
        #expect(off.cause?.reason == .off && off.holdsMessage == true)
    }

    @Test @MainActor func stopWhileStartingKeepsTheMessage() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:anthropic/claude-opus-4-5", thinking: .low, initialPrompt: "first")
        let id = try await host.server.startNewAgent(config, launch: launch, defaultServiceTier: .standard)
        #expect(host.server.state.agents.first?.startPhase == .starting)
        let stop = UUID()
        let answer = try await host.server.nativeThread(agentID: id, request: .abort(expectedSessionID: "", generation: "", operationID: stop))
        #expect(answer == .accepted(operationID: stop))
        let stopped = try await problem(host, id)
        #expect(stopped.cause?.reason == .stoppedByPerson && stopped.holdsMessage == true)
    }

    @Test func aStartOutOfTimeSaysSo() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let (pi, events) = try await launch(host, "first", env: ["STUB_PI_STARTUP_GATE": "wait"], timeout: 1)
        _ = await statuses(events)
        let late = try await problem(host, pi.agent.id)
        #expect(late.cause?.reason == .timedOut && late.holdsMessage == true)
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

    @Test func acknowledgedRewriteAndCommandsNeedNoMatchingBubble() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let (_, rewritten) = try await launch(host, "scripted-rewrite", env: ["STUB_PI_REWRITE": "1"])
        #expect(await statuses(rewritten) == [.pending, .working])
        let (_, handled) = try await launch(host, "/session-name info done")
        #expect(await statuses(handled) == [.pending, .handled])
        let (_, failed) = try await launch(host, "/session-name fail boom")
        #expect(await statuses(failed) == [.pending, .failed("boom")])
    }

    @Test func uncertainDeliveryDoesNotKillOrReplayTheTurn() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let (pi, events) = try await launch(host, "late-start", timeout: 1)
        guard case .failed = await statuses(events).last else { Issue.record("expected uncertainty"); return }
        try Data().write(to: host.dir.appendingPathComponent("late-start"))
        _ = try await pi.snapshot("delayed turn still running") { $0.running }
        #expect(pi.stdin("prompt").count == 1)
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
