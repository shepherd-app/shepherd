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
        var unreadable = false
        var inputLog: String?
        func models() throws -> ModelListing {
            if unreadable { throw LaunchInventory.Problem.checking }
            return ModelListing(models: ["fixture/fixture", "other/same", "third/same", "only/plain"], defaultModel: nil, withoutThinking: ["only/plain"])
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: StubPi.command, env: inputLog.map { ["STUB_PI_LOG": $0, "SHEPHERD_AGENT_ID": agent.id.rawValue,
                "STUB_PI_MODEL": #"{"provider":"only","id":"plain"}"#, "STUB_PI_REPORTED_THINKING": "off"] } ?? [:])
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
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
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
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        let settings = launch
        let threads = hosting { settings }
        // Neither a sign-in nor an install sends it.
        await host.server.restartThreadsAwaitingSignIn(hosting: threads) { _, _ in true }
        host.server.harnessInstallationChanged()
        #expect(try await problem(host, receipt.agentID) == failed)

        await #expect(throws: RemoteCreateAgentError.self) {
            try await host.server.perform(.restartPi(newConversation: false), on: receipt.agentID, hosting: threads)
        }
        let held = try #require(failed.heldOpening)
        #expect(held.sessionID == receipt.sessionID && held.operationID == receipt.openingID)
        let stale = HeldOpening(sessionID: held.sessionID, operationID: UUID())
        await #expect(throws: RemoteCreateAgentError.self) {
            try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: stale), on: receipt.agentID, hosting: threads)
        }
        #expect(try await problem(host, receipt.agentID) == failed)
        let retry = RemoteAgentAction.restartPi(newConversation: false, model: config.model, retry: held)
        try await host.server.perform(retry, on: receipt.agentID, hosting: threads)
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        // A second Retry, as from another client, starts and sends nothing.
        await #expect(throws: RemoteCreateAgentError.self) {
            try await host.server.perform(retry, on: receipt.agentID, hosting: threads)
        }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the first message") { pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" } }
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
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"anthropic","id":"claude-opus-4-5"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.lastPathComponent
        if readyBeforeBinding { try Data().write(to: gate) }

        // Retry's own two steps, with a hold between them.
        let agent = try #require(host.server.state.agents.first), pane = try #require(agent.paneID)
        let (updates, events) = AsyncStream<Status>.makeStream()
        var spawn = AgentSpawn(agent: agent, cwd: host.dir.path, settings: launch)
        spawn.startup = AgentStartup(opening: nil, events: events, waitsForBinding: true, transferredOpeningID: receipt.openingID,
                                     approvedModel: agent.model, approvedThinking: agent.thinkingLevel?.rawValue)
        let info = try #require(try await host.server.spawnAgent(spawn))
        if readyBeforeBinding {
            try await eventually("pi to be ready") { @Sendable [server = host.server] in await server.threadWaitsOnlyForBinding(sessionID: info.id) }
        }
        let held = try #require(try await problem(host, receipt.agentID).heldOpening)
        try await host.server.updatePaneSession(tabID: agent.tabID, paneID: pane, sessionID: info.id, retry: held)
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
        let failed = try await problem(host, id)
        _ = host.server.harnessOffer.set(["pi": false])
        let threads = hosting { AgentLaunchSettings() }
        await #expect(throws: AgentStartFailure.self) {
            try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: failed.heldOpening), on: id, hosting: threads)
        }
        let off = try await problem(host, id)
        #expect(off.cause?.reason == .off && off.holdsMessage == true)
    }

    @Test @MainActor func crashBeforeDispatchRestoresOnlyAnExplicitRetry() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        let log = host.dir.appendingPathComponent("input.log")
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": "wait", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 retain")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let copy = try makeScratchDirectory("restart")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let restarted = try ScratchServer(dir: copy, pi: setup)
        defer { restarted.stop() }
        let recovery = AgentRecoveryStore(directory: copy.appendingPathComponent("agent-recovery"))
        let checkpoint = try #require(try recovery.checkpoint(for: receipt.agentID))
        let restored = try #require(restarted.server.state.agents.first { $0.id == receipt.agentID })
        let original = try #require(receipt.openingID)
        #expect(checkpoint.unreadOpenings == [original])
        #expect(checkpoint.sessionID == restored.effectivePiSessionID)
        #expect(checkpoint.paused && !checkpoint.active && checkpoint.items.isEmpty)
        try #require(restored.startPhase == .cantStart)
        let saved = try await problem(restarted, receipt.agentID)
        let held = try #require(saved.heldOpening)
        #expect(held.sessionID != receipt.sessionID && held.operationID == receipt.openingID)
        #expect(await restarted.server.agentsNeedingStartupRecovery().isEmpty)
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        let settings = launch
        let threads = hosting { settings }
        await #expect(throws: RemoteCreateAgentError.self) {
            try await restarted.server.perform(.restartPi(newConversation: false), on: receipt.agentID, hosting: threads)
        }
        try await restarted.server.perform(.restartPi(newConversation: false, model: config.model, retry: held),
                                           on: receipt.agentID, hosting: threads)
        let agent = try #require(restarted.server.state.agents.first)
        let session = try #require(restarted.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: restarted, agent: agent, sessionID: session, log: log)
        let expected = try #require(config.initialPrompt)
        // The host also issues a goal-configuration prompt before the person's input.
        try await eventuallyOnMain("the original opening, not a control prompt") {
            pi.stdin("prompt").contains { $0["message"] as? String == expected }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == expected }.count == 1)
    }

    @Test @MainActor func freshClientSeesOneUnsentOpeningAfterFailedStartAndColdRestart() async throws {
        let original = try isolatedHost()
        defer { original.stop() }
        let space = Space(name: "scratch", path: original.dir.path)
        try await original.server.addSpace(space)
        let text = "tools:0 inspect the attachment"
        let image = NativeImage(mimeType: "image/png", data: ThreadImagesTests.png(), name: "/private/secret-name.png")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_STARTUP_GATE": "ready"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: text, initialImages: [image])
        let receipt = try await original.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let later = UUID()
        let secondImage = ThreadImagesTests.nativeImage(ThreadImagesTests.png(side: 14))
        let additional = NativeThreadRequest.send(expectedSessionID: "", generation: "", operationID: later,
                                                  text: "second draft", delivery: .followUp, images: [secondImage])
        #expect(try await original.server.nativeThread(agentID: id, request: additional) == .accepted(operationID: later))
        try Data().write(to: original.dir.appendingPathComponent("ready"))
        let failed = try await problem(original, id)
        let operation = try #require(receipt.openingID)
        let copy = try makeScratchDirectory("failed")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: original.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let cold = try ScratchServer(dir: copy, pi: setup)
        defer { cold.stop() }
        for host in [original, cold] {
            let server = host.server
            let log = host.dir.appendingPathComponent("reviewed.log")
            let threads = hosting {
                var retry = AgentLaunchSettings()
                retry.childEnvironment = ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
                                          "STUB_PI_REPORTED_THINKING": "low", "STUB_PI_LOG": log.path]
                return retry
            }
            server.serveThreads(threads)
            let path = host.dir.appendingPathComponent("h.sock").path
            let tokenURL = host.dir.appendingPathComponent("remote-token")
            try server.startLocalListener(path: path, tokenURL: tokenURL)
            let client = RemoteHostClient(localSocket: path)
            defer { client.disconnect() }
            let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
            let store = NativeThreadStore()
            let poll = Task { await store.run { try await client.nativeThread(agentID: id, request: $0) } }
            defer { poll.cancel() }
            try await eventuallyOnMain("fresh store receives the held opening") { store.startProblem != nil }
            await store.refresh(fresh: true)
            #expect(store.messages.isEmpty && store.displayedMessages.count == 2)
            #expect(store.displayedMessages.compactMap(\.operationID) == [operation, later])
            #expect(store.displayedMessages.last?.blocks.first?.text == "second draft")
            let row = try #require(store.displayedMessages.first)
            #expect(row.operationID == operation && row.blocks.first?.text == text)
            let attachment = try #require(row.blocks.last)
            #expect(attachment.kind == .unsupportedImage && attachment.mimeType == image.mimeType)
            #expect(attachment.byteCount == image.data.count && attachment.imageID != nil)
            let review = try #require(store.startProblem?.heldOpening)
            await #expect(throws: RemoteHostClientError.self) {
                try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: review))
            }
            let ref = try #require(attachment.image)
            let stale = NativeThreadRequest.image(expectedSessionID: "another", imageID: ref.id, offset: 0)
            #expect(try await client.nativeThread(agentID: id, request: stale).failureCode == NativeImageCode.unknown)
            #expect(await store.images.image(ref) == .image(image.data))
            await #expect(throws: RemoteHostClientError.self) {
                try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: review))
            }
            let second = try #require(store.displayedMessages.last?.blocks.last?.image)
            #expect(await store.images.image(second) == .image(secondImage.data))
            let partial = HeldOpening(sessionID: review.sessionID, operationID: operation, revision: review.revision,
                                      operations: [operation], imageCounts: [1])
            await #expect(throws: RemoteHostClientError.self) {
                try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: partial))
            }
            #expect(!attachment.text.contains("secret-name"))
            let turn = try #require(store.turns.last)
            #expect(turn.sendingNote == "Not sent · Waiting for Retry")
            #expect(turn.bubbles.first?.pending == true && turn.bubbles.first?.sentAt == nil)
            #expect(store.startProblem?.cause == failed.cause)
            #expect(store.startProblem?.exitCode == 1)
            if host.dir == copy { #expect(store.startProblem?.lines.isEmpty == true) }
            #expect(store.startProblem?.heldOpening?.operationID == operation)
            #expect(server.state.agents.first?.startPhase == .cantStart)
            #expect(await server.agentsNeedingStartupRecovery().isEmpty)
            await #expect(throws: RemoteHostClientError.self) {
                try await client.agentAction(agentID: id, action: .restartPi(newConversation: false))
            }
            #expect(try await problem(host, id).heldOpening == store.startProblem?.heldOpening)
            if host.dir == copy {
                await NativeStartRestart.perform(.retry, store: store, offered: true, connected: true) {
                    try await client.agentAction(agentID: id, action: $0)
                }
                let agent = try #require(server.state.agents.first)
                let sid = try #require(server.state.tabs.first?.layout.leaves.first?.sessionID)
                let pi = PiAgent(host: host, agent: agent, sessionID: sid, log: log)
                try await eventuallyOnMain("both reviewed messages reached the approved harness") {
                    pi.stdin("prompt").contains { $0["message"] as? String == "second draft" }
                }
                let sent = pi.stdin("prompt").compactMap { $0["message"] as? String }.filter { !$0.hasPrefix("/shepherd-goal ") }
                #expect(sent == [text, "second draft"])
            }
        }
    }

    @Test @MainActor func onlyRetryCanMoveAHeldOpeningToAnotherHarness() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let log = host.dir.appendingPathComponent("replacement.log")
        let server = host.server
        server.harnesses = [.kestrel: Catalog(inputLog: log.path)]
        server.setHarnesses(["kestrel": true])
        let threads = hosting { AgentLaunchSettings() }
        server.serveThreads(threads)
        let space = Space(name: "scratch", path: host.dir.path)
        try await server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path,
                                    model: "pi:stub/model-a", thinking: .off, initialPrompt: "tools:0 transfer")
        let id = try await server.startNewAgent(config, launch: launch, defaultServiceTier: .standard)
        let failed = try await problem(host, id)
        let route = "kestrel:only/plain"
        let pick = NativeThreadRequest.setModel(expectedSessionID: "", generation: "", operationID: UUID(), model: route)
        #expect(try await server.nativeThread(agentID: id, request: pick).failureCode == "stale_session")
        #expect(try await problem(host, id) == failed)
        try await server.perform(.restartPi(newConversation: false, model: route, retry: failed.heldOpening), on: id, hosting: threads)
        let agent = try #require(server.state.agents.first)
        #expect(agent.engine == .kestrel && agent.model == "only/plain" && agent.thinkingLevel == .off)
        let session = try #require(server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        let expected = try #require(config.initialPrompt)
        // The host also issues a goal-configuration prompt before the person's input.
        try await eventuallyOnMain("the original opening, not a control prompt") {
            pi.stdin("prompt").contains { $0["message"] as? String == expected }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == expected }.count == 1)
    }

    @Test(arguments: ["wrongModel", "wrongThinking", "missingThinking"]) @MainActor
    func retryRequiresTheActualHarnessRoute(_ mismatch: String) async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("drift.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "pi:stub/model-a",
                                    thinking: .low, initialPrompt: "must not be sent")
        config.requestedThinking = .low
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let first = try await problem(host, receipt.agentID)
        launch.childEnvironment["STUB_PI_STARTUP_EXIT"] = nil
        launch.childEnvironment["STUB_PI_MODEL"] = mismatch == "wrongModel" ? #"{"provider":"other","id":"model-a"}"# : #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = mismatch == "wrongThinking" ? "high" : mismatch == "missingThinking" ? "" : "low"
        let settings = launch
        try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: first.heldOpening),
                                      on: receipt.agentID, hosting: hosting { settings })
        let failed = try await problem(host, receipt.agentID)
        #expect(failed.cause?.reason == .routeMismatch && failed.heldOpening?.operationID == receipt.openingID)
        let current = try #require(failed.heldOpening)
        let pi = PiAgent(host: host, agent: try #require(host.server.state.agents.first), sessionID: current.sessionID, log: log)
        #expect(!pi.stdin("prompt").contains { $0["message"] as? String == config.initialPrompt })
    }

    @Test @MainActor func retryRejectsUnverifiedRoutesAndEffort() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        host.server.harnesses = [.kestrel: Catalog()]
        host.server.setHarnesses(["kestrel": true])
        var agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        agent.thinkingLevel = .high
        for route in ["stub/model-a", "unknown:fixture/fixture", "kestrel:fixture/fixture", "kestrel:only/plain"] {
            await #expect(throws: AgentStartFailure.self) { try await host.server.checkRetry(agent, model: route) }
        }
        agent.thinkingLevel = .off
        let verified = try await host.server.checkRetry(agent, model: "kestrel:only/plain")
        #expect(verified.choice.qualified == "kestrel:only/plain" && verified.thinking == .off)
        host.server.harnesses = [.kestrel: Catalog(unreadable: true)]
        await #expect(throws: AgentStartFailure.self) { try await host.server.checkRetry(agent, model: "kestrel:only/plain") }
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
        let path = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        defer { client.disconnect() }
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        let store = NativeThreadStore()
        let task = Task { await store.run { try await client.nativeThread(agentID: id, request: $0) } }
        defer { task.cancel() }
        try await eventuallyOnMain("cancellable startup without a question") { store.stopsStart }
        let first = try #require(try await client.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(first.initializing == true && first.dialogs.isEmpty && first.supportedActions.contains("abort"))
        let stale = NativeThreadRequest.abort(expectedSessionID: first.piSessionID, generation: "", operationID: UUID())
        #expect(try await client.nativeThread(agentID: id, request: stale).failureCode == "stale_session")
        let wrong = NativeThreadRequest.abort(expectedSessionID: "another", generation: first.generation, operationID: UUID())
        #expect(try await client.nativeThread(agentID: id, request: wrong).failureCode == "stale_session")
        let opening = try #require(UUID(uuidString: id.rawValue))
        let conflict = NativeThreadRequest.abort(expectedSessionID: first.piSessionID, generation: first.generation, operationID: opening)
        #expect(try await client.nativeThread(agentID: id, request: conflict).failureCode == "invalid")
        await store.abort()
        let stopped = try await problem(host, id)
        #expect(stopped.cause?.reason == .stoppedByPerson && stopped.holdsMessage == true)
        let settings = launch
        host.server.serveThreads(hosting { settings })
        let reviewed = try await client.nativeThread(agentID: id, request: .snapshot())
        #expect(reviewed.snapshotValue?.startProblem?.heldOpening == stopped.heldOpening)
        try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: stopped.heldOpening))
        let second = try #require(try await client.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(second.initializing == true && second.generation != first.generation)
        let delayed = NativeThreadRequest.abort(expectedSessionID: first.piSessionID, generation: first.generation, operationID: UUID())
        #expect(try await client.nativeThread(agentID: id, request: delayed).failureCode == "stale_session")
        let stop = UUID()
        let answer = try await client.nativeThread(agentID: id, request: .abort(expectedSessionID: second.piSessionID,
                                                                              generation: second.generation, operationID: stop))
        #expect(answer == .accepted(operationID: stop))
        let stoppedAgain = try await problem(host, id)
        #expect(stoppedAgain.holdsMessage == true && stoppedAgain.heldOpening?.operationID == opening)
        #expect(stoppedAgain.heldOpening != stopped.heldOpening)
        await #expect(throws: RemoteHostClientError.self) {
            try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: stopped.heldOpening))
        }
        #expect(try await problem(host, id) == stoppedAgain)
    }

    @Test @MainActor func lateReadinessAfterStopCannotReleaseTheOpening() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let gate = host.dir.appendingPathComponent("boot")
        let log = host.dir.appendingPathComponent("late.log")
        // Simulate a child that ignores TERM and answers bootstrap before KILL.
        host.server.dropsSignal = { _, signal in signal == SIGTERM }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent, "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "never deliver")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let first = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let op = UUID()
        let stop = NativeThreadRequest.abort(expectedSessionID: first.piSessionID, generation: first.generation, operationID: op)
        for _ in 0..<2 {
            #expect(try await host.server.nativeThread(agentID: id, request: stop) == .accepted(operationID: op))
        }
        try Data().write(to: gate)
        let pi = PiAgent(host: host, agent: try #require(host.server.state.agents.first), sessionID: receipt.sessionID, log: log)
        _ = try await pi.waitForStdin("get_state")
        let stopped = try await problem(host, id)
        #expect(stopped.cause?.reason == .stoppedByPerson && stopped.heldOpening?.operationID == receipt.openingID)
        #expect(!pi.stdin("prompt").contains { $0["message"] as? String == "never deliver" })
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

    /// Stop between the opening's dispatch and its send, while pi's preface still runs:
    /// the send is cancelled before pi takes it, so the opening waits in the paused
    /// queue instead of dropping with only a notice. Resuming then sends it once.
    @Test @MainActor func stopDuringOpeningDeliveryQueuesTheMessageInOrder() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "hello")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        // Park the send behind a gate instead of racing it: the dispatch is registered,
        // but the preface never releases the send, so Stop lands deterministically in
        // the dispatch-to-send window.
        let gate = Locked<(() -> Void)?>(nil)
        let preface = Locked<((@escaping () -> Void) -> Void)?>(nil)
        try await pi.thread { @Sendable in
            let thread = $0
            preface.withValue { $0 = thread.beforePrompt }
            thread.beforePrompt = { send in gate.withValue { $0 = send } }
        }
        let opening = try #require(receipt.openingID)
        try await eventually("the opening dispatch to park") { @Sendable in gate.current != nil }
        let flight = try await pi.thread { @Sendable in ($0.dispatches.map(\.id), Array($0.preparingPrompts.keys)) }
        #expect(flight.0 == [opening])
        #expect(flight.1 == [opening])
        let live = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(!live.piSessionID.isEmpty)
        let stop = UUID()
        let stopped = try await host.server.nativeThread(agentID: id, request: .abort(expectedSessionID: live.piSessionID,
            generation: live.generation, operationID: stop))
        guard case .accepted = stopped else { Issue.record("stop refused: \(stopped)"); return }
        try await eventually("the stopped opening to wait queued") { @Sendable [server = host.server] in
            let queue = try await server.nativeThread(agentID: id, request: .snapshot()).snapshotValue?.queue
            return queue?.paused == true && queue?.items.map(\.text) == ["hello"]
        }
        #expect(!pi.stdin("prompt").contains { $0["message"] as? String == "hello" }, "pi never took the cancelled opening")
        // The cancellation already answered the parked send: releasing it sends nothing,
        // and with the preface restored the queued opening goes on resume, exactly once.
        try await pi.thread { @Sendable _ in gate.withValue { $0?(); $0 = nil } }
        try await pi.thread { @Sendable in $0.beforePrompt = preface.withValue { $0 } }
        let queued = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let resumed = try await host.server.nativeThread(agentID: id, request: .queue(expectedSessionID: queued.piSessionID,
            generation: queued.generation, operationID: UUID(), action: .sendNow(ids: [opening])))
        guard case .accepted = resumed else { Issue.record("resume refused: \(resumed)"); return }
        try await eventuallyOnMain("the resumed opening to reach pi") {
            pi.stdin("prompt").contains { $0["message"] as? String == "hello" }
        }
        _ = try await pi.snapshot("the resumed opening to finish") { @Sendable in !$0.running && $0.queue?.items.isEmpty != false }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "hello" }.count == 1,
                "the released park sends nothing more")
    }

    /// A stop Shepherd asked for on a thread that never served still surfaces its message:
    /// the thread waits under Needs you with a held opening Retry can send, once.
    @Test @MainActor func requestedStopKeepsAVisibleHeldMessage() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        let gate = host.dir.appendingPathComponent("boot")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": gate.lastPathComponent, "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 held")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        #expect(host.server.state.agents.first?.startPhase == .starting)
        await host.server.stopKeepingAgent(sessionID: receipt.sessionID)
        let stopped = try await problem(host, receipt.agentID)
        #expect(stopped.holdsMessage == true && stopped.heldOpening?.operationID == receipt.openingID)
        try Data().write(to: gate)
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        let settings = launch
        try await host.server.perform(.restartPi(newConversation: false, model: config.model, retry: stopped.heldOpening),
                                      on: receipt.agentID, hosting: hosting { settings })
        try await eventuallyOnMain("started") { host.server.state.agents.first?.startPhase == nil }
        let agent = try #require(host.server.state.agents.first)
        let session = try #require(host.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: host, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 held" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 held" }.count == 1)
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

    /// A send retried with the same operation to a thread that resumes on one waits once:
    /// the restart carries it a single time.
    @Test @MainActor func resumeOnSendDeliversARetriedSendOnce() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        let log = host.dir.appendingPathComponent("input.log")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#, "STUB_PI_REPORTED_THINKING": "low"]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await host.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        let pi = PiAgent(host: host, agent: agent, sessionID: receipt.sessionID, log: log)
        try await eventuallyOnMain("served") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        try await eventually("settled") { @Sendable [server = host.server] in
            try await server.nativeThread(agentID: id, request: .snapshot()).snapshotValue?.running == false
        }
        // Only a Claude conversation resumes on send; the exit reads the engine then.
        host.server.store.updateLive { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { return }
            state.agents[index].engine = .claude
        }
        // The stub dies on its own, as a crashed pi does: `killSession` would mark the
        // stop requested, which keeps no problem and never resumes on send.
        let pid = try await host.server.enqueue { @Sendable [server = host.server] in
            try #require(server.rpcThread(forAgent: id)).session.processIdentifier
        }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("resumes on send") { @Sendable [server = host.server] in
            (try? await server.nativeThread(agentID: id, request: .snapshot()).snapshotValue?.startProblem?.resumesOnSend) == true
        }
        host.server.onNativeThreadDemand = { _ in }
        let live = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let op = UUID()
        let send = NativeThreadRequest.send(expectedSessionID: live.piSessionID, generation: live.generation,
                                            operationID: op, text: "tools:0 again", delivery: .followUp)
        for _ in 0..<2 {
            guard case .accepted = try await host.server.nativeThread(agentID: id, request: send) else {
                Issue.record("resumed send not taken"); return
            }
        }
        host.server.store.updateLive { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { return }
            state.agents[index].engine = nil
        }
        let gate = host.dir.appendingPathComponent("boot")
        launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.lastPathComponent
        let settings = launch
        let current = try #require(host.server.state.agents.first { $0.id == id })
        let spawn = AgentSpawn(agent: current, cwd: host.dir.path, settings: settings)
        let info = try #require(try await host.server.spawnAgent(spawn))
        try await host.server.updatePaneSession(tabID: current.tabID, paneID: try #require(current.paneID), sessionID: info.id)
        let next = PiAgent(host: host, agent: current, sessionID: info.id, log: log)
        let waiting = try await next.thread { @Sendable in $0.unreadOpeningPrompts.map(\.entry.text) }
        #expect(waiting == ["tools:0 again"])
    }

    /// A failed start projects every held message, in order, with revision-scoped image
    /// references and no bytes or local paths.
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
        let live = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let second = UUID()
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: live.piSessionID, generation: live.generation, operationID: second,
            text: "tools:0 second", delivery: .followUp)) else { Issue.record("follow-up not held"); return }
        host.server.killSession(receipt.sessionID)
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let opening = try #require(receipt.openingID)
        #expect(held.operations == [opening, second] && held.imageCounts == [1, 0])
        let snap = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(snap.provisional.map(\.operationID) == [opening, second])
        #expect(snap.provisional.map { $0.blocks.first?.text } == ["tools:0 first", "tools:0 second"])
        let revision = try #require(held.revision).uuidString
        let firstRefs = snap.provisional.first?.blocks.compactMap(\.imageID) ?? []
        #expect(firstRefs == ["held|\(revision)|\(opening.uuidString)|0"])
        #expect(snap.provisional.last?.blocks.compactMap(\.imageID) == [])
        let block = try #require(snap.provisional.first?.blocks.first { $0.imageID != nil })
        #expect(block.mimeType == "image/png" && (block.byteCount ?? 0) > 0)
    }

    /// Retry over the wire needs the current snapshot and every attachment fetched: an
    /// unreviewed Retry is refused, and a reviewed one goes.
    @Test @MainActor func retryNeedsEveryAttachmentFetched() async throws {
        let host = try isolatedHost()
        defer { host.stop() }
        let space = Space(name: "scratch", path: host.dir.path)
        try await host.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1"]
        let image = NativeImage(mimeType: "image/png", data: ThreadImagesTests.png())
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: host.dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 inspect", initialImages: [image])
        let id = try await host.server.startNewAgent(config, launch: launch, defaultServiceTier: .standard)
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        let path = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        defer { client.disconnect() }
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        let snap = try #require(try await client.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(snap.startProblem?.heldOpening == held)
        do {
            try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: held))
            Issue.record("unreviewed retry went")
        } catch let error as RemoteHostClientError {
            guard case .rejected(let code, _) = error, code == "review_required" else {
                Issue.record("wrong refusal: \(error)"); return
            }
        }
        let hid = try #require(snap.provisional.first?.blocks.compactMap(\.imageID).first)
        var offset = 0, total = Int.max
        while offset < total {
            let result = try await client.nativeThread(agentID: id, request: .image(expectedSessionID: snap.piSessionID, imageID: hid, offset: offset))
            guard case .imageChunk(let chunk) = result else { Issue.record("no chunk: \(result)"); return }
            total = chunk.totalBytes
            offset += chunk.data.count
        }
        #expect(total == image.data.count)
        launch.childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
        launch.childEnvironment["STUB_PI_REPORTED_THINKING"] = "low"
        let settings = launch
        host.server.serveThreads(hosting { settings })
        try await client.agentAction(agentID: id, action: .restartPi(newConversation: false, model: config.model, retry: held))
        let second = try #require(try await client.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        #expect(second.initializing == true)
    }

    /// A remote client's opening (no local receipt) is staged before its agent exists: a crash
    /// before dispatch still revives it for an explicit Retry, which sends it once.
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
        let copy = try makeScratchDirectory("restart")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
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
        let live = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let second = UUID()
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: live.piSessionID, generation: live.generation, operationID: second,
            text: "tools:0 second", delivery: .followUp)) else { Issue.record("follow-up not held"); return }
        let staged = try #require(try AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery")).checkpoint(for: id))
        #expect(staged.pending.map(\.entry.id) == [opening, second])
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

    /// A client's chosen creation id is idempotent: retrying the same draft after a lost reply
    /// lands on the first attempt's thread instead of failing or duplicating it.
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
        let first = try await client.createAgent(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a",
                                                 thinking: .low, initialPrompt: "tools:0 once", agentID: chosen)
        #expect(first == chosen)
        let second = try await client.createAgent(spaceID: space.id, cwd: space.path, model: "pi:stub/model-a",
                                                  thinking: .low, initialPrompt: "tools:0 once", agentID: chosen)
        #expect(second == chosen)
        #expect(host.server.state.agents.filter { $0.id == chosen }.count == 1)
    }

    /// A held set carrying what no review can show (page elements here) refuses Retry with the
    /// reason and the remedy, not a request to review it again.
    @Test @MainActor func retryRefusesUnreviewablePayloadsTruthfully() async throws {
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
        let live = try #require(try await host.server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
        let element = BrowserElement(page: "https://example.test", selector: "main", label: "main", width: 10, height: 10)
        guard case .accepted = try await host.server.nativeThread(agentID: id, request: .send(
            expectedSessionID: live.piSessionID, generation: live.generation, operationID: UUID(),
            text: "tools:0 with elements", delivery: .followUp, browserElements: [element])) else {
            Issue.record("element send not held"); return
        }
        host.server.killSession(receipt.sessionID)
        let failed = try await problem(host, id)
        let held = try #require(failed.heldOpening)
        #expect((held.operations ?? []).count == 2)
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
}
