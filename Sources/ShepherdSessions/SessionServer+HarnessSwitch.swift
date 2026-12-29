import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A thread moving to another harness: the pick (`setModel` with another harness's model, as the pickers name it, or a
/// provider the thread's harness changes only by starting again) and how far the move has come.
final class HarnessSwitchPending {
    let operationID: UUID
    /// The picker's fence before the move. The agent record can change before the replacement is servable.
    let sourceSession: String?
    let sourceGeneration: String?
    var target: AgentEngine
    var model: String
    let authorization: @Sendable () -> Bool
    /// A direct native pick, not the Project replaying its already-saved choice.
    var projectPick: ProjectModelPick?
    /// The same harness starting again for a replaced API key: no move, so the thread says nothing of one.
    var restart = false
    /// Refreshing MCP keeps the thread's saved launch preferences unchanged.
    var preserveSettings = false
    /// A Project worker refresh belongs to the assignment that approved it, even if another task reuses this Agent.
    var mcpRefreshAssignment: MCPRefreshAssignmentFence?
    /// The move began: the old engine is stopping or stopped. Before that, it waits for the run's next boundary.
    var started = false
    /// The pi held at its boundary for the move (`parkForUpdate`), answered if the move is called off.
    var park: (fd: Int32, id: Int)?
    /// Who waits for the outcome: the pick of an idle thread, answered once the new harness serves it.
    /// In the order they asked. A Project's delivery needs the outcome itself, never an early answer.
    var waiters: [(project: Bool, reply: (NativeThreadResult) -> Void)] = []
    /// Clients were told it was taken before it was over, as the conversation is compacted first.
    var answered = false
    /// The harness it leaves was stopped, and is starting only to compact.
    var startsToCompact = false
    /// The person picked the thread's own harness again before its engine stopped.
    var calledOff = false
    /// How the receiving model reads the conversation, independent of transcript storage.
    var transfer = HarnessHistory.Transfer.unmeasured

    func wait(project: Bool, _ reply: @escaping (NativeThreadResult) -> Void) {
        waiters.append((project, reply))
    }

    init(operationID: UUID, target: AgentEngine, model: String, source: RPCThreadState?,
         authorization: @escaping @Sendable () -> Bool = { true }) {
        self.operationID = operationID
        self.sourceSession = source?.piSessionID
        self.sourceGeneration = source?.generation
        self.target = target
        self.model = model
        self.authorization = authorization
    }
}

/// A stopped card's model pick, staged on the agent record without moving or sending: the
/// explicit authorized Retry starts the picked harness and sends the held set once. Bound to
/// the hold it reviewed, so a changed hold drops it.
struct StagedModelPick: Codable, Hashable, Sendable {
    var operationID: UUID
    var target: AgentEngine
    var model: String
    var heldSession: SessionID
    var heldRevision: UUID?
}

/// Moving a thread to another harness, mid-turn included (the person's "hand off now"). Each harness keeps the
/// conversation in its own format under the thread's one session id; the move carries it across (`HarnessHistory`):
///
/// - An idle thread's engine stops, the conversation goes to the other harness, which starts on it; the next message
///   runs there. The queue comes along in the recovery checkpoint the move saves.
/// - A running thread is first asked to hold at its next boundary: after the tool call in flight, before its next model
///   request (pi's status extension parks there, as for an update; Kestrel holds on `hold_at_boundary`). A run that
///   ends first moves as an idle one. The move then saves an active checkpoint, so the other harness continues the
///   same turn without a new message (restart recovery: `get_restart_recovery`, `resume_session`). A harness that can't
///   continue a turn (`AgentHarness.continuesInterruptedTurns` is false) takes the thread only once the run has
///   ended, as does any move from an engine that holds at no boundary (every harness but Pi and Kestrel). A working goal,
///   which would keep the run going, lets it end and goes on after the move.
/// - A harness that takes the conversation as text (`AgentHarness.takesHistoryAsText`) has to fit it in its model. One too
///   long is compacted by the harness it is on before the move. Nothing is ever cut: if it can't be compacted, the thread
///   stays where it is and says why.
/// - If the other harness can't start, the thread goes back to the one it was on, the turn and queue continuing there,
///   and says why in the thread.
///
/// The thread keeps its id, session id, history, queue, goal, title, worktree and settings; the conversation shows a
/// quiet "Switched to <Harness> · <model>" line where the move happened (`ThreadOriginStore.HarnessSwitch`).
extension SessionServer {
    static let staleHandOff = NativeThreadResult.failure(code: "stale_session", message: "Refresh the thread before acting.")

    /// Server queue: the agent's staged pick, when it reviewed this hold; a stage for another
    /// hold is dropped.
    func stagedModelPick(for agentID: AgentID, heldSession: SessionID, revision: UUID?) -> StagedModelPick? {
        guard let staged = stagedModelPicks[agentID] else { return nil }
        guard staged.heldSession == heldSession, staged.heldRevision == revision else {
            stagedModelPicks[agentID] = nil
            return nil
        }
        return staged
    }

    /// Server queue: a model pick. Nil when it moves the thread (answered through `reply`); otherwise the request to go
    /// on with, a harness's lead taken off a model on the thread's own harness. A pick while the thread holds content
    /// Retry hasn't sent stages the choice without moving or sending; an explicit authorized Retry then starts the
    /// picked harness and sends once.
    func routeHarnessChange(_ request: NativeThreadRequest, agent: Agent, projectReplay: Bool = false,
                            authorization: @escaping @Sendable () -> Bool = { true },
                            reply: @escaping (NativeThreadResult) -> Void) -> NativeThreadRequest? {
        guard case .setModel(let expected, let generation, let operationID, let picked) = request else { return request }
        guard authorization() else {
            reply(.failure(code: "send_cancelled", message: "The work changed before its model could be switched."))
            return nil
        }
        let current = agent.engine ?? .pi
        // A lead names the harness ("kestrel:…", "pi:…"); a bare id is a model of the thread's own harness, as every
        // client has always sent for a thread's own models.
        let parsed = AgentEngine.parse(picked)
        let (target, model) = parsed.model == picked ? (current, picked) : parsed
        let thread = rpcThread(forAgent: agent.id)
        let live = thread?.session.isAlive == true ? thread : nil
        // A move now would bind a replacement that takes the held opening past Retry's checks, so the
        // choice stages instead: the agent record carries it (crash-durable), the hold stays intact, and
        // nothing moves until an explicit authorized Retry validates and starts it. Projects replay their
        // own saved choices past this. A starting pi keeps its harness: re-pick once it serves.
        if !projectReplay {
            let leafSession = agent.paneID.flatMap { pane in
                store.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: pane)?.sessionID
            }
            // A kept identity means the dead attempt holds prompts nothing alive can diverge.
            let keptHeld = live == nil && leafSession.flatMap { heldIdentity($0) } != nil
            if keptHeld, let heldSession = leafSession, let held = heldIdentity(heldSession) {
                // The pick must name the held attempt it reviewed: the card's own fences, or the
                // legacy empty pair. Anything else is stale, from another attempt or liveness.
                let legacyFences = expected.isEmpty && generation.isEmpty
                guard legacyFences || (expected == heldSession.rawValue && generation == HeldOpening.cardGeneration) else {
                    reply(Self.staleHandOff); return nil
                }
                // A replayed operation answers as it did; a reused operation with another choice
                // conflicts and is refused. A newer pick restages over an older one, as a newer
                // move does. (Recorded move answers replay below.)
                if let staged = stagedModelPick(for: agent.id, heldSession: heldSession, revision: held.revision) {
                    if staged.operationID == operationID {
                        guard staged.target == target, staged.model == model else {
                            reply(Self.staleHandOff); return nil
                        }
                        reply(.accepted(operationID: operationID)); return nil
                    }
                    if staged.target == target, staged.model == model {
                        answer(operationID, .accepted(operationID: operationID), reply); return nil
                    }
                }
                if let done = harnessSwitchResults.first(where: { $0.id == operationID }) { reply(done.result); return nil }
                // Retry validated this hold and its replacement isn't bound yet: no pick stages or
                // moves until it has, so the engine Retry starts is the one it reviewed.
                if isRetrying(heldSession) {
                    reply(.failure(code: "busy", message: "The thread is starting. Try again when it has."))
                    return nil
                }
                // A move already begun owns the thread: the pick waits for it. One that hasn't
                // begun is called off by the pick.
                if let pending = harnessSwitches[agent.id], pending.started {
                    reply(.failure(code: "busy", message: "The thread is moving to \(harnessName(pending.target)). Try again when it has."))
                    return nil
                }
                if target != current {
                    guard target == .pi || harnesses[target] != nil else {
                        reply(.failure(code: "harness_refused", message: "There's no harness called \(target.rawValue) here.")); return nil
                    }
                    guard harnessOffer.isOn(target) else {
                        reply(.failure(code: "harness_refused", message: "\(harnessName(target)) is off in Settings ▸ \(harnessName(target)).")); return nil
                    }
                    guard model.contains("/") else {
                        reply(.failure(code: "harness_refused", message: "Model must be provider/id.")); return nil
                    }
                    if let harness = harnesses[target] {
                        do { try harness.check(model: model) } catch {
                            reply(.failure(code: "harness_refused", message: String(describing: error))); return nil
                        }
                        guard harness.runs(Self.config(of: agent)), harness.keepsGoals || live?.goal?.isActive != true else {
                            reply(.failure(code: "harness_refused", message: "\(harnessName(target)) can't run this kind of thread yet.")); return nil
                        }
                    }
                } else {
                    guard !model.isEmpty else {
                        reply(.failure(code: "harness_refused", message: "Model must be provider/id.")); return nil
                    }
                }
                do {
                    try mutateState {
                        guard let index = $0.agents.firstIndex(where: { $0.id == agent.id }) else { return }
                        $0.agents[index].engine = target == .pi ? nil : target
                        $0.agents[index].model = model
                    }
                } catch {
                    reply(.failure(code: "harness_refused", message: String(describing: error))); return nil
                }
                if let pending = harnessSwitches[agent.id], !pending.started { cancelHarnessSwitch(agent.id) }
                stagedModelPicks[agent.id] = StagedModelPick(operationID: operationID, target: target, model: model,
                                                             heldSession: heldSession, heldRevision: held.revision)
                answer(operationID, .accepted(operationID: operationID), reply)
                return nil
            }
            if live != nil, thread?.unreadOpeningPrompts.isEmpty == false {
                reply(.failure(code: "busy", message: "The thread is starting. Try again when it has."))
                return nil
            }
        }
        // A Project setting can start the move before its picker sends the native request. Join that exact
        // destination even once the agent record has flipped. A different thread generation still cannot act.
        if let pending = harnessSwitches[agent.id], pending.started, pending.target == target, pending.model == model {
            guard pending.authorization() && authorization()
                    && ((expected == pending.sourceSession && generation == pending.sourceGeneration)
                    || (expected == live?.piSessionID && generation == live?.generation)) else {
                reply(Self.staleHandOff); return nil
            }
            pending.calledOff = false
            if pending.answered, !projectReplay { answer(operationID, .accepted(operationID: operationID), reply); return nil }
            pending.wait(project: projectReplay) { [weak self, original = pending.operationID] result in
                let own: NativeThreadResult = if case .accepted = result { .accepted(operationID: operationID) } else { result }
                if operationID == original { reply(own) }
                else { self?.answer(operationID, own, reply) }
            }
            return nil
        }
        let relaunch = target == current && target != .pi
            && harnesses[target]?.relaunches(from: live?.model ?? agent.model, to: model) == true
        if target == current, !relaunch {
            // A pick on the harness the thread is on calls off a move that has not begun.
            if let pending = harnessSwitches[agent.id] {
                if !pending.started { cancelHarnessSwitch(agent.id) }
                else if !projectReplay, pending.target != target {
                    // Nor one still compacting. Past that the engine this pick is for has stopped.
                    guard live != nil, !handingOff.contains(agent.id) else {
                        reply(.failure(code: "busy", message: "The thread is moving to \(harnessName(pending.target)). Try again when it has.")); return nil
                    }
                    pending.calledOff = true
                }
            }
            return model == picked ? request : .setModel(expectedSessionID: expected, generation: generation, operationID: operationID, model: model)
        }
        if let done = harnessSwitchResults.first(where: { $0.id == operationID }) { reply(done.result); return nil }
        if let live, expected != live.piSessionID || generation != live.generation { reply(Self.staleHandOff); return nil }
        let name = harnessName(target)
        func refuse(_ message: String) { reply(.failure(code: "harness_refused", message: message)) }
        if live?.running != true, !projectAllowsHandOff(agent.id) {
            refuse("Wait for the Project worker's helpers to finish before changing harness.")
            return nil
        }
        guard target == .pi || harnesses[target] != nil else {
            return { refuse("There's no harness called \(target.rawValue) here."); return nil }()
        }
        guard harnessOffer.isOn(target) else { return { refuse("\(name) is off in Settings ▸ \(name)."); return nil }() }
        guard model.contains("/") else { return { refuse("Model must be provider/id."); return nil }() }
        if let harness = harnesses[target] {
            do { try harness.check(model: model) } catch { return { refuse(String(describing: error)); return nil }() }
            guard harness.runs(Self.config(of: agent)), harness.keepsGoals || live?.goal?.isActive != true else {
                return { refuse("\(name) can't run this kind of thread yet."); return nil }()
            }
        }
        if let pending = harnessSwitches[agent.id] {
            if pending.operationID == operationID {
                // A move that still waits (for a boundary, or a helper) was accepted: waiting on it could outlast the client.
                if pending.started, !pending.answered { pending.wait(project: projectReplay, reply) } else { reply(.accepted(operationID: operationID)) }
                return nil
            }
            guard !pending.started else {
                return { reply(.failure(code: "busy", message: "The thread is moving to \(harnessName(pending.target)). Try again when it has.")); return nil }()
            }
            // The newer pick wins; the run still moves at its next boundary, unless the pick before it had to wait for the end.
            if !canContinueTurn(pending.target), canContinueTurn(target), let live,
               live.running || helpersHoldMove(agent.id, live) {
                live.movesTo = nil
                askForBoundaryHold(agent.id, thread: live, engine: current)
            }
            pending.target = target
            pending.model = model
            if !canContinueTurn(target), let live { letGoalMove(pending, live) }
            else if live?.movesTo != nil { live?.movesTo = name }
            pending.projectPick = projectReplay ? nil : projectModelPick(agent.id, model: target.qualified(model))
            answer(operationID, .accepted(operationID: operationID), reply)
            return nil
        }
        let pending = HarnessSwitchPending(operationID: operationID, target: target, model: model, source: live,
                                           authorization: authorization)
        pending.projectPick = projectReplay ? nil : projectModelPick(agent.id, model: target.qualified(model))
        harnessSwitches[agent.id] = pending
        // An idle thread's helpers would end with its engine: the move waits for them, as a running thread's does.
        let waitsForHelpers = live.map { !$0.running && helpersHoldMove(agent.id, $0) } ?? false
        guard let live, live.running || waitsForHelpers else {
            pending.wait(project: projectReplay, reply)
            beginHarnessSwitch(agent.id, midTurn: false)
            return nil
        }
        // Mid-turn, or behind a helper: the pick is taken now, and the run moves at its next boundary (for a thread at
        // rest, in the turn a helper's result starts). The queue waits for the new harness.
        live.heldForHandOff = true
        answer(operationID, .accepted(operationID: operationID), reply)
        if canContinueTurn(target) {
            ShepherdLog.info("agent \(agent.id) moves to \(name) at its next boundary")
            askForBoundaryHold(agent.id, thread: live, engine: current)
        } else {
            ShepherdLog.info("agent \(agent.id) moves to \(name) when its run ends")
            letGoalMove(pending, live)
        }
        if waitsForHelpers { recheckHeldMove(agent.id) }
        return nil
    }

    /// Whether the thread has to stay on its engine, which its helpers end with (`HostChildren` is the session's, pi's runs
    /// are its process's): one is at work, or its result has not reached the thread. A run takes results only as it settles,
    /// so one that came in during the run is still lost at a boundary. The host's runtime is asked too: its rows aren't
    /// published with Subagent display off.
    private func helpersHoldMove(_ agentID: AgentID, _ thread: RPCThreadState) -> Bool {
        if thread.childResultPending || thread.subagents.contains(where: { !$0.isTerminal && $0.paused != true }) { return true }
        guard let runtime = HostChildren.runtime(for: agentID.rawValue) else { return false }
        return runtime.hasHelperAtWork || runtime.hasPendingResult
    }

    /// Server queue: a Stop, a failed run or a queued message keeps a helper's result from waking an idle thread, until its
    /// next turn; and that turn waits for the move, or would run on the harness the person is leaving. So with no helper at
    /// work, such a result goes into the conversation as context and moves with it. One that can wake the thread still does.
    private func deliverHeldResults(_ agentID: AgentID, _ thread: RPCThreadState) {
        guard !thread.piBusy else { return }
        if let runtime = HostChildren.runtime(for: agentID.rawValue), !runtime.hasHelperAtWork, runtime.hasPendingResult {
            runtime.deliverForMove()
        }
        if thread.childResultPending, !thread.subagents.contains(where: { !$0.isTerminal && $0.paused != true }) {
            askPiForHeldResults(agentID, inputWaiting: thread.parentInputWaiting == true)
        }
    }

    /// Server queue: asks again, a second from now, about a move an idle thread's helpers hold. Never at once: a finished
    /// helper's row goes out before its result reaches the thread. A running thread's move is its boundaries' to make.
    func recheckHeldMove(_ agentID: AgentID) {
        guard let pending = harnessSwitches[agentID], !pending.started else { return }
        if let thread = rpcThread(forAgent: agentID) { deliverHeldResults(agentID, thread) }
        let operationID = pending.operationID, check = UUID()
        heldMoveChecks[agentID] = check
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.heldMoveChecks[agentID] == check else { return }
            self.heldMoveChecks[agentID] = nil
            guard let pending = self.harnessSwitches[agentID], pending.operationID == operationID, !pending.started,
                  let thread = self.rpcThread(forAgent: agentID), !thread.running else { return }
            // An engine just taken over from the build before has yet to say how it runs, which the move takes along.
            let starting = !thread.isServable && thread.bootstrapFailure == nil
            if starting || thread.piBusy || self.helpersHoldMove(agentID, thread) { self.recheckHeldMove(agentID) }
            else if self.goalHoldsMove(pending, thread) { return }
            else { self.beginHarnessSwitch(agentID, midTurn: false) }
        }
    }

    /// A working goal stays where goals work: the move waits for a run that ends with the goal done or at rest.
    private func goalHoldsMove(_ pending: HarnessSwitchPending, _ thread: RPCThreadState) -> Bool {
        harnesses[pending.target]?.keepsGoals == false && thread.goal?.isActive == true
    }

    /// Server queue: the move waits for the run to end, which the thread says, so a goal that moves along must not keep it going.
    private func letGoalMove(_ pending: HarnessSwitchPending, _ thread: RPCThreadState) {
        thread.movesTo = harnessName(pending.target)
        if pending.target == .pi || harnesses[pending.target]?.keepsGoals == true { thread.yieldGoalToMove() }
        else { thread.endGoalYieldToMove() }
    }

    private func canContinueTurn(_ target: AgentEngine) -> Bool { harnesses[target]?.continuesInterruptedTurns ?? true }

    /// Server queue: asks the run on `engine` to hold at its next boundary.
    private func askForBoundaryHold(_ agentID: AgentID, thread: RPCThreadState, engine: AgentEngine) {
        func waitForEnd() {
            ShepherdLog.info("agent \(agentID)'s \(harnessName(engine)) holds at no boundary: it moves when its run ends")
            guard let pending = harnessSwitches[agentID], !pending.started, rpcThread(forAgent: agentID) === thread else { return }
            letGoalMove(pending, thread)
        }
        if engine == .pi {
            // With no status connection there is no boundary to hold at.
            if !askPiToHoldAtBoundary(agentID) { waitForEnd() }
        } else {
            thread.session.request(.holdAtBoundary(enabled: true)) { result in
                if case .success(let response) = result, response.success { return }
                waitForEnd()
            }
        }
    }

    /// The person's name for a harness.
    func harnessName(_ engine: AgentEngine) -> String {
        engine == .pi ? "Pi" : harnesses[engine]?.name ?? engine.rawValue
    }

    /// The kind of thread `agent` is, as a harness is asked whether it runs one (`AgentHarness.runs`).
    static func config(of agent: Agent) -> NewAgentConfig {
        var config = NewAgentConfig(spaceID: agent.spaceID, workingDirectory: "", model: agent.model, thinking: agent.thinkingLevel ?? .off)
        config.designID = agent.designID
        config.coordinatorFor = agent.coordinatorFor
        config.sideChatOf = agent.sideChatOf
        config.automationOrigin = agent.automationOrigin
        return config
    }

    private func answer(_ operationID: UUID, _ result: NativeThreadResult, _ reply: (NativeThreadResult) -> Void) {
        harnessSwitchResults.append((operationID, result))
        if harnessSwitchResults.count > 32 { harnessSwitchResults.removeFirst() }
        reply(result)
    }

    /// Server queue: calls off a move that has not begun: the run goes on where it is, and its queue with it.
    func cancelHarnessSwitch(_ agentID: AgentID) {
        guard let pending = harnessSwitches.removeValue(forKey: agentID), !pending.started else { return }
        releaseHandOffPark(pending.park)
        if let thread = rpcThread(forAgent: agentID) {
            if store.state.agents.first(where: { $0.id == agentID })?.runsOnPi == false {
                thread.session.request(.holdAtBoundary(enabled: false)) { _ in }
            }
            thread.heldForHandOff = false
            thread.endGoalYieldToMove()
            thread.drainIfReady()
        }
        for waiter in pending.waiters { waiter.reply(.failure(code: "cancelled", message: "The thread stays where it is.")) }
    }

    /// Server queue: pi reached a boundary its status extension offers (`parkForUpdate`). True when a move holds it there.
    func holdForHarnessSwitch(_ agentID: AgentID, piSessionID: String, park: (fd: Int32, id: Int)) -> Bool {
        guard let pending = harnessSwitches[agentID], !pending.started, canContinueTurn(pending.target),
              let thread = rpcThread(forAgent: agentID), thread.piSessionID == piSessionID,
              projectAllowsHandOff(agentID),
              // The move waits for a boundary with no helper at work and no result due, or for the run to end.
              !helpersHoldMove(agentID, thread) else { return false }
        pending.park = park
        beginHarnessSwitch(agentID, midTurn: true)
        return true
    }

    /// Server queue: a harness holds the run at the boundary the move asked for (`RPCEvent.boundaryHeld`).
    func harnessBoundaryHeld(agentID: AgentID, thread: RPCThreadState) {
        guard let pending = harnessSwitches[agentID], !pending.started, canContinueTurn(pending.target),
              rpcThread(forAgent: agentID) === thread else {
            // Nothing moves here: let the run go on.
            thread.session.request(.holdAtBoundary(enabled: false)) { _ in }
            return
        }
        if !projectAllowsHandOff(agentID) || helpersHoldMove(agentID, thread) {
            // The run goes on, and the move waits for a boundary with no helper at work and no result due, or for the run to end.
            thread.session.request(.holdAtBoundary(enabled: false)) { _ in }
            thread.session.request(.holdAtBoundary(enabled: true)) { _ in }
            return
        }
        beginHarnessSwitch(agentID, midTurn: true)
    }

    /// A Kestrel engine reads its API keys once, as it starts. After `provider`'s key was saved or removed, each thread on
    /// that provider starts its engine again: at once when idle, else when its run, question or helpers are over.
    /// `provider` is Kestrel's id (`KestrelLaunch.kestrelProvider`).
    @MainActor
    public func kestrelKeyChanged(provider: String) {
        let affected = state.agents.filter { agent in
            guard agent.engine == .kestrel, let model = agent.model, let slash = model.firstIndex(of: "/") else { return false }
            return KestrelLaunch.kestrelProvider(String(model[..<slash])) == provider
        }.map(\.id)
        replacedKeyAgents.formUnion(affected)
        queue.async { [self] in
            for agentID in affected {
                guard let sessionID = boundSession(of: agentID), rpcSession(sessionID)?.0.isAlive == true else { continue }
                staleKeyEngines[agentID] = sessionID
                restartForReplacedKey(agentID)
            }
        }
    }

    /// Main actor: the thread's engine still holds a key that was since replaced, so a refusal it reports says nothing about
    /// the saved one.
    @MainActor
    public func holdsReplacedKey(_ agentID: AgentID) -> Bool { replacedKeyAgents.contains(agentID) }

    private func boundSession(of agentID: AgentID) -> SessionID? {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), let paneID = agent.paneID else { return nil }
        return store.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: paneID)?.sessionID
    }

    /// Server queue: restarts a thread marked by `kestrelKeyChanged` once that loses nothing, through the same stop and
    /// start as a move to another harness.
    private func restartForReplacedKey(_ agentID: AgentID) {
        guard let stale = staleKeyEngines[agentID] else { return }
        guard boundSession(of: agentID) == stale, let (session, thread) = rpcSession(stale), session.isAlive,
              let agent = store.state.agents.first(where: { $0.id == agentID }), agent.engine == .kestrel,
              let model = agent.model else {
            staleKeyEngines[agentID] = nil // its engine is gone: the next one reads the key afresh
            return
        }
        guard !drainingForUpdate, harnesses[.kestrel] != nil, harnessSwitches[agentID] == nil,
              projectAllowsHandOff(agentID), thread.canRestartEngine,
              HostChildren.runtime(for: agentID.rawValue)?.canEndWithParent != false else {
            retryReplacedKeyRestartsLater()
            return
        }
        staleKeyEngines[agentID] = nil
        let pending = HarnessSwitchPending(operationID: UUID(), target: .kestrel, model: model, source: thread)
        pending.restart = true
        harnessSwitches[agentID] = pending
        thread.heldForHandOff = true // before the queue goes on: it belongs to the new engine
        beginHarnessSwitch(agentID, midTurn: false)
    }

    /// Server queue: much of what holds a restart back ends with no run settling and no row changing (a goal paused or
    /// cleared, a report-only helper's result delivered, subagent display off), so a waiting one is asked again.
    private func retryReplacedKeyRestartsLater() {
        guard !retryingReplacedKeyRestarts else { return }
        retryingReplacedKeyRestarts = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.retryingReplacedKeyRestarts = false
            for agentID in Array(self.staleKeyEngines.keys) { self.restartForReplacedKey(agentID) }
        }
    }

    /// Server queue: the run ended before a boundary held it: the thread moves as an idle one.
    func harnessTurnSettled(agentID: AgentID, thread: RPCThreadState) {
        restartForMCPRefresh(agentID)
        if rpcThread(forAgent: agentID) === thread { restartForReplacedKey(agentID) }
        guard let pending = harnessSwitches[agentID], !pending.started, rpcThread(forAgent: agentID) === thread,
              !goalHoldsMove(pending, thread) else { return }
        if helpersHoldMove(agentID, thread) { recheckHeldMove(agentID) }
        else { beginHarnessSwitch(agentID, midTurn: false) }
    }

    /// Server queue: the thread's helpers finished: a move that waited for them goes once their results are in and the
    /// run is over.
    func harnessChildrenSettled(_ agentID: AgentID) {
        restartForMCPRefresh(agentID)
        restartForReplacedKey(agentID)
        recheckHeldMove(agentID)
    }

    /// Server queue: accepts a refresh for the same live session that the trusted caller just revalidated.
    @discardableResult
    func acceptMCPRefresh(_ agentID: AgentID, sessionID: SessionID, assignment: MCPRefreshAssignmentFence) -> Bool {
        guard boundSession(of: agentID) == sessionID, self.agentID(forSession: sessionID) == agentID,
              let (session, _) = rpcSession(sessionID), session.isAlive, session.launchAgentID == agentID,
              let agent = store.state.agents.first(where: { $0.id == agentID }), agent.engine != nil, agent.engine != .pi,
              agent.sideChatOf == nil, agent.coordinatorFor == nil, agent.designID == nil, agent.automationOrigin == nil,
              !store.state.isProjectCoordinator(agentID),
              mcpRefreshAssignmentIsCurrent(agentID, expected: assignment, in: store.state) else { return false }
        let refresh = PendingMCPRefresh(sessionID: sessionID, assignment: assignment)
        pendingMCPRefreshes[agentID] = refresh
        restartForMCPRefresh(agentID)
        return pendingMCPRefreshes[agentID] == refresh || harnessSwitches[agentID]?.mcpRefreshAssignment == assignment
    }

    /// Server queue: resumes this engine with the current effective MCP configuration once no work can be interrupted.
    func restartForMCPRefresh(_ agentID: AgentID) {
        guard let pendingRefresh = pendingMCPRefreshes[agentID] else { return }
        let requestedSession = pendingRefresh.sessionID
        guard boundSession(of: agentID) == requestedSession, self.agentID(forSession: requestedSession) == agentID,
              let (session, thread) = rpcSession(requestedSession), session.isAlive, session.launchAgentID == agentID,
              let agent = store.state.agents.first(where: { $0.id == agentID }), let engine = agent.engine, engine != .pi,
              agent.sideChatOf == nil, agent.coordinatorFor == nil, agent.designID == nil, agent.automationOrigin == nil,
              !store.state.isProjectCoordinator(agentID),
              mcpRefreshAssignmentIsCurrent(agentID, expected: pendingRefresh.assignment, in: store.state) else {
            pendingMCPRefreshes.removeValue(forKey: agentID)
            return
        }
        // A refresh never resumes work the person stopped. A later user send gets the saved configuration on its next launch.
        guard !thread.stopRequested else {
            pendingMCPRefreshes.removeValue(forKey: agentID)
            return
        }
        guard !drainingForUpdate, harnessSwitches[agentID] == nil, harnesses[engine] != nil, harnessOffer.isOn(engine),
              projectAllowsHandOff(agentID), thread.canRestartEngine, thread.runningTools.isEmpty,
              session.handoffBlocker == nil, thread.handoffBlocker == nil, thread.kestrelFeatures?.handoffBlocker == nil,
              HostChildren.runtime(for: agentID.rawValue)?.canEndWithParent != false,
              let model = agent.model ?? thread.model else {
            retryMCPRefreshesLater()
            return
        }

        pendingMCPRefreshes.removeValue(forKey: agentID)
        let pending = HarnessSwitchPending(operationID: UUID(), target: engine, model: model, source: thread)
        pending.restart = true
        pending.preserveSettings = true
        pending.mcpRefreshAssignment = pendingRefresh.assignment
        harnessSwitches[agentID] = pending
        thread.heldForHandOff = true
        beginHarnessSwitch(agentID, midTurn: false)
    }

    /// Server queue: a question, helper, active turn, or host handoff can defer refresh without losing its session fence.
    func retryMCPRefreshesLater() {
        guard !pendingMCPRefreshes.isEmpty, !mcpRefreshRetryScheduled else { return }
        mcpRefreshRetryScheduled = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.mcpRefreshRetryScheduled = false
            for agentID in Array(self.pendingMCPRefreshes.keys) { self.restartForMCPRefresh(agentID) }
        }
    }

    private func beginHarnessSwitch(_ agentID: AgentID, midTurn: Bool) {
        guard let pending = harnessSwitches[agentID], !pending.started, projectAllowsHandOff(agentID) else { return }
        guard pending.authorization() else {
            stayOnHarness(agentID, operationID: pending.operationID, problem: nil)
            return
        }
        if let assignment = pending.mcpRefreshAssignment,
           !mcpRefreshAssignmentIsCurrent(agentID, expected: assignment, in: store.state) {
            stayOnHarness(agentID, operationID: pending.operationID, problem: nil)
            return
        }
        pending.started = true
        rpcThread(forAgent: agentID)?.movesTo = nil
        let operationID = pending.operationID
        Task { @MainActor in await self.performHarnessSwitch(agentID, operationID: operationID, midTurn: midTurn) }
    }

    /// What a move starts from, read on the server queue as the old engine stops.
    private struct HandOffPlan {
        var agent: Agent
        var cwd: String
        var sessionID: SessionID?
        var wasRunning: Bool
        var from: AgentEngine
        var target: AgentEngine
        var model: String
        var previousModel: String?
        /// The level the thread runs at as it moves: a pi thread's lives only in pi's session until now.
        var thinking: ThinkingLevel?
        var projectPick: ProjectModelPick?
        var restart = false
        var preserveSettings = false
        var transfer = HarnessHistory.Transfer.unmeasured
        var checkpoint: AgentRecoveryStore.Checkpoint?
        /// The goal that was working as the engine stopped, to be resumed on the next one.
        var goal: NativeGoal?
        var at: Double
    }

    private enum StartOutcome {
        case served
        case failed(String)
    }

    @MainActor
    private func performHarnessSwitch(_ agentID: AgentID, operationID: UUID, midTurn: Bool) async {
        switchingHarness[agentID] = operationID
        defer { if switchingHarness[agentID] == operationID { switchingHarness[agentID] = nil } }
        guard await enqueueValue({ self.harnessSwitches[agentID]?.operationID == operationID
            && self.harnessSwitches[agentID]?.authorization() == true }) else {
            await enqueueValue {
                if self.harnessSwitches[agentID]?.operationID == operationID {
                    self.stayOnHarness(agentID, operationID: operationID, problem: nil)
                }
            }
            return
        }
        if let problem = await compactForHandOff(agentID, midTurn: midTurn) {
            await enqueueValue { self.stayOnHarness(agentID, operationID: operationID, problem: problem) }
            return
        }
        guard let plan = await enqueueValue({ () -> HandOffPlan? in
            guard let pending = self.harnessSwitches[agentID], pending.operationID == operationID,
                  pending.authorization() else {
                if self.harnessSwitches[agentID]?.operationID == operationID {
                    self.stayOnHarness(agentID, operationID: operationID, problem: nil)
                }
                return nil
            }
            if self.harnessSwitches[agentID]?.calledOff == true {
                self.stayOnHarness(agentID, operationID: operationID, problem: nil)
                return nil
            }
            return self.stopEngineForHandOff(agentID, midTurn: midTurn)
        }) else {
            await enqueueValue {
                // A restart that was put off is over already, and the person may have picked another harness since.
                guard self.harnessSwitches[agentID]?.operationID == operationID else { return }
                self.finishHarnessSwitch(agentID, .failure(code: "unavailable", message: "The thread is gone."))
            }
            return
        }
        if let sessionID = plan.sessionID { await waitForExit(sessionID) }
        guard await enqueueValue({ self.harnessSwitches[agentID]?.operationID == operationID
            && self.harnessSwitches[agentID]?.authorization() == true }) else {
            await restoreAfterFailedSwitch(plan, reason: "The work changed while the thread was moving.")
            return
        }
        let name = await enqueueValue { self.harnessName(plan.target) }
        do {
            let level = await handOffThinking(plan)
            let seed = try await carryConversation(plan, thinking: level)
            if !plan.preserveSettings {
                try await enqueue {
                    guard self.harnessSwitches[agentID]?.operationID == operationID,
                          self.harnessSwitches[agentID]?.authorization() == true,
                          let index = self.store.state.agents.firstIndex(where: { $0.id == agentID }) else {
                        throw HarnessHistory.Failure(description: "The work changed before its model could be switched.")
                    }
                    try self.mutateState {
                        $0.agents[index].engine = plan.target == .pi ? nil : plan.target
                        $0.agents[index].model = plan.model
                        $0.agents[index].thinkingLevel = level
                    }
                }
            }
            if let seed { pendingSeeds[agentID] = seed }
            guard await enqueueValue({ self.harnessSwitches[agentID]?.operationID == operationID
                && self.harnessSwitches[agentID]?.authorization() == true }) else {
                await restoreAfterFailedSwitch(plan, reason: "The work changed while the thread was moving.")
                return
            }
            let outcome = await startForHandOff(plan.agent.id, model: plan.model,
                                                thinking: plan.preserveSettings ? plan.thinking : nil)
            pendingSeeds[agentID] = nil
            if case .failed(let reason) = outcome { throw HarnessHistory.Failure(description: reason) }
            if let goal = plan.goal { await resumeCarriedGoal(agentID, goal) }
            // Once served, a continued turn may already have made tool calls. Never replay the original
            // checkpoint just because saving the Project preference failed.
            let saveFailure: String?
            do {
                if let pick = plan.projectPick { try await saveProjectModelPick(pick) }
                saveFailure = nil
            } catch { saveFailure = "The thread moved to \(name), but its Project model couldn't be saved: \(error)" }
            let mark = ThreadOriginStore.HarnessSwitch(at: plan.at, harness: name, model: plan.model,
                                                       modelName: harnessOffer.name(of: plan.target.qualified(plan.model)))
            await enqueueValue {
                if plan.restart {
                } else if let thread = self.rpcThread(forAgent: agentID) {
                    let note: String?
                    if case .digest = plan.transfer {
                        note = "\(name) will use local excerpts to fit its context window. The full history is still here."
                    } else { note = nil }
                    thread.recordHarnessSwitch(mark, preparation: note)
                } else {
                    self.originStore.update(sessionID: plan.agent.effectivePiSessionID, change: .harnessSwitch(mark), generation: 0) { _ in }
                }
                ShepherdLog.info(plan.restart ? "agent \(agentID) restarted its \(name) engine for a replaced key"
                                 : "agent \(agentID) moved to \(name) (\(plan.model))\(midTurn ? " mid-turn" : "")")
                if let saveFailure {
                    self.rpcThread(forAgent: agentID)?.recordHostNotice(saveFailure)
                    self.finishHarnessSwitch(agentID, .failure(code: "project_model", message: saveFailure))
                } else {
                    self.finishHarnessSwitch(agentID, .accepted(operationID: self.harnessSwitches[agentID]?.operationID ?? UUID()))
                }
            }
        } catch {
            let reason = String(describing: error)
            ShepherdLog.warning("agent \(agentID) could not move to \(name): \(reason)")
            await restoreAfterFailedSwitch(plan, reason: plan.restart ? "Couldn't restart this thread after the key changed: \(reason)"
                                           : "Couldn't switch this thread to \(name): \(reason)")
        }
    }

    /// Server queue: ends a move before its engine stopped, called off or for `problem`: the thread goes on where it is.
    private func stayOnHarness(_ agentID: AgentID, operationID: UUID, problem: String?) {
        guard let pending = harnessSwitches[agentID], pending.operationID == operationID else { return }
        let reason = pending.calledOff ? nil : problem.map { "Couldn't switch this thread to \(harnessName(pending.target)): \($0)" }
        ShepherdLog.info("agent \(agentID) stays on its harness: \(problem ?? "called off")")
        finishHarnessSwitch(agentID, reason.map { .failure(code: "too_long", message: $0) }
            ?? .failure(code: "cancelled", message: "The thread stays where it is."))
        releaseHandOffPark(pending.park)
        guard let thread = rpcThread(forAgent: agentID) else { return }
        if store.state.agents.first(where: { $0.id == agentID })?.runsOnPi == false {
            thread.session.request(.holdAtBoundary(enabled: false)) { _ in }
        }
        thread.heldForHandOff = false
        thread.endGoalYieldToMove()
        if let reason { thread.recordHostNotice(reason) }
        thread.drainIfReady()
    }

    /// Prefer native compaction when safe. Otherwise prepare local excerpts for the
    /// destination only. The source thread and checkpoint remain authoritative until stop.
    @MainActor
    private func compactForHandOff(_ agentID: AgentID, midTurn: Bool) async -> String? {
        struct Move {
            var from: AgentEngine, target: any AgentHarness, model: String, agent: Agent, cwd: String, runs: Bool
        }
        guard let move = await enqueueValue({ () -> Move? in
            guard let pending = self.harnessSwitches[agentID], pending.authorization(), !pending.restart,
                  let target = self.harnesses[pending.target], target.takesHistoryAsText,
                  let agent = self.store.state.agents.first(where: { $0.id == agentID }), agent.engine ?? .pi != pending.target,
                  let leaf = agent.paneID.flatMap({ pane in self.store.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: pane) })
            else { return nil }
            let thread = self.rpcThread(forAgent: agentID).flatMap { $0.session.isAlive ? $0 : nil }
            // What is sent from here on runs on the new harness.
            thread?.heldForHandOff = true
            thread?.handOffBegan = true
            return Move(from: agent.engine ?? .pi, target: target, model: pending.model, agent: agent, cwd: AgentLaunch.resolvedCwd(leaf.cwd), runs: thread != nil)
        }) else { return nil }
        let sessionID = move.agent.effectivePiSessionID, root = pi.sessionsRoot, offer = harnessOffer, limits = handoverLimit
        let source = move.from == .pi ? nil : harnesses[move.from]
        func measure() async -> HarnessHistory.Transfer {
            await Task.detached(priority: .userInitiated) {
                let seed = source != nil ? source?.transcript(sessionID: sessionID, cwd: move.cwd).flatMap(HarnessHistory.seed(transcript:))
                    : PiSessionFile.file(sessionID: sessionID, cwd: move.cwd, sessionsRoot: root)
                        .flatMap { try? Data(contentsOf: $0) }.flatMap(HarnessHistory.seed(piSession:))
                guard let seed else { return HarnessHistory.Transfer.unmeasured }
                let held = move.target.transcript(sessionID: sessionID, cwd: move.cwd).flatMap { try? Data(contentsOf: $0) }
                let sizes = HarnessHistory.handoverSizes(seed: seed, held: held)
                let waiting = move.target.pendingHandover(sessionID: sessionID)
                // Claude's catalog carries no windows. Use what its own CLI has
                // reported, without starting it just to size a handoff.
                let window: Int?
                if let claude = move.target as? ClaudeHarness {
                    window = claude.handoffWindow(model: move.model)
                } else {
                    window = offer.models(of: move.target).contexts?[move.model].flatMap(KestrelLaunch.window)
                }
                let limit = limits(move.model.hasSuffix("[1m]") ? 1_000_000 : window)
                return .choose(sizes: sizes, waiting: waiting, limit: limit)
            }.value
        }
        func prepare() async -> HarnessHistory.Transfer {
            let transfer = await measure()
            await enqueueValue { self.harnessSwitches[agentID]?.transfer = transfer }
            return transfer
        }
        // Compacting takes a model call, longer than a client waits. The thread shows it, and says if the move fails.
        func answerClients() async {
            await enqueueValue {
                guard let pending = self.harnessSwitches[agentID] else { return }
                let waiters = pending.waiters.filter { !$0.project }
                pending.waiters.removeAll { !$0.project }
                pending.answered = true
                for waiter in waiters { waiter.reply(.accepted(operationID: pending.operationID)) }
            }
        }
        // One already under way may be all it needs.
        let deadline = ContinuousClock.now + .seconds(600)
        while await enqueueValue({ self.rpcThread(forAgent: agentID).map { $0.session.isAlive && $0.compactingRun != nil } ?? false }),
              ContinuousClock.now < deadline {
            guard await enqueueValue({ self.harnessSwitches[agentID]?.calledOff == false }) else { return nil }
            await answerClients()
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard ContinuousClock.now < deadline else { return "Compaction timed out. Retry after it finishes." }
        guard case .digest = await prepare() else { return nil }
        guard await enqueueValue({ self.harnessSwitches[agentID]?.calledOff == false }) else { return nil }
        let name = move.target.name, from = harnessName(move.from)
        // A parked turn is not idle: a compact command would interrupt it.
        // A local handoff answers on service like a short one, not before a failed
        // destination has been restored or its previous failure notice has gone.
        guard !midTurn, move.from == .pi || move.from == .kestrel else { return nil }
        await answerClients()
        if !move.runs {
            // Starting it here would run what it was stopped with, on the harness the person is leaving.
            if let saved = await enqueueValue({ self.handOffCheckpoint(for: agentID) }), saved.active || (!saved.paused && !saved.items.isEmpty) {
                return nil // Use local excerpts rather than starting unfinished work.
            }
            await enqueueValue { self.harnessSwitches[agentID]?.startsToCompact = true }
            let started = await startForHandOff(agentID, model: move.from == .pi ? nil : move.agent.model)
            await enqueueValue { self.harnessSwitches[agentID]?.startsToCompact = false }
            guard case .served = started else {
                return "the conversation is too long for \(name), and \(from) couldn't start to compact it."
            }
        }
        ShepherdLog.info("agent \(agentID) compacts on \(from) before it moves to \(name)")
        let problem = await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            queue.async {
                guard self.harnessSwitches[agentID]?.calledOff == false else { return done.resume(returning: nil) }
                guard let thread = self.rpcThread(forAgent: agentID), thread.session.isAlive else { return done.resume(returning: "\(from) stopped.") }
                thread.heldForHandOff = true
                thread.handOffBegan = true
                thread.compact(instructions: nil, operationID: UUID(), finished: { done.resume(returning: $0) }) { result in
                    if case .failure(_, let message) = result { done.resume(returning: message) }
                }
            }
        }
        if let problem { return "the conversation is too long for \(name), and compacting it failed. \(problem)" }
        _ = await prepare() // A native summary plus its retained tail can still exceed the destination window.
        return nil
    }

    /// Server queue: saves what the move takes along (the turn, if it was running, and the queue) and stops the old engine,
    /// as a stop Shepherd asked for. Nil when the thread is gone, or when a restart for a replaced key has to wait again.
    private func stopEngineForHandOff(_ agentID: AgentID, midTurn: Bool) -> HandOffPlan? {
        guard let pending = harnessSwitches[agentID] else { return nil }
        guard pending.authorization() else {
            stayOnHarness(agentID, operationID: pending.operationID, problem: nil)
            return nil
        }
        guard let agent = store.state.agents.first(where: { $0.id == agentID }),
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }), let paneID = agent.paneID,
              let leaf = tab.layout.leaf(withID: paneID) else { return nil }
        if let assignment = pending.mcpRefreshAssignment,
           !mcpRefreshAssignmentIsCurrent(agentID, expected: assignment, in: store.state) {
            stayOnHarness(agentID, operationID: pending.operationID, problem: nil)
            return nil
        }
        if pending.restart, let sessionID = leaf.sessionID, let (session, thread) = rpcSession(sessionID), session.isAlive,
           !thread.canRestartEngine || HostChildren.runtime(for: agentID.rawValue)?.canEndWithParent == false {
            // A message came in since the restart began: this engine runs it, and restarts after it.
            thread.heldForHandOff = false
            staleKeyEngines[agentID] = sessionID
            finishHarnessSwitch(agentID, .accepted(operationID: pending.operationID))
            thread.drainIfReady()
            retryReplacedKeyRestartsLater()
            return nil
        }
        handingOff.insert(agentID)
        var plan = HandOffPlan(agent: agent, cwd: AgentLaunch.resolvedCwd(leaf.cwd), sessionID: leaf.sessionID, wasRunning: false,
                               from: agent.engine ?? .pi, target: pending.target, model: pending.model,
                               previousModel: agent.model, thinking: agent.thinkingLevel, projectPick: pending.projectPick, restart: pending.restart, transfer: pending.transfer,
                               checkpoint: handOffCheckpoint(for: agentID),
                               at: Self.nowMilliseconds())
        plan.preserveSettings = pending.preserveSettings
        if let sessionID = leaf.sessionID, let (session, thread) = rpcSession(sessionID), session.isAlive {
            plan.wasRunning = true
            plan.goal = thread.goal?.isActive == true ? thread.goal : nil
            plan.previousModel = thread.model ?? agent.model
            plan.thinking = thread.thinking.flatMap(ThinkingLevel.init(rawValue:)) ?? agent.thinkingLevel
            var checkpoint = thread.recoveryCheckpoint(sessionID: agent.effectivePiSessionID)
            checkpoint?.attempts = 0
            if !midTurn { checkpoint?.active = false }
            if midTurn, checkpoint == nil {
                checkpoint = .init(sessionID: agent.effectivePiSessionID, active: true, items: [], pending: [], paused: false, mode: thread.effectiveMode)
            }
            // The turn and the queue as they stand; the old thread writes nothing more.
            _ = saveHandOffCheckpoint(checkpoint, for: agentID)
            plan.checkpoint = checkpoint
            thread.recoveryHeld = true
            thread.heldForHandOff = true
            stopForHandOff(sessionID)
        }
        return plan
    }

    @MainActor
    private func waitForExit(_ sessionID: SessionID) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while await sessionInfo(sessionID: sessionID)?.isAlive == true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// Carries on a goal the move's stop paused, once the engine now serving the thread shows it.
    @MainActor
    private func resumeCarriedGoal(_ agentID: AgentID, _ goal: NativeGoal) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let done = await enqueueValue { () -> Bool in
                guard let thread = self.rpcThread(forAgent: agentID), thread.session.isAlive else { return true }
                return thread.resumeCarriedGoal(id: goal.id, deadline: goal.deadline)
            }
            if done { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        ShepherdLog.warning("agent \(agentID)'s goal stays paused after its move")
    }

    /// `resumeCarriedGoal` for an engine that hasn't served yet, however long it takes, while it lives.
    @MainActor
    private func resumeCarriedGoalOnceServed(_ agentID: AgentID, _ goal: NativeGoal) async {
        while await enqueueValue({
            self.rpcThread(forAgent: agentID).map { $0.session.isAlive && !$0.isServable } == true
        }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await resumeCarriedGoal(agentID, goal)
    }

    /// The thread's level on its new model. The listing can ask a provider, so it is read off the main actor.
    @MainActor
    private func handOffThinking(_ plan: HandOffPlan) async -> ThinkingLevel? {
        guard let level = plan.thinking else { return nil }
        let catalog = modelCatalog, offer = harnessOffer, model = plan.model
        let harness = plan.target == .pi ? nil : harnesses[plan.target]
        return await Task.detached {
            SessionServer.handOffLevel(level, model: model, listing: harness.map { offer.models(of: $0) } ?? catalog())
        }.value
    }

    /// Carry a preference across a handoff. Unknown effort stays omitted; plain models use Off.
    static func handOffLevel(_ level: ThinkingLevel, model: String, listing: ModelListing) -> ThinkingLevel? {
        guard listing.takesThinking(model) else { return .off }
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        guard let id = trimmed.isEmpty ? listing.defaultModel : trimmed,
              let names = listing.thinkingLevels?[id] else { return level }
        let offered = names.compactMap(ThinkingLevel.init(rawValue:))
        guard !offered.isEmpty else { return nil }
        return level.clamped(to: offered)
    }

    /// Gives the target harness the conversation the thread had: pi's session as a seed for another harness, another's
    /// transcript appended to pi's session, or one harness's transcript as another's seed; and the goal, or that there is
    /// none, from the one store to the other. Returns the seed to start with.
    @MainActor
    private func carryConversation(_ plan: HandOffPlan, thinking: ThinkingLevel?) async throws -> URL? {
        guard plan.from != plan.target else { return nil }
        let sessionID = plan.agent.effectivePiSessionID, cwd = plan.cwd, root = pi.sessionsRoot
        let source = plan.from == .pi ? nil : harnesses[plan.from]?.transcript(sessionID: sessionID, cwd: cwd)
        let seeds = supportDirectory.appendingPathComponent("harness-seeds", isDirectory: true)
        let target = plan.target, model = plan.model
        // Kestrel's model, taking pi's conversation, is told Kestrel's tool names (pi's are told theirs by its status
        // extension, which sees Kestrel's turns in the session).
        let note = plan.from == .pi && target == .kestrel ? HarnessHistory.kestrelNote(readOnly: plan.agent.sideChatOf != nil) : nil
        let from = plan.from, transfer = plan.transfer
        let goalFile = KestrelGoal.file(stateDirectory: kestrelStateDirectory, sessionID: sessionID)
        // A harness without goals has none to give, and keeps none.
        let givesGoal = from == .pi || harnesses[from]?.keepsGoals == true
        let takesGoal = target == .pi || harnesses[target]?.keepsGoals == true
        return try await Task.detached(priority: .userInitiated) { () throws -> URL? in
            func carryGoal() throws {
                guard givesGoal, takesGoal else { return }
                try SessionServer.carryGoal(from: from, to: target, file: goalFile, sessionID: sessionID, cwd: cwd, sessionsRoot: root)
            }
            if target == .pi {
                if let source {
                    try HarnessHistory.appendToPi(transcript: source, sessionID: sessionID, cwd: cwd, sessionsRoot: root, model: model, thinking: thinking)
                }
                try carryGoal()
                return nil
            }
            var seed: Data?
            if let source {
                seed = HarnessHistory.seed(transcript: source)
            } else {
                seed = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                    .flatMap { try? Data(contentsOf: $0) }.flatMap(HarnessHistory.seed(piSession:))
            }
            if seed == nil, transfer != .unmeasured {
                throw HarnessHistory.Failure(description: "Could not reread the conversation. Retry the switch.")
            }
            seed = try seed.map(transfer.prepare)
            try carryGoal()
            return try seed.map { seed in
                try HarnessHistory.writeSeed(note.map { HarnessHistory.withNote(seed, text: $0) } ?? seed, directory: seeds, sessionID: sessionID)
            }
        }.value
    }

    /// Moves the goal, or that there is none, from the store of the engine a thread leaves to the one it takes.
    nonisolated static func carryGoal(from: AgentEngine, to target: AgentEngine, file goalFile: URL,
                                      sessionID: String, cwd: String, sessionsRoot root: URL) throws {
        let stored: NativeGoal?
        if from == .pi {
            stored = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                .flatMap { try? Data(contentsOf: $0) }.flatMap(HarnessHistory.goal(piSession:))
        } else {
            let record = KestrelGoal.record(goalFile)
            // pi keeps its own goal: with nothing on file, the harness left had nothing to say of one.
            if record == nil, target == .pi { return }
            if record?.isLeftBehind(on: from.rawValue) == true { return }
            stored = KestrelGoal.read(goalFile)
        }
        let goal = HarnessHistory.carried(stored)
        if target == .pi {
            try HarnessHistory.appendGoal(goal, sessionID: sessionID, cwd: cwd, sessionsRoot: root)
        } else if goal != nil || FileManager.default.fileExists(atPath: goalFile.path) {
            try KestrelGoal.write(goal, engine: target.rawValue, to: goalFile)
        }
    }

    /// Main actor: another harness's conversation for a thread starting on one with none of its own: pi's, when pi had
    /// one (a thread resumed or moved here with pi's conversation). Nil when there is nothing to take. Requested
    /// history (`requiring`) refuses when the transcript is stale, missing or unusable instead of silently starting fresh.
    @MainActor
    func seedFromPi(agent: Agent, cwd: String, requiring proof: PiResume? = nil) async throws -> URL? {
        let sessionID = agent.effectivePiSessionID, root = pi.sessionsRoot
        let seeds = supportDirectory.appendingPathComponent("harness-seeds", isDirectory: true)
        let note = agent.engine == .kestrel ? HarnessHistory.kestrelNote(readOnly: agent.sideChatOf != nil) : nil
        return try await Task.detached(priority: .userInitiated) { () -> URL? in
            guard let file = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root),
                  let data = try? Data(contentsOf: file), let seed = HarnessHistory.seed(piSession: data) else {
                if proof != nil { throw AgentStartFailure(message: "The original Pi conversation changed or is no longer available.") }
                return nil
            }
            if let proof {
                // The read file must still be the admission's own: a read of one
                // conversation must never seed as another.
                guard PiSessionFile.isOwnFile(file) && FileStamp(file) == proof.stamp else {
                    throw AgentStartFailure(message: "The original Pi conversation changed or is no longer available.")
                }
                guard let written = try? HarnessHistory.writeSeed(note.map { HarnessHistory.withNote(seed, text: $0) } ?? seed,
                                                                  directory: seeds, sessionID: sessionID) else {
                    throw AgentStartFailure(message: "The original Pi conversation changed or is no longer available.")
                }
                return written
            }
            return try? HarnessHistory.writeSeed(note.map { HarnessHistory.withNote(seed, text: $0) } ?? seed, directory: seeds, sessionID: sessionID)
        }.value
    }

    /// Starts the thread's engine as the move's own start, and waits until it serves the thread (its recovery restored)
    /// or stops before it does.
    @MainActor
    private func startForHandOff(_ agentID: AgentID, model: String?, thinking: ThinkingLevel? = nil) async -> StartOutcome {
        guard let agent = state.agents.first(where: { $0.id == agentID }) else { return .failed("The thread is gone.") }
        var spawn = AgentSpawn(agent: agent, cwd: "", settings: harnessSwitchHosting?.launch() ?? AgentLaunchSettings())
        if let hosting = harnessSwitchHosting { spawn.mcp = hosting.mcp }
        spawn.handOff = true
        spawn.stillWanted = { !Task.isCancelled }
        if let model { spawn.takeModelOverride = { model } }
        if let thinking { spawn.takeThinkingOverride = { thinking } }
        let started: SessionInfo
        do {
            guard let info = try await respawnAgent(spawn) else { return .failed("Its engine did not start.") }
            started = info
        } catch let failed as PaneBindingFailed {
            killSession(failed.sessionID)
            return .failed(failed.reason)
        } catch {
            return .failed(String(describing: error))
        }
        let deadline = ContinuousClock.now + handOffStartLimit
        var servedSince: ContinuousClock.Instant?
        while ContinuousClock.now < deadline {
            let state = await enqueueValue { () -> (alive: Bool, servable: Bool, restored: Bool, problem: String?) in
                guard let (session, thread) = self.rpcSession(started.id) else { return (false, false, false, nil) }
                let problem = self.startProblem(of: started.id).map { $0.lines.isEmpty ? $0.title : $0.lines.joined(separator: " ") }
                return (session.isAlive, thread.isServable, !thread.restoringRecovery, problem)
            }
            if !state.alive { return .failed(state.problem ?? "It stopped before it served the thread.") }
            if state.servable {
                // Served, and the move's checkpoint taken up (or nothing to take up within a few seconds).
                let since = servedSince ?? ContinuousClock.now
                servedSince = since
                if state.restored || ContinuousClock.now - since > .seconds(5) { return .served }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .failed("It did not start in time.")
    }

    /// The target harness didn't start: the thread goes back to the harness it was on, as it was (its record, and the
    /// turn and queue the move saved), starts there again if it was running, and says why.
    @MainActor
    private func restoreAfterFailedSwitch(_ plan: HandOffPlan, reason: String) async {
        let agentID = plan.agent.id
        pendingSeeds[agentID] = nil
        let failed = await enqueueValue { () -> SessionID? in
            if let index = self.store.state.agents.firstIndex(where: { $0.id == agentID }) {
                try? self.mutateState {
                    $0.agents[index].engine = plan.agent.engine
                    $0.agents[index].model = plan.preserveSettings ? plan.agent.model : (plan.previousModel ?? plan.agent.model)
                    $0.agents[index].thinkingLevel = plan.agent.thinkingLevel
                }
            }
            let agent = self.store.state.agents.first { $0.id == agentID }
            let leaf = agent.flatMap { agent in agent.paneID.flatMap { self.store.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: $0) } }
            if let sessionID = leaf?.sessionID, sessionID != plan.sessionID { self.stopForHandOff(sessionID) }
            _ = self.saveHandOffCheckpoint(plan.checkpoint, for: agentID)
            return leaf?.sessionID
        }
        if let failed { await waitForExit(failed) }
        var restored = false
        if plan.wasRunning {
            // pi's own session names its model; another harness is started on the one it ran.
            let model = plan.preserveSettings ? plan.model : (plan.from == .pi ? nil : plan.previousModel)
            switch await startForHandOff(agentID, model: model, thinking: plan.preserveSettings ? plan.thinking : nil) {
            case .served: restored = true
            case .failed(let why): await keepRefusedStart(agentID, error: AgentStartFailure(message: why), silentOnly: true)
            }
        }
        if restored, let goal = plan.goal { await resumeCarriedGoal(agentID, goal) }
        await enqueueValue {
            // An engine only slow to come back is still the thread's: it says why too, and takes its goal up once it serves.
            if let thread = self.rpcThread(forAgent: agentID), thread.session.isAlive {
                thread.recordHostNotice(reason)
                if !restored, let goal = plan.goal { Task { @MainActor in await self.resumeCarriedGoalOnceServed(agentID, goal) } }
            }
            self.finishHarnessSwitch(agentID, .failure(code: "harness_failed", message: reason))
        }
    }

    /// Server queue: the move is over, well or not: whoever waits hears how, and the thread's recovery is its own again.
    private func finishHarnessSwitch(_ agentID: AgentID, _ result: NativeThreadResult) {
        handingOff.remove(agentID)
        guard let pending = harnessSwitches.removeValue(forKey: agentID) else { return }
        let answer: NativeThreadResult = if case .accepted = result { .accepted(operationID: pending.operationID) } else { result }
        harnessSwitchResults.removeAll { $0.id == pending.operationID }
        harnessSwitchResults.append((pending.operationID, answer))
        if harnessSwitchResults.count > 32 { harnessSwitchResults.removeFirst() }
        for waiter in pending.waiters { waiter.reply(answer) }
        if rpcThread(forAgent: agentID)?.session.isAlive == true { projectRuntimeReady(agentID: agentID) }
        else { projectRuntimeExited(agentID: agentID) }
        restartForMCPRefresh(agentID)
    }
}
