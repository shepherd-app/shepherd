import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What the host starts a client's threads and terminals with (`serveThreads`), read
/// at each request.
public struct ThreadHosting {
    public struct Defaults: Sendable {
        public var model: String?
        public var thinking: ThinkingLevel
        public var serviceTier: ServiceTier
        public var worktreeBaseMode: WorktreeBaseMode
        public var worktreeFetchBeforeCreate: Bool
        /// Settings ▸ Agents ▸ Threads a thread starts work in: where `agent_spawn` puts one that doesn't say.
        public var subThreadPlace: SpawnPlace
        /// Settings ▸ Agents ▸ Threads can start threads: off, agent_spawn is refused in a turn a person didn't start.
        public var threadsStartThreads: Bool

        public init(model: String?, thinking: ThinkingLevel, serviceTier: ServiceTier,
                    worktreeBaseMode: WorktreeBaseMode, worktreeFetchBeforeCreate: Bool, subThreadPlace: SpawnPlace = .checkout,
                    threadsStartThreads: Bool = false) {
            self.threadsStartThreads = threadsStartThreads
            self.model = model
            self.thinking = thinking
            self.serviceTier = serviceTier
            self.worktreeBaseMode = worktreeBaseMode
            self.worktreeFetchBeforeCreate = worktreeFetchBeforeCreate
            self.subThreadPlace = subThreadPlace
        }
    }

    public var defaults: @MainActor () -> Defaults
    public var launch: @MainActor () -> AgentLaunchSettings
    /// What each agent's pi gets for MCP.
    public var mcp: AgentSpawn.MCP
    /// A terminal's shell: the user's login command.
    public var shell: @MainActor () -> SessionCommand

    public init(defaults: @escaping @MainActor () -> Defaults, launch: @escaping @MainActor () -> AgentLaunchSettings,
                mcp: @escaping AgentSpawn.MCP = { _, _, _, _, _ in nil }, shell: @escaping @MainActor () -> SessionCommand) {
        self.defaults = defaults
        self.launch = launch
        self.mcp = mcp
        self.shell = shell
    }
}

/// Threads and terminals on the host: the requests a client (the app over `host.sock`, an
/// iPhone, another Mac) makes of them, and an agent's own `terminal_*` tools, answered here. A terminal's shell starts when a client asks for it.
extension SessionServer {
    /// Serves threads and terminals from here on. Once per server, before clients connect.
    @MainActor
    public func serveThreads(_ hosting: ThreadHosting) {
        harnessSwitchHosting = hosting
        onRemoteCreationOptions = { [weak self] spaceID, cwd, fetchFirst, completion in
            Task { @MainActor in
                // An empty space is No space: the defaults alone, as no repository has a base.
                let space = self?.state.spaces.first(where: { $0.id == spaceID })
                guard self != nil, space != nil || spaceID.rawValue.isEmpty else {
                    return completion(.failure(RemoteCreateAgentError("Space no longer exists")))
                }
                let defaults = hosting.defaults()
                let fetch = fetchFirst ?? defaults.worktreeFetchBeforeCreate
                let resolution = await Task.detached {
                    guard let space, let cwd else { return GitWorktree.BaseResolution(startPoint: nil, display: "", note: "") }
                    // Start fetches (`startRequestedAgent`), so the form doesn't wait for a fetch it may never use.
                    return GitWorktree.resolveBase(repo: cwd, mode: defaults.worktreeBaseMode,
                                                   fetchFirst: fetch, projectBase: space.worktreeBase, fetchesAtStart: true)
                }.value
                var spaceModel: String?
                if let space { spaceModel = await self?.projects.startupModel(for: space.path) }
                completion(.success(.init(base: resolution.display, note: resolution.note, fetchFirst: fetch,
                                          model: defaults.model, thinking: defaults.thinking, serviceTier: defaults.serviceTier,
                                          spaceModel: spaceModel)))
            }
        }
        fleetThreadHosting = hosting
        onRemoteCreateAgent = { [weak self] request, completion in
            StartTimeline.mark("thread.request")
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do {
                    if let moved = request.moved {
                        completion(.success(try await self.adoptMovedThread(request, moved, hosting: hosting)))
                    } else {
                        let receipt = try await self.startHostedThread(request, hosting: hosting, source: .client)
                        self.stashStartupReceipt(receipt)
                        completion(.success(receipt.agentID))
                    }
                }
                catch let failure as AgentStartFailure { completion(.failure(RemoteCreateAgentError(failure))) }
                catch { completion(.failure(RemoteCreateAgentError(String(describing: error)))) }
            }
        }
        onRemoteAgentAction = { [weak self] agentID, action, completion in
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do {
                    try await self.perform(action, on: agentID, hosting: hosting)
                    completion(.success(()))
                } catch let refusal as RemoteCreateAgentError {
                    // Said to the person as it is, not as a Swift value.
                    completion(.failure(refusal))
                } catch let refusal as ProjectFileError {
                    completion(.failure(RemoteCreateAgentError(refusal.description, code: refusal.code)))
                } catch {
                    completion(.failure(RemoteCreateAgentError(String(describing: error))))
                }
            }
        }
        let panes: (PaneRequest, @escaping (PaneOutcome) -> Void) -> Void = { [weak self] request, respond in
            Task { @MainActor in
                guard let self else { return respond(.failed(code: "unavailable", message: "host is shutting down")) }
                respond(await self.handleTerminalRequest(request, hosting: hosting))
            }
        }
        onPaneRequest = panes
        onRemotePaneRequest = panes
        // An agent's agent_* tools: its peers are this host's threads.
        serveAgentPeers(AgentPeerHosting(
            defaults: hosting.defaults,
            startAgent: { [unowned self] request in
                let receipt = try await startHostedThread(request, hosting: hosting, source: .peer)
                if let parent = request.startedBy?.agentID {
                    observePeerStartup(receipt, parent: parent, hosting: hosting)
                }
                return receipt.agentID
            },
            deleteAgent: { [unowned self] id, done in
                Task { @MainActor in
                    do { try await deleteAgent(id); done(nil) } catch { done(error) }
                }
            },
            moveThread: { [unowned self] id, spaceID in try await moveRequestedThread(id, to: spaceID, hosting: hosting) }))
        // The branch picker's "move here" restarts pi, so it needs the launch settings here; every
        // other query goes on to `serveAgentQueries`' handler.
        let queries = onRemoteAgentQuery
        onRemoteAgentQuery = { [weak self] agentID, query, local, completion in
            guard case .moveToCheckout(let path, let branch) = query else {
                guard let queries else { return completion(.failure(RemoteCreateAgentError("Open Shepherd on the host for this."))) }
                return queries(agentID, query, local, completion)
            }
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do {
                    try await self.restartingAfterMove(agentID, hosting: hosting) {
                        try await self.moveThreadToCheckout(agentID, path: path, branch: branch)
                    }
                    completion(.success(.ok))
                } catch let refusal as ProjectFileError {
                    completion(.failure(RemoteCreateAgentError(refusal.description, code: refusal.code)))
                } catch { completion(.failure(RemoteCreateAgentError(String(describing: error)))) }
            }
        }
        watchCheckouts()
        // A client opened a thread whose pi has not started since the host did.
        onNativeThreadDemand = { [weak self] agentID in
            Task { @MainActor in await self?.startThreadPi(agentID, hosting: hosting) }
        }
        serveHostedDesigns(hosting)
        // No web view here: the app's window draws boards.
        relayDesignDrawingToApp()
        // Nor a window: review_diff and Remove space's confirmation are the app's.
        relayWindowRequestsToApp()
    }

    /// The header's branch chip and recorded worktree branches with no app: each thread's
    /// checkout read after the events the app's view model reads it after (a thread appearing, a
    /// tool that may write files, a subagent writing files or ending, a turn starting or ending).
    @MainActor
    private func watchCheckouts() {
        let monitor = CheckoutMonitor(read: CheckoutMonitor.git) { [weak self] ids, cwd, checkout in
            await self?.setAgentCheckouts(ids, checkout, directory: cwd)
        }
        let (onState, onTool, onStatus, onChildren) = (onStateChanged, onAgentToolFinished, onAgentStatus, onAgentChildrenTouchedFiles)
        onStateChanged = { state in
            onState?(state)
            MainActor.assumeIsolated { monitor.sync(directories: CheckoutMonitor.directories(state), order: state.agents.map(\.id)) }
        }
        onAgentToolFinished = { id, tool in
            onTool?(id, tool)
            MainActor.assumeIsolated { if CheckoutMonitor.touchesFiles(tool: tool) { monitor.refresh(id, after: .seconds(1)) } }
        }
        onAgentChildrenTouchedFiles = { id in
            onChildren?(id)
            MainActor.assumeIsolated { monitor.refresh(id, after: .seconds(1)) }
        }
        onAgentStatus = { id, status, failure in
            onStatus?(id, status, failure)
            MainActor.assumeIsolated { monitor.refresh(id, after: .milliseconds(300)) }
        }
        // The thread the app shows, after a selection or the app coming back: a commit in a
        // terminal or an editor's save changed no state.
        onThreadFocused = { id in MainActor.assumeIsolated { monitor.refresh(id, priority: true) } }
        monitor.sync(directories: CheckoutMonitor.directories(state), order: state.agents.map(\.id))
    }

    /// Starts a thread's pi with the host's launch settings; a failure is logged.
    @MainActor @discardableResult
    func startThreadPi(_ agentID: AgentID, hosting: ThreadHosting, checksResume: Bool = true, model: String? = nil,
                       interrupted: InterruptedWork? = nil, consultationTicket: UUID? = nil) async -> SessionID? {
        try? await startBoundThread(agentID, hosting: hosting, checksResume: checksResume, model: model,
                                   interrupted: interrupted, consultationTicket: consultationTicket)
    }

    @MainActor @discardableResult
    func startBoundThread(_ agentID: AgentID, hosting: ThreadHosting, checksResume: Bool = true, model: String? = nil,
                          interrupted: InterruptedWork? = nil, consultationTicket: UUID? = nil,
                          key: LaunchProbes.Key? = nil, resume: PiResume? = nil, kestrelResume: KestrelResume? = nil,
                          strict: Bool = false, retry: AgentStartup.Retry? = nil) async throws -> SessionID? {
        guard let agent = state.agents.first(where: { $0.id == agentID }), interrupted?.matches(state) != false else { throw CancellationError() }
        var spawn = AgentSpawn(agent: agent, cwd: "", settings: hosting.launch())
        spawn.mcp = hosting.mcp
        spawn.checksResume = checksResume
        spawn.consultationTicket = consultationTicket
        if let interrupted {
            spawn.interrupted = interrupted
            spawn.stillWanted = { [unowned self] in interrupted.matches(self.state) }
        }
        if let model { spawn.takeModelOverride = { model } }
        if key != nil || resume != nil || kestrelResume != nil {
            do {
                let (prepared, pane) = try LaunchFence.prepared(agent, in: state)
                spawn.fence = LaunchFence(agent: prepared, pane: pane, key: key, resume: resume, kestrelResume: kestrelResume)
            } catch {
                if strict { throw error }
                await keepRefusedStart(agentID, error: error)
                return nil
            }
        }
        spawn.seedProof = resume
        spawn.handOff = strict
        do {
            if let retry {
                let (_, events) = AsyncStream<AgentStartupReceipt.Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
                spawn.startup = AgentStartup(opening: nil, events: events, waitsForBinding: true, retry: retry)
            }
            return try await respawnAgent(spawn)?.id
        } catch is CancellationError where interrupted != nil {
            return nil
        } catch let failed as PaneBindingFailed {
            killSession(failed.sessionID)
            if strict { throw failed }
        } catch is CancellationError {
            // A canceled restart neither spawns nor warns.
            if strict { throw CancellationError() }
        } catch {
            ShepherdLog.warning("start of \(agentID) failed: \(error)")
            if strict { throw error }
        }
        return nil
    }

    /// A sign-in landed in this process's own store (a client's, served by the host): every pi thread that stopped because
    /// nothing signed in for its model, and that `waitsOn` this sign-in (the thread and pi's lines), starts again as
    /// Retry does. The app's own sign-ins restart through its view model.
    @MainActor
    public func restartThreadsAwaitingSignIn(hosting: ThreadHosting, where waitsOn: (Agent, [String]) -> Bool) async {
        for agent in state.agents where agent.runsOnPi {
            guard let (_, pane) = try? threadPane(of: agent.id), let session = pane.sessionID,
                  let problem = await enqueueValue({ self.startProblem(of: session) }), problem.kind == .notSignedIn,
                  waitsOn(agent, problem.lines) else { continue }
            // A first message nothing has read goes only when the person says Retry.
            guard await heldOpening(sessionID: session) == nil else { continue }
            do { try await perform(.restartPi(newConversation: false), on: agent.id, hosting: hosting) }
            catch { ShepherdLog.warning("restart of \(agent.id) after a sign-in failed: \(error)") }
        }
    }

    /// Moves a thread to another space as the app's drag does (`moveThread` stops its pi). A pi
    /// that ran starts again in the new space, or in the old one when the move failed after
    /// stopping it; a thread that was dormant stays dormant until a client opens it.
    @MainActor
    private func moveRequestedThread(_ agentID: AgentID, to spaceID: SpaceID, hosting: ThreadHosting) async throws {
        try await restartingAfterMove(agentID, hosting: hosting) { try await self.moveThread(agentID, to: spaceID) }
    }

    /// `move` stops the thread's pi (`relocateThread`); a pi that ran starts again afterwards,
    /// wherever the thread now is.
    @MainActor
    private func restartingAfterMove(_ agentID: AgentID, hosting: ThreadHosting, _ move: () async throws -> Bool) async throws {
        let sessionID = state.agents.first { $0.id == agentID }.flatMap { agent in
            state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
        }
        let wasAlive = if let sessionID { await sessionInfo(sessionID: sessionID)?.isAlive == true } else { false }
        do {
            guard try await move() else { return }
        } catch {
            // Only a pi the move had already stopped starts again.
            if wasAlive, let sessionID, await sessionInfo(sessionID: sessionID)?.isAlive != true { await startThreadPi(agentID, hosting: hosting) }
            throw error
        }
        if wasAlive { await startThreadPi(agentID, hosting: hosting) }
    }

    /// A client's new thread, in a new worktree when it names a branch.
    @MainActor
    func startRequestedAgent(_ request: RemoteCreateAgentRequest, hosting: ThreadHosting) async throws -> AgentID {
        if let moved = request.moved { return try await adoptMovedThread(request, moved, hosting: hosting) }
        return try await startHostedThread(request, hosting: hosting, source: .client).agentID
    }

    enum ThreadSource { case client, peer, worker }

    @MainActor
    func stashStartupReceipt(_ receipt: AgentStartupReceipt) {
        startupReceipts.append((receipt.agentID, receipt))
        if startupReceipts.count > 64 {
            // Never evict a pending receipt under unrelated launches: only receipts for deleted agents go.
            let live = Set(state.agents.map(\.id))
            startupReceipts.removeAll { !live.contains($0.0) }
        }
        if startupReceipts.count > 1024 { startupReceipts.removeFirst(startupReceipts.count - 1024) }
    }

    @MainActor
    func takeStartupReceipt(for agentID: AgentID) -> AgentStartupReceipt? {
        guard let index = startupReceipts.firstIndex(where: { $0.0 == agentID }) else { return nil }
        return startupReceipts.remove(at: index).1
    }

    /// The receipt-returning creation all hosted threads share. `source` names the caller for launch routing.
    @MainActor
    func startHostedThread(_ request: RemoteCreateAgentRequest, hosting: ThreadHosting, source: ThreadSource) async throws -> AgentStartupReceipt {
        let defaults = hosting.defaults()
        var spaceID = request.spaceID, cwd = request.cwd
        var makeCheckout: (@Sendable () async throws -> (display: String, startCommit: String?, identity: String?))?
        if request.standalone, let agentID = request.agentID {
            (spaceID, cwd) = try await standaloneThreadFolder(for: agentID)
        }
        guard let space = state.spaces.first(where: { $0.id == spaceID }) else {
            throw RemoteCreateAgentError("Space no longer exists")
        }
        var startupModel = request.model
        if startupModel == nil, request.piSessionID == nil, !request.standalone {
            startupModel = await projects.startupModel(for: space.path)
        }
        // A default for a different harness must not reroute a Pi resume.
        let defaultEngine = defaults.model.flatMap { AgentEngine.parseLaunch($0).engine } ?? .pi
        if startupModel == nil, request.piSessionID == nil || defaultEngine == .pi {
            startupModel = defaults.model
        }
        var config = NewAgentConfig(spaceID: spaceID, workingDirectory: cwd ?? space.path,
                                    model: startupModel,
                                    thinking: request.thinking,
                                    inheritedThinking: defaults.thinking,
                                    initialPrompt: request.initialPrompt, initialImages: request.initialImages,
                                    serviceTier: request.serviceTier)
        config.requestedThinking = request.thinkingPicked ? request.thinking : nil
        config.openingReview = request.openingReview
        config.initialName = request.name
        config.piSessionID = request.piSessionID
        config.reservedAgentID = request.agentID
        config.creationReceipt = request.creationReceipt.map {
            // A standalone request resolves its hidden space only here.
            Agent.CreationReceipt(caller: $0.caller, digest: $0.digest, spaceID: spaceID)
        }
        if let path = request.worktreePath, let branch = request.worktreeBranch {
            // An existing checkout (an imported worktree): it must be the space's repository's, on `branch`.
            let identity = try await Task.detached { try GitWorktree.identity(at: path) }.value
            let repo = try await Task.detached { try GitWorktree.primaryCheckout(at: space.path) }.value
            guard identity.repo == repo, identity.branch == branch else {
                throw RemoteCreateAgentError("That checkout isn't \(branch) of \(space.name)'s repository.")
            }
            config.workingDirectory = identity.path
            config.worktreeBranch = branch
            config.worktreeBase = request.worktreeBase
            config.worktreePath = identity.path
        } else if let branch = request.worktreeBranch {
            let repo = config.workingDirectory
            let fetchFirst = request.worktreeFetchFirst ?? defaults.worktreeFetchBeforeCreate
            let trimmed = request.worktreeBase?.trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = trimmed?.isEmpty == false ? trimmed : nil
            let exists = request.worktreeBranchExists
            let reviewHead = request.requiredReviewHead
            let required = request.requiredBaseCommit
            let worker = request.orchestratorCreationAuthorization != nil && request.startedBy?.orchestratorWork != nil
            // An existing remote branch ("origin/x") is checked out as a local x tracking it (`addExisting`).
            let local = exists && branch.hasPrefix("origin/") ? String(branch.dropFirst("origin/".count)) : branch
            let path = GitWorktree.destination(repo: repo, branch: local)
            try await Task.detached {
                guard try GitWorktree.primaryCheckout(at: repo) == GitWorktree.primaryCheckout(at: space.path) else {
                    throw RemoteCreateAgentError("Choose a directory in the selected space's repository")
                }
                guard !FileManager.default.fileExists(atPath: path) else { throw GitWorktree.Failure(message: "\(path) already exists") }
            }.value
            // Makes the checkout and returns its base as shown, with the commit it actually started from. The fetch
            // and git worktree add take seconds in a real repository, so this runs once the thread shows.
            makeCheckout = {
                try await Task.detached {
                    let start: (point: String?, display: String)
                    if let chosen {
                        if !fetchFirst || GitWorktree.namesBranch(repo: repo, base: chosen) {
                            GitWorktree.fetchPicked(repo: repo, base: chosen, fetchFirst: fetchFirst)
                        } else {
                            // A typed commit, tag or `origin/HEAD` names no branch to fetch: the default base is fetched for it.
                            _ = GitWorktree.resolveBase(repo: repo, mode: defaults.worktreeBaseMode, fetchFirst: true,
                                                        projectBase: space.worktreeBase)
                        }
                        start = (chosen, chosen)
                    } else {
                        let resolution = GitWorktree.resolveBase(repo: repo, mode: defaults.worktreeBaseMode, fetchFirst: fetchFirst,
                                                                 projectBase: space.worktreeBase)
                        start = (resolution.startPoint, resolution.display)
                    }
                    let identity: String?
                    if worker && !exists {
                        identity = try GitWorktree.addWorker(repo: repo, branch: branch, from: start.point, requiring: required)
                    } else {
                        if exists { _ = try GitWorktree.addExisting(repo: repo, branch: branch) }
                        else { _ = try GitWorktree.add(repo: repo, branch: branch, from: start.point, requiring: required) }
                        identity = nil
                    }
                    if let reviewHead { try GitWorktree.verifyReviewHead(worktree: path, expected: reviewHead) }
                    // The branch is new (or newly attached): its tip is what this checkout started from, read back
                    // rather than trusted from the name, which may move. The thread does not exist yet, so nothing
                    // could have committed to it first.
                    return (start.display, GitWorktree.branchTip(repo: repo, branch: local), identity)
                }.value
            }
            config.workingDirectory = path
            config.worktreeBranch = local
            config.worktreeBase = chosen
            config.worktreePath = path
        }
        config.dispatchedFrom = request.dispatchedFrom
        config.startedBy = request.startedBy
        config.orchestrator = request.orchestrator
        if let origin = request.automationOrigin {
            config.automationOrigin = origin
            config.isAutomation = true
        }
        // A thread Fleet started for work in a folder of the repository starts in that folder of its fresh checkout,
        // so its checkout is made before the thread is.
        if let subdirectory = request.subdirectory, config.worktreePath != nil {
            if let made = makeCheckout {
                config.worktreeBase = try await made().display
                makeCheckout = nil
            }
            let folder = URL(fileURLWithPath: config.workingDirectory).appendingPathComponent(subdirectory).path
            if Self.folderExists(folder) { config.workingDirectory = folder }
        }
        // Otherwise the thread shows at once, with its opening prompt, and its checkout is made while it does.
        let picked = config.worktreeBase
        let prepare = makeCheckout.map { made in
            { @MainActor (id: AgentID) async throws in
                let checkout = try await made()
                if picked == nil || checkout.startCommit != nil || checkout.identity != nil {
                    try await self.setAgentWorktree(id, base: picked == nil ? checkout.display : nil, baseCommit: checkout.startCommit,
                                                    workerCheckoutIdentity: checkout.identity)
                }
            }
        }
        return try await startNewAgentWithReceipt(config, launch: hosting.launch(), defaultServiceTier: defaults.serviceTier, mcp: hosting.mcp,
                                                 prepare: prepare, authorized: request.orchestratorCreationAuthorization)
    }

    /// A client's action on one of its threads.
    @MainActor
    func perform(_ action: RemoteAgentAction, on agentID: AgentID, hosting: ThreadHosting) async throws {
        if !Self.isReadOnlyAgentAction(action) { try await verifyRemoteAssignmentCheck() }
        switch action {
        case .rename(let name): try await renameAgent(agentID, to: name)
        case .reorder(let target): try await reorderAgent(agentID, onto: target)
        case .deleteKeepingWorktree: try await deleteAgent(agentID)
        case .move(let spaceID): try await moveRequestedThread(agentID, to: spaceID, hosting: hosting)
        case .renameTerminal(let paneID, let title):
            let (tab, _) = try terminal(paneID, of: agentID)
            let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            try await updateLayoutStructure(tabID: tab.id, layout: tab.layout.updatingLeaf(paneID) {
                $0.title = name?.isEmpty == false ? name : nil
            })
        case .killTerminalProcess(let paneID):
            let (_, leaf) = try terminal(paneID, of: agentID)
            guard let session = leaf.sessionID, await killForegroundCommand(sessionID: session) else {
                throw RemoteCreateAgentError("Nothing is running in that terminal.")
            }
        case .startTerminal(let paneID):
            let (tab, _) = try terminal(paneID, of: agentID)
            _ = try await startTerminal(paneID, inTab: tab.id, shell: hosting.shell())
        case .openTerminal(let cwd, let command):
            let (_, thread) = try threadPane(of: agentID)
            let root = URL(fileURLWithPath: (thread.cwd as NSString).expandingTildeInPath).standardizedFileURL.path
            let target = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath).standardizedFileURL.path
            guard target == root || target.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
                throw RemoteCreateAgentError("That folder is not in the thread's folder.")
            }
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RemoteCreateAgentError("Nothing to run.") }
            let outcome = await handleTerminalRequest(.open(agentID: agentID, axis: .vertical, cwd: target, relativeTo: nil, command: command),
                                                      hosting: hosting)
            if case .failed(_, let message) = outcome { throw RemoteCreateAgentError(message) }
        case .restartPi(let newConversation, let model, let retry):
            let (_, thread) = try threadPane(of: agentID)
            var route: AgentStartup.Retry?
            if let session = thread.sessionID {
                guard await sessionInfo(sessionID: session)?.isAlive != true else { return }
                // Single-flight: another Retry owns the hold's start; this one is already answered.
                let claim = try await authorizeAndBeginRetry(retry, sessionID: session, agentID: agentID, model: model)
                guard claim.admitted else { return }
                route = claim.retry
            } else if retry != nil {
                throw RemoteCreateAgentError("That Retry is stale. Refresh the thread.")
            }
            await retryUnboundStart(agentID)
            let started = try? await startBoundThread(agentID, hosting: hosting, checksResume: !newConversation,
                                                      model: route?.model ?? model, retry: route)
            if started == nil, let route {
                await releaseRetry(route.held)
            }
        case .markSeen(let upTo): try await markCompletionSeen(agentID, upTo: upTo)
        case .mutePushes(let muted): try await setPushMuted(agentID, muted: muted)
        case .setGroup(let group): try await setThreadGroup(agentID, group)
        case .autoRename: try await autoRename(agentID, hosting: hosting)
        case .readCheckout: onThreadFocused?(agentID)
        case .moveToMac(let request):
            // The thread named by the request is the one the action is on, whatever the request says.
            var request = request
            request.agentID = agentID
            try await moveThreadToMac(request)
        case .startSideChat(let question): _ = try await startSideChat(of: agentID, question: question, hosting: hosting)
        }
    }

    /// `/btw <question>`, from this Mac's app, a phone or another Mac (`RemoteAgentAction.startSideChat`): the thread's conversation
    /// so far, copied into a new pi session here as Fork Thread copies it, becomes its side chat, launched read-only in the thread's
    /// folder with `question` its first message. The side chat it had goes once this one exists; a failure leaves that one as it
    /// was. Nothing reaches the thread itself, which goes on with any turn it runs.
    @MainActor
    func startSideChat(of threadID: AgentID, question: String, hosting: ThreadHosting) async throws -> AgentID {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw RemoteCreateAgentError("Ask the side chat something after /btw.") }
        guard let thread = state.agents.first(where: { $0.id == threadID }), thread.sideChatOf == nil, state.isOrdinaryThread(thread) else {
            throw RemoteCreateAgentError("Only a thread of its own starts a side chat.")
        }
        // Refused before anything is copied, so the side chat it has stays.
        guard thread.engine != .antigravity else { throw RemoteCreateAgentError("Side chats don't work on Antigravity yet.") }
        let (_, pane) = try threadPane(of: threadID)
        let cwd = AgentLaunch.resolvedCwd(pane.cwd)
        // A thread that has written nothing yet has nothing to hand on: its side chat starts a conversation of its own. It runs on
        // the thread's harness, from a copy of the conversation in that harness's own files.
        let forked = try await forkConversation(of: thread, cwd: cwd)
        let earlier = state.agents.filter { $0.sideChatOf == threadID }.map(\.id)
        let defaults = hosting.defaults()
        var config = NewAgentConfig(spaceID: thread.spaceID, workingDirectory: cwd, model: thread.modelContinuing(fallback: defaults.model),
                                    thinking: thread.thinkingLevel ?? defaults.thinking, initialPrompt: question)
        config.initialName = "Side chat"
        config.nameIsFinal = true
        config.piSessionID = forked
        config.sideChatOf = threadID
        let id = try await startNewAgent(config, launch: hosting.launch(), defaultServiceTier: defaults.serviceTier, mcp: hosting.mcp)
        for old in earlier {
            do { try await deleteAgent(old) } catch SessionServerError.noSuchAgent {}
        }
        return id
    }

    /// An agent's `terminal_*` tool, or a client's terminal request: only the agent's own
    /// terminals, never its thread. A terminal is a tab of its own, so where to split is ignored.
    @MainActor
    func handleTerminalRequest(_ request: PaneRequest, hosting: ThreadHosting) async -> PaneOutcome {
        let agentID = request.agentID
        guard let (tab, thread) = try? threadPane(of: agentID) else {
            return .failed(code: "no_such_agent", message: "unknown agent \(agentID)")
        }
        func lookup(_ id: PaneID, threadCode: String) -> Result<LeafPane, PaneLookupRefusal> {
            guard let leaf = tab.layout.leaf(withID: id), leaf.isReview != true else {
                return .failure(PaneLookupRefusal(code: "no_such_terminal", message: "terminal \(id) is not in this agent's layout"))
            }
            guard leaf.agentID == nil, leaf.id != thread.id else {
                return .failure(PaneLookupRefusal(code: threadCode, message: "\(id) is the agent's own thread, not a terminal"))
            }
            return .success(leaf)
        }
        switch request {
        case .list:
            let focused: PaneID? = await enqueueValue { self.localFocusedPane }
            let leaves: [LeafPane] = TerminalPanel.tabs(in: tab.layout, thread: thread.id).map(\.leaf)
                .filter { $0.agentID == nil && $0.id != thread.id && $0.isReview != true }
            var panes: [PaneInfo] = []
            for leaf in leaves {
                panes.append(PaneInfo(id: leaf.id, cwd: leaf.cwd, isAgentPane: false, isFocused: leaf.id == focused,
                                      isAlive: await isRunning(leaf.sessionID)))
            }
            return .panes(panes)
        case .open(_, _, let cwd, _, let command):
            do { try await verifyRemoteAssignmentCheck() }
            catch let error as ProjectFileError { return .failed(code: error.code, message: error.description) }
            catch { return .failed(code: "forbidden", message: "Assignment control not granted.") }
            let terminal = LeafPane(cwd: cwd.map { ($0 as NSString).expandingTildeInPath } ?? thread.cwd)
            // Before the split, or a dead tab stays in the layout; never the home folder instead.
            guard Self.folderExists(terminal.cwd) else {
                return .failed(code: "no_such_directory", message: "\(terminal.cwd) is missing")
            }
            guard let layout = tab.layout.splitting(pane: thread.id, axis: .horizontal, newPane: terminal) else {
                return .failed(code: "open_failed", message: "could not open a terminal beside the thread")
            }
            do {
                try await updateLayoutStructure(tabID: tab.id, layout: layout)
                let session = try await startTerminal(terminal.id, inTab: tab.id, shell: hosting.shell())
                if let command, !command.isEmpty { typeCommand(command, sessionID: session) }
                return .opened(PaneInfo(id: terminal.id, cwd: terminal.cwd, isAgentPane: false, isFocused: false, isAlive: true))
            } catch {
                return .failed(code: "open_failed", message: String(describing: error))
            }
        case .close(_, let id):
            do { try await verifyRemoteAssignmentCheck() }
            catch let error as ProjectFileError { return .failed(code: error.code, message: error.description) }
            catch { return .failed(code: "forbidden", message: "Assignment control not granted.") }
            switch lookup(id, threadCode: "not_closable") {
            case .failure(let refusal): return .failed(code: refusal.code, message: refusal.message)
            case .success(let leaf):
                guard let layout = tab.layout.closing(pane: id) else {
                    return .failed(code: "not_closable", message: "the layout's only terminal cannot be closed")
                }
                if let session = leaf.sessionID { killSession(session) }
                do { try await updateLayoutStructure(tabID: tab.id, layout: layout) }
                catch { return .failed(code: "close_failed", message: String(describing: error)) }
                return .ok
            }
        case .focus(_, let id):
            // Nothing has the keyboard with no app.
            if case .failure(let refusal) = lookup(id, threadCode: "no_such_terminal") {
                return .failed(code: refusal.code, message: refusal.message)
            }
            return .ok
        case .sendInput(_, let id, let text, let submit):
            switch lookup(id, threadCode: "not_writable") {
            case .failure(let refusal): return .failed(code: refusal.code, message: refusal.message)
            case .success(let leaf):
                guard let session = leaf.sessionID, await isRunning(session) else {
                    return .failed(code: "no_session", message: "terminal \(id) has no running process")
                }
                write(sessionID: session, data: Data((submit ? text + "\n" : text).utf8))
                return .ok
            }
        case .read(_, let id):
            switch lookup(id, threadCode: "no_such_terminal") {
            case .failure(let refusal): return .failed(code: refusal.code, message: refusal.message)
            case .success(let leaf):
                guard let session = leaf.sessionID else { return .content(paneID: id, lines: []) }
                return .content(paneID: id, lines: await screenText(sessionID: session) ?? [])
            }
        }
    }

    /// A binding can outlive its process: a restored layout still names the last run's sessions.
    @MainActor
    private func isRunning(_ sessionID: SessionID?) async -> Bool {
        guard let sessionID else { return false }
        return await sessionInfo(sessionID: sessionID)?.isAlive == true
    }

    /// Starts the shell of terminal `paneID` in tab `tabID` and binds it, unless one is already
    /// running there: its session either way.
    @MainActor
    public func startTerminal(_ paneID: PaneID, inTab tabID: TabID, shell: SessionCommand) async throws -> SessionID {
        guard let leaf = state.tabs.first(where: { $0.id == tabID })?.layout.leaf(withID: paneID), leaf.agentID == nil else {
            throw SessionServerError.noSuchPane(paneID)
        }
        if let bound = leaf.sessionID, await isRunning(bound) { return bound }
        // Two demands for one pane are routine (a view shown again, the Mac and a phone, an agent's
        // terminal_open): a request while the shell starts waits for that start rather than failing.
        if let starting = startingTerminals[paneID] { return try await starting.value }
        guard Self.folderExists(leaf.cwd) else { throw RemoteCreateAgentError("\(leaf.cwd) is missing") }
        let start = Task { @MainActor in
            defer { self.startingTerminals[paneID] = nil }
            // No view has measured it yet: start at the grid this Mac's terminals last reported.
            let grid = await self.enqueueValue { self.lastLocalGrid } ?? (cols: 80, rows: 24)
            let info = try await self.createSession(params: CreateSessionParams(
                cwd: AgentLaunch.resolvedCwd(leaf.cwd), command: shell.argv, cols: grid.cols, rows: grid.rows,
                env: shell.env.isEmpty ? nil : shell.env, runtime: .pty))
            do {
                try await self.updatePaneSession(tabID: tabID, paneID: paneID, sessionID: info.id)
            } catch {
                self.killSession(info.id)
                throw error
            }
            return info.id
        }
        startingTerminals[paneID] = start
        return try await start.value
    }

    @MainActor
    func threadPane(of agentID: AgentID) throws -> (Tab, LeafPane) {
        guard let agent = state.agents.first(where: { $0.id == agentID }),
              let tab = state.tabs.first(where: { $0.id == agent.tabID }) else { throw SessionServerError.noSuchAgent(agentID) }
        return (tab, agent.paneID.flatMap { tab.layout.leaf(withID: $0) } ?? tab.layout.firstLeaf)
    }

    @MainActor
    private func terminal(_ paneID: PaneID, of agentID: AgentID) throws -> (Tab, LeafPane) {
        let (tab, thread) = try threadPane(of: agentID)
        guard let leaf = tab.layout.leaf(withID: paneID), leaf.agentID == nil, leaf.id != thread.id, leaf.isReview != true else {
            throw RemoteCreateAgentError("That is not a terminal of this thread.")
        }
        return (tab, leaf)
    }
}

struct PaneLookupRefusal: Error {
    let code: String
    let message: String
}
