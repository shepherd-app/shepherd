import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A checkout can move the pane, but cannot choose a different launch.
struct LaunchFence: Sendable {
    let agent: Agent
    let pane: LeafPane
    let key: LaunchProbes.Key?
    let resume: PiResume?
    var kestrelResume: KestrelResume?
    var replacing: SessionID?
    /// Only an adopted engine refresh replaces a particular stopped RPC generation.
    var refreshGeneration: String?

    static func prepared(_ original: Agent, in state: ShepherdState, replacing: SessionID? = nil) throws -> (Agent, LeafPane) {
        guard let current = state.agents.first(where: { $0.id == original.id }),
              current.tabID == original.tabID, current.spaceID == original.spaceID,
              current.engine == original.engine, current.model == original.model,
              current.thinkingLevel == original.thinkingLevel, current.serviceTier == original.serviceTier,
              current.piSessionID == original.piSessionID, current.sideChatOf == original.sideChatOf,
              current.designID == original.designID, current.coordinatorFor == original.coordinatorFor,
              current.projectWorkerFor == original.projectWorkerFor, current.executionFor == original.executionFor,
              current.automationOrigin == original.automationOrigin, current.startedBy == original.startedBy,
              current.dispatchedFrom == original.dispatchedFrom, current.movedFrom == original.movedFrom,
              current.movedTo == nil, (current.orchestrator == nil) == (original.orchestrator == nil),
              let id = current.paneID,
              let tab = state.tabs.first(where: { $0.id == current.tabID && $0.spaceID == current.spaceID }),
              let pane = tab.layout.leaf(withID: id), pane.agentID == current.id, pane.sessionID == replacing else {
            throw AgentStartFailure(message: "The thread or its launch selection changed while starting.")
        }
        return (current, pane)
    }

    func check(in state: ShepherdState, offer: HarnessOffer) throws {
        let (_, current) = try Self.prepared(agent, in: state, replacing: replacing)
        try Self.checkAuthority(key: key, resume: resume, kestrelResume: kestrelResume, offer: offer)
        guard current.id == pane.id, current.cwd == pane.cwd else {
            throw AgentStartFailure(message: "The folder, harness or sign-in changed while starting. Try again.")
        }
    }

    /// The carried authority alone, before the thread exists. Rejects stale
    /// credentials without re-probing, so a changed account can never authorize
    /// a launch the preflight verified under another. Tolerates Shepherd's own
    /// settings management, which the launch rewrites after the snapshot.
    static func checkAuthority(key: LaunchProbes.Key?, resume: PiResume?, kestrelResume: KestrelResume?, offer: HarnessOffer) throws {
        if let kestrelResume, !kestrelResume.current {
            throw AgentStartFailure(message: "The original Kestrel conversation changed or is no longer available.")
        }
        if let resume, !resume.current {
            throw AgentStartFailure(message: "The original Pi conversation changed or is no longer available.")
        }
        guard key?.authorityCurrent(on: offer) != false else {
            throw AgentStartFailure(message: "The folder, harness or sign-in changed while starting. Try again.")
        }
    }
}

/// How an agent's pi is spawned into its pane: what the caller's settings decide, as values.
public struct AgentSpawn {
    /// What an agent's pi gets for MCP, given the parent project of its folder, the state the
    /// launch read, and whether its folder was verified as a worktree of its space.
    public typealias MCP = (_ parent: String?, _ agent: Agent, _ cwd: String, _ state: ShepherdState, _ verifiedWorktree: Bool) throws -> MCPLaunch?

    public var agent: Agent
    /// The agent's folder, resolved (`AgentLaunch.resolvedCwd`).
    public var cwd: String
    public var settings: AgentLaunchSettings
    public var isAutomation = false
    var requiresFast = false
    /// The model this start takes whatever its session says (Use another model), taken only
    /// once the launch line is built.
    public var takeModelOverride: () -> String? = { nil }
    /// A handoff refresh can keep its effective reasoning level without persisting it as a new preference.
    var takeThinkingOverride: () -> ThinkingLevel? = { nil }
    /// A Project follow-up restores exactly this proven conversation, or refuses (`AgentSpawnRefused`).
    public var requiredHistoryEntryID: String?
    /// A reason to start no pi at all: the agent keeps its place with it (a missing folder).
    public var problem: PiHomeProblem?
    /// A resumed pi that doesn't find its conversation is stopped (`createSession(params:resuming:)`).
    public var checksResume = true
    public var cols = 80
    public var rows = 24
    public var mcp: MCP = { _, _, _, _, _ in nil }
    /// Holds the checkout while pi starts in it; returns its release.
    public var reserveCheckout: ((String) throws -> (() -> Void))?
    /// Read last, just before pi spawns: false when the pane no longer wants it.
    public var stillWanted: () -> Bool = { true }
    /// A worker continuation must keep its assignment through process creation and pane binding.
    var interrupted: InterruptedWork?
    /// The start a hand-off makes on the thread's new harness (`SessionServer+HarnessSwitch`): the only one while it moves.
    var handOff = false
    var startup: AgentStartup?
    var fence: LaunchFence?
    /// Requested history the seed must still prove at consumption: a stale, missing
    /// or unusable transcript refuses instead of silently starting fresh. Nil seeds
    /// opportunistically (fresh starts, moves), as before.
    var seedProof: PiResume?
    /// Only a wake requested by a live worker consultation.
    var consultationTicket: UUID?

    public init(agent: Agent, cwd: String, settings: AgentLaunchSettings) {
        self.agent = agent
        self.cwd = cwd
        self.settings = settings
    }
}

/// A Project follow-up whose proven conversation is gone: nothing was spawned.
public struct AgentSpawnRefused: Error, CustomStringConvertible {
    public let problem: PiHomeProblem
    public var description: String { problem.description }
}

/// A respawned pi that its pane refused (`SessionServer.respawnAgent`): it is still running,
/// and the caller stops it.
public struct PaneBindingFailed: Error, CustomStringConvertible {
    public let paneID: PaneID
    public let sessionID: SessionID
    public let reason: String
    public var description: String { "failed to bind session \(sessionID) to pane \(paneID): \(reason)" }
}

extension SessionServer {
    /// Respawns an agent's pi into its own pane after a launch, and binds it there. Nil, with
    /// nothing spawned, when its pane no longer holds it or is already bound to a live session,
    /// when `startNewAgent` or another respawn is still starting it, or when `stillWanted` says no. A folder that is gone keeps the agent's place with a start
    /// problem, as does a start that throws or that its pane refuses (`keepRefusedStart`). `spawn.cwd` is ignored: the pane's folder is the agent's.
    @MainActor
    public func respawnAgent(_ spawn: AgentSpawn) async throws -> SessionInfo? {
        let agentID = spawn.agent.id, state = self.state
        // The agent's process from before an update is about to be taken up: a second one would share its conversation.
        guard await enqueueValue({ self.pendingAdoption == nil }) else { return nil }
        guard !creatingAgents.contains(agentID), spawn.handOff || switchingHarness[agentID] == nil,
              let agent = state.agents.first(where: { $0.id == agentID }), let paneID = agent.paneID,
              let tab = state.tabs.first(where: { $0.id == agent.tabID }),
              let pane = tab.layout.leaf(withID: paneID), pane.agentID == agentID else { return nil }
        // The pane stays unbound until the spawn below returns, across awaits: a second respawn (startup
        // recovery and a client's first poll) would read it unbound too and start another pi for the agent.
        guard respawningAgents.insert(agentID).inserted else { return nil }
        defer { respawningAgents.remove(agentID) }
        var spawn = spawn
        try spawn.fence?.check(in: state, offer: harnessOffer)
        spawn.agent = agent
        spawn.cwd = AgentLaunch.resolvedCwd(pane.cwd)
        // A scheduled run's engine starting again is still unattended, so it still asks first.
        if Self.automationRunAgentIDs(in: state).contains(agentID) { spawn.isAutomation = true }
        if spawn.problem == nil, !Self.folderExists(pane.cwd) { spawn.problem = PiHomeProblem("folder missing: \(pane.cwd)") }
        if let bound = pane.sessionID, await sessionInfo(sessionID: bound)?.isAlive == true { return nil }
        // Demand and recovery cannot borrow another caller's in-flight Retry.
        if let bound = pane.sessionID, let held = await enqueueValue({ self.heldIdentity(bound) }) {
            guard let retry = spawn.startup?.retry, retry.held == held,
                  await enqueueValue({ self.isRetrying(bound) && self.currentHold(held, agent: agentID) }) else { return nil }
            let (_, originalPane) = try LaunchFence.prepared(retry.agent, in: self.state, replacing: bound)
            do {
                if let model = retry.model {
                    let full = try await checkRetry(agent, model: model)
                    spawn.startup?.retry = .init(held: held, agent: retry.agent, model: full)
                    spawn.takeModelOverride = { full }
                } else {
                    // No model is allowed only for a proven Pi resume. Preserve a receipt's
                    // original file stamp and check any model known from the transcript too.
                    let cwd = spawn.cwd, proof = spawn.fence?.resume, session = agent.effectivePiSessionID
                    guard spawn.checksResume, agent.runsOnPi, agent.model == nil,
                          let (resume, settings) = await Task.detached(operation: { [pi] () -> (PiResume, NativeThreadSnapshot?)? in
                              guard let resume = proof ?? PiResume.capture(session: session, cwd: cwd, root: pi.sessionsRoot) else { return nil }
                              return (resume, PiSessionPreview.snapshot(file: resume.file, sessionID: session))
                          }).value else {
                        throw AgentStartFailure(message: "The original Pi conversation is missing or has no usable history.")
                    }
                    if proof == nil {
                        spawn.fence = LaunchFence(agent: retry.agent, pane: originalPane, key: nil, resume: resume, replacing: bound)
                    }
                    spawn.startup?.retry = .init(held: held, agent: retry.agent, model: settings?.model,
                                                 resumedSession: session, resumedThinking: settings?.thinking)
                }
            } catch {
                await keepRefusedStart(agentID, error: error)
                throw error
            }
        } else if spawn.startup?.retry != nil { return nil }
        // Read just before pi spawns: the pane still holds the agent, and nothing bound it meanwhile.
        let wanted = spawn.stillWanted
        spawn.stillWanted = { [unowned self] in
            let leaf = self.state.tabs.first(where: { $0.id == tab.id })?.layout.leaf(withID: paneID)
            return leaf?.agentID == agentID && leaf?.cwd == pane.cwd && leaf?.sessionID == pane.sessionID && wanted()
        }
        let started: SessionInfo?
        do {
            started = try await spawnAgent(spawn)
        } catch is CancellationError where spawn.interrupted != nil {
            return nil
        } catch let refused as AgentSpawnRefused {
            throw refused
        } catch {
            if let ticket = spawn.consultationTicket,
               !(await enqueueValue({ self.canWakeForConsultation(agentID, ticket: ticket) })) { return nil }
            // A hand-off's own start is undone by the move.
            if !spawn.handOff { await keepRefusedStart(agentID, error: error) }
            throw error
        }
        guard let info = started else { return nil }
        do {
            try await updatePaneSession(tabID: tab.id, paneID: paneID, sessionID: info.id, interrupted: spawn.interrupted)
        } catch is CancellationError where spawn.interrupted != nil {
            killSession(info.id)
            return nil
        } catch {
            // The caller stops this engine: the thread says why it has none.
            if !spawn.handOff { await keepRefusedStart(agentID, error: error) }
            throw PaneBindingFailed(paneID: paneID, sessionID: info.id, reason: String(describing: error))
        }
        return info
    }

    /// Startup respawn with no app: every agent whose unfinished work may be recovered
    /// (`agentsNeedingStartupRecovery`), in workspace order, one at a time. Recovery resumes each
    /// turn once its pi serves. Other agents wait for demand. A failed respawn is logged.
    @MainActor
    public func respawnAgentsNeedingRecovery(_ spawn: (Agent) -> AgentSpawn) async {
        let recovering = await agentsNeedingStartupRecovery()
        for agent in state.agents where recovering.contains(agent.id) {
            do {
                _ = try await respawnAgent(spawn(agent))
            } catch let failed as PaneBindingFailed {
                ShepherdLog.warning("respawn of \(agent.id) refused: \(failed)")
                killSession(failed.sessionID)
            } catch {
                ShepherdLog.warning("respawn of \(agent.id) failed: \(error)")
            }
        }
    }

    /// Spawns an agent's `pi --mode rpc` (its launch line from `AgentLaunch`) for a new agent and
    /// for a respawn alike. Nil, with nothing spawned, when the pane stopped wanting it
    /// (`stillWanted`). Binding the session to its pane is the caller's.
    @MainActor
    public func spawnAgent(_ spawn: AgentSpawn) async throws -> SessionInfo? {
        let agent = spawn.agent, cwd = spawn.cwd
        spawningAgents += 1
        defer { spawningAgents -= 1 }
        StartTimeline.mark("spawn.begin", agent.id.rawValue)
        replacedKeyAgents.remove(agent.id)
        var (fresh, problem) = (false, spawn.problem)
        if let runtimes = harnessOffer.runtimeStore(for: agent.engine ?? .pi) {
            let id = agent.engine ?? .pi
            guard runtimes.active(id.rawValue) != nil else {
                let name = harnessName(id)
                throw AgentStartFailure(message: "Install \(name) in Settings → \(name) to resume this thread.", kind: .harnessMissing,
                                        cause: NativeStartCause(reason: .notInstalled, harness: id.rawValue, model: agent.model))
            }
        }
        if agent.engine == .codex, let harness = harnesses[.codex] as? CodexHarness {
            // codex may have been updated or removed since Shepherd last looked.
            let discovery = harness.discovery
            let found = await Task.detached { discovery.refresh() }.value
            if let reason = found.reason { throw AgentStartFailure(message: reason) }
        }
        if agent.engine == .antigravity, let harness = harnesses[.antigravity] as? AntigravityHarness {
            // agy may have been updated or removed since Shepherd last looked.
            let discovery = harness.discovery
            if let reason = await Task.detached(operation: { discovery.refresh() }).value.reason { throw AgentStartFailure(message: reason) }
        }
        if let engine = agent.engine, !agent.runsOnPi { return try await spawnHarnessAgent(spawn, engine: engine) }
        if problem == nil {
            // In a fleet, the newest sign-ins of the other Macs come first: a refresh token another Mac rotated is no use here.
            await fleetCredentialFence()
            StartTimeline.mark("spawn.credential-fence", agent.id.rawValue)
            try spawn.fence?.check(in: self.state, offer: harnessOffer)
            // Ready Shepherd's pi home, and give pi a session to find, so --session-id does not warn.
            (fresh, problem) = await AgentLaunch.prepare(for: agent, cwd: cwd, pi: pi, codemode: spawn.settings.codemode,
                                                         requiredHistoryEntryID: spawn.requiredHistoryEntryID,
                                                         requiredResume: spawn.fence?.resume?.file)
            StartTimeline.mark("spawn.home-prepared", agent.id.rawValue)
            if spawn.requiredHistoryEntryID != nil, let problem { throw AgentSpawnRefused(problem: problem) }
        }
        let state = self.state
        let verifiedWorktree = await Self.ownedWorktreeWithoutMetadata(agent: agent, cwd: cwd, state: state)
        let owningSpace = StatusExtension.worktreeOwningSpace(agent: agent, cwd: cwd, state: state, verifiedWorktree: verifiedWorktree)
        // An owned worktree inherits from the space holding its owning space, as a thread in that space's folder would.
        let inheritance = await projects.inheritance(of: cwd, owner: owningSpace, state: state)
        let inherited = await projects.launchDefaults(for: cwd)
        let mcpSpace = await projects.mcpSpace(of: owningSpace ?? cwd, state: state)
        StartTimeline.mark("spawn.project-lookups", agent.id.rawValue)
        // RPC mode ignores a positional prompt; an opening prompt goes to the session afterwards.
        let command = try problem.map { AgentLaunch.refusedCommand($0) }
            ?? AgentLaunch.rpcCommand(for: agent, cwd: cwd, pi: pi, settings: spawn.settings, sessionIsFresh: fresh,
                                      isAutomation: spawn.isAutomation,
                                      project: state.projectContext(for: agent.id),
                                      worktreeOwningSpace: owningSpace,
                                      suggestFiles: (try? suggestions.snapshot())?.settings.files(for: spawn.isAutomation ? .automation : .thread) ?? [],
                                      modelOverride: spawn.takeModelOverride(),
                                      inherited: inherited,
                                      // The server's own socket: what its extensions report to and a hand-off holds them by.
                                      socketPath: socketPath,
                                      mcp: {
                                          try Self.mcpLaunch(spawn, cwd: cwd, state: state, verifiedWorktree: verifiedWorktree,
                                                             inheritance: inheritance, mcpSpace: mcpSpace)
                                      })
        if MuseHarness.fullAccess(for: agent, environment: command.env) { noteAsking(agent.id, false) }
        var environment = command.env.merging(harnessEnvironment(spawn.settings.harnessOptions)) { $1 }
        environment.merge(await Self.commandEnvironment(for: agent, launch: environment,
                                                       support: pi.home.deletingLastPathComponent())) { $1 }
        if let selection = command.env["SHEPHERD_VISION_MODELS"], AgentEngine.parse(selection).engine == .kestrel,
           let harness = harnesses[.kestrel] as? KestrelHarness, harnessOffer.isOn(.kestrel) {
            let offer = harnessOffer
            let listing = await Task.detached { offer.models(of: harness) }.value
            if let argv = KestrelLaunch.visionCommand(selection, engine: harness.engine, offered: listing) {
                environment["SHEPHERD_VISION_COMMAND"] = String(decoding: try JSONEncoder().encode(argv), as: UTF8.self)
            }
        }
        // A forked transcript resumes: pi not finding it is a start problem, never a new session.
        let resuming = spawn.checksResume && !fresh ? agent.effectivePiSessionID : nil
        StartTimeline.mark("spawn.command-built", agent.id.rawValue)
        guard spawn.stillWanted() else { return nil }
        let releaseCheckout = try spawn.reserveCheckout?(cwd)
        defer { releaseCheckout?() }
        return try await createAgentSession(agent: agent.id, ticket: spawn.consultationTicket,
            params: CreateSessionParams(cwd: cwd, command: command.argv, cols: spawn.cols, rows: spawn.rows,
                                        env: environment, runtime: .rpc),
            resuming: resuming, startup: spawn.startup, fence: spawn.fence, interrupted: spawn.interrupted)
    }

    /// What an agent's pi is launched with for MCP (`AgentSpawn.mcp`), shared with its folder's parent space, scoped to
    /// a Goal loop's servers for a loop step. A harness thread's MCP servers are read from the same (`KestrelMCP`).
    static func mcpLaunch(_ spawn: AgentSpawn, cwd: String, state: ShepherdState, verifiedWorktree: Bool,
                          inheritance: (parent: String, excluded: SpaceInheritanceExclusions, extensions: [String])?,
                          mcpSpace: String) throws -> MCPLaunch? {
        let agent = spawn.agent, parent = inheritance?.parent
        // Parent skills and commands come through the same extension, so a child space gets them with MCP off too.
        let launch = try spawn.mcp(parent, agent, cwd, state, verifiedWorktree)
            ?? (parent == nil ? nil : MCPLaunch(extensions: spawn.settings.deferTools ? ["builtin:tool-search"] : [], environment: [:])
                  .sharingProject(parent, agent: agent, cwd: cwd, state: state, verifiedWorktree: verifiedWorktree))
        var scoped = launch?.excluding(inheritance?.excluded ?? SpaceInheritanceExclusions())
            .loadingParentExtensions(inheritance?.extensions ?? [])
        // Project MCP sign-ins belong to the space (Shepherd's pi engine patch).
        scoped?.environment["SHEPHERD_MCP_SPACE"] = mcpSpace
        // A Goal loop's step uses only the loop's servers, and writes only where the loop allows.
        if let origin = agent.automationOrigin, origin.loopStep != nil,
           let spec = state.automations.first(where: { $0.id == origin.automationID })?.loop {
            scoped = try scoped?.scopedToLoop(spec)
        }
        return scoped
    }

    /// The MCP servers a harness thread in `cwd` gets: what a pi thread there would (`mcpLaunch`), read by `KestrelMCP`.
    /// What it can't be given is logged by name, never with a value.
    @MainActor
    private func harnessMCP(_ spawn: AgentSpawn, cwd: String, loopStep: String?) async throws -> KestrelMCP.Servers {
        let agent = spawn.agent, state = self.state
        // As pi's launch: a Project's coordinator and a side chat get no MCP servers.
        guard agent.coordinatorFor == nil, agent.sideChatOf == nil else { return KestrelMCP.Servers() }
        let verifiedWorktree = await Self.ownedWorktreeWithoutMetadata(agent: agent, cwd: cwd, state: state)
        let owningSpace = StatusExtension.worktreeOwningSpace(agent: agent, cwd: cwd, state: state, verifiedWorktree: verifiedWorktree)
        let inheritance = await projects.inheritance(of: cwd, owner: owningSpace, state: state)
        let mcpSpace = await projects.mcpSpace(of: owningSpace ?? cwd, state: state)
        let launch = try Self.mcpLaunch(spawn, cwd: cwd, state: state, verifiedWorktree: verifiedWorktree,
                                        inheritance: inheritance, mcpSpace: mcpSpace)
        let home = pi.home, userHome = pi.userHome
        let servers = await Task.detached {
            KestrelMCP.servers(launch: launch, piHome: home, cwd: cwd, userHome: userHome, loopStep: loopStep)
        }.value
        for (name, reason) in servers.skipped.sorted(by: { $0.key < $1.key }) {
            ShepherdLog.info("MCP server \(name) is not given to \(agent.id): \(reason)")
        }
        return servers
    }

    /// The person's terminal environment for a thread's commands (`CommandEnvironment`): every harness's full-access
    /// threads, by one rule. A thread that asks before acting is not one.
    static func commandEnvironment(for agent: Agent, launch: [String: String], support: URL, engine: AgentEngine = .pi,
                                   options: HarnessSettings.Values = [:]) async -> [String: String] {
        let full = MuseHarness.fullAccess(for: agent, environment: launch, engine: engine, options: options)
        return await Task.detached { CommandEnvironment.launch(fullAccess: full, support: support) }.value
    }

    /// Spawns the harness of a thread that is not pi's (`AgentHarness`): no pi home or extensions; its MCP servers are pi's (`harnessMCP`). Its model is the
    /// thread's, else the space's or the host's default, since only pi's session keeps one. A harness this host does not
    /// have, or one that can't run the thread as it is, keeps the thread's place with the reason.
    @MainActor
    private func spawnHarnessAgent(_ spawn: AgentSpawn, engine: AgentEngine) async throws -> SessionInfo? {
        let agent = spawn.agent, cwd = spawn.cwd
        var command = spawn.problem.map { AgentLaunch.refusedCommand($0, harness: harnessName(engine)) }
        var unusable = [String]()
        if command == nil {
            // In a fleet, catch up rotated OAuth tokens (Codex, Kestrel ChatGPT, MCP) before probing models or launching.
            await fleetCredentialFence()
            StartTimeline.mark("spawn.credential-fence", agent.id.rawValue)
            try spawn.fence?.check(in: self.state, offer: harnessOffer)
            if let proof = spawn.fence?.kestrelResume,
               kestrelEngine?.sessionFile(sessionID: agent.effectivePiSessionID, cwd: cwd) != proof.file {
                throw AgentStartFailure(message: "The prepared folder no longer contains the admitted Kestrel conversation.")
            }
            do {
                guard let harness = harnesses[engine] else {
                    throw AgentStartFailure(message: "This thread runs on \(engine.rawValue), which this Shepherd doesn't have.")
                }
                let inherited = await projects.launchDefaults(for: cwd)
                // A space's default model is pi's: a Codex thread with none of its own takes Codex's default.
                var model = spawn.takeModelOverride() ?? agent.model ?? (engine == .codex ? nil : inherited?.model)
                if model == nil {
                    let catalog = modelCatalog, offer = harnessOffer
                    model = await Task.detached {
                        guard offer.runtimes != nil || offer.runtimeStore(for: engine) != nil else { return catalog().defaultModel }
                        let listing = offer.models(of: harness)
                        return listing.defaultModel ?? listing.models.first
                    }.value
                }
                let thinking = engine.launchThinking(spawn.takeThinkingOverride() ?? agent.thinkingLevel,
                                                     inherited: inherited?.thinking.flatMap(ThinkingLevel.init(rawValue:)))
                var launch = AgentHarnessLaunch(model: model, thinking: thinking, userHome: pi.userHome, socketPath: socketPath,
                                                instructionsDirectory: instructions.directory)
                launch.requiresFast = spawn.requiresFast
                launch.piHome = pi.home
                // What pi reads for a thread here: the space's own, then Settings ▸ Skills', then how to work in Shepherd.
                let space = URL(fileURLWithPath: cwd, isDirectory: true)
                launch.skillDirectories = [space.appendingPathComponent(".shepherd/skills"), space.appendingPathComponent(".agents/skills"),
                                           pi.files.sharedSkills]
                launch.toolEnvironment = AgentHarnessLaunch.tools(for: agent, settings: spawn.settings, isAutomation: spawn.isAutomation)
                if launch.toolEnvironment["SHEPHERD_PANES"] == "1", let skill = try? PanesExtension.installedSkillFolder() {
                    launch.skillDirectories.append(skill)
                }
                // The design skill, as pi's design extension hands it a design's agent and a thread that may target designs.
                if launch.toolEnvironment["SHEPHERD_DESIGN_ID"] != nil || launch.toolEnvironment["SHEPHERD_DESIGN_TOOLS"] == "1" {
                    launch.skillDirectories.append(try DesignExtension.installedSkillFolder())
                }
                let files = (try? suggestions.snapshot())?.settings.files(for: spawn.isAutomation ? .automation : .thread) ?? []
                launch.toolEnvironment["SHEPHERD_SUGGEST_FILES"] = agent.coordinatorFor == nil && files.contains(.agents) ? InstructionFile.agents.fileName : ""
                // A Project's thread gets its Project's tools, as pi's project extension gives them (`ShepherdTools.projectContext`):
                // a coordinator's typed tools and nothing else, a worker's plan, publish and question beside its own.
                if let project = self.state.projectContext(for: agent.id) {
                    launch.toolEnvironment["SHEPHERD_PROJECT_CONTEXT"] = try ProjectContextExtension.context(project)
                    launch.toolEnvironment["SHEPHERD_PROJECT_COORDINATOR"] = agent.coordinatorFor != nil ? "1" : "0"
                    if agent.coordinatorFor != nil {
                        for key in ["SHEPHERD_EXT_BROWSER", "SHEPHERD_COMPUTER_USE", "SHEPHERD_COMPUTER_USE_HOME", "SHEPHERD_DESIGN_TOOLS", "SHEPHERD_DESIGN_REFS"] {
                            launch.toolEnvironment[key] = nil
                        }
                    }
                }
                launch.promptDirectories = [space.appendingPathComponent(".shepherd/prompts"), pi.home.appendingPathComponent("prompts")]
                launch.threadsStartThreads = spawn.settings.threadsStartThreads
                launch.options = spawn.settings.harnessOptions
                launch.askedByStarter = Self.askedByStarter(agent, in: self.state)
                noteAsking(agent.id, !MuseHarness.fullAccess(for: agent, environment: launch.toolEnvironment, engine: engine,
                                                             options: launch.options))
                launch.toolEnvironment.merge(harnessEnvironment(spawn.settings.harnessOptions)) { $1 }
                if spawn.settings.visionModel.hasPrefix("pi:"), harnessOffer.isOn(.pi) {
                    let setup = pi
                    launch.toolEnvironment[PiVision.commandKey] = await Task.detached { PiVision.command(pi: setup) }.value
                }
                // Settings ▸ Hooks, which the host runs on the thread's events (`KestrelHooks`); a coordinator runs none.
                if agent.coordinatorFor == nil, agent.sideChatOf == nil {
                    launch.toolEnvironment[HooksExtension.environmentKey] = pi.home.deletingLastPathComponent()
                        .appendingPathComponent("hooks", isDirectory: true).path
                }
                if let model { launch.toolEnvironment["SHEPHERD_MODEL"] = model }
                // What pi's context and vision extensions and its Compact at setting give a thread, in Kestrel's own terms.
                if engine != .claude {
                    launch.context = await kestrelContext(model: model, harness: harness, settings: spawn.settings)
                }
                // Another harness's conversation: the one a hand-off wrote, else pi's, when this harness has none yet.
                launch.seedHistory = pendingSeeds.removeValue(forKey: agent.id)
                if launch.seedHistory == nil, harness.transcript(sessionID: agent.effectivePiSessionID, cwd: cwd) == nil {
                    launch.seedHistory = try await seedFromPi(agent: agent, cwd: cwd, requiring: spawn.seedProof)
                }
                launch.toolEnvironment.merge(await Self.commandEnvironment(for: agent, launch: launch.toolEnvironment,
                                                                           support: pi.home.deletingLastPathComponent(),
                                                                           engine: engine, options: launch.options)) { $1 }
                // Settings ▸ Tools ▸ MCP servers, as a pi thread here gets them.
                launch.mcp = try await harnessMCP(spawn, cwd: cwd, loopStep: launch.toolEnvironment["SHEPHERD_LOOP_STEP"]?
                    .split(separator: ":").dropFirst(2).first.map(String.init))
                kestrelSignIns.set(launch.mcp.signIns, for: agent.id)
                // A side chat, a coordinator and a read-only thread are meant to have none (`ClaudeMCP`).
                if !(engine == .claude && launch.context.readOnly) {
                    let servers = launch.mcp, home = pi.home, name = harnessName(engine)
                    unusable = await Task.detached { HarnessMCP.unusable(engine, name: name, launch: servers, piHome: home) }.value
                }
                if engine == .claude {
                    // Keychain and instruction IO must not hold up the main actor.
                    command = try await Task.detached { [launch] in
                        try harness.command(for: agent, cwd: cwd, launch: launch)
                    }.value
                } else {
                    command = try harness.command(for: agent, cwd: cwd, launch: launch)
                }
            } catch {
                command = SessionCommand(argv: AgentHarnessLaunchLine.refused(String(describing: error)).argv, env: [:])
            }
        }
        StartTimeline.mark("spawn.command-built", agent.id.rawValue)
        guard spawn.stillWanted(), let started = command else { return nil }
        let releaseCheckout = try spawn.reserveCheckout?(cwd)
        defer { releaseCheckout?() }
        guard let info = try await createAgentSession(agent: agent.id, ticket: spawn.consultationTicket,
            params: CreateSessionParams(cwd: cwd, command: started.argv, cols: spawn.cols, rows: spawn.rows,
                                        env: started.env.isEmpty ? nil : started.env, runtime: .rpc), startup: spawn.startup,
            fence: spawn.fence, interrupted: spawn.interrupted) else { return nil }
        if !unusable.isEmpty {
            await enqueueValue { [unusable] in
                for line in unusable { self.rpcSession(info.id)?.1.recordHostNotice(line, level: .info) }
            }
        }
        return info
    }

    /// A Kestrel thread's context options (`KestrelLaunch.context`): the model lists are read off the main actor.
    @MainActor
    func kestrelContext(model: String?, harness: any AgentHarness, settings: AgentLaunchSettings) async -> KestrelLaunch.Context {
        let offer = harnessOffer, catalog = modelCatalog, files = pi.files
        let endpoints = (harness as? KestrelHarness)?.engine.endpointProviders ?? []
        // Kestrel's own values; another harness compacts and trims for itself.
        let kestrel = harness.id == .kestrel, options = settings.harnessOptions
        let trim = kestrel && HarnessSettings.value("kestrel", HarnessSettings.Option.trimToolOutput, in: options) == HarnessSetting.on
        let compactAt = kestrel ? Int(HarnessSettings.value("kestrel", HarnessSettings.Option.compactAt, in: options)) : nil
        return await Task.detached {
            KestrelLaunch.launchContext(model: model, trimToolOutput: trim, compactAtPercent: compactAt, visionModel: settings.visionModel,
                                        catalog: catalog(), endpointProviders: endpoints) { offer.models(of: harness) }
        }.value
    }

    /// Settings ▸ Harnesses as a thread starts: agent_spawn offers these, and the host checks again when one is asked for.
    /// The first is the default of a managed build.
    var enabledHarnesses: [AgentEngine] {
        AgentEngine.byDefault([AgentEngine.pi] + harnesses.keys.sorted { $0.rawValue < $1.rawValue }, engine: { $0 }).filter(harnessOffer.isOn)
    }

    var harnessEnvironment: [String: String] { harnessEnvironment(harnessOptions.withLock { $0 }) }

    /// What a launch with these page settings gets, its helpers' included.
    func harnessEnvironment(_ options: HarnessSettings.Values) -> [String: String] {
        var env = ["SHEPHERD_HARNESSES": enabledHarnesses.map(\.rawValue).joined(separator: ",")]
        // How a Pi thread's children extension starts helpers on enabled harnesses.
        if harnessOffer.isOn(.claude), let claude = harnesses[.claude] as? ClaudeHarness {
            env["SHEPHERD_CLAUDE_CHILD"] = claude.childSetup
        }
        if harnessOffer.isOn(.kestrel), let engine = (harnesses[.kestrel] as? KestrelHarness)?.engine { env[KestrelLaunch.childKey] = KestrelLaunch.childLaunch(engine) }
        if harnessOffer.isOn(.muse), let muse = harnesses[.muse] as? MuseHarness {
            env["SHEPHERD_MUSE_CHILD"] = ChildLauncher.museSetup(muse, options: options, current: ChildLauncher.optionsFile(in: pi.files))
        }
        if harnessOffer.isOn(.codex), let codex = harnesses[.codex] as? CodexHarness {
            env["SHEPHERD_CODEX_CHILD"] = ChildLauncher.codexSetup(codex, options: options, current: ChildLauncher.optionsFile(in: pi.files))
        }
        return env
    }

    /// The model agent_spawn asked for, as New thread names it: pi's bare, another harness's led by its id. A harness that is
    /// off or missing, or a model it doesn't offer, is refused with what is offered; "kestrel:" alone takes its first model.
    nonisolated func spawnModel(_ asked: String?, validateModel: Bool = true) async -> Result<String?, AgentStartFailure> {
        let on = enabledHarnesses
        let managed = harnessOffer.runtimes != nil
        if managed, on.isEmpty {
            return .failure(AgentStartFailure(message: "Install or enable a harness in Settings before starting a thread."))
        }
        let fallback = managed ? on.first.flatMap { $0 == .pi ? nil : $0.qualified("") } : nil
        guard let asked = asked ?? fallback else { return .success(nil) }
        let (engine, model) = AgentEngine.parse(asked)
        if managed, !on.contains(engine) {
            let name = harnessName(engine)
            return .failure(AgentStartFailure(message: "Install or enable \(name) in Settings → \(name) to start this thread."))
        }
        let names = on.map { harnesses[$0]?.name ?? ($0 == .pi ? "Pi" : $0.rawValue) }.joined(separator: ", ")
        guard engine != .pi else {
            if asked.hasPrefix("pi:") { return model.isEmpty ? .success(nil) : .success(model) }
            return .success(asked)
        }
        guard let harness = harnesses[engine] else {
            return .failure(AgentStartFailure(message: "There's no harness called \(engine.rawValue). Harnesses on: \(names)."))
        }
        guard on.contains(engine) else {
            return .failure(AgentStartFailure(message: "\(harness.name) is off in Settings ▸ \(harness.name). Harnesses on: \(names)."))
        }
        // A client can name a custom model not in the provider's list. Only agent_spawn validates that list.
        if !validateModel, !model.isEmpty { return .success(asked) }
        let offer = harnessOffer
        let listing = await Task.detached { offer.models(of: harness) }.value
        let offered = listing.models
        if model.isEmpty {
            guard let first = listing.defaultModel ?? offered.first else {
                return .failure(AgentStartFailure(message: "\(harness.name) has no models signed in. Sign in under Settings ▸ \(harness.name)."))
            }
            return .success(engine.qualified(first))
        }
        guard offered.isEmpty || offered.contains(model) else {
            let some = offered.prefix(8).joined(separator: ", ")
            return .failure(AgentStartFailure(message: "\(harness.name) doesn't offer \(model). It offers: \(some)\(offered.count > 8 ? ", …" : "")."))
        }
        return .success(engine.qualified(model))
    }

    /// Server queue. A thread on a harness other than pi keeps its model and thinking level in its agent record, since
    /// only pi's session keeps them: what its engine now runs with is saved for its next start.
    func rememberHarnessSetting(agentID: AgentID, model: String?, thinking: RPCThreadState.ThinkingUpdate) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), !agent.runsOnPi else { return }
        let level: ThinkingLevel? = switch thinking {
        case .unchanged: agent.thinkingLevel
        case .replace(let value): value
        }
        guard (model != nil && model != agent.model) || level != agent.thinkingLevel else { return }
        if agent.engine == .kestrel, let model, model != agent.model { kestrelModelChanged(agentID: agentID, model: model) }
        try? mutateState { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
            if let model { state.agents[index].model = model }
            state.agents[index].thinkingLevel = level
        }
    }

    /// Server queue. A Kestrel thread switched models: whether its pictures are described, and its window for compaction,
    /// follow the new one, as pi's vision extension and compaction read the model each request.
    func kestrelModelChanged(agentID: AgentID, model: String) {
        guard let features = rpcThread(forAgent: agentID)?.kestrelFeatures,
              let harness = harnesses[AgentEngine(rawValue: features.environment["SHEPHERD_HARNESS_ENGINE"] ?? "kestrel")] else { return }
        let offer = harnessOffer, catalog = modelCatalog
        let endpoints = (harness as? KestrelHarness)?.engine.endpointProviders ?? []
        let compactAt = harness.id == .kestrel
            ? Int(HarnessSettings.value("kestrel", HarnessSettings.Option.compactAt, in: harnessOptions.withLock { $0 })) : nil
        let vision = features.environment["SHEPHERD_VISION_MODELS"] ?? ""
        DispatchQueue.global(qos: .utility).async { [weak features] in
            let context = KestrelLaunch.launchContext(model: model, trimToolOutput: false,
                                                      compactAtPercent: compactAt, visionModel: vision,
                                                      catalog: catalog(), endpointProviders: endpoints) { offer.models(of: harness) }
            features?.queue.async { features?.contextChanged(context) }
        }
    }

    public static func folderExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: (path as NSString).expandingTildeInPath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Forked threads retain space ownership and cwd but not worktree-management metadata.
    /// Verify Git's actual relationship off the main actor, never infer ownership from sibling names.
    static func ownedWorktreeWithoutMetadata(agent: Agent, cwd: String, state: ShepherdState) async -> Bool {
        guard agent.worktreeBranch == nil, agent.worktreePath == nil,
              let space = state.spaces.first(where: { $0.id == agent.spaceID }),
              PiHome.canonical(space.path) != PiHome.canonical(cwd) else { return false }
        let owner = PiHome.canonical(space.path)
        return await Task.detached(priority: .userInitiated) {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: URL(fileURLWithPath: cwd).appendingPathComponent(".git").path,
                                                 isDirectory: &directory), !directory.boolValue else { return false }
            return (try? GitWorktree.containsCheckout(repo: owner, checkout: cwd)) == true
        }.value
    }
}
