import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A thread that moves between Macs, on the host that gives it up and on the one that takes it (`FleetMove.swift`, `FleetDispatchMove.swift`).
/// A move the host refused: the reason is what the person reads.
struct FleetMoveRefused: Error, CustomStringConvertible {
    var code: String
    var message: String
    var description: String { message }
}

extension SessionServer {
    /// The thread Fleet starts here for a dispatch, or takes from a move (`FleetDispatchHost.createThread`): made as a client's is
    /// (`startRequestedAgent`), so its model is resolved against what this host can start now and nothing stands in for one it can't.
    /// The answer says which of three things happened: a thread whose engine is starting (with that start's own updates), a thread
    /// that keeps its place with no engine (and why), or no thread at all (and the check that refused it, when one did).
    @MainActor
    func startFleetThread(_ request: RemoteCreateAgentRequest) async -> Result<FleetStartedThread, FleetStartFailure> {
        guard let hosting = fleetThreadHosting else { return .failure(FleetStartFailure(message: "This Mac can't start threads right now.")) }
        var request = request
        guard request.serviceTier != .fast else { return .failure(.init(message: "Fast requires local approval.")) }
        request.serviceTier = .standard
        if let from = request.dispatchedFrom, from.orchestratorWork != nil {
            let reserved = request.agentID
            guard await enqueueValue({ [self] in
                guard let entry = fleet?.dispatch.inbound[from.dispatchID], let reserved else { return false }
                return entry.workerLaunch?.agent == reserved && entry.workerStop == nil && entry.record.state == .preparing
            }) else { return .failure(.init(message: "Worker launch was withdrawn.")) }
        }
        do {
            if let moved = request.moved {
                return .success(FleetStartedThread(agentID: try await adoptMovedThread(request, moved, hosting: hosting)))
            }
            // A thread or a loop named the level it sent; a person's picker sends its fallback, which is fitted to the model.
            let explicit = request.dispatchedFrom?.agentID != nil || request.automationOrigin != nil
            request.thinkingPicked = request.thinkingPicked || explicit
            let receipt = try await startHostedThread(request, hosting: hosting, source: .worker)
            return .success(FleetStartedThread(agentID: receipt.agentID, startup: receipt.updates, sessionID: receipt.sessionID))
        } catch {
            let failure = error as? AgentStartFailure
            let message = failure?.message ?? (error as? RemoteCreateAgentError)?.message ?? String(describing: error)
            // The thread was added before its engine was refused: it is here, waiting for Retry, not lost with the failure.
            if request.moved == nil, failure?.launchProblem == nil, let dispatch = request.dispatchedFrom?.dispatchID,
               let kept = state.agents.first(where: { $0.dispatchedFrom?.dispatchID == dispatch && $0.movedTo == nil }) {
                return .success(FleetStartedThread(agentID: kept.id, refused: message))
            }
            return .failure(FleetStartFailure(message: message, problem: failure?.launchProblem))
        }
    }

    /// A client's `RemoteAgentAction.moveToMac`: asks the fleet's engine and answers once the move is accepted (or refused with the reason).
    func moveThreadToMac(_ request: FleetMoveRequest) async throws {
        let assignmentCheck = Self.remoteAssignmentCheck
        let refusal: FleetDispatchRefusal? = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let dispatch = fleet?.dispatch else {
                    return continuation.resume(returning: FleetDispatchRefusal(code: FleetDispatchCode.fleetOff, message: "Fleet isn't running on this Mac."))
                }
                do { try assignmentCheck?() }
                catch { return continuation.resume(throwing: error) }
                dispatch.moveThread(request) { result in
                    if case .failure(let refusal) = result { continuation.resume(returning: refusal) } else { continuation.resume(returning: nil) }
                }
            }
        }
        if let refusal { throw FleetMoveRefused(code: refusal.code, message: refusal.message) }
    }

    /// Server queue: where a thread's conversation is and what pi runs in, for a move (`FleetDispatchHost.moveSource`).
    func fleetMoveSource(_ agentID: AgentID) -> FleetMoveSource? {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }),
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }),
              let leaf = agent.paneID.flatMap({ tab.layout.leaf(withID: $0) }) else { return nil }
        let cwd = AgentLaunch.resolvedCwd(leaf.cwd)
        // A Muse, Codex or Antigravity session binding is local to its host. Never ship a stale Pi session in its place.
        guard agent.engine != .muse, agent.engine != .codex, agent.engine != .antigravity else { return nil }
        let session = agent.effectivePiSessionID
        // A native Claude session cannot be picked up on another Mac from a Pi transcript.
        guard agent.engine != .claude else { return nil }
        // A Kestrel thread's conversation is Kestrel's two files, packed as the move reads them (`KestrelSessionFile.pack`).
        if agent.engine == .kestrel {
            return FleetMoveSource(sessionID: session, transcript: nil, cwd: cwd, kestrelHome: kestrelEngine?.home)
        }
        return FleetMoveSource(sessionID: session, transcript: PiSessionFile.file(sessionID: session, cwd: cwd, sessionsRoot: pi.sessionsRoot),
                               origins: originStore.directory, cwd: cwd)
    }

    /// Stops the pi of a thread that is moving, keeping the thread (`FleetDispatchHost.stopPiForMove`): returns once it has exited, so what it
    /// wrote to its session file is whole.
    func stopPiForMove(_ agentID: AgentID) async {
        let session: SessionID? = await enqueueValue { [self] in
            guard let agent = store.state.agents.first(where: { $0.id == agentID }), let tab = store.state.tabs.first(where: { $0.id == agent.tabID }) else { return nil }
            return agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.sessionID }
        }
        guard let session else { return }
        await stopKeepingAgent(sessionID: session)
        let deadline = ContinuousClock.now + .seconds(10)
        while await sessionInfo(sessionID: session)?.isAlive == true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// The thread another Mac moved here: its conversation installed where pi will find it, and the thread made with the id it had (a
    /// thread this Mac gave up earlier comes back in its own place), then pi resumes the conversation. Idempotent on the move: a thread
    /// this move already made is the answer. Throws, leaving no thread, when it can't be made.
    @MainActor
    func adoptMovedThread(_ request: RemoteCreateAgentRequest, _ moved: RemoteCreateAgentRequest.Moved, hosting: ThreadHosting) async throws -> AgentID {
        guard let agentID = request.agentID, let path = request.worktreePath, let branch = request.worktreeBranch else {
            throw RemoteCreateAgentError("A moved thread names its id, its worktree and its branch.")
        }
        guard let space = state.spaces.first(where: { $0.id == request.spaceID }) else { throw RemoteCreateAgentError("Space no longer exists") }
        let existing = state.agents.first { $0.id == agentID }
        if let existing, existing.movedTo == nil {
            if existing.movedFrom?.moveID == moved.from.moveID { return agentID }
            throw RemoteCreateAgentError("This Mac already runs that thread.")
        }
        guard request.serviceTier != .fast, request.dispatchedFrom?.orchestratorWork == nil,
              SkillsStore.isName(request.piSessionID ?? agentID.rawValue) else {
            throw RemoteCreateAgentError("This move requires local authorization or has an invalid session.")
        }
        guard movingAgents.insert(agentID).inserted else { throw RemoteCreateAgentError("This thread is already moving.") }
        defer { movingAgents.remove(agentID) }
        let (engine, model) = request.model.map(AgentEngine.parse) ?? (.pi, "")
        if let problem = FleetDispatch.harnessMoveProblem(engine) { throw RemoteCreateAgentError(problem) }
        guard harnessOffer.enabled(engine) else {
            throw AgentStartFailure(message: "The requested harness is disabled.", launchProblem: .disabled)
        }
        // Check a named model before touching the checkout or replacing history. A Pi resume
        // bypasses fresh-model selection, so carry this authority through to its launch fence.
        var launchKey: LaunchProbes.Key?
        if !model.isEmpty {
            do {
                let (_, snapshot) = try await resolvedSnapshot(model, engine: engine, thinking: nil, preference: nil, parent: nil, for: nil)
                launchKey = snapshot.keys[engine]
            } catch let problem as LaunchInventory.Problem {
                throw AgentStartFailure(message: problem.localizedDescription, launchProblem: problem)
            }
        }
        let identity = try await Task.detached { try GitWorktree.identity(at: path) }.value
        let repo = try await Task.detached { try GitWorktree.primaryCheckout(at: space.path) }.value
        guard identity.repo == repo, identity.branch == branch else {
            throw RemoteCreateAgentError("That checkout isn't \(branch) of \(space.name)'s repository.")
        }
        var cwd = identity.path
        if let subdirectory = request.subdirectory {
            let folder = URL(fileURLWithPath: cwd).appendingPathComponent(subdirectory).path
            if Self.folderExists(folder) { cwd = folder }
        }
        // The conversation, where pi looks for it for that folder; the note that closes it is the divider the thread draws.
        let sessionID = request.piSessionID ?? agentID.rawValue
        let root = pi.sessionsRoot
        let note = moved.note
        // A Kestrel thread's conversation arrives packed, and Kestrel makes it its own for this folder (`KestrelSessionFile.install`).
        if engine == .kestrel {
            guard let kestrel = kestrelEngine else { throw RemoteCreateAgentError("This Mac's Shepherd doesn't have Kestrel, which this thread runs on.") }
            if let packed = moved.transcript {
                do {
                    try await Task.detached { try KestrelSessionFile.install(packed, engine: kestrel, sessionID: sessionID, cwd: cwd, note: note) }.value
                } catch { throw RemoteCreateAgentError("This Mac couldn't keep the conversation: \(error)") }
            } else {
                try await Task.detached {
                    try KestrelSessionFile.clearMoveFiles(sessionID: sessionID, cwd: cwd, home: kestrel.home)
                }.value
            }
        }
        // The conversation that arrived, by the id it is kept under (the thread's own when it names no other), is what pi resumes: its
        // model is the conversation's, so a thread that named none is given none. A seeded header alone is no conversation, and a
        // thread that never ran arrives with none: installing seeds pi's own header for it. Malformed bytes are refused before
        // anything is written.
        var resumes = false
        var proof: PiResume?
        if engine == .pi {
            guard let installed = await Task.detached(operation: {
                PiSessionFile.installMove(moved.transcript, sessionID: sessionID, cwd: cwd, sessionsRoot: root, note: note)
            }).value else { throw RemoteCreateAgentError("This Mac couldn't keep the conversation.") }
            resumes = installed.resumes
            if resumes {
                // The install proved history; stamp its file so consumption revalidates the same bytes. Never the note's
                // content: a divider alone carries no proof, and a file already changed fails the move here, source intact.
                guard PiSessionFile.isOwnFile(installed.file), let stamp = FileStamp(installed.file) else {
                    throw RemoteCreateAgentError("This Mac couldn't keep the conversation.")
                }
                proof = PiResume(file: installed.file, stamp: stamp)
            }
        }
        let defaults = hosting.defaults()
        // A thread that named no model and has no conversation takes this host's default only on its own harness, pi.
        let ownDefault = resumes ? nil : defaults.model.map(AgentEngine.parseLaunch).flatMap { $0.engine == nil || $0.engine == .pi ? "pi:" + $0.model : nil }
        // The level it had is what it was left at, not a new choice: it is fitted to its model here (`admittedLaunch`), never a
        // reason to refuse the thread after its sender gave it up. One that had none keeps none: this host's default isn't its level.
        let thinking = request.thinking ?? defaults.thinking
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: cwd, model: request.model ?? ownDefault,
                                    thinking: thinking, initialPrompt: nil, serviceTier: request.serviceTier ?? .standard)
        // The harness it ran on is a saved choice, a bare model's pi included: no other harness that lists the model takes it.
        config.launchEngine = engine
        config.resumesMovedPi = resumes
        config.movedResumeProof = proof
        config.movedLaunchKey = resumes ? launchKey : nil
        config.leavesThinkingUnset = request.thinking == nil
        // Only an accepted move may add origins. Wait asynchronously for those writes
        // before acknowledging the move. Standalone previews use a separate store.
        func keepAttribution() async {
            guard let proof, let attribution = moved.reportAttribution, !attribution.isEmpty else { return }
            let origins = originStore
            await Task.detached {
                guard proof.current, let data = try? Data(contentsOf: proof.file), proof.current else { return }
                FleetMoveReportAttribution.restore(transcript: data, sessionID: sessionID,
                                                   attestations: attribution, origins: origins)
                await withCheckedContinuation { done in origins.io.async { done.resume() } }
            }.value
        }
        config.reservedAgentID = agentID
        config.initialName = request.name
        config.piSessionID = request.piSessionID
        config.worktreeBranch = branch
        config.worktreeBase = request.worktreeBase
        config.worktreePath = identity.path
        config.dispatchedFrom = request.dispatchedFrom
        config.startedBy = request.startedBy
        config.movedFrom = moved.from
        config.nameIsFinal = moved.nameIsFinal
        config.pushMuted = moved.pushMuted
        config.lastActiveAt = moved.lastActiveAt
        if let tombstone = existing {
            let admission = try await launchAdmission(config, id: agentID)
            // The carried authority alone, before the tombstone is revived: a changed sign-in or transcript refuses here,
            // with the thread still live where it was, instead of reviving a thread whose start would fail it.
            try LaunchFence.checkAuthority(key: admission.key, resume: admission.resume,
                                           kestrelResume: admission.kestrelResume, offer: harnessOffer)
            let reviveCwd = state.tabs.first { $0.id == tombstone.tabID }?.layout.leaf(withID: tombstone.paneID ?? PaneID())?.cwd
            try await reviveMovedThread(agentID, request: request, moved: moved, space: space, cwd: cwd, branch: branch,
                                        admitted: admission.config, engine: admission.engine)
            do {
                guard try await startBoundThread(agentID, hosting: hosting, key: admission.key, resume: admission.resume,
                                                 kestrelResume: admission.kestrelResume, strict: true) != nil else {
                    throw RemoteCreateAgentError("The revived thread could not start.")
                }
            } catch {
                // A historical failure is not evidence that this launch bound a session.
                await rollbackRevive(agentID, to: tombstone, cwd: reviveCwd, moveID: moved.from.moveID)
                guard state.agents.contains(where: { $0.id == agentID && $0.movedTo == nil && $0.movedFrom?.moveID == moved.from.moveID }) else {
                    throw error
                }
            }
            await keepAttribution()
            return agentID
        }
        do {
            let agent = try await startNewAgent(config, launch: hosting.launch(), defaultServiceTier: defaults.serviceTier, mcp: hosting.mcp)
            await keepAttribution()
            return agent
        } catch {
            // The thread exists but its pi didn't start: it is here (it says why and waits for Retry), not a failed move.
            if state.agents.contains(where: { $0.id == agentID && $0.movedFrom?.moveID == moved.from.moveID }) {
                await keepAttribution()
                return agentID
            }
            throw error
        }
    }

    /// A thread this Mac gave up comes back: the same agent and tab, now in the worktree it arrived in, no longer a tombstone.
    @MainActor
    private func reviveMovedThread(_ agentID: AgentID, request: RemoteCreateAgentRequest, moved: RemoteCreateAgentRequest.Moved, space: Space,
                                   cwd: String, branch: String, admitted: NewAgentConfig, engine: AgentEngine) async throws {
        try await enqueue { [self] in
            guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }), store.state.agents[index].movedTo != nil else {
                throw RemoteCreateAgentError("The moved thread changed while it was starting.")
            }
            try mutateState { state in
                let tabID = state.agents[index].tabID
                state.agents[index].movedTo = nil
                state.agents[index].movedFrom = moved.from
                state.agents[index].spaceID = space.id
                state.agents[index].status = .idle
                state.agents[index].lastFailure = nil
                state.agents[index].name = request.name ?? state.agents[index].name
                state.agents[index].nameIsFinal = moved.nameIsFinal
                state.agents[index].model = admitted.model
                state.agents[index].engine = engine == .pi ? nil : engine
                state.agents[index].thinkingLevel = admitted.leavesThinkingUnset ? nil : admitted.thinking
                state.agents[index].serviceTier = request.serviceTier ?? .standard
                state.agents[index].piSessionID = request.piSessionID
                state.agents[index].worktreeBranch = branch
                state.agents[index].worktreeOriginalBranch = nil
                state.agents[index].worktreeBase = request.worktreeBase
                state.agents[index].worktreePath = request.worktreePath
                state.agents[index].dispatchedFrom = request.dispatchedFrom
                state.agents[index].startedBy = request.startedBy
                state.agents[index].pushMuted = moved.pushMuted
                state.agents[index].lastActiveAt = moved.lastActiveAt ?? SessionServer.nowMilliseconds()
                let paneID = state.agents[index].paneID
                if let tabIndex = state.tabs.firstIndex(where: { $0.id == tabID }) {
                    state.tabs[tabIndex].spaceID = space.id
                    if let paneID { state.tabs[tabIndex].layout = state.tabs[tabIndex].layout.updatingLeaf(paneID) { $0.cwd = cwd; $0.sessionID = nil } }
                }
            }
        }
    }

    /// Undoes a revive whose start was refused without marking the thread: the ownership fields go back to the tombstone,
    /// so the refused move's sender takes the thread back instead of two Macs owning a live copy.
    @MainActor
    private func rollbackRevive(_ agentID: AgentID, to tombstone: Agent, cwd: String?, moveID: UUID) async {
        do {
            try await enqueue { [weak self] in
                guard let self, self.store.state.agents.contains(where: { $0.id == agentID }) else { return }
                guard self.fleet?.dispatch.host.threadFacts(agentID)?.alive != true else { return }
                try self.mutateState { state in
                    guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
                    let current = state.agents[index]
                    guard current.movedTo == nil, current.movedFrom?.moveID == moveID else { return }
                    state.agents[index] = tombstone
                    let tabID = state.agents[index].tabID
                    if let cwd, let paneID = state.agents[index].paneID,
                       let tabIndex = state.tabs.firstIndex(where: { $0.id == tabID }) {
                        state.tabs[tabIndex].spaceID = tombstone.spaceID
                        state.tabs[tabIndex].layout = state.tabs[tabIndex].layout.updatingLeaf(paneID) { $0.cwd = cwd }
                    }
                }
            }
        } catch {
            ShepherdLog.warning("rollback of revived \(agentID) failed: \(error)")
        }
    }
}
