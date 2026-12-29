import AppKit
import Foundation
import Synchronization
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
        let id: AgentEngine
        var name: String { id == .claude ? "Claude" : "Kestrel" }
        let note = "scripted"
        let thinkingLevels: [String: [String]]?
        var onProbe: @Sendable () -> Void
        var onCommand: @Sendable (String?) -> Void
        var listedModels: [String]
        init(id: AgentEngine = .kestrel, thinkingLevels: [String: [String]]? = nil,
             onProbe: @escaping @Sendable () -> Void = {},
             onCommand: @escaping @Sendable (String?) -> Void = { _ in },
             listedModels: [String] = ["fixture/fixture", "fixture/known", "other/same", "third/same", "only/plain"]) {
            self.id = id
            self.thinkingLevels = thinkingLevels
            self.onProbe = onProbe
            self.onCommand = onCommand
            self.listedModels = listedModels
        }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing {
            onProbe()
            return ModelListing(models: listedModels, defaultModel: nil, withoutThinking: ["only/plain"], thinkingLevels: thinkingLevels)
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            onCommand(launch.thinking?.rawValue)
            return SessionCommand(argv: StubPi.command, env: [
                "SHEPHERD_AGENT_ID": agent.id.rawValue,
            ])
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

    @Test @MainActor func legacyUnpickedAdapterFallbackStaysNilThroughSpawn() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.claude, in: host.dir)
        let received = Mutex<[String?]>([])
        host.server.harnesses = [.claude: Catalog(
            id: .claude,
            thinkingLevels: ["fixture/fixture": [], "fixture/known": ["off", "high"]],
            onCommand: { level in received.withLock { $0.append(level) } })]
        host.server.setHarnesses(["pi": false, "claude": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let threads = hosting { AgentLaunchSettings() }

        // Legacy clients send a fallback effort but omit `thinkingPicked`.
        let legacy = RemoteCreateAgentRequest(spaceID: space.id, cwd: nil, model: "claude:fixture/fixture",
                                              thinking: .medium, initialPrompt: "first")
        let legacyID = try await host.server.startRequestedAgent(legacy, hosting: threads)
        #expect(host.server.state.agents.first { $0.id == legacyID }?.thinkingLevel == nil)
        try await eventuallyOnMain("the adapter spawn to receive no fallback effort") {
            received.withLock { $0.contains(where: { $0 == nil }) }
        }

        var explicit = legacy
        explicit.agentID = AgentID()
        explicit.model = "claude:fixture/known"
        explicit.thinking = .off
        explicit.thinkingPicked = true
        let explicitID = try await host.server.startRequestedAgent(explicit, hosting: threads)
        #expect(host.server.state.agents.first { $0.id == explicitID }?.thinkingLevel == .off)
        try await eventuallyOnMain("the explicit Off choice to reach the adapter spawn") {
            received.withLock { $0.contains("off") }
        }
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

    @Test @MainActor func adapterLaunchKeepsInheritedDefaultSeparateFromExplicitOff() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.claude, in: host.dir)
        let server = host.server
        server.harnesses = [.claude: Catalog(id: .claude, thinkingLevels: ["fixture/fixture": ["off", "high"]])]
        server.setHarnesses(["claude": true])
        let fallback = NewAgentConfig(spaceID: SpaceID(), workingDirectory: host.dir.path,
                                      model: "claude:fixture/fixture", thinking: .high, inheritedThinking: .medium)
        let (plainDefault, engine) = try await server.admittedLaunch(fallback)
        #expect(engine == .claude && plainDefault.thinking == nil)

        var explicit = fallback
        explicit.requestedThinking = .off
        #expect(try await server.admittedLaunch(explicit).0.thinking == .off)
        explicit.requestedThinking = .low
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(explicit) }
    }

    @Test @MainActor func unknownAdapterLevelsStayDistinctFromPlainAndExplicitOff() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.claude, in: host.dir)
        let server = host.server
        // A present-empty per-model list is unknown, not an Off-only model.
        server.harnesses = [.claude: Catalog(id: .claude, thinkingLevels: ["fixture/fixture": []])]
        server.setHarnesses(["claude": true])
        let fallback = NewAgentConfig(spaceID: SpaceID(), workingDirectory: host.dir.path,
                                      model: "claude:fixture/fixture", thinking: .high, inheritedThinking: .medium)
        let (unknown, engine) = try await server.admittedLaunch(fallback)
        #expect(engine == .claude && unknown.thinking == nil)

        var explicit = fallback
        explicit.requestedThinking = .off
        do {
            _ = try await server.admittedLaunch(explicit)
            Issue.record("An explicit level must not be accepted against an unknown catalog")
        } catch let failure as AgentStartFailure {
            #expect(failure.message.contains("hasn’t reported reasoning levels"))
        }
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

    @Test(arguments: [true, false]) @MainActor
    func onlyAnExistingPiConversationCanOmitItsModel(explicit: Bool) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let setup = host.server.pi
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let agentID = AgentID()
        let id = explicit ? UUID().uuidString : agentID.rawValue
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: agentID,
                                    thinking: .low, piSessionID: explicit ? id : nil)
        await #expect(throws: AgentStartFailure.self) {
            _ = try await host.server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard)
        }
        try #require(PiSessionFile.seedIfMissing(sessionID: id, cwd: space.path, sessionsRoot: setup.sessionsRoot))
        let file = try #require(PiSessionFile.file(sessionID: id, cwd: space.path, sessionsRoot: setup.sessionsRoot))
        let header = try Data(contentsOf: file)
        let transcript = header + Data("{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"low\"}\n".utf8)
        try transcript.write(to: file)
        var prepared = false
        await #expect(throws: AgentStartFailure.self) {
            _ = try await host.server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                prepared = true
                try FileManager.default.removeItem(at: file)
            })
        }
        #expect(prepared && host.server.state.agents.isEmpty && host.server.state.tabs.isEmpty)
        #expect(!PiSessionFile.exists(sessionID: id, cwd: space.path, sessionsRoot: setup.sessionsRoot))
        try transcript.write(to: file)
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        #expect(await statuses(receipt.updates) == [.pending, .ready])
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.piSessionID == config.piSessionID && agent.effectivePiSessionID == id)
        #expect(agent.engine == nil && agent.model == nil)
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
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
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
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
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

        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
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
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.lastPathComponent
        if readyBeforeBinding { try Data().write(to: gate) }

        // Retry's own two steps, with a hold between them.
        let agent = try #require(host.server.state.agents.first), pane = try #require(agent.paneID)
        let (updates, events) = AsyncStream<Status>.makeStream()
        var spawn = AgentSpawn(agent: agent, cwd: host.dir.path, settings: launch)
        let claim = try await host.server.authorizeAndBeginRetry(nil, sessionID: receipt.sessionID, agentID: agent.id)
        let retry = try #require(claim.retry)
        let (_, otherEvents) = AsyncStream<Status>.makeStream()
        var wrongOwner = launch.childEnvironment
        wrongOwner["SHEPHERD_AGENT_ID"] = AgentID().rawValue
        let unrelated = try await host.server.createSession(params: CreateSessionParams(
            cwd: space.path, command: StubPi.command, env: wrongOwner, runtime: .rpc),
            startup: AgentStartup(opening: nil, events: otherEvents, waitsForBinding: true, retry: retry))
        await #expect(throws: SessionServerError.self) {
            try await host.server.updatePaneSession(tabID: agent.tabID, paneID: pane, sessionID: unrelated.id)
        }
        host.server.killSession(unrelated.id)
        spawn.startup = AgentStartup(opening: nil, events: events, waitsForBinding: true, retry: retry)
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

    @Test(arguments: ["provider", "model", "thinking", "missingThinking"]) @MainActor
    func retryRequiresTheActualHarnessRoute(_ mismatch: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("drift.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "pi:stub/model-a",
                                    thinking: .low, initialPrompt: "tools:0 held")
        config.requestedThinking = .low
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let first = try await problem(host, id)
        let held = try #require(first.heldOpening)
        let agent = try #require(host.server.state.agents.first)
        let pane = try #require(agent.paneID)
        let pi = PiAgent(host: host, agent: agent, sessionID: held.sessionID, log: log)
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        let matching = launch
        let threads = hosting { matching }
        #expect(await host.server.startThreadPi(id, hosting: threads) == nil)
        let other = try await host.server.createSession(params: CreateSessionParams(
            cwd: space.path, command: StubPi.command, env: matching.childEnvironment, runtime: .rpc))
        await #expect(throws: SessionServerError.self) {
            try await host.server.updatePaneSession(tabID: agent.tabID, paneID: pane, sessionID: other.id)
        }
        host.server.killSession(other.id)
        for stale in [HeldOpening(sessionID: other.id, operationID: held.operationID, revision: held.revision,
                                 operations: held.operations, imageCounts: held.imageCounts),
                      HeldOpening(sessionID: held.sessionID, operationID: UUID(), revision: held.revision,
                                  operations: held.operations, imageCounts: held.imageCounts)] {
            await #expect(throws: RemoteCreateAgentError.self) {
                try await host.server.perform(.restartPi(newConversation: false, retry: stale), on: id, hosting: threads)
            }
        }
        #expect(try await problem(host, id).heldOpening == held)
        switch mismatch {
        case "provider": launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"other","id":"model-a"}"#
        case "model": launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-b"}"#
        case "thinking": launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "high"
        default: launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = ""
        }
        let drift = launch
        try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                      on: id, hosting: hosting { drift })
        let failed = try await problem(host, id)
        let current = try #require(failed.heldOpening)
        #expect(failed.cause?.reason == .routeMismatch)
        #expect(current.sessionID != held.sessionID && current.operationID == receipt.openingID)
        #expect(!pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 held" })
        try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: current),
                                      on: id, hosting: threads)
        try await eventuallyOnMain("matching Retry delivers the held operation") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 held" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 held" }.count == 1)
    }

    @Test(arguments: ["legacy", "resume", "resumeWithModel"]) @MainActor
    func retryRestoresLegacyRoute(_ source: String) async throws {
        try await checkResumedRetry(source: source)
    }

    @Test(arguments: [
        #"{"id":"vendor/model-a"}"#, #"{"provider":"stub"}"#,
        #"{"provider":"","id":"vendor/model-a"}"#, #"{"provider":"stub","id":""}"#,
        #"{"provider":"  ","id":"vendor/model-a"}"#, #"{"provider":"stub","id":"  "}"#,
        #"{"provider":"","id":""}"#
    ]) @MainActor
    func retryRejectsIncompleteModel(_ report: String) async throws {
        try await checkResumedRetry(source: "resume", invalidModel: report)
    }

    @MainActor private func checkResumedRetry(source: String, invalidModel: String? = nil) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let id = AgentID()
        let resume = source != "legacy"
        if resume {
            let root = host.server.pi.sessionsRoot
            try #require(PiSessionFile.seedIfMissing(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
            let file = try #require(PiSessionFile.file(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
            var history = try Data(contentsOf: file) + Data("{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"low\"}\n".utf8)
            if source == "resumeWithModel" {
                history.append(Data("{\"type\":\"model_change\",\"provider\":\"stub\",\"modelId\":\"model-a\"}\n".utf8))
            }
            try history.write(to: file)
        }
        let log = host.dir.appendingPathComponent("retry.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path,
                                   "STUB_PI_SESSION_ID": id.rawValue, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: id,
                                    model: resume ? nil : "model-a", thinking: .low, initialPrompt: "tools:0 retained")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let first = try await problem(host, id)
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.model == config.model)
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"other","id":"model-a"}"#
        if let invalidModel {
            launch.childEnvironment["STUB_PI_STATE_MODEL"] = invalidModel
        } else if source == "resume" {
            launch.childEnvironment["STUB_PI_SESSION_ID"] = "another"
        }
        let wrong = launch
        try await host.server.perform(.restartPi(newConversation: false, retry: first.heldOpening),
                                      on: id, hosting: hosting { wrong })
        try await eventuallyOnMain("retry settles") { host.server.state.agents.first?.startPhase != .starting }
        try #require(host.server.state.agents.first?.startPhase == .cantStart)
        let rejected = try await problem(host, id)
        #expect(rejected.cause?.reason == .routeMismatch)
        #expect(rejected.heldOpening?.operationID == receipt.openingID)
        #expect(!pi.stdin("prompt").contains { $0["message"] as? String == config.initialPrompt })
        launch.childEnvironment["STUB_PI_SESSION_ID"] = id.rawValue
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        if invalidModel != nil {
            launch.childEnvironment["STUB_PI_STATE_MODEL"] = #"{"provider":"stub","id":"vendor/model-a"}"#
        }
        let matching = launch
        try await host.server.perform(.restartPi(newConversation: false, retry: rejected.heldOpening),
                                      on: id, hosting: hosting { matching })
        try await eventuallyOnMain("matching route") {
            pi.stdin("prompt").contains { $0["message"] as? String == config.initialPrompt }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == config.initialPrompt }.count == 1)
    }

    @Test(arguments: [ThinkingLevel.low, .off]) @MainActor
    func rejectedRetryPreservesEffort(_ level: ThinkingLevel) async throws {
        let host = try isolatedHost()
        var restarted: ScratchServer?
        defer { (restarted ?? host).stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("retry.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "pi:stub/model-a",
                                    thinking: level, initialPrompt: "tools:0 retained")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        var failed = try await problem(host, id)
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        host.server.setHarnesses(["kestrel": true])
        let pick = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = pick else { Issue.record("pick refused"); return }
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.thinkingLevel == level)
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        for attempt in 1...3 {
            let gate = host.dir.appendingPathComponent("release-\(attempt)")
            host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
                "STUB_PI_LOG": log.path, "STUB_PI_STARTUP_GATE": gate.lastPathComponent,
                "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#,
                "STUB_PI_STATE_THINKING_LEVELS": attempt == 1 ? #"["high"]"# : #"["off","low","high"]"#,
                "STUB_PI_REPORTED_THINKING": attempt == 3 ? level.rawValue : "high"])]
            try await host.server.perform(.restartPi(newConversation: false, retry: failed.heldOpening),
                                          on: id, hosting: hosting { .init() })
            try Data().write(to: gate)
            try await eventuallyOnMain("retry settles") { host.server.state.agents.first?.startPhase != .starting }
            #expect(host.server.state.agents.first?.thinkingLevel == level)
            if attempt < 3 {
                #expect(try host.persisted().agents.first?.thinkingLevel == level)
                guard host.server.state.agents.first?.startPhase == .cantStart else {
                    Issue.record("incompatible retry served"); return
                }
                failed = try await problem(host, id)
                #expect(failed.cause?.reason == .routeMismatch && failed.heldOpening?.operationID == receipt.openingID)
                #expect(!pi.stdin("prompt").contains { $0["message"] as? String == config.initialPrompt })
            }
        }
        try await eventuallyOnMain("matching effort") {
            pi.stdin("prompt").contains { $0["message"] as? String == config.initialPrompt }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == config.initialPrompt }.count == 1)
        host.stop(keepFiles: true)
        restarted = try ScratchServer(dir: host.dir, pi: host.server.pi)
        #expect(restarted?.server.state.agents.first?.thinkingLevel == level)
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
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let opening = try #require(receipt.openingID)
        let conflict = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: opening))
        guard case .failure("operation_conflict", _) = conflict else { Issue.record("Stop reused the opening ID"); return }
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

    @Test @MainActor func preparationCannotReplaceSelectionButCanMovePane() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: AgentID(),
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 once")
        let changes: [(inout Agent) -> Void] = [
            { $0.engine = .kestrel }, { $0.model = "unlisted/model" },
            { $0.thinkingLevel = .high }, { $0.piSessionID = UUID().uuidString }
        ]
        var preparations = 0
        for change in changes {
            await #expect(throws: AgentStartFailure.self) {
                _ = try await server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard, prepare: { id in
                    preparations += 1
                    var agent = try #require(server.state.agents.first { $0.id == id })
                    change(&agent)
                    try await server.updateAgent(agent)
                })
            }
            #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
        }
        let folder = host.dir.appendingPathComponent("prepared")
        let log = host.dir.appendingPathComponent("prompt.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        let receipt = try await server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard, prepare: { id in
            preparations += 1
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(#"{"sessionIdFromArgs": true}"#.utf8).write(to: folder.appendingPathComponent("stub-pi-startup.json"))
            // Replace both references atomically: a dangling pane is never valid persisted state.
            var state = server.state
            let agent = try #require(state.agents.firstIndex { $0.id == id })
            let tab = try #require(state.tabs.firstIndex { $0.id == state.agents[agent].tabID })
            let pane = LeafPane(cwd: folder.path, agentID: id)
            state.tabs[tab].layout = .leaf(pane)
            state.agents[agent].paneID = pane.id
            try await server.putState(state)
        })
        #expect(preparations == changes.count + 1)
        #expect(await statuses(receipt.updates) == [.pending, .working])
        let agent = try #require(server.state.agents.first)
        #expect(agent.effectivePiSessionID == receipt.agentID.rawValue)
        #expect(PiSessionFile.exists(sessionID: agent.effectivePiSessionID, cwd: folder.path, sessionsRoot: server.pi.sessionsRoot))
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == config.initialPrompt }.count == 1)
    }

    @Test @MainActor func harnessProbesAfterSyncAndCannotLaunchAfterSecondRotation() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let synced = host.dir.appendingPathComponent("synced")
        server.harnesses = [.kestrel: Catalog(onProbe: {
            #expect(FileManager.default.fileExists(atPath: synced.path))
        })]
        server.setHarnesses(["kestrel": true])
        server.afterCredentialFenceForTests = {
            do { try Data().write(to: synced) } catch { Issue.record(error) }
            server.invalidateHarnessModels(.kestrel)
        }
        defer { server.afterCredentialFenceForTests = nil }
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "kestrel:only/plain", thinking: .off)
        var prepared = false
        await #expect(throws: AgentStartFailure.self) {
            _ = try await server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                prepared = true
            })
        }
        #expect(prepared && server.state.agents.isEmpty && server.state.tabs.isEmpty)
    }

    private final class PartialDeletion: FleetSecurityKeychain {
        enum Failure: Error { case fallback }
        let failRead: Bool
        let primaryDeleted = Mutex(false)
        let beforeDelete: @Sendable () -> Void

        init(failRead: Bool, beforeDelete: @escaping @Sendable () -> Void) {
            self.failRead = failRead
            self.beforeDelete = beforeDelete
        }

        func read(service: String, account: String) throws -> String? {
            if account == "fallback", failRead { throw Failure.fallback }
            return "fixture"
        }

        func write(_ value: String?, service: String, account: String) throws {
            #expect(value == nil)
            if account == "fallback" { throw Failure.fallback }
            beforeDelete()
            primaryDeleted.withLock { $0 = true }
        }
    }

    @Test(arguments: ["file", "fallbackRead", "fallbackDelete"]) @MainActor
    func queuedLaunchCannotOvertakeFleetWriteInvalidation(_ operation: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "kestrel:only/plain", thinking: .off)
        let id = AgentID()
        let admission = try await server.launchAdmission(config, id: id)
        var (agent, tab, pane) = admission.config.thread(id: id, in: server.state, defaultServiceTier: .standard)
        agent.engine = admission.engine
        try await server.addAgent(agent, withTab: tab)
        let fence = LaunchFence(agent: agent, pane: pane, key: try #require(admission.key), resume: nil, kestrelResume: admission.kestrelResume)
        try fence.check(in: server.state, offer: server.harnessOffer)
        let auth = host.dir.appendingPathComponent("account.json")
        let exclusions = host.dir.appendingPathComponent("excluded.json")
        let params = CreateSessionParams(cwd: space.path, command: StubPi.command, runtime: .rpc)
        let refused: Bool = await withCheckedContinuation { result in
            server.queue.async {
                // FleetMaterializer's write runs in this turn. The launch is already next;
                // a revision bump dispatched by onWrite would run too late.
                server.queue.async {
                    do {
                        _ = try server.launchOnQueue(params: params, resuming: nil, startup: nil, fence: fence)
                        result.resume(returning: false)
                    } catch {
                        result.resume(returning: error is AgentStartFailure)
                    }
                }
                if operation != "file" {
                    let fake = PartialDeletion(failRead: operation == "fallbackRead") {
                        #expect(throws: AgentStartFailure.self) { try fence.check(in: server.state, offer: server.harnessOffer) }
                    }
                    let entry = FleetSecurityKeychainEntry(engine: .kestrel, id: "fixture", service: "fixture",
                                                           account: "primary", fallbackAccounts: ["fallback"], exclusionNames: [])
                    let source = FleetSecurityKeychainSource(keychain: fake, exclusions: exclusions, entries: [entry],
                                                             offer: server.harnessOffer) { entry in
                        server.invalidateHarnessModels(entry.engine)
                    }
                    #expect(throws: PartialDeletion.Failure.self) { try source.write(entry.unit, nil, origin: "fixture") }
                    #expect(fake.primaryDeleted.withLock { $0 })
                    return
                }
                let source = FleetHarnessAuthSource(file: auth, kind: .kestrelOpenAI, exclusions: exclusions) {
                    server.harnessAuthSyncWrote(.kestrel)
                }
                let value = Data(#"{"registration":{"id":"fixture"},"tokens":{"access":"rotated"}}"#.utf8)
                do { try source.write(FleetHarnessAuthSource.Kind.kestrelOpenAI.unit, value, origin: "fixture") }
                catch { Issue.record(error) }
            }
        }
        #expect(refused)
        if operation == "file" { #expect(FileManager.default.fileExists(atPath: auth.path)) }
        #expect(await server.listSessions().isEmpty)
    }

    @Test @MainActor func synchronizedRotationInvalidatesProbeBeforeSpawn() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let auth = server.pi.files.directory.appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(at: auth.deletingLastPathComponent(), withIntermediateDirectories: true)
        let exclusions = host.dir.appendingPathComponent("excluded.json")
        server.afterCredentialFenceForTests = {
            let source = FleetCredentialsSource(file: auth, kind: .providers, exclusions: exclusions)
            let generation = server.state.agents.isEmpty ? "before" : "after"
            do {
                try source.write("credential:fixture", Data(#"{"type":"api_key","key":"\#(generation)"}"#.utf8), origin: "fixture")
            } catch { Issue.record(error) }
        }
        defer { server.afterCredentialFenceForTests = nil }
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "pi:stub/model-a", thinking: .low)
        var sawFirstWrite = false
        await #expect(throws: AgentStartFailure.self) {
            _ = try await server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                sawFirstWrite = try String(contentsOf: auth, encoding: .utf8).contains("before")
            })
        }
        #expect(sawFirstWrite)
        let sawRotation = try String(contentsOf: auth, encoding: .utf8).contains("after")
        #expect(sawRotation)
        #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
    }

    @Test(arguments: [true, false]) @MainActor
    func explicitResumeCannotBecomeFreshWithDefaults(withDefaultModel: Bool) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let model: String? = withDefaultModel ? "pi:anthropic/claude-opus-4-5" : nil
        let hosting = ThreadHosting(defaults: {
            .init(model: model, thinking: .low, serviceTier: .standard, worktreeBaseMode: .fresh, worktreeFetchBeforeCreate: false)
        }, launch: { .init() }, shell: { fatalError() })
        let id = AgentID()
        let session = UUID().uuidString
        let root = server.pi.sessionsRoot
        var request = RemoteCreateAgentRequest(spaceID: space.id, cwd: space.path, model: nil, thinking: nil, initialPrompt: nil)
        request.agentID = id
        request.piSessionID = session
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: id,
                                    model: model, thinking: .low, piSessionID: session)
        func refused() async {
            await #expect(throws: AgentStartFailure.self) { try await server.startRequestedAgent(request, hosting: hosting) }
            await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
            #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
            #expect(await server.listSessions().isEmpty)
            #expect(!PiSessionFile.exists(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
        }
        await refused()
        #expect(!PiSessionFile.exists(sessionID: session, cwd: space.path, sessionsRoot: root))
        try #require(PiSessionFile.seedIfMissing(sessionID: session, cwd: space.path, sessionsRoot: root))
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: space.path, sessionsRoot: root))
        let header = try Data(contentsOf: file)
        await refused()
        #expect(try Data(contentsOf: file) == header)
        let invalidBlocks = [
            "\"\"",
            #"" \t\n""#,
            #"[{"type":"text","text":""},{"type":"text","text":"  "}]"#,
            #"[{"type":"unknown_block"}]"#,
            #"[{}]"#,
            #"[{"type":"text","text":" "},{"type":"bogus","value":1}]"#,
            #"[{"type":"image"}]"#,
            #"[{"type":"image","mimeType":"image/png"}]"#,
            #"[{"type":"image","mimeType":"image/png","data":""}]"#,
            #"[{"type":"image","mimeType":"image/png","data":"not-base64!"}]"#,
            #"[{"type":"image","mimeType":"","data":"AQ=="}]"#,
            #"[{"type":"image","mimeType":"text/plain","data":"AQ=="}]"#,
            #"[{"type":"image","mimeType":"image/png","sha256":""}]"#,
            #"[{"type":"thinking","thinking":"  "}]"#,
            #"[{"type":"toolCall","id":"c1","name":" "}]"#,
        ]
        let validNontextBlocks = [
            #"[{"type":"text","text":" "},{"type":"image","mimeType":"image/png","data":"AQ=="}]"#,
            #"[{"type":"toolCall","id":"c1","name":"bash","arguments":{"command":"ls"}}]"#,
            #"[{"type":"thinking","thinking":"checking state"}]"#,
        ]
        for type in ["message", "custom_message"] {
            func event(_ content: String) -> String {
                type == "message"
                    ? #"{"type":"message","message":{"role":"user","content":\#(content)}}"#
                    : #"{"type":"custom_message","content":\#(content)}"#
            }
            func transcript(_ events: [String]) -> Data {
                header + Data((events.joined(separator: "\n") + "\n").utf8)
            }
            for invalid in invalidBlocks {
                let bytes = transcript([event(invalid)])
                try bytes.write(to: file)
                await refused()
                #expect(try Data(contentsOf: file) == bytes)
            }
            for valid in validNontextBlocks {
                try transcript([event(valid)]).write(to: file)
                let admission = try await server.launchAdmission(config, id: id)
                #expect(admission.resume?.file == file && admission.engine == .pi)
            }
            // A blank or unknown-only first row must not hide later genuine history.
            try transcript([event("\"\""), event(#"[{"type":"unknown_block"}]"#), event(#""later genuine content""#)]).write(to: file)
            let laterText = try await server.launchAdmission(config, id: id)
            #expect(laterText.resume?.file == file && laterText.engine == .pi)

            try transcript([event(#"[{"type":"image","mimeType":"image/png"}]"#), event(validNontextBlocks[1])]).write(to: file)
            let laterNontext = try await server.launchAdmission(config, id: id)
            #expect(laterNontext.resume?.file == file && laterNontext.engine == .pi)
        }
        // A new thread may reserve its own identifier without requesting a resume.
        request.piSessionID = nil
        if withDefaultModel {
            let created = try await server.startRequestedAgent(request, hosting: hosting)
            #expect(created == id && server.state.agents.first?.model == "anthropic/claude-opus-4-5")
        } else {
            await #expect(throws: AgentStartFailure.self) { try await server.startRequestedAgent(request, hosting: hosting) }
            #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
        }
    }

    @Test @MainActor func resumeRequiresValidHistoryAndOriginalFile() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let id = AgentID()
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: id, thinking: .low)
        let root = server.pi.sessionsRoot
        try #require(PiSessionFile.seedIfMissing(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
        let file = try #require(PiSessionFile.file(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
        let header = try Data(contentsOf: file)
        for invalid in ["\n", "  \n", "{\"type\":\"message\",", "{\"type\":\"message\"}\n", "{}\n"] {
            try (header + Data(invalid.utf8)).write(to: file)
            await #expect(throws: AgentStartFailure.self) {
                _ = try await server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard,
                                                   prepare: { _ in Issue.record("invalid history reached preparation") })
            }
        }
        let event = Data("{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"low\"}\n".utf8)
        let otherHeader = Data("{\"type\":\"session\",\"id\":\"other\"}\n".utf8)
        try (otherHeader + event).write(to: file)
        await #expect(throws: AgentStartFailure.self) { try await server.admittedLaunch(config) }
        let transcript = header + event
        try transcript.write(to: file)
        var replaced = false
        await #expect(throws: AgentStartFailure.self) {
            _ = try await server.startNewAgent(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                try transcript.write(to: file, options: .atomic)
                replaced = true
            })
        }
        #expect(replaced && server.state.agents.isEmpty && server.state.tabs.isEmpty)
        #expect(await server.listSessions().isEmpty)
    }

    @Test(arguments: ["remove", "replace", "rewrite", "unchanged", "explicitHeader"]) @MainActor
    func resumeRetryNeverTransfersOpeningToAnotherConversation(_ mutation: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let id = AgentID()
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: id,
                                    model: mutation == "explicitHeader" ? "pi:anthropic/claude-opus-4-5" : nil,
                                    thinking: .low, initialPrompt: "tools:0 retained",
                                    piSessionID: mutation == "explicitHeader" ? id.rawValue : nil)
        let root = server.pi.sessionsRoot
        try #require(PiSessionFile.seedIfMissing(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
        let file = try #require(PiSessionFile.file(sessionID: id.rawValue, cwd: space.path, sessionsRoot: root))
        let header = try Data(contentsOf: file)
        let history = header + Data("{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"low\"}\n".utf8)
        try history.write(to: file)
        let log = host.dir.appendingPathComponent("retry-input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path, "STUB_PI_SESSION_ID": id.rawValue]
        let receipt = try await server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        guard case .failed = await statuses(receipt.updates).last else { Issue.record("missed exit"); return }
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        let original = try #require(server.state.agents.first)
        let pi = PiAgent(host: host, agent: original, sessionID: receipt.sessionID, log: log)
        switch mutation {
        case "explicitHeader": try header.write(to: file)
        case "remove": try FileManager.default.removeItem(at: file)
        case "replace": try history.write(to: file, options: .atomic)
        case "rewrite":
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"high\"}\n".utf8))
        default:
            let retry = try #require(try await server.retryStartup(receipt, launch: launch))
            #expect(retry.openingID == receipt.openingID)
            #expect(await statuses(retry.updates) == [.pending, .working])
            #expect(pi.stdin("prompt").filter { $0["message"] as? String == config.initialPrompt }.count == 1)
            return
        }
        await #expect(throws: AgentStartFailure.self) { try await server.retryStartup(receipt, launch: launch) }
        #expect(server.state.tabs.first?.layout.firstLeaf.sessionID == receipt.sessionID)
        #expect(pi.stdin("prompt").isEmpty)
        if mutation == "remove" { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        if mutation == "explicitHeader" { #expect(try Data(contentsOf: file) == header) }
    }

    @Test @MainActor func admittedAgentConsumesItsAdmissionWithoutReprobing() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let reservedID = AgentID()
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: reservedID,
                                    model: "kestrel:other/same", thinking: .high)
        let admission = try await server.launchAdmission(config, id: reservedID)
        #expect(admission.engine == .kestrel && admission.key != nil && admission.resume == nil)
        // A re-resolution now would find no such model: the commit must consume
        // the carried admission, not re-probe it. (A context-options metadata
        // read may still occur; it authorizes nothing.)
        var relisted = Catalog()
        relisted.listedModels = ["gone/gone"]
        server.harnesses = [.kestrel: relisted]
        let receipt = try await server.startAdmittedAgent(admission, id: reservedID, launch: .init(), defaultServiceTier: .standard)
        #expect(receipt.agentID == reservedID)
        #expect(receipt.fence?.key == admission.key)
        let agent = try #require(server.state.agents.first { $0.id == reservedID })
        #expect(agent.engine == .kestrel && agent.model == "other/same" && agent.thinkingLevel == .high)
        #expect(await statuses(receipt.updates).first == .pending)
    }

    @Test @MainActor func admittedAgentRejectsStaleAuthority() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let reservedID = AgentID()
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: reservedID,
                                    model: "kestrel:other/same", thinking: .high)
        let admission = try await server.launchAdmission(config, id: reservedID)
        // The account changes after preflight: the carried authority must fail
        // closed instead of re-probing under the new account.
        server.harnessOffer.invalidate(.kestrel)
        do {
            try await server.startAdmittedAgent(admission, id: reservedID, launch: .init(), defaultServiceTier: .standard)
            Issue.record("Started on stale authority")
        } catch let failure as AgentStartFailure {
            #expect(failure.message == "The folder, harness or sign-in changed while starting. Try again.")
        }
        #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
    }

    @Test @MainActor func admittedPiLaunchToleratesSettingsChurnButNotAuthChange() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        func freshConfig(_ id: AgentID) -> NewAgentConfig {
            NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: id,
                           model: "pi:anthropic/claude-opus-4-5", thinking: .low)
        }
        // Another launch's settings management between preflight and commit moves
        // the full identity on, but the account authority still holds: commit.
        let firstID = AgentID()
        let first = try await server.launchAdmission(freshConfig(firstID), id: firstID)
        let settingsURL = server.pi.files.settings
        var settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]) ?? [:]
        settings["w260probe"] = UUID().uuidString
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            .write(to: settingsURL, options: .atomic)
        #expect(first.key?.current(on: server.harnessOffer) == false)
        #expect(first.key?.authorityCurrent(on: server.harnessOffer) == true)
        let receipt = try await server.startAdmittedAgent(first, id: firstID, launch: .init(), defaultServiceTier: .standard)
        #expect(receipt.agentID == firstID)
        // A changed sign-in between preflight and commit still fails closed.
        let secondID = AgentID()
        let second = try await server.launchAdmission(freshConfig(secondID), id: secondID)
        try Data(#"{"rotated":true}"#.utf8).write(to: server.harnessOffer.piAuthFile, options: .atomic)
        do {
            try await server.startAdmittedAgent(second, id: secondID, launch: .init(), defaultServiceTier: .standard)
            Issue.record("Started on a changed sign-in")
        } catch let failure as AgentStartFailure {
            #expect(failure.message == "The folder, harness or sign-in changed while starting. Try again.")
        }
        #expect(server.state.agents.count == 1)
    }

    @Test @MainActor func admittedPiResumeRejectsChangedTranscript() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let root = server.pi.sessionsRoot
        let session = UUID().uuidString
        try #require(PiSessionFile.seedIfMissing(sessionID: session, cwd: space.path, sessionsRoot: root))
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: space.path, sessionsRoot: root))
        let header = try Data(contentsOf: file)
        let line = #"{"id":"m1","type":"message","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}"# + "\n"
        try (header + Data(line.utf8)).write(to: file)
        let reservedID = AgentID()
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, reservedAgentID: reservedID, thinking: .low, piSessionID: session)
        let admission = try await server.launchAdmission(config, id: reservedID)
        #expect(admission.engine == .pi && admission.resume != nil)
        try FileManager.default.removeItem(at: file)
        do {
            try await server.startAdmittedAgent(admission, id: reservedID, launch: .init(), defaultServiceTier: .standard)
            Issue.record("Started on a changed transcript")
        } catch let failure as AgentStartFailure {
            #expect(failure.message == "The original Pi conversation changed or is no longer available.")
        }
        #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
    }

    @Test @MainActor func contradictoryHarnessAndMissingPiSessionRefuses() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "kestrel:fixture/fixture",
                                    thinking: .high, piSessionID: "ghost-session")
        do {
            try await server.launchAdmission(config, id: AgentID())
            Issue.record("Admitted a contradictory launch")
        } catch let failure as AgentStartFailure {
            #expect(failure.message == "The original Pi conversation is missing or has no usable history, so it can’t start on Kestrel.")
        }
        #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
    }

    @Test @MainActor func usableTranscriptProceedsOnExplicitHarness() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        server.harnesses = [.kestrel: Catalog()]
        server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let session = UUID().uuidString
        try #require(PiSessionFile.seedIfMissing(sessionID: session, cwd: space.path, sessionsRoot: server.pi.sessionsRoot))
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: space.path, sessionsRoot: server.pi.sessionsRoot))
        let header = try Data(contentsOf: file)
        let line = #"{"id":"m1","type":"message","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}"# + "\n"
        try (header + Data(line.utf8)).write(to: file)
        // Forks, side chats and hand-offs seed the new harness from this transcript.
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "kestrel:fixture/fixture",
                                    thinking: .high, piSessionID: session)
        let admission = try await server.launchAdmission(config, id: AgentID())
        #expect(admission.engine == .kestrel && admission.resume?.file == file)
    }

    @Test @MainActor func canceledStartThrowsCancellationAndLeavesNothing() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.claude, in: host.dir)
        let server = host.server
        server.harnesses = [.claude: StubbedHarness(id: .claude)]
        server.setHarnesses(["pi": false, "claude": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "claude:fixture/fixture",
                                    thinking: .medium)
        let task = Task {
            try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
        #expect(await server.listSessions().isEmpty)
        // Clean recovery: the same start works right after.
        _ = try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        #expect(server.state.agents.count == 1)
        #expect(!(await server.listSessions().isEmpty))
    }

    @Test(arguments: ["signOut", "change", "unchanged"]) @MainActor
    func codexAdmissionBindsAuthFileThroughSpawn(_ mutation: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.codex, in: host.dir)
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        server.harnesses = [.codex: StubbedHarness(id: .codex)]
        server.setHarnesses(["pi": false, "codex": true])
        // Signed in, with contents no check ever reads.
        let auth = server.harnessOffer.codexAuthFile
        try FileManager.default.createDirectory(at: auth.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"opaque\":\"sign-in\"}".utf8).write(to: auth)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "codex:fixture/fixture",
                                    thinking: .medium)
        let id = AgentID()
        let admission = try await server.launchAdmission(config, id: id)
        var (agent, tab, pane) = admission.config.thread(id: id, in: server.state, defaultServiceTier: .standard)
        agent.engine = admission.engine
        try await server.addAgent(agent, withTab: tab)
        let fence = LaunchFence(agent: agent, pane: pane, key: try #require(admission.key), resume: nil, kestrelResume: admission.kestrelResume)
        try fence.check(in: server.state, offer: server.harnessOffer)
        switch mutation {
        case "signOut": try FileManager.default.removeItem(at: auth)
        case "change": try Data("{\"opaque\":\"another-sign-in-with-longer-bytes\"}".utf8).write(to: auth)
        default: break
        }
        // No revision invalidation: the stamp alone must reject a changed sign-in.
        let params = CreateSessionParams(cwd: space.path, command: StubPi.command, runtime: .rpc)
        let launched: Bool = await withCheckedContinuation { result in
            server.queue.async {
                do {
                    _ = try server.launchOnQueue(params: params, resuming: nil, startup: nil, fence: fence)
                    result.resume(returning: true)
                } catch {
                    result.resume(returning: !(error is AgentStartFailure))
                }
            }
        }
        #expect(launched == (mutation == "unchanged"))
        #expect((await server.listSessions().isEmpty) == (mutation != "unchanged"))
    }

    @Test @MainActor func requestedSeedIsConsumedWhenCurrent() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.claude, in: host.dir)
        let server = host.server
        let stub = StubbedHarness(id: .claude)
        let seeds = stub.seedSeen
        server.harnesses = [.claude: stub]
        server.setHarnesses(["pi": false, "claude": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let session = UUID().uuidString
        try #require(PiSessionFile.seedIfMissing(sessionID: session, cwd: space.path, sessionsRoot: server.pi.sessionsRoot))
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: space.path, sessionsRoot: server.pi.sessionsRoot))
        let line = #"{"id":"m1","type":"message","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}"# + "\n"
        try (Data(contentsOf: file) + Data(line.utf8)).write(to: file)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "claude:fixture/fixture",
                                    thinking: .medium, piSessionID: session)
        _ = try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        let seed = seeds.withValue { $0 }
        #expect(seed != nil)
        if let seed { #expect(FileManager.default.fileExists(atPath: seed.path)) }
        #expect(server.state.agents.count == 1)
        #expect(!(await server.listSessions().isEmpty))
    }

    @Test @MainActor func seedConsumptionVerifiesRequestedProof() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let session = UUID().uuidString
        let root = server.pi.sessionsRoot
        try #require(PiSessionFile.seedIfMissing(sessionID: session, cwd: space.path, sessionsRoot: root))
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: space.path, sessionsRoot: root))
        let header = try Data(contentsOf: file)
        let line = #"{"id":"m1","type":"message","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}"# + "\n"
        try (header + Data(line.utf8)).write(to: file)
        var agent = Fixture.agent(in: space).agent
        agent.piSessionID = session
        let proof = try #require(PiResume.capture(session: session, cwd: space.path, root: root))
        // Current proof seeds; no proof with no file seeds nothing, quietly.
        #expect(try await server.seedFromPi(agent: agent, cwd: space.path, requiring: proof) != nil)
        try FileManager.default.removeItem(at: file)
        #expect(try await server.seedFromPi(agent: agent, cwd: space.path) == nil)
        // A stale proof refuses: a read of one conversation must never seed as another.
        let other = #"{"id":"m9","type":"message","message":{"role":"user","content":[{"type":"text","text":"a different conversation entirely"}]}}"# + "\n"
        try (header + Data(other.utf8)).write(to: file)
        await #expect(throws: AgentStartFailure.self) {
            _ = try await server.seedFromPi(agent: agent, cwd: space.path, requiring: proof)
        }
    }

    @Test(arguments: ["delete", "replace"]) @MainActor
    func staleRequestedSeedRefusesInsteadOfStartingFresh(_ mutation: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        try RefusedStartTests.install(.claude, in: host.dir)
        let server = host.server
        server.harnesses = [.claude: StubbedHarness(id: .claude)]
        server.setHarnesses(["pi": false, "claude": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let session = UUID().uuidString
        try #require(PiSessionFile.seedIfMissing(sessionID: session, cwd: space.path, sessionsRoot: server.pi.sessionsRoot))
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: space.path, sessionsRoot: server.pi.sessionsRoot))
        let header = try Data(contentsOf: file)
        let line = #"{"id":"m1","type":"message","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}"# + "\n"
        try (header + Data(line.utf8)).write(to: file)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "claude:fixture/fixture",
                                    thinking: .medium, piSessionID: session)
        await #expect(throws: AgentStartFailure.self) {
            _ = try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                if mutation == "delete" {
                    try FileManager.default.removeItem(at: file)
                } else {
                    let other = #"{"id":"m2","type":"message","message":{"role":"user","content":[{"type":"text","text":"a different conversation entirely"}]}}"# + "\n"
                    try (header + Data(other.utf8)).write(to: file)
                }
            })
        }
        #expect(server.state.agents.isEmpty && server.state.tabs.isEmpty)
        #expect(await server.listSessions().isEmpty)
    }

    /// A cross-harness pick on a stopped card stages the choice without moving or sending: the
    /// hold stays intact under Needs you, and the reviewed Retry starts the picked harness and
    /// sends the held message exactly once.
    @Test @MainActor func crossHarnessPickOnAStoppedCardStagesForRetry() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let dead = PiAgent(host: host, agent: try #require(host.server.state.agents.first { $0.id == id }),
                           sessionID: receipt.sessionID, log: log)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        #expect(host.server.state.agents.first { $0.id == id }?.startPhase == .cantStart)
        #expect(try await problem(host, id).heldOpening == held)
        #expect(dead.stdin("prompt").isEmpty, "nothing sends before the explicit Retry")
        let moving = try await host.server.enqueue { @Sendable [server = host.server] in server.harnessSwitches[id] != nil }
        #expect(!moving)
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// A Retry reviewed before the held set changed stays refused after a staged pick: the
    /// choice waits with the hold, and the fresh identity sends every held message once.
    @Test @MainActor func stagedPickKeepsStaleRetryRefused() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        let stale = HeldOpening(sessionID: held.sessionID, operationID: UUID(), revision: held.revision,
                                operations: held.operations, imageCounts: held.imageCounts)
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        do {
            try await host.server.perform(.restartPi(newConversation: false, retry: stale), on: id, hosting: hosting { settings })
            Issue.record("stale retry went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("stale"))
        }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(try await problem(host, id).heldOpening == held)
        try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    private func previewClient(_ host: ScratchServer) async throws -> RemoteHostClient {
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        let port = try host.server.startRemoteListener(port: 0, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient()
        _ = try await client.connect(host: "127.0.0.1", port: port, token: token, clientName: "review")
        return client
    }

    private func png(width: Int) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 4096,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    @Test(arguments: ["hidden", "mixed", "binding", "delivery"])
    @MainActor func heldRetryRechecksReview(_ change: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent, "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path, model: "pi:stub/model-a",
                                    thinking: .low, initialPrompt: change == "mixed" ? "tools:0 first" : nil)
        let receipt = try await server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID, operation = UUID()
        let sender = try await previewClient(host)
        defer { sender.disconnect() }
        guard case .accepted = try await sender.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: operation, text: "tools:0 private", delivery: .followUp))
        else { Issue.record("send refused"); return }
        guard case .accepted = try await server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        try await eventuallyOnMain("failed start") { server.state.agents.first?.startPhase == .cantStart }
        let pi = PiAgent(host: host, agent: try #require(server.state.agents.first), sessionID: receipt.sessionID, log: log)
        // Keep the real remote connection and fingerprint. Toggle just its live grant.
        let allowed = Locked(true)
        let key = SessionServer.WaitingForPiSendKey(agentID: id, operationID: operation)
        try await server.enqueue { @Sendable in
            let grant = try #require(server.waitingForPiAuthorizations[key])
            server.waitingForPiAuthorizations[key] = .init(fingerprint: grant.fingerprint,
                check: { allowed.current && grant.check() })
        }
        let hidden = change == "hidden" || change == "mixed"
        allowed.withValue { $0 = !hidden }
        let page = try #require(try await sender.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let card = try #require(page.startProblem)
        if hidden {
            #expect(!page.provisional.contains { $0.operationID == operation })
            #expect(card.heldOpening?.operations?.contains(operation) != true)
            allowed.withValue { $0 = true }
        }
        if change != "delivery" { launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil }
        let settings = launch
        let threads = hosting {
            if change == "binding" { allowed.withValue { $0 = false } }
            return settings
        }
        if hidden {
            for retry in [card.heldOpening, nil] {
                await #expect(throws: RemoteCreateAgentError.self) {
                    try await server.perform(.restartPi(newConversation: false, model: config.model, retry: retry),
                                             on: id, hosting: threads)
                }
            }
        } else {
            try await server.perform(.restartPi(newConversation: false, model: config.model, retry: card.heldOpening), on: id, hosting: threads)
            if change == "delivery" {
                allowed.withValue { $0 = false }
                try Data().write(to: gate)
            }
            try await eventuallyOnMain("revoked retry kept its input") { server.state.agents.first?.startPhase == .cantStart }
            allowed.withValue { $0 = true }
        }
        // Binding may have booted the harness and configured goals. No user prompt may go.
        let prompts = pi.stdin("prompt").compactMap { $0["message"] as? String }
        #expect(prompts.filter { !$0.hasPrefix(#"/shepherd-goal {"action":"configure","#) }.isEmpty)
        if hidden { #expect(pi.stdin("prompt").isEmpty) }
        let fresh = try #require(try await sender.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let held = try #require(fresh.startProblem?.heldOpening)
        #expect(held.operations == fresh.provisional.compactMap(\.operationID))
        #expect(held.operations?.last == operation)
        try await server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                 on: id, hosting: hosting { settings })
        try await eventuallyOnMain("reviewed send delivered") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 private" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 private" }.count == 1)
    }

    @Test(arguments: ["malformed", "mislabeled", "oversized"])
    @MainActor func heldRetryRefusesUnreadable(_ kind: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait", "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let image: NativeImage = switch kind {
        case "malformed": NativeImage(mimeType: "image/png", data: Data("bad png".utf8))
        case "mislabeled": NativeImage(mimeType: "image/jpeg", data: ThreadImagesTests.png())
        default: NativeImage(mimeType: "image/png", data: try png(width: 4097))
        }
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path, model: "pi:stub/model-a",
                                    thinking: .low, initialPrompt: "tools:0 pictured", initialImages: [image])
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let pi = PiAgent(host: host, agent: try #require(host.server.state.agents.first), sessionID: receipt.sessionID, log: log)
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        let settings = launch
        for retry in [held, nil] {
            do {
                try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: retry),
                                              on: id, hosting: hosting { settings })
                Issue.record("unreadable image was accepted")
                return
            } catch let error as RemoteCreateAgentError {
                #expect(error.message.contains("image") && error.message.contains("again"))
            }
        }
        #expect(try await problem(host, id).heldOpening == held)
        #expect(pi.stdin("prompt").isEmpty)
    }

    @Test @MainActor func heldPreviewInspectsImageHeaders() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let boundary = try png(width: 4096)
        let images = [NativeImage(mimeType: "image/png", data: Data("invalid".utf8)),
                      NativeImage(mimeType: "image/png", data: try png(width: 4097)),
                      NativeImage(mimeType: "image/jpeg", data: boundary),
                      NativeImage(mimeType: "image/png", data: boundary)]
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "pictures", initialImages: images)
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let revision = try #require(held.revision)
        let client = try await previewClient(host)
        defer { client.disconnect() }
        let snapshot = try #require(try await client.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let blocks = try #require(snapshot.provisional.first).blocks.filter { $0.kind == .unsupportedImage }
        try #require(blocks.count == 4)
        for index in images.indices {
            let ref = "held|\(revision.uuidString)|\(held.operationID.uuidString)|\(index)"
            let result = try await client.nativeThread(agentID: id, request: .image(
                expectedSessionID: snapshot.piSessionID, imageID: ref, offset: 0))
            if index == 3 {
                #expect(blocks[index].imageID == ref)
                guard case .imageChunk(let chunk) = result else { Issue.record("boundary PNG refused"); return }
                #expect(chunk.data == boundary.prefix(NativeImage.chunkBytes))
            } else {
                #expect(blocks[index].imageID == nil)
                #expect(result.failureCode == NativeImageCode.unknown)
            }
        }
    }

    @Test(arguments: ["plain", "escaped", "envelope", "normal"])
    @MainActor func heldPreviewFitsRemoteEnvelope(_ kind: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low)
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let client = try await previewClient(host)
        defer { client.disconnect() }
        let texts = ["a", "b"].map { prefix in
            switch kind {
            case "plain": String(repeating: prefix, count: 550_000)
            case "envelope": String(repeating: prefix, count: NDJSON.maxPayloadBytes / 2 - 64)
            case "escaped": prefix + String(repeating: "🌲\"\\\n", count: 55_000)
            default: prefix + "🌲\"\\\n"
            }
        }
        let operations = [UUID(), UUID()]
        for (operation, text) in zip(operations, texts) {
            guard case .accepted = try await client.nativeThread(agentID: id, request: .send(
                expectedSessionID: "", generation: "", operationID: operation, text: text, delivery: .followUp)) else {
                Issue.record("valid send refused"); return
            }
        }
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        #expect(held.operations == operations)
        let result = try await client.nativeThread(agentID: id, request: .snapshot())
        #expect(result.failureCode != "too_large")
        guard case .snapshot(let page) = result else { Issue.record("missing remote card"); return }
        #expect(page.startProblem?.heldOpening == held)
        let frame = try NDJSON.encode(RemoteReply.nativeThread(id: Int.min, result: result))
        #expect(frame.count - 1 <= NDJSON.maxPayloadBytes)
        if kind == "normal" {
            #expect(!page.clipped)
            #expect(page.provisional.map(\.operationID) == operations)
            #expect(page.provisional.map { $0.blocks.first?.text } == texts)
            try await host.server.authorizeRetry(held, sessionID: held.sessionID, agentID: id)
        } else {
            #expect(page.clipped && page.clips?.live == 1)
            #expect(page.startProblem?.lines.last?.contains("do not fit") == true)
            #expect(page.provisional.map(\.operationID) == [operations[0]])
            #expect(page.provisional.first?.blocks.first?.text == texts[0])
            await #expect(throws: RemoteCreateAgentError.self) {
                try await host.server.authorizeRetry(held, sessionID: held.sessionID, agentID: id)
            }
            #expect(try await problem(host, id).heldOpening == held)
        }
    }

    @Test @MainActor func failedStartProjectsEveryHeldMessageAndImage() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent]
        let image = NativeImage(mimeType: "image/png", data: ThreadImagesTests.png(), name: "/private/secret-name.png")
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first", initialImages: [image])
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        // No snapshot while it starts (`native_starting`): the follow-up is held without one.
        let second = UUID()
        let sender = try await previewClient(host)
        defer { sender.disconnect() }
        guard case .accepted = try await sender.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: second,
            text: "tools:0 second", delivery: .followUp, images: [image, image])) else { Issue.record("follow-up not held"); return }
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let opening = try #require(receipt.openingID)
        #expect(held.operations == [opening, second] && held.imageCounts == [1, 2])
        let snap = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(snap.provisional.map(\.operationID) == [opening, second])
        #expect(snap.provisional.map { $0.blocks.first?.text } == ["tools:0 first", "tools:0 second"])
        let revision = try #require(held.revision).uuidString
        let firstRefs = snap.provisional.first?.blocks.compactMap(\.imageID) ?? []
        #expect(firstRefs == ["held|\(revision)|\(opening.uuidString)|0"])
        let secondRefs = try #require(snap.provisional.last).blocks.compactMap(\.imageID)
        #expect(secondRefs == [0, 1].map { "held|\(revision)|\(second.uuidString)|\($0)" })
        let encoded = String(decoding: try JSONEncoder().encode(snap), as: UTF8.self)
        #expect(!encoded.contains("secret-name") && !encoded.contains(image.data.base64EncodedString()))
        let block = try #require(snap.provisional.first?.blocks.first { $0.imageID != nil })
        #expect(block.mimeType == "image/png" && (block.byteCount ?? 0) > 0)
        let read = NativeThreadRequest.image(expectedSessionID: snap.piSessionID, imageID: try #require(secondRefs.last), offset: 0)
        guard case .imageChunk = try await host.server.nativeThread(agentID: id, request: read) else {
            Issue.record("authorized attachment missing"); return
        }
        for request in [read, .snapshot()] {
            let refused = try await host.server.nativeThreadAuthorized(agentID: id, request: request, authorization: { false })
            #expect(refused.failureCode != nil)
        }
        let other = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        guard case .accepted = try await host.server.nativeThread(agentID: other.agentID, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        _ = try await problem(host, other.agentID)
        let foreign = try #require(try await host.server.nativeThread(agentID: other.agentID, request: .snapshot()).snapshotValue)
        let wrongThread = try await sender.nativeThread(agentID: other.agentID, request: .image(
            expectedSessionID: foreign.piSessionID, imageID: try #require(secondRefs.last), offset: 0))
        #expect(wrongThread.failureCode == NativeImageCode.unknown)
        sender.disconnect()
        try await eventually("sender grant expired") { @Sendable in
            try await host.server.nativeThread(agentID: id, request: read).failureCode == NativeImageCode.unknown
        }
        let after = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(after.provisional.map(\.operationID) == [opening])
    }

    /// A held image fetches over the wire for review, and the reviewed identity authorizes
    /// the Retry; a stale identity is refused instead of sending a set nobody reviewed.
    @Test @MainActor func retryReviewsEveryAttachmentOverTheWire() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let gate = host.dir.appendingPathComponent("boot")
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent, "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let png = ThreadImagesTests.png(bytes: NativeImage.chunkBytes + 100)
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 pictured",
                                    initialImages: [NativeImage(mimeType: "image/png", data: png, name: "shot.png")])
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: UUID())) else { Issue.record("stop refused"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let client = try await previewClient(host)
        defer { client.disconnect() }
        let shown = try #require(try await client.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let imageID = try #require(shown.provisional.flatMap(\.blocks).compactMap(\.imageID).first)
        var offset = 0, total = Int.max, bytes = Data()
        while offset < total {
            let result = try await client.nativeThread(agentID: id, request: .image(
                expectedSessionID: shown.piSessionID, imageID: imageID, offset: offset))
            guard case .imageChunk(let chunk) = result else { Issue.record("no chunk: \(result)"); return }
            try #require(!chunk.data.isEmpty && chunk.data.count <= NativeImage.chunkBytes)
            #expect(chunk.offset == offset && chunk.imageID == imageID)
            total = chunk.totalBytes
            offset += chunk.data.count
            bytes += chunk.data
        }
        #expect(bytes == png)
        let revision = try #require(held.revision).uuidString
        for (session, ref, start) in [(shown.piSessionID, imageID, -1), (shown.piSessionID, imageID, total),
                                      ("other", imageID, 0), (shown.piSessionID, imageID + "1", 0),
                                      (shown.piSessionID, imageID.replacingOccurrences(of: revision, with: UUID().uuidString), 0)] {
            let refused = try await client.nativeThread(agentID: id, request: .image(expectedSessionID: session, imageID: ref, offset: start))
            #expect(refused.failureCode == NativeImageCode.unknown)
        }
        let original = try #require(host.server.state.agents.first { $0.id == id })
        var moved = original
        moved.movedTo = MovedTo(hostID: UUID(), hostName: "other", at: 1, moveID: UUID())
        try await host.server.updateAgent(moved)
        let hidden = try await client.nativeThread(agentID: id, request: .image(
            expectedSessionID: shown.piSessionID, imageID: imageID, offset: 0))
        #expect(hidden.failureCode == NativeImageCode.unknown)
        await #expect(throws: RemoteHostClientError.self) {
            _ = try await client.nativeThread(agentID: id, request: .snapshot())
        }
        try await host.server.updateAgent(original)
        let settings = launch
        let stale = HeldOpening(sessionID: held.sessionID, operationID: UUID(), revision: held.revision,
                                operations: held.operations, imageCounts: held.imageCounts)
        do {
            try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: stale),
                                          on: id, hosting: hosting { settings })
            Issue.record("stale retry went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("stale"))
        }
        #expect(try await problem(host, id).heldOpening == held)
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        let retrySettings = launch
        try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                      on: id, hosting: hosting { retrySettings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the pictured message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 pictured" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 pictured" }.count == 1)
        let expired = try await client.nativeThread(agentID: id, request: .image(
            expectedSessionID: shown.piSessionID, imageID: imageID, offset: 0))
        #expect(expired.failureCode == NativeImageCode.unknown)
    }

    /// A staged pick doesn't launder an unreviewable hold: Retry still refuses page elements
    /// with the reason and the remedy, and the hold stays intact.
    @Test @MainActor func stagedPickKeepsUnreviewableHoldRefused() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let element = BrowserElement(page: "https://example.test", selector: "main", label: "main", width: 10, height: 10)
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: UUID(),
            text: "tools:0 with elements", delivery: .followUp, browserElements: [element])) else {
            Issue.record("element send not held"); return
        }
        let stop = UUID()
        let stopped = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: stop))
        guard case .accepted = stopped else { Issue.record("stop refused: \(stopped)"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        let settings = launch
        do {
            try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                          on: id, hosting: hosting { settings })
            Issue.record("payload retry went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("page elements"))
            #expect(error.message.contains("Delete this thread"))
        }
        #expect(try await problem(host, id).heldOpening == held)
    }

    /// A same-harness pick on a stopped card stages too: a legacy bare Retry then sends the
    /// single fresh hold once, on the picked model.
    @Test @MainActor func sameHarnessPickOnAStoppedCardStagesForLegacyRetry() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "stub/model-b"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        #expect(host.server.state.agents.first { $0.id == id }?.model == "stub/model-b")
        #expect(try await problem(host, id).heldOpening == held)
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-b"}"#
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        try await host.server.perform(.restartPi(newConversation: false), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.model == "stub/model-b")
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// A stopped thread holding nothing still moves at once on a cross-harness pick: staging
    /// only ever holds back content Retry hasn't sent.
    @Test @MainActor func crossHarnessPickWithoutAHoldStillMovesAtOnce() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        _ = try await pi.waitForStdin("prompt")
        _ = try await pi.snapshot("settled") { @Sendable in $0.running == false }
        let pid = try await host.server.enqueue { @Sendable [server = host.server] in
            try #require(server.rpcThread(forAgent: id)).session.processIdentifier
        }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("stopped") { @Sendable [server = host.server] in
            try await server.nativeThread(agentID: id, request: .snapshot()).snapshotValue?.startProblem?.kind == .stopped
        }
        let moved = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = moved else { Issue.record("move refused: \(moved)"); return }
        // Serving again with no problem; the stub reports its own model, so the move reads
        // off the agent record.
        _ = try await pi.snapshot("serving on the picked harness") { @Sendable in $0.startProblem == nil && !$0.piSessionID.isEmpty }
        #expect(host.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
    }

    /// A pick while the thread still starts is refused retryably: the starting pi keeps its
    /// harness, and the held opening stays with it.
    @Test @MainActor func pickWhileStartingIsRefusedUntilItServes() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        #expect(host.server.state.agents.first?.startPhase == .starting)
        let refused = try await host.server.nativeThread(agentID: receipt.agentID, request: .setModel(
            expectedSessionID: "", generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .failure(let code, _) = refused, code == "busy" else {
            Issue.record("starting pick not refused retryably: \(refused)"); return
        }
        #expect(host.server.state.agents.first?.engine == nil)
        #expect(host.server.state.agents.first?.model == "stub/model-a")
    }

    /// A staged pick must name the held attempt it reviewed: another session, another
    /// generation, or half the fences is stale, and the record and the hold stay untouched.
    /// The card's own fences stage.
    @Test @MainActor func stagedPickNeedsTheHeldAttemptsFences() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let fences = [("nope", "1"), (held.sessionID.rawValue, "1"), ("nope", HeldOpening.cardGeneration),
                      (held.sessionID.rawValue, ""), ("", HeldOpening.cardGeneration)]
        for (expected, generation) in fences {
            let refused = try await host.server.nativeThread(agentID: id, request: .setModel(
                expectedSessionID: expected, generation: generation, operationID: UUID(), model: "kestrel:fixture/fixture"))
            guard case .failure(let code, _) = refused, code == "stale_session" else {
                Issue.record("stale pick not refused: \(refused)"); return
            }
        }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == nil)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "stub/model-a")
        #expect(try await problem(host, id).heldOpening == held)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(
            expectedSessionID: held.sessionID.rawValue, generation: HeldOpening.cardGeneration,
            operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("fenced pick not staged: \(staged)"); return }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
    }

    /// A staged operation answers the same when asked again; the same operation reused
    /// with another choice conflicts and is refused, leaving the stage and hold intact.
    @Test @MainActor func stagedPickDeduplicatesItsOperationAndRejectsConflicts() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let operation = UUID()
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: operation, model: "kestrel:fixture/fixture"))
        guard case .accepted(let first) = staged, first == operation else {
            Issue.record("pick not staged: \(staged)"); return
        }
        let replayed = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: operation, model: "kestrel:fixture/fixture"))
        guard case .accepted(let second) = replayed, second == operation else {
            Issue.record("replay answered differently: \(replayed)"); return
        }
        let conflicted = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: operation, model: "kestrel:other/other"))
        guard case .failure(let code, _) = conflicted, code == "stale_session" else {
            Issue.record("conflict not refused: \(conflicted)"); return
        }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        #expect(try await problem(host, id).heldOpening == held)
    }

    /// A newer pick restages over an older one, as a newer move does: changing back before
    /// Retry runs the latest reviewed choice, sending the held message once.
    @Test @MainActor func newerPickRestagesOverAnOlderOne() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let first = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = first else { Issue.record("first pick not staged: \(first)"); return }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        let second = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "pi:stub/model-a"))
        guard case .accepted = second else { Issue.record("second pick not staged: \(second)"); return }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == nil)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "stub/model-a")
        #expect(try await problem(host, id).heldOpening == held)
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.engine == nil, "the reviewed choice runs, not the superseded stage")
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// A pick racing Retry's replacement loses retryably: Retry validated the hold and its
    /// engine isn't bound yet, so the choice it reviewed is what starts and sends once.
    @Test @MainActor func pickDuringRetryPreBindIsRefused() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        // Retry takes the hold without spawning yet: the pick races nothing, and pre-bind
        // is entered deterministically. The spawn below then follows perform's own steps.
        let admitted = try await host.server.authorizeAndBeginRetry(held, sessionID: held.sessionID, agentID: id)
        #expect(admitted.admitted)
        let raced = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "pi:stub/model-b"))
        guard case .failure(let code, _) = raced, code == "busy" else {
            Issue.record("pre-bind pick not refused retryably: \(raced)"); return
        }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        let (identity, choice) = try await host.server.enqueue { @Sendable [server = host.server] in
            (server.heldIdentity(held.sessionID), server.stagedModelPicks[id]?.model)
        }
        #expect(identity == held && choice == "fixture/fixture", "the refused pick disturbs nothing")
        // Hold the replacement before it serves: its gate file appears only after the pick.
        let gate = host.dir.appendingPathComponent("release-retry")
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.lastPathComponent
        let settings = launch
        let threads = hosting { settings }
        let started = Task {
            await host.server.retryUnboundStart(id)
            _ = try await host.server.startBoundThread(id, hosting: threads, retry: admitted.retry)
        }
        try Data().write(to: gate)
        try await started.value
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// Retry runs the reviewed choice: when the agent record no longer carries the staged
    /// pick, or the Retry names another model, it refuses instead of sending held content
    /// on an engine nobody reviewed.
    @Test @MainActor func retryRefusesWhenTheReviewedChoiceChanged() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        // The choice changes out from under the reviewed Retry.
        try await host.server.enqueue { @Sendable [server = host.server] in
            try server.mutateState {
                guard let index = $0.agents.firstIndex(where: { $0.id == id }) else { return }
                $0.agents[index].engine = nil
                $0.agents[index].model = "stub/model-a"
            }
        }
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        do {
            try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
            Issue.record("changed-choice retry went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("model changed"))
        }
        // Restoring the reviewed choice lets a Retry naming another model be told apart: it
        // contradicts the stage, so it is refused too.
        try await host.server.enqueue { @Sendable [server = host.server] in
            try server.mutateState {
                guard let index = $0.agents.firstIndex(where: { $0.id == id }) else { return }
                $0.agents[index].engine = .kestrel
                $0.agents[index].model = "fixture/fixture"
            }
        }
        do {
            try await host.server.perform(.restartPi(newConversation: false, model: "other/other", retry: held),
                                          on: id, hosting: hosting { settings })
            Issue.record("contradicting-model retry went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("model changed"))
        }
        #expect(try await problem(host, id).heldOpening == held)
        try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// A staged choice is on the agent record, so it survives a restart alongside the crash-safe
    /// held opening: a fresh reviewed Retry starts the picked harness and sends the held message
    /// once, and a fresh follow-up message goes once.
    @Test @MainActor func stagedChoiceSurvivesARestart() async throws {
        let host = try isolatedHost()
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let preCrashHeld = try #require(try await problem(host, id).heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); host.stop(); return }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        host.stop(keepFiles: true)

        let dir = host.dir
        let setup = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let next = try ScratchServer(dir: dir, pi: setup)
        defer { next.stop() }
        next.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        next.server.setHarnesses(["kestrel": true])
        #expect(next.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(next.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        let revived = try #require(try await problem(next, id).heldOpening)
        #expect(revived.sessionID != preCrashHeld.sessionID, "restart issues a fresh Retry identity")
        var retryLaunch = AgentLaunchSettings()
        retryLaunch.childEnvironment = ["STUB_PI_LOG": log.path]
        let settings = retryLaunch
        await #expect(throws: RemoteCreateAgentError.self) {
            try await next.server.perform(.restartPi(newConversation: false, retry: preCrashHeld), on: id, hosting: hosting { settings })
        }
        try await next.server.perform(.restartPi(newConversation: false, retry: revived), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { next.server.state.agents.first?.startPhase == nil }
        let agent = try #require(next.server.state.agents.first { $0.id == id })
        let session = try #require(next.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: next, agent: agent, sessionID: session, log: log)
        _ = try await pi.snapshot("serving on the picked harness") { @Sendable in $0.startProblem == nil && !$0.piSessionID.isEmpty }
        try await eventuallyOnMain("the revived held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
        let snapshot = try await pi.snapshot("settled") { @Sendable in $0.running == false }
        let left = try await pi.thread { @Sendable in $0.items.map(\.entry.text) }
        #expect(left == [], "no duplicate queued copy after the held opening delivered")
        let sent = try await next.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: snapshot.piSessionID, generation: snapshot.generation,
            operationID: UUID(), text: "tools:0 again", delivery: .followUp))
        guard case .accepted = sent else { Issue.record("fresh send refused: \(sent)"); return }
        try await eventuallyOnMain("the fresh message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 again" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 again" }.count == 1)
    }

    /// Two reviewed Retries racing pre-bind start one engine: the second coalesces onto the
    /// first, answering success without spawning, and neither disturbs the staged choice or
    /// the hold. The held message sends exactly once. A legitimate later Retry after the
    /// replacement fails still starts a fresh engine.
    @Test @MainActor func twoReviewedRetriesDuringPreBindStartOneEngine() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        let spawns = Locked(0)
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#],
            starting: { spawns.withValue { $0 += 1 } })]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        // Hold the replacement before it serves: it stays alive (so a late second Retry
        // still finds a live session) while both Retries serialize in either order: one is
        // admitted, the other coalesces, and neither disturbs the reviewed choice or hold.
        let gate = host.dir.appendingPathComponent("release-duplicate-retry")
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.lastPathComponent
        let settings = launch
        let threads = hosting { settings }
        let first = Task { try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: threads) }
        let second = Task { try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: threads) }
        try await first.value
        try await second.value
        try Data().write(to: gate)
        #expect(spawns.current == 1, "one actual spawn for two reviewed retries")
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        #expect(agent.engine == .kestrel && agent.model == "fixture/fixture", "the reviewed choice runs unclobbered")
        let consumed = try await host.server.enqueue { @Sendable [server = host.server] in server.stagedModelPicks[id] == nil }
        #expect(consumed, "the bind consumes the stage it ran")
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
        // The replacement fails after serving: a legitimate later Retry still starts fresh.
        host.server.killSession(session)
        try await eventually("replacement to die") { @Sendable [server = host.server] in
            await server.sessionInfo(sessionID: session)?.isAlive != true
        }
        try await host.server.perform(.restartPi(newConversation: false), on: id, hosting: threads)
        try await eventually("fresh engine to start", timeout: .seconds(30)) { @Sendable [spawns] in spawns.current == 2 }
        _ = try await pi.snapshot("serving again") { @Sendable in $0.startProblem == nil && !$0.piSessionID.isEmpty }
    }

    /// A Retry names the model choice its card reviewed: after another client stages its
    /// own, the stale choice is refused, the stage stands, and a Retry without a choice
    /// follows the current one and sends once.
    @Test @MainActor func retryWithASupersededReviewedModelIsRefused() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        host.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_REPORTED_THINKING": "low",
            "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#])]
        host.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        // Another client stages its choice first, with its card's own fences.
        let staged = try await host.server.nativeThread(agentID: id, request: .setModel(
            expectedSessionID: held.sessionID.rawValue, generation: HeldOpening.cardGeneration,
            operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        // This client's card still reviews its own model: naming it is stale now.
        do {
            try await host.server.perform(.restartPi(newConversation: false, model: "stub/model-a", retry: held),
                                          on: id, hosting: hosting { settings })
            Issue.record("superseded-choice retry went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("model changed"))
        }
        #expect(host.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(host.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        #expect(try await problem(host, id).heldOpening == held)
        // Without naming a choice, Retry follows the current one and sends once.
        try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// A bare Retry names no reviewed set: on a multi-message hold it is refused as
    /// unreviewed, leaving the hold for a reviewed Retry to send.
    @Test @MainActor func bareRetryOnAMultiMessageHoldIsRefusedAsUnreviewed() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: UUID(),
            text: "tools:0 second", delivery: .followUp)) else {
            Issue.record("second send not held"); return
        }
        let stop = UUID()
        let stopped = try await host.server.nativeThread(agentID: id, request: .abort(
            expectedSessionID: "", generation: "", operationID: stop))
        guard case .accepted = stopped else { Issue.record("stop refused: \(stopped)"); return }
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        #expect(held.operations?.count == 2)
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        let settings = launch
        do {
            try await host.server.perform(.restartPi(newConversation: false), on: id, hosting: hosting { settings })
            Issue.record("bare retry on two held messages went")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("reviewed first"))
        }
        #expect(try await problem(host, id).heldOpening == held)
        try Data().write(to: gate)
        try await host.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
    }

    /// An older client's same-harness pick (a model without the reviewed identity) still
    /// Retries a reviewable hold: it proceeds and sends once on the named model.
    @Test @MainActor func modelOnlyRetryWithoutIdentityStillSendsOnce() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("input.log")
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        _ = try await problem(host, id)
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-b"}"#
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        let settings = launch
        try await host.server.perform(.restartPi(newConversation: false, model: "stub/model-b"), on: id, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// A remote client's opening is staged before its agent exists: a cold crash before dispatch
    /// revives it under a fresh Retry identity (rejecting stale pre-crash Retry), and a fresh
    /// reviewed Retry sends it once.
    @Test @MainActor func remoteCreationStagesItsOpening() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let settings = launch
        let request = RemoteCreateAgentRequest(spaceID: space.id, cwd: nil, model: "pi:stub/model-a",
                                               thinking: .low, initialPrompt: "tools:0 retain")
        let id = try await host.server.startRequestedAgent(request, hosting: hosting { settings })
        let preCrashSession = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let copy = try makeScratchDirectory("restart")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let restarted = try ScratchServer(dir: copy, pi: setup)
        defer { restarted.stop() }
        let saved = try await problem(restarted, id)
        let held = try #require(saved.heldOpening)
        #expect(held.sessionID != preCrashSession, "restart mints a fresh pane session so pre-crash Retry is stale")
        #expect(held.operations == [held.operationID] && held.imageCounts == [0])
        let stalePreCrash = HeldOpening(sessionID: preCrashSession, operationID: held.operationID,
                                        revision: held.revision, operations: held.operations, imageCounts: held.imageCounts)
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_LOG"] = copy.appendingPathComponent("input.log").path
        let retrySettings = launch
        await #expect(throws: RemoteCreateAgentError.self) {
            try await restarted.server.perform(.restartPi(newConversation: false, model: request.model, retry: stalePreCrash),
                                               on: id, hosting: hosting { retrySettings })
        }
        try await restarted.server.perform(.restartPi(newConversation: false, model: request.model, retry: held),
                                           on: id, hosting: hosting { retrySettings })
        try await eventuallyOnMain("started") { restarted.server.state.agents.first?.startPhase == nil }
        let log = copy.appendingPathComponent("input.log")
        let agent = try #require(restarted.server.state.agents.first)
        let session = try #require(restarted.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: restarted, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the staged opening") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 retain" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 retain" }.count == 1)
    }

    /// A cold crash during checkout (after `addWithStagedOpening`, before pane binding when
    /// `leaf.sessionID == nil`) still revives the held opening under a fresh Retry identity and
    /// sends it once on fresh reviewed Retry.
    @Test @MainActor func crashBeforePaneBindingRevivesStagedOpening() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let enteredPrepare = Locked(false)
        let (waitPrepare, releasePrepare) = AsyncStream<Void>.makeStream()
        defer { releasePrepare.finish() }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 checkout")
        let id = AgentID()
        var seeded = config
        seeded.reservedAgentID = id
        let creation = Task { @MainActor in
            try? await host.server.startNewAgentWithReceipt(seeded, launch: launch, defaultServiceTier: .standard, prepare: { _ in
                enteredPrepare.withValue { $0 = true }
                for await _ in waitPrepare { break }
            })
        }
        defer { creation.cancel() }
        try await eventuallyOnMain("prepare entered") { enteredPrepare.current }
        #expect(host.server.state.tabs.first?.layout.leaves.first?.sessionID == nil)

        let copy = try makeScratchDirectory("restart-prebind")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        releasePrepare.finish()
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let restarted = try ScratchServer(dir: copy, pi: setup)
        defer { restarted.stop() }
        let saved = try await problem(restarted, id)
        let held = try #require(saved.heldOpening)
        #expect(held.operations == [held.operationID] && held.imageCounts == [0])

        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_LOG"] = copy.appendingPathComponent("input.log").path
        let retrySettings = launch
        try await restarted.server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                           on: id, hosting: hosting { retrySettings })
        try await eventuallyOnMain("started") { restarted.server.state.agents.first?.startPhase == nil }
        let log = copy.appendingPathComponent("input.log")
        let agent = try #require(restarted.server.state.agents.first)
        let session = try #require(restarted.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: restarted, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the staged opening") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 checkout" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 checkout" }.count == 1)
    }

    /// Sends held while starting are staged as accepted: a crash revives every one, in order,
    /// and Retry sends each exactly once.
    @Test @MainActor func sendsWhileStartingSurviveACrash() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let opening = try #require(receipt.openingID)
        let second = UUID()
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: second,
            text: "tools:0 second", delivery: .followUp)) else { Issue.record("follow-up not held"); return }
        let staged = try #require(try AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery")).checkpoint(for: id))
        #expect(staged.pending.map(\.entry.id) == [opening, second])
        #expect(staged.unreadOpenings == [opening, second])
        let copy = try makeScratchDirectory("restart")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let restarted = try ScratchServer(dir: copy, pi: setup)
        defer { restarted.stop() }
        let saved = try await problem(restarted, id)
        let held = try #require(saved.heldOpening)
        #expect(held.operations == [opening, second] && held.imageCounts == [0, 0])
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_LOG"] = copy.appendingPathComponent("input.log").path
        let retrySettings = launch
        try await restarted.server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                           on: id, hosting: hosting { retrySettings })
        try await eventuallyOnMain("started") { restarted.server.state.agents.first?.startPhase == nil }
        let log = copy.appendingPathComponent("input.log")
        let agent = try #require(restarted.server.state.agents.first)
        let session = try #require(restarted.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: restarted, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("ordered delivery") {
            pi.stdin("prompt").compactMap { $0["message"] as? String }.filter { $0.hasPrefix("tools:0") } == ["tools:0 first", "tools:0 second"]
        }
    }

    /// A client's chosen creation id is idempotent on both `createAgent` and `startThread`:
    /// retrying the same draft after a lost reply lands on the first attempt's thread instead
    /// of failing or duplicating it.
    @Test @MainActor func retriedCreationIdLandsOnTheSameThread() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let settings = launch
        host.server.serveThreads(hosting { settings })
        let path = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        defer { client.disconnect() }
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        let chosen = AgentID()
        let proof = CreationProof()
        let first = try await client.createAgent(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a",
                                                 thinking: .low, initialPrompt: "tools:0 once", agentID: chosen, proof: proof)
        #expect(first == chosen)
        let original = try #require(host.server.state.agents.first { $0.id == chosen })
        #expect(proof.matches(original))
        let second = try await client.createAgent(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a",
                                                  thinking: .low, initialPrompt: "tools:0 once", agentID: chosen, proof: CreationProof(existing: original))
        #expect(second == chosen)
        #expect(host.server.state.agents.filter { $0.id == chosen }.count == 1)

        let localChosen = AgentID()
        let start = RemoteThreadStart(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a", thinking: .low,
                                      initialPrompt: "tools:0 local once", agentID: localChosen)
        let localFirst = try await client.startThread(start)
        #expect(localFirst == localChosen)
        let localSecond = try await client.startThread(start)
        #expect(localSecond == localChosen)
        #expect(host.server.state.agents.filter { $0.id == localChosen }.count == 1)

        func refused(_ operation: () async throws -> AgentID) async throws {
            do {
                _ = try await operation()
                Issue.record("Unverified retry was accepted")
            } catch RemoteHostClientError.rejected(let code, let message) {
                #expect(code == "invalid")
                #expect(message == "Could not verify this thread creation.")
            }
        }
        func retry(_ sender: RemoteHostClient, prompt: String = "tools:0 once", images: [NativeImage] = [],
                   destination: SpaceID? = nil) async throws -> AgentID {
            try await sender.createAgent(spaceID: destination ?? space.id, cwd: space.path, model: "pi:stub/model-a",
                                         thinking: .low, initialPrompt: prompt, initialImages: images, agentID: chosen)
        }
        try await refused { try await retry(client, prompt: "edited") }
        try await refused { try await retry(client, images: [NativeImage(mimeType: "image/png", data: Data([1]))]) }
        try await refused { try await retry(client, destination: SpaceID()) }
        var changed = start
        changed.worktreeBranchExists = true
        try await refused { try await client.startThread(changed) }
        changed = start
        changed.agentID = chosen
        changed.initialPrompt = "tools:0 once"
        try await refused { try await client.startThread(changed) }

        let deviceToken = host.dir.appendingPathComponent("device-token")
        let port = try host.server.startRemoteListener(port: 0, tokenURL: deviceToken)
        let phone = RemoteHostClient()
        defer { phone.disconnect() }
        let snapshot = try await phone.connect(host: "127.0.0.1", port: port,
                                               token: String(contentsOf: deviceToken, encoding: .utf8), clientName: "Shepherd")
        let visible = try #require(snapshot.agents.first { $0.id == chosen })
        #expect(visible.creationReceipt == nil)
        try await refused { try await retry(phone) }
        let exact = try await retry(client)
        #expect(exact == chosen)
        #expect(host.server.state.agents.count == 2)
    }

    /// A replacement takes over the previous attempt's unread messages ahead of what it
    /// collected while starting: the oldest goes first, to pi and in the queue.
    @Test @MainActor func retryTakeoverKeepsHeldOrder() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent, "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 second")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let agent = try #require(host.server.state.agents.first { $0.id == receipt.agentID })
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        let older = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: "tools:0 first",
            sentAt: Date().timeIntervalSince1970 * 1000 - 1000), images: [])
        try await pi.thread { @Sendable in $0.takeOver([older]) }
        let held = try await pi.thread { @Sendable in $0.unreadOpeningPrompts.map(\.entry.text) }
        #expect(held == ["tools:0 first", "tools:0 second"])
        try Data().write(to: gate)
        try await eventuallyOnMain("ordered delivery") {
            pi.stdin("prompt").compactMap { $0["message"] as? String }.filter { $0.hasPrefix("tools:0") } == ["tools:0 first", "tools:0 second"]
        }
    }

    /// Legacy recovery checkpoints written before `unreadOpenings` still decode with `unreadOpenings == nil`.
    @Test func legacyCheckpointWithoutUnreadOpeningsDecodesSafely() throws {
        let json = """
        {"sessionID":"s1","active":false,"items":[],"pending":[],"paused":true,"mode":"oneAtATime","attempts":0}
        """
        let decoded = try JSONDecoder().decode(AgentRecoveryStore.Checkpoint.self, from: Data(json.utf8))
        #expect(decoded.sessionID == "s1")
        #expect(decoded.unreadOpenings == nil)
        #expect(decoded.paused == true)
    }

    /// W500 F1: normal startup does not feed the fresh staged opening through both
    /// `recoveryAtLaunch` and live submission — it delivers once with an unpaused empty queue.
    @Test @MainActor func normalStartupSendsStagedOpeningOnceWithoutRecoveryDuplicate() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 once")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let agent = try #require(host.server.state.agents.first { $0.id == receipt.agentID })
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        try await eventuallyOnMain("the opening prompt") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 once" }
        }
        let settled = try await pi.snapshot("settled") { @Sendable in !$0.running && !$0.piSessionID.isEmpty }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 once" }.count == 1)
        #expect(settled.queue == nil || settled.queue?.items.isEmpty == true)
        #expect(settled.queue?.paused != true)
        #expect(try await pi.thread { @Sendable in $0.recoveryAtLaunch == nil })
    }

    /// W500 F2: the write-ahead checkpoint for the first opening preserves all accepted staging
    /// followers; a cold crash between the first dispatch commit and the second opening keeps
    /// both in paused recovery without losing or auto-replaying either.
    @Test @MainActor func crashBetweenTwoOpeningsPreservesFollowerWithoutAutoReplay() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let opening = try #require(receipt.openingID)
        let second = UUID()
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: second,
            text: "tools:0 second", delivery: .followUp)) else { Issue.record("second send not held"); return }
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: host.dir.appendingPathComponent("input.log"))
        // Hold `first` after its write-ahead checkpoint commits, before `second` can be dispatched.
        let parked = Locked(false)
        try await pi.thread { @Sendable in
            $0.beforePrompt = { _ in parked.withValue { $0 = true } }
        }
        try Data().write(to: gate)
        try await eventually("first opening parked after checkpoint commit") { @Sendable in parked.current }
        try await eventually("first write-ahead checkpoint on disk") { @Sendable [dir = host.dir] in
            guard let cp = try? AgentRecoveryStore(directory: dir.appendingPathComponent("agent-recovery")).checkpoint(for: id) else {
                return false
            }
            return cp.pending.map(\.entry.id) == [opening, second] && cp.unreadOpenings == [second]
        }
        // Cold restart from that exact checkpoint: neither `first` nor `second` is lost or auto-replayed.
        let copy = try makeScratchDirectory("f2")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let restarted = try ScratchServer(dir: copy, pi: setup)
        defer { restarted.stop() }
        let restartedLog = copy.appendingPathComponent("input.log")
        var nextLaunch = AgentLaunchSettings()
        nextLaunch.childEnvironment = ["STUB_PI_LOG": restartedLog.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let restartedAgent = try #require(restarted.server.state.agents.first { $0.id == id })
        let spawn = AgentSpawn(agent: restartedAgent, cwd: copy.path, settings: nextLaunch)
        let info = try #require(try await restarted.server.spawnAgent(spawn))
        try await restarted.server.updatePaneSession(tabID: restartedAgent.tabID, paneID: try #require(restartedAgent.paneID), sessionID: info.id)
        let nextPi = PiAgent(host: restarted, agent: restartedAgent, sessionID: info.id, log: restartedLog)
        let restored = try await nextPi.snapshot("restored paused queue with both openings") { @Sendable in
            $0.queue?.paused == true && $0.queue?.items.map(\.id) == [opening, second]
        }
        #expect(restored.queue?.items.map(\.text) == ["tools:0 first", "tools:0 second"])
        let userPrompts = nextPi.stdin("prompt").compactMap { $0["message"] as? String }.filter { !$0.hasPrefix("/shepherd-goal ") }
        #expect(userPrompts.isEmpty, "neither uncertain first nor unsent follower auto-replays")
    }

    /// W500 F3: live transport revocation drops a held remote send before Retry, and cold restart
    /// never confers local authority on a held remote send — Retry moves it into #1617 local review.
    @Test @MainActor func coldRestartNeverConfersAuthorityOnHeldRemoteSends() async throws {
        // Part 1: live transport revocation before Retry drops the remote send.
        do {
            let host = try isolatedHost()
            defer { host.stop() }
            let space = Space(name: "scratch", path: host.dir.path)
            try await host.server.addSpace(space)
            let gate = host.dir.appendingPathComponent("boot")
            let log = host.dir.appendingPathComponent("input.log")
            var launch = AgentLaunchSettings()
            launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent, "STUB_PI_LOG": log.path,
                "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
            let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                        model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 local")
            let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
            let id = receipt.agentID
            let allowed = Locked(true)
            let remoteOp = UUID()
            let accepted = await withCheckedContinuation { continuation in
                host.server.queue.async {
                    guard let thread = host.server.rpcThread(forAgent: id) else {
                        continuation.resume(returning: NativeThreadResult.failure(code: "missing", message: "no thread"))
                        return
                    }
                    thread.handle(
                        .send(expectedSessionID: "", generation: "", operationID: remoteOp,
                              text: "tools:0 revoked-remote", delivery: .followUp),
                        holdsSendsWhileStarting: true,
                        transportAuthorization: { allowed.current },
                        remoteHeld: true) { continuation.resume(returning: $0) }
                }
            }
            guard case .accepted = accepted else { Issue.record("remote send not held: \(accepted)"); return }
            host.server.killSession(receipt.sessionID)
            let preRevokeHeld = try #require(try await problem(host, id).heldOpening)
            // Revoke transport permission before Retry: pre-revocation identity is stale (#1623),
            // refreshed identity omits the revoked send, and Retry refuses while the unpreviewable
            // revoked send cannot be reviewed — nothing reaches pi.
            allowed.withValue { $0 = false }
            launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
            let retrySettings = launch
            await #expect(throws: RemoteCreateAgentError.self) {
                try await host.server.perform(.restartPi(newConversation: false, retry: preRevokeHeld), on: id, hosting: hosting { retrySettings })
            }
            let refreshed = try #require(try await problem(host, id).heldOpening)
            #expect(refreshed.operations == [receipt.openingID].compactMap { $0 })
            await #expect(throws: RemoteCreateAgentError.self) {
                try await host.server.perform(.restartPi(newConversation: false, retry: refreshed), on: id, hosting: hosting { retrySettings })
            }
            #expect(!FileManager.default.fileExists(atPath: log.path), "revoked remote send never reaches pi")
        }

        // Part 2: cold restart drops live grants, so held remote send fails closed into local review.
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 local")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let remoteOp = UUID()
        let accepted = await withCheckedContinuation { continuation in
            host.server.queue.async {
                guard let thread = host.server.rpcThread(forAgent: id) else {
                    continuation.resume(returning: NativeThreadResult.failure(code: "missing", message: "no thread"))
                    return
                }
                thread.handle(
                    .send(expectedSessionID: "", generation: "", operationID: remoteOp,
                          text: "tools:0 remote-needs-review", delivery: .followUp),
                    holdsSendsWhileStarting: true,
                    transportAuthorization: { true },
                    remoteHeld: true) { continuation.resume(returning: $0) }
            }
        }
        guard case .accepted = accepted else { Issue.record("remote send not held: \(accepted)"); return }
        let copy = try makeScratchDirectory("f3")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let restarted = try ScratchServer(dir: copy, pi: setup)
        defer { restarted.stop() }
        let held = try #require(try await problem(restarted, id).heldOpening)
        let log = copy.appendingPathComponent("input.log")
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_LOG"] = log.path
        let retrySettings = launch
        try await restarted.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: hosting { retrySettings })
        try await eventuallyOnMain("started") { restarted.server.state.agents.first?.startPhase == nil }
        let agent = try #require(restarted.server.state.agents.first { $0.id == id })
        let session = try #require(restarted.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: restarted, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("local opening sent") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 local" }
        }
        let paused = try await pi.snapshot("remote send held for local review") { @Sendable in
            !$0.running && $0.queue?.paused == true && $0.queue?.items.map(\.id) == [remoteOp]
        }
        #expect(paused.queue?.notice == RPCThreadState.localReviewNotice)
        #expect(paused.queue?.items.first?.localReviewToken != nil)
        #expect(!pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 remote-needs-review" })
    }

    /// W500 F4: during checkout/staging, reusing an operation ID with a different payload is
    /// rejected with `operation_conflict`, while an exact replay is accepted idempotently.
    @Test @MainActor func checkoutRejectsConflictingPayloadUnderSameOperationAllowsExactReplay() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let enteredPrepare = Locked(false)
        let (waitPrepare, releasePrepare) = AsyncStream<Void>.makeStream()
        defer { releasePrepare.finish() }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait"]
        let id = AgentID()
        let openingText = "tools:0 original"
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: openingText)
        config.reservedAgentID = id
        let creation = Task { @MainActor in
            try? await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard, prepare: { _ in
                enteredPrepare.withValue { $0 = true }
                for await _ in waitPrepare { break }
            })
        }
        defer { creation.cancel() }
        try await eventuallyOnMain("prepare entered") { enteredPrepare.current }
        let staged = try #require(try AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery")).checkpoint(for: id))
        let openingID = try #require(staged.unreadOpenings?.first)

        // Different payload under the same operation ID during checkout -> operation_conflict.
        let conflict = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: openingID,
            text: "tools:0 mutated", delivery: .followUp))
        guard case .failure("operation_conflict", _) = conflict else {
            Issue.record("expected operation_conflict, got \(conflict)")
            return
        }
        // Exact replay of the same operation ID and payload -> accepted.
        let replay = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: "", generation: "", operationID: openingID,
            text: openingText, delivery: .followUp))
        guard case .accepted(let acceptedID) = replay, acceptedID == openingID else {
            Issue.record("expected accepted replay, got \(replay)")
            return
        }
        releasePrepare.finish()
    }

    /// W500 F6: while checkout/preparation can still fail and delete the provisional agent,
    /// new follow-up sends are refused before acceptance so a failed preparation never deletes
    /// an already-accepted send.
    @Test @MainActor func failedPreparationRefusesFollowUpBeforeAcceptance() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let enteredPrepare = Locked(false)
        let (waitPrepare, releasePrepare) = AsyncStream<Void>.makeStream()
        defer { releasePrepare.finish() }
        let launch = AgentLaunchSettings()
        let id = AgentID()
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 opening")
        config.reservedAgentID = id
        let creation = Task { @MainActor () -> Error? in
            do {
                _ = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard, prepare: { _ in
                    enteredPrepare.withValue { $0 = true }
                    for await _ in waitPrepare { break }
                    throw AgentStartFailure(message: "checkout failed")
                })
                return nil
            } catch {
                return error
            }
        }
        try await eventuallyOnMain("prepare entered") { enteredPrepare.current }
        // A new follow-up send during preparation must be refused (not accepted and then deleted).
        do {
            let reply = try await host.server.nativeThread(agentID: id, request: .send(
                expectedSessionID: "", generation: "", operationID: UUID(),
                text: "tools:0 follow-up", delivery: .followUp))
            Issue.record("expected native_starting refusal during prepare, got \(reply)")
        } catch let error as RemoteHostClientError {
            guard case .rejected(code: NativeThreadCode.starting, _) = error else {
                Issue.record("unexpected error during prepare: \(error)")
                return
            }
        }
        releasePrepare.finish()
        let failure = await creation.value
        #expect(failure != nil)
        #expect(!host.server.state.agents.contains { $0.id == id })
    }

    /// W507 F6: provisioning guard stays active through rollback (including failed `deleteAgent`),
    /// and a stale attempt never clears a replacement attempt's guard.
    @Test @MainActor func followUpRefusedDuringRollbackAndStaleCleanupPreservesReplacement() async throws {
        let host = try isolatedHost()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: host.dir.path)
            host.stop()
        }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let enteredPrepare = Locked(false)
        let (waitPrepare, releasePrepare) = AsyncStream<Void>.makeStream()
        defer { releasePrepare.finish() }
        let launch = AgentLaunchSettings()
        let id = AgentID()
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 opening")
        config.reservedAgentID = id
        let creation = Task { @MainActor () -> Error? in
            do {
                _ = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard, prepare: { _ in
                    enteredPrepare.withValue { $0 = true }
                    for await _ in waitPrepare { break }
                    throw AgentStartFailure(message: "checkout failed")
                })
                return nil
            } catch {
                return error
            }
        }
        try await eventuallyOnMain("prepare entered") { enteredPrepare.current }
        let capturedToken1 = await host.server.enqueueValue { @Sendable [server = host.server] in server.provisioningAgents[id] }
        let token1 = try #require(capturedToken1)
        // Make state persistence fail during rollback so `deleteAgent` throws while the agent row remains.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: host.dir.path)
        releasePrepare.finish()
        let failure = await creation.value
        #expect(failure != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: host.dir.path)
        // Guard remained active after failed rollback deletion: follow-up sends are still refused.
        let afterFailedDelete = await host.server.enqueueValue { @Sendable [server = host.server] in server.provisioningAgents[id] }
        #expect(afterFailedDelete == token1)
        do {
            let reply = try await host.server.nativeThread(agentID: id, request: .send(
                expectedSessionID: "", generation: "", operationID: UUID(),
                text: "tools:0 after-failed-delete", delivery: .followUp))
            Issue.record("expected native_starting refusal after failed rollback, got \(reply)")
        } catch let error as RemoteHostClientError {
            guard case .rejected(code: NativeThreadCode.starting, _) = error else {
                Issue.record("unexpected error after failed rollback: \(error)")
                return
            }
        }
        // A newer replacement attempt's token is never cleared by stale token1 cleanup.
        let token2 = UUID()
        await host.server.enqueueValue { @Sendable [server = host.server] in
            server.provisioningAgents[id] = token2
            if server.provisioningAgents[id] == token1 { server.provisioningAgents[id] = nil }
        }
        let afterStaleCleanup = await host.server.enqueueValue { @Sendable [server = host.server] in server.provisioningAgents[id] }
        #expect(afterStaleCleanup == token2)
    }

    /// W507 F8: identical createAgent / startThread retries during provisioning return retryable
    /// `native_starting` (never `agentCreated`), fail cleanly if provisioning fails, and return
    /// `agentCreated` once after commit. A provisional row with `leaf.sessionID == nil` after
    /// restart also refuses `agentCreated`.
    @Test @MainActor func identicalRetryDuringProvisioningDoesNotReturnSuccessThenSucceedsOnceCommitted() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let settings = launch
        host.server.serveThreads(hosting { settings })
        let path = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        defer { client.disconnect() }
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")

        // Part 1: identical retry while provisioning returns `native_starting`, then rollback removes the thread.
        let provisionalID = AgentID()
        let enteredPrepare = Locked(false)
        let (waitPrepare, releasePrepare) = AsyncStream<Void>.makeStream()
        defer { releasePrepare.finish() }
        let req = RemoteRequest.startThread(id: 0, thread: RemoteThreadStart(
            spaceID: space.id, cwd: space.path, model: "pi:stub/model-a", thinking: .low,
            initialPrompt: "tools:0 provisional", agentID: provisionalID))
        let digest = try #require(CreationProof.digest(req))
        var failingConfig = NewAgentConfig(spaceID: space.id, workingDirectory: space.path,
                                           model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 provisional")
        failingConfig.reservedAgentID = provisionalID
        failingConfig.creationReceipt = Agent.CreationReceipt(caller: "local", digest: digest, spaceID: space.id)
        let failingTask = Task { @MainActor () -> Error? in
            do {
                _ = try await host.server.startNewAgentWithReceipt(failingConfig, launch: settings, defaultServiceTier: .standard, prepare: { _ in
                    enteredPrepare.withValue { $0 = true }
                    for await _ in waitPrepare { break }
                    throw AgentStartFailure(message: "checkout failed")
                })
                return nil
            } catch {
                return error
            }
        }
        try await eventuallyOnMain("provisional prepare entered") { enteredPrepare.current }
        do {
            _ = try await client.startThread(RemoteThreadStart(
                spaceID: space.id, cwd: space.path, model: "pi:stub/model-a", thinking: .low,
                initialPrompt: "tools:0 provisional", agentID: provisionalID))
            Issue.record("identical retry during provisioning must not return agentCreated")
        } catch let error as RemoteHostClientError {
            guard case .rejected(code: NativeThreadCode.starting, _) = error else {
                Issue.record("expected native_starting during provisioning, got \(error)")
                return
            }
            #expect(error.leavesOutcomeUnknown)
        }
        releasePrepare.finish()
        #expect(await failingTask.value != nil)
        #expect(!host.server.state.agents.contains { $0.id == provisionalID })

        // Part 2: once committed (pane bound), identical retry returns `agentCreated` once.
        let committedID = AgentID()
        let first = try await client.createAgent(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a",
                                                 thinking: .low, initialPrompt: "tools:0 committed", agentID: committedID)
        #expect(first == committedID)
        let second = try await client.createAgent(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a",
                                                  thinking: .low, initialPrompt: "tools:0 committed", agentID: committedID)
        #expect(second == committedID)
        #expect(host.server.state.agents.filter { $0.id == committedID }.count == 1)

        // Part 3: a provisional row left with `leaf.sessionID == nil` (e.g. after restart) also refuses `agentCreated`.
        let orphanID = AgentID()
        let orphanReq = RemoteRequest.startThread(id: 0, thread: RemoteThreadStart(
            spaceID: space.id, cwd: space.path, model: "pi:stub/model-a", thinking: .low,
            initialPrompt: nil, agentID: orphanID))
        let orphanDigest = try #require(CreationProof.digest(orphanReq))
        var orphanConfig = NewAgentConfig(spaceID: space.id, workingDirectory: space.path,
                                          model: "pi:stub/model-a", thinking: .low, initialPrompt: nil)
        orphanConfig.reservedAgentID = orphanID
        orphanConfig.creationReceipt = Agent.CreationReceipt(caller: "local", digest: orphanDigest, spaceID: space.id)
        let (orphanAgent, orphanTab, _) = orphanConfig.thread(id: orphanID, in: host.server.state, defaultServiceTier: .standard)
        try await host.server.addAgent(orphanAgent, withTab: orphanTab)
        do {
            _ = try await client.startThread(RemoteThreadStart(
                spaceID: space.id, cwd: space.path, model: "pi:stub/model-a", thinking: .low,
                initialPrompt: nil, agentID: orphanID))
            Issue.record("provisional row with nil pane session must not return agentCreated")
        } catch let error as RemoteHostClientError {
            guard case .rejected(code: NativeThreadCode.starting, _) = error else {
                Issue.record("expected native_starting for unbound row, got \(error)")
                return
            }
        }
    }
}
