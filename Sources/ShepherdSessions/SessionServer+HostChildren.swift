import Foundation
import os
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The host's child runtime for a thread whose harness has none of its own (`HostChildren`): what it asks of this server.
extension SessionServer {
    /// In a harness thread's launch: the conversation its records belong to (`KestrelLaunch` passes the session id).
    static let harnessSessionKey = "SHEPHERD_HARNESS_SESSION"

    private func childLauncher() -> ChildLauncher {
        var launcher = ChildLauncher(pi: pi, kestrel: (harnesses[.kestrel] as? KestrelHarness)?.engine,
                                     instructionsDirectory: instructions.directory, userHome: pi.userHome)
        if harnessOffer.isOn(.claude) { launcher.claude = harnesses[.claude] as? ClaudeHarness }
        if harnessOffer.isOn(.muse) { launcher.muse = harnesses[.muse] as? MuseHarness }
        if harnessOffer.isOn(.codex) { launcher.codex = harnesses[.codex] as? CodexHarness }
        return launcher
    }

    private var helperLookup: @Sendable (String, AgentEngine) async -> Result<LaunchInventory.Resolution, LaunchInventory.Problem> {
        { [weak self] model, engine in
            guard let self else { return .failure(.checking) }
            do { return .success(try await self.resolveLaunch(model, engine: engine)) }
            catch is CancellationError { return .failure(.checking) }
            catch let problem as LaunchInventory.Problem { return .failure(problem) }
            catch { return .failure(.checking) }
        }
    }

    /// One assignment, one live parent. Never use a parent's tier, profile or turn text as authorization.
    @MainActor
    func authorizeChildFast(agentID: AgentID, owner: String, session: RPCSession,
                            model: String, cwd: String, prompt: String) async throws {
        func live() async -> Bool {
            await enqueueValue {
                guard let thread = self.rpcThread(forAgent: agentID) else { return false }
                return thread.session === session && session.isAlive && thread.piSessionID == owner
            }
        }
        guard let hosting = harnessSwitchHosting, await live() else { throw HostChildren.Failure("No active parent session") }
        guard try await authorizeSpawnSpeed(.fast, model: model, sender: agentID, cwd: cwd, prompt: prompt,
                                            defaults: hosting.defaults) == .fast, await live() else {
            throw HostChildren.Failure("Fast helper authorization expired. Do not retry.")
        }
    }

    /// Pi owns its runs. Use the same resolver on a lookup thread without registering,
    /// restoring or starting a second runtime. Pi already qualified saved rows and inheritance.
    func resolvePiChildModel(_ model: String, agentID: AgentID, effort: String?, cancellation: ToolCallCancellation) throws -> String {
        try cancellation.check()
        guard model.utf8.count <= 1024 else { throw LaunchInventory.Problem.invalidModel }
        _ = try LaunchInventory.request(model, engine: nil)
        let root = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        let config = HostChildren.Configuration(agentID: agentID, parentEngine: .pi, owner: agentID.rawValue, cwd: root.path,
            root: root, subagents: pi.files.sharedSubagents, defaults: .init(), userHome: pi.userHome, display: false,
            launcher: childLauncher(), workflowWorker: [])
        let host = HostChildren.Host(parentModel: { (nil, nil) }, piModels: { [modelCatalog] in modelCatalog().models },
            parentMessages: { [] }, publish: { _ in }, deliver: { _, _, done in done(.rejected) }, resolveLaunch: helperLookup)
        let route = try HostChildren(configuration: config, host: host)
            .resolveModel(profile: nil, explicit: model, effort: effort, cancellation: cancellation)
        return route.engine.rawValue + ":" + route.model
    }

    /// Starts `agentID`'s runtime when its launch says the host runs its helpers, and registers it for its tools. Any queue.
    func startHostChildren(agentID: AgentID, env: [String: String], cwd: String, session: RPCSession, sessionQueue: DispatchQueue,
                           threadMarker: String?, hostTools: ShepherdHostTools? = nil, adopting: HostChildren.Handoff? = nil) -> HostChildren? {
        guard env[HostChildren.environmentKey] == "1", env["SHEPHERD_NATIVE_CHILDREN"] == "1",
              let owner = env[Self.harnessSessionKey], !owner.isEmpty else { return nil }
        let defaults: ChildProfiles.Defaults
        do { defaults = try ChildProfiles.defaults(env) }
        catch {
            ShepherdLog.warning("agent \(agentID) has no helpers: \(error)")
            return nil
        }
        let parentEngine = AgentEngine(rawValue: env["SHEPHERD_HARNESS_ENGINE"] ?? "kestrel")
        let parent = harnesses[parentEngine]
        let pi = self.pi
        var launcher = childLauncher()
        launcher.bridge = try? ChildrenExtension.installedPath()
        launcher.commandEnvironment = env.filter { [CommandEnvironment.key, CommandEnvironment.pathKey].contains($0.key) }
        launcher.museFullAccess = env["SHEPHERD_MUSE_FULL_ACCESS"] == "1"
        launcher.options = harnessOptions.withLock { $0 }
        if parentEngine != .claude {
            launcher.environment = ProcessInfo.processInfo.environment.merging(env.filter { ["PATH", "HOME", "TMPDIR", "CFFIXED_USER_HOME"].contains($0.key) }) { $1 }
        }
        let space = URL(fileURLWithPath: cwd, isDirectory: true)
        var configuration = HostChildren.Configuration(
            agentID: agentID, parentEngine: parentEngine, owner: owner, cwd: cwd,
            root: URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("children", isDirectory: true),
            subagents: pi.files.sharedSubagents, defaults: defaults, userHome: pi.userHome,
            skillDirectories: [space.appendingPathComponent(".shepherd/skills"), space.appendingPathComponent(".agents/skills"), pi.files.sharedSkills],
            display: env["SHEPHERD_SUBAGENT_DISPLAY"] != "0", launcher: launcher)
        if let kestrel = launcher.kestrel { configuration.workflowWorker = kestrel.command + [WorkflowWorker.argument] }
        // A helper's processes carry its parent thread's marker, so closing the thread sweeps what they left running.
        configuration.ownedThread = threadMarker
        configuration.projectWorker = env["SHEPHERD_PROJECT_CONTEXT"] != nil
        configuration.projectCoordinator = env["SHEPHERD_PROJECT_COORDINATOR"] == "1"
        // A design's agent has its design tools, which its helpers may use through it (`HostChildren+DesignRelay`), as pi's
        // children extension reads them from the parent's active tools.
        let drawsDesign = !(env["SHEPHERD_DESIGN_ID"] ?? "").isEmpty
        if drawsDesign { configuration.parentTools += ChildProfiles.designTools }
        if let bound = childStallBound { configuration.stallBound = bound }
        let catalog = modelCatalog
        let kestrelHarness = harnesses[.kestrel], offer = harnessOffer
        let runtime = HostChildren(configuration: configuration, host: HostChildren.Host(
            parentModel: { [weak self] in
                guard let self else { return (nil, nil) }
                return self.queue.sync {
                    guard let agent = self.store.state.agents.first(where: { $0.id == agentID }) else { return (nil, nil) }
                    return (agent.model.map { (agent.engine ?? .pi).qualified($0) }, agent.thinkingLevel?.rawValue)
                }
            },
            piModels: { catalog().models },
            parentMessages: { parent?.transcript(sessionID: owner, cwd: cwd).map(ChildFork.transcript) ?? [] },
            publish: { [weak self] rows in self?.queue.async { self?.applyAgentChildren(agentID: agentID, children: rows) } },
            authorizeScope: { [weak self] timestamp in
                guard let self else { throw HostChildren.Failure("Shepherd is shutting down.") }
                // A tool call's own thread, never a server queue: it may wait on the server.
                return try self.queue.sync { () throws -> ProjectChildScope? in
                    switch self.admitProjectChild(agentID: agentID, sessionID: owner, userTimestamp: timestamp) {
                    case .success(let admitted): return admitted.scope
                    case .failure(let refusal): throw HostChildren.Failure(refusal.message)
                    }
                }
            },
            sweep: { [weak self] attempt in
                // What a stopped helper attempt left running in the background (`SHEPHERD_OWNED_BASH`).
                guard let scope = UUID(uuidString: attempt) else { return }
                self?.queue.async { self?.enqueueBashSweep(agentID, scope: scope) }
            },
            deliver: { [weak session] content, trigger, done in
                sessionQueue.async {
                    guard let session else { done(.unknown); return }
                    session.request(.customMessage(content: content, customType: "shepherd-child", display: false,
                                                   details: .object(["backgroundReport": .bool(true)]), triggerTurn: trigger, deliverAs: .followUp)) { result in
                        switch result {
                        case .success(let response): done(response.success ? .accepted : .rejected)
                        case .failure(.inputRejected): done(.rejected)
                        case .failure: done(.unknown)
                        }
                    }
                }
            },
            designRelay: { [weak hostTools] in drawsDesign ? hostTools?.designRelay() : nil },
            authorizeFast: { [weak self, weak session] model, cwd, prompt, cancellation in
                // Only the tool's own thread waits, outside the runtime lock. Each wait owns its answer.
                guard let self, let session else { throw HostChildren.Failure("No active parent session") }
                let done = ChildGate()
                let refusal = OSAllocatedUnfairLock<String?>(initialState: nil)
                let task = Task { @MainActor in
                    defer { done.open() }
                    do {
                        try await self.authorizeChildFast(agentID: agentID, owner: owner, session: session,
                                                         model: model, cwd: cwd, prompt: prompt)
                    } catch { refusal.withLock { $0 = String(describing: error) } }
                }
                guard done.wait(timeout: 90, cancellation: cancellation) else {
                    task.cancel()
                    throw HostChildren.Failure("Fast helper authorization cancelled or timed out. Do not retry.")
                }
                if let reason = refusal.withLock({ $0 }) { throw HostChildren.Failure(reason) }
            },
            kestrelModels: { kestrelHarness.map { offer.models(of: $0) } ?? ModelListing(models: [], defaultModel: nil) },
            resolveLaunch: helperLookup))
        HostChildren.register(runtime)
        if let adopting { runtime.adopt(adopting) }
        HostChildren.noticeIO.async { runtime.restore() }
        return runtime
    }
}
