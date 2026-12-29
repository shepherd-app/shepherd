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
    /// A client's `RemoteAgentAction.moveToMac`: asks the fleet's engine and answers once the move is accepted (or refused with the reason).
    func moveThreadToMac(_ request: FleetMoveRequest) async throws {
        let refusal: FleetDispatchRefusal? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let dispatch = fleet?.dispatch else {
                    return continuation.resume(returning: FleetDispatchRefusal(code: FleetDispatchCode.fleetOff, message: "Fleet isn't running on this Mac."))
                }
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
        let (engine, model) = request.model.map(AgentEngine.parse) ?? (.pi, "")
        if let problem = FleetDispatch.harnessMoveProblem(engine) { throw RemoteCreateAgentError(problem) }
        if engine == .kestrel {
            guard let kestrel = kestrelEngine else { throw RemoteCreateAgentError("This Mac's Shepherd doesn't have Kestrel, which this thread runs on.") }
            if let packed = moved.transcript {
                do {
                    try await Task.detached { try KestrelSessionFile.install(packed, engine: kestrel, sessionID: sessionID, cwd: cwd, note: note) }.value
                } catch { throw RemoteCreateAgentError("This Mac couldn't keep the conversation: \(error)") }
            } else {
                // No transcript installs nothing: clear a previous attempt's files for this id, so the native check
                // reads what arrived (nothing) instead of stale bytes. Best-effort, like the install's own pre-clean.
                let target = KestrelSessionFile.sessionURL(sessionID: sessionID, cwd: cwd, home: kestrel.home)
                for url in [target, KestrelSessionFile.transcript(beside: target)] {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        let installed = engine == .kestrel ? nil : await Task.detached { () -> (resumes: Bool, file: URL)? in
            var source = moved.transcript
            if source == nil {
                // A thread that never ran has no conversation: pi's own header for it is the start of one.
                PiSessionFile.seedIfMissing(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                source = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
            }
            return PiSessionFile.installMove(source, sessionID: sessionID, cwd: cwd, sessionsRoot: root, note: note)
        }.value
        guard engine == .kestrel || installed != nil else { throw RemoteCreateAgentError("This Mac couldn't keep the conversation.") }
        let resumes = installed?.resumes ?? false
        // Attribution the sender verified, kept only once the thread is here and the
        // installed transcript resumes it: a local origin record with no operation id,
        // re-proved against the installed bytes, or nothing when nothing verifies. A
        // refused adoption writes nothing. The file read and parse run off the main
        // actor; the store's own queue orders the write ahead of the thread's first
        // preview read, so no synchronous flush is needed.
        func keepAttribution() async {
            guard resumes, let attribution = moved.reportAttribution, !attribution.isEmpty else { return }
            let origins = originStore
            await Task.detached { [sessionID, cwd, root, attribution, origins] in
                guard let installedFile = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root),
                      let installedData = try? Data(contentsOf: installedFile) else { return }
                FleetMoveReportAttribution.restore(transcript: installedData, sessionID: sessionID,
                                                   attestations: attribution, origins: origins)
            }.value
        }
        let defaults = hosting.defaults()
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: cwd, model: request.model ?? defaults.model,
                                    thinking: request.thinking ?? defaults.thinking, initialPrompt: nil, serviceTier: request.serviceTier)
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
            // The carried authority alone, before the tombstone is revived: a changed sign-in or transcript refuses here,
            // with the thread still live where it was, instead of reviving a thread whose start would fail it.
            let admission = try await launchAdmission(config, id: agentID)
            try LaunchFence.checkAuthority(key: admission.key, resume: admission.resume,
                                           kestrelResume: admission.kestrelResume, offer: harnessOffer)
            let reviveCwd = state.tabs.first { $0.id == tombstone.tabID }?.layout.leaf(withID: tombstone.paneID ?? PaneID())?.cwd
            try await reviveMovedThread(agentID, request: request, moved: moved, space: space, cwd: cwd, branch: branch)
            do {
                try await startThreadPi(agentID, hosting: hosting, strict: true)
                await keepAttribution()
            } catch {
                // Marked failures keep the thread here saying why, like a new move; an unmarked one (a fence the start
                // tripped after the revive) rolls the revive back and refuses, so exactly one Mac owns a live copy.
                if state.agents.first(where: { $0.id == agentID })?.lastFailure != nil {
                    await keepAttribution()
                    return agentID
                }
                await rollbackRevive(agentID, to: tombstone, cwd: reviveCwd)
                throw error
            }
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
                                   cwd: String, branch: String) async throws {
        try await enqueue { [self] in
            try mutateState { state in
                guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
                let tabID = state.agents[index].tabID
                state.agents[index].movedTo = nil
                state.agents[index].movedFrom = moved.from
                state.agents[index].spaceID = space.id
                state.agents[index].status = .idle
                state.agents[index].lastFailure = nil
                state.agents[index].name = request.name ?? state.agents[index].name
                state.agents[index].nameIsFinal = moved.nameIsFinal
                // The harness the thread runs on comes back with it (`AgentEngine.qualified`).
                if let named = request.model.map(AgentEngine.parse) {
                    state.agents[index].model = named.model.isEmpty ? state.agents[index].model : named.model
                    state.agents[index].engine = named.engine == .pi ? nil : named.engine
                }
                state.agents[index].thinkingLevel = request.thinking ?? state.agents[index].thinkingLevel
                state.agents[index].serviceTier = request.serviceTier ?? state.agents[index].serviceTier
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
    /// so the refused move's sender takes the thread back instead of two Macs owning a live copy. Admitted metadata
    /// (model, space) stays as revived; the next move re-stages it.
    @MainActor
    func rollbackRevive(_ agentID: AgentID, to tombstone: Agent, cwd: String?) async {
        do {
            try await enqueue { [weak self] in
                guard let self, self.store.state.agents.contains(where: { $0.id == agentID }) else { return }
                try self.mutateState { state in
                    guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
                    state.agents[index].movedTo = tombstone.movedTo
                    state.agents[index].movedFrom = nil
                    state.agents[index].status = tombstone.status
                    state.agents[index].lastFailure = tombstone.lastFailure
                    let tabID = state.agents[index].tabID
                    if let cwd, let paneID = state.agents[index].paneID,
                       let tabIndex = state.tabs.firstIndex(where: { $0.id == tabID }) {
                        state.tabs[tabIndex].layout = state.tabs[tabIndex].layout.updatingLeaf(paneID) { $0.cwd = cwd }
                    }
                }
            }
        } catch {
            ShepherdLog.warning("rollback of revived \(agentID) failed: \(error)")
        }
    }
}
