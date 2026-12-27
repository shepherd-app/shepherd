import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The host's child runtime for a thread whose harness has none of its own (`HostChildren`): what it asks of this server.
extension SessionServer {
    /// In a harness thread's launch: the conversation its records belong to (`KestrelLaunch` passes the session id).
    static let harnessSessionKey = "SHEPHERD_HARNESS_SESSION"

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
        let kestrel = (harnesses[.kestrel] as? KestrelHarness)?.engine
        let parentEngine = AgentEngine(rawValue: env["SHEPHERD_HARNESS_ENGINE"] ?? "kestrel")
        let parent = harnesses[parentEngine]
        let pi = self.pi
        var launcher = ChildLauncher(pi: pi, bridge: try? ChildrenExtension.installedPath(), kestrel: kestrel,
                                     instructionsDirectory: instructions.directory, userHome: pi.userHome)
        if harnessOffer.isOn(.claude) { launcher.claude = harnesses[.claude] as? ClaudeHarness }
        if harnessOffer.isOn(.muse) { launcher.muse = harnesses[.muse] as? MuseHarness }
        launcher.commandEnvironment = env.filter { [CommandEnvironment.key, CommandEnvironment.pathKey].contains($0.key) }
        launcher.museFullAccess = env["SHEPHERD_MUSE_FULL_ACCESS"] == "1"
        launcher.options = harnessOptions.withLock { $0 }
        if harnessOffer.isOn(.codex) { launcher.codex = harnesses[.codex] as? CodexHarness }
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
        if let kestrel { configuration.workflowWorker = kestrel.command + [WorkflowWorker.argument] }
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
            kestrelModels: { kestrelHarness.map { offer.models(of: $0) } ?? ModelListing(models: [], defaultModel: nil) },
            resolveLaunch: { [weak self] model, engine, parent in
                guard let self else { return .failure(.checking) }
                // Only the named harness is asked when there is one. The level is the harness's to apply, as before.
                do throws(LaunchInventory.Problem) { return .success(try await self.resolveLaunch(model, engine: engine, parent: parent)) }
                catch { return .failure(error) }
            }))
        HostChildren.register(runtime)
        if let adopting { runtime.adopt(adopting) }
        HostChildren.noticeIO.async { runtime.restore() }
        return runtime
    }
}
