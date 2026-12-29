import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What the cycle runtime keeps between events, in memory on the server queue.
struct LoopRuntime: Codable {
    /// The events that started a cycle, for its Suggest prompt (gone after a restart).
    var cycleEvents: [UUID: [AutomationEvent]] = [:]
    /// Build threads that settled with no pull request seen yet, and when.
    var buildSettled: [AgentID: Double] = [:]
    /// Step threads that settled while waiting on helpers.
    var heldSettles: Set<AgentID> = []
    /// Steps recorded but not started while their loop had its threads-at-once running, oldest first.
    var waitingSteps: [WaitingStep] = []

    struct WaitingStep: Equatable, Codable {
        var automationID: AutomationID
        var cycleID: UUID
        var step: LoopStep
        var suggestionID: String?
        var agentID: AgentID
        var events: [AutomationEvent]
        /// It found no room once, so its time budget restarts when it starts.
        var waited = false
        /// Reviewed delivery guard carried across delayed step launch and opening dispatch.
        var deliveryGuard: StepDeliveryGuard? = nil
        /// Stop fence from the cycle's launch, rechecked before the step's thread and opening.
        var stopFence: AutomationStopFence? = nil
    }
}

extension LoopRuntime {
    private enum CodingKeys: String, CodingKey { case cycleEvents, buildSettled, heldSettles, waitingSteps }

    /// A build that takes over reads this from the one before it, which may hold no settles back.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cycleEvents = try c.decode([UUID: [AutomationEvent]].self, forKey: .cycleEvents)
        buildSettled = try c.decode([AgentID: Double].self, forKey: .buildSettled)
        heldSettles = try c.decodeIfPresent(Set<AgentID>.self, forKey: .heldSettles) ?? []
        waitingSteps = try c.decode([WaitingStep].self, forKey: .waitingSteps)
    }
}

/// A cycle's open pull request that no thread's link covers.
struct OrphanedLoopPullRequest: Sendable {
    var automationID: AutomationID
    var cycleID: UUID
    var url: String
    /// The loop's folder, where gh runs.
    var cwd: String
}

extension LoopCycle.PRState {
    init(_ state: PullRequestState) {
        self = switch state {
        case .open, .draft: .open
        case .merged: .merged
        case .closed: .closed
        }
    }
}

/// Goal loops' cycles (`LoopCycles`) driven on the server: a cycle starts from a trigger or Run now,
/// each step is an ordinary thread started like a triggered run (`startLoopThread`), step threads
/// report through their own tools, people answer Pick from any client, and pull requests and metric
/// readings move a cycle to Reflect. Cycle state lives in `LoopStore` and changes only on the queue.
extension SessionServer {
    /// How long a Build thread that settled may take to show its pull request before it fails.
    static let buildPullRequestGrace: Double = 180
    static let loopClockInterval: Duration = .seconds(60)

    // MARK: Starting a cycle

    /// One cycle of a Goal loop: Suggest starts now. An event that fires while a cycle is still before
    /// Pick waits in the loop's inbox for the next Suggest; Run now then refuses.
    @MainActor
    func startCycle(_ automation: Automation, events: [AutomationEvent], scope: AutomationDeliveryScope? = nil,
                    authority: AutomationTriggers.LaunchAuthority? = nil) async throws {
        guard let hosting = automationHosting else { throw AgentStartFailure(message: "loops aren't served") }
        // A Stop, Delete, or Pause already in progress refuses the start here: with the flag set,
        // the generation bump is still to come, so a fence captured now would be fresh.
        guard stoppingAutomations[automation.id, default: 0] <= 0 else {
            throw AgentStartFailure(message: "the loop was stopped")
        }
        // The launch's identity: a Stop or Delete past this point bumps the generation and
        // both cycle creation and the step's opening delivery refuse it below.
        let stopFence = await enqueueValue { AutomationStopFence(automationID: automation.id, generation: self.automationStopGeneration[automation.id, default: 0]) }
        await cycleStartGate?()
        if let problem = await automationRunHistoryProblem() { throw AgentStartFailure(message: problem) }
        let trigger: String? = if events.isEmpty { "Run now" }
            // A schedule's tick, not every event without a GitHub kind: a slip, a signal and new MCP items have none either.
            else if events.allSatisfy({ $0.id.hasPrefix("schedule:") }) { "Scheduled run" }
            else { AutomationRunText.summary(events) }
        // A claimed start compares its claim's epoch against the current one: a Stop/Delete
        // that completed before the fence was captured still refuses it. Read last, so the
        // stop it can miss lands in the sliver between this read and creation. Unclaimed
        // starts (Run now, reviewed) skip it: they carry no claim to be stale.
        var epochCheck: (claimed: UInt64, current: UInt64)?
        if let epoch = authority?.epoch {
            epochCheck = (epoch, await automationTriggers.currentEpoch(for: automation.id))
        }
        await cycleBeginGate?()
        try await enqueue {
            if let scope { try self.checkDelivery(scope) }
            try self.beginCycle(automation.id, trigger: trigger, events: events, scope: scope, stopFence: stopFence,
                                epochCheck: epochCheck)
        }
        hosting.triggersChanged()
    }

    /// Server queue.
    private func beginCycle(_ id: AutomationID, trigger: String?, events: [AutomationEvent],
                            scope: AutomationDeliveryScope? = nil, stopFence: AutomationStopFence,
                            epochCheck: (claimed: UInt64, current: UInt64)? = nil) throws {
        guard let automation = store.state.automations.first(where: { $0.id == id }), automation.loop != nil else {
            throw AgentStartFailure(message: "The loop no longer exists")
        }
        try checkStopFence(stopFence)
        if let check = epochCheck, check.claimed != check.current {
            throw AgentStartFailure(message: "the loop was stopped")
        }
        let cycles: [LoopCycle]
        do { cycles = try loopStore.cycles(id) } catch { throw AgentStartFailure(message: error.description) }
        if let open = cycles.last(where: LoopCycles.isBeforePick) {
            guard !events.isEmpty else {
                throw AgentStartFailure(message: "Cycle \(open.number) is still before Pick: pick, dismiss or stop it first.")
            }
            for event in events {
                do { try loopStore.addSignal(id, name: event.title, text: LoopPrompt.eventSignal(event)) } catch {
                    ShepherdLog.warning("loop event not kept for the next cycle: \(error)")
                }
            }
            return
        }
        let (cycle, effects) = LoopCycles.start(number: (cycles.map(\.number).max() ?? 0) + 1, trigger: trigger,
                                                now: Date().timeIntervalSince1970)
        do { try loopStore.saveCycle(id, cycle) } catch { throw AgentStartFailure(message: error.description) }
        loopRuntime.cycleEvents[cycle.id] = events
        perform(effects, automation: automation, cycle: cycle, scope: scope, stopFence: stopFence)
    }

    // MARK: Events

    /// Server queue: moves a cycle by `event`, saves it and runs what it asks for. `revision` fences a
    /// person's control: a cycle that changed since they looked refuses it.
    @discardableResult
    func applyLoopEvent(_ automationID: AutomationID, cycleID: UUID, _ event: LoopCycles.Event, revision: UInt64? = nil,
                        scope: AutomationDeliveryScope? = nil, now: Date = Date()) throws(LoopCycles.Refusal) -> LoopCycle {
        guard let automation = store.state.automations.first(where: { $0.id == automationID }), let spec = automation.loop else {
            throw LoopCycles.Refusal("not_a_loop", "Only a goal loop has cycles.")
        }
        let cycles: [LoopCycle]
        do { cycles = try loopStore.cycles(automationID) } catch {
            throw LoopCycles.Refusal(RemoteAutomationRequest.loopDamagedCode, error.description)
        }
        guard let cycle = cycles.first(where: { $0.id == cycleID }) else {
            throw LoopCycles.Refusal("no_such_cycle", "The cycle no longer exists on the host.")
        }
        let context = LoopCycles.Context(name: automation.name, spec: spec, now: now.timeIntervalSince1970,
                                         openPRs: cycles.filter { $0.prState == .open }.count,
                                         latestValue: loopStore.readings(automationID).last { $0.value != nil }?.value)
        let (next, effects) = if let revision { try LoopCycles.control(cycle, revision: revision, event, context) }
            else { try LoopCycles.next(cycle, event, context) }
        if next != cycle {
            do { try loopStore.saveCycle(automationID, next) } catch {
                throw LoopCycles.Refusal(RemoteAutomationRequest.loopDamagedCode, error.description)
            }
        }
        perform(effects, automation: automation, cycle: next, scope: scope)
        // A step that ended (a report, a failure, Stop) makes room for one waiting.
        if loopRuntime.waitingSteps.contains(where: { $0.automationID == automationID }) { startWaitingSteps(automationID, now: now) }
        return next
    }

    /// Server queue: runs a cycle's effects. A step's thread id is reserved and recorded before the
    /// thread exists, so its first report always finds its step.
    private func perform(_ effects: [LoopCycles.Effect], automation: Automation, cycle: LoopCycle,
                         scope: AutomationDeliveryScope? = nil, stopFence: AutomationStopFence? = nil) {
        let id = automation.id
        for effect in effects {
            switch effect {
            case .journal(let kind, let text, let detail):
                loopStore.append(id, LoopJournalEntry(at: Date().timeIntervalSince1970, kind: kind, cycle: cycle.number,
                                                      text: AutomationRunText.bounded(text, bytes: 4 * 1024),
                                                      detail: detail.map { AutomationRunText.bounded($0, bytes: 1024) }))
            case .notify(let kind, let title, let body):
                Task { @MainActor [weak self] in self?.notifyLoop(id, title: title, body: body, kind: kind) }
                // Paired phones too (a pick waits on you wherever you are), as the trigger clock's loop banners do.
                pushNotifications.sendLoop(id, kind: kind, title: title, preview: body)
            case .stopThread(let agentID):
                // A step another Mac runs is stopped there.
                if fleet?.dispatch.cancelLoopStep(agentID) == true { continue }
                stopLoopThread(agentID)
            case .pauseLoop:
                Task { @MainActor [weak self] in try? await self?.pauseAutomationTriggers(id) }
            case .startStep(let step, let suggestionID):
                let agentID = AgentID()
                do {
                    try applyLoopEvent(id, cycleID: cycle.id, .stepStarted(step, agentID: agentID, suggestionID: suggestionID))
                } catch {
                    ShepherdLog.warning("loop step not recorded: \(error)")
                    continue
                }
                let events = step == .suggest ? loopRuntime.cycleEvents.removeValue(forKey: cycle.id) ?? [] : []
                let deliveryGuard: StepDeliveryGuard? = scope.map { scope in
                    let isRetry: Bool = if case .retry = scope.action { true } else { false }
                    return StepDeliveryGuard(
                        automation: scope.automation,
                        runs: scope.runs,
                        uncertainRuns: scope.uncertainRuns,
                        otherCycles: isRetry ? [] : scope.cycles,
                        uncertainStepIndices: isRetry ? (scope.cycles.first?.uncertainSteps ?? []) : [],
                        cycleID: cycle.id,
                        step: step,
                        suggestionID: suggestionID,
                        agentID: agentID,
                        isRetry: isRetry
                    )
                }
                // Recorded now, started when the loop has room: its threads at once is the loop's own limit.
                loopRuntime.waitingSteps.append(LoopRuntime.WaitingStep(automationID: id, cycleID: cycle.id, step: step,
                                                                        suggestionID: suggestionID, agentID: agentID, events: events,
                                                                        deliveryGuard: deliveryGuard, stopFence: stopFence))
                startWaitingSteps(id)
            }
        }
    }

    /// Server queue: stops a step's thread on this Mac. Its turn stops (and a goal pauses), and the step's own prompt
    /// is taken back if pi never read it; the thread stays to read, steer or retry, with what a person sent it.
    private func stopLoopThread(_ agentID: AgentID) {
        // Its opening prompt carries the thread's id (`OpeningPrompt`).
        let opening = UUID(uuidString: agentID.rawValue)
        // A pi that exited before it served left that prompt for Retry to send.
        if let opening { withdrawKeptPrompt(agentID: agentID, id: opening) }
        // Withdraw from any unbound RPC session spawned for this step before pane binding commits.
        if let opening { withdrawUnboundOpenings(forAgent: agentID, opening: opening) }
        guard let thread = rpcThread(forAgent: agentID) else { return }
        // Until its pi serves, an abort is refused and the prompt it holds would still run.
        if let opening { thread.withdrawOpeningPrompt(id: opening) }
        guard thread.isServable, let session = thread.piSessionID else { return }
        let request = NativeThreadRequest.abort(expectedSessionID: session, generation: thread.generation, operationID: UUID())
        Task { [weak self] in _ = try? await self?.nativeThread(agentID: agentID, request: request) }
    }

    /// Server queue: starts the loop's waiting steps, oldest first, while fewer of its step threads
    /// than its threads at once (`AutomationLimits.maxConcurrent`, 0 for no limit) are live. A step
    /// waiting here counts as running in its cycle; one whose cycle moved on is dropped.
    func startWaitingSteps(_ id: AutomationID, now: Date = Date()) {
        guard loopRuntime.waitingSteps.contains(where: { $0.automationID == id }) else { return }
        guard let automation = store.state.automations.first(where: { $0.id == id }), automation.loop != nil,
              let cycles = try? loopStore.cycles(id) else {
            loopRuntime.waitingSteps.removeAll { $0.automationID == id }
            return
        }
        let waiting = Set(loopRuntime.waitingSteps.map(\.agentID))
        func live(_ agent: AgentID) -> Bool {
            cycles.contains { cycle in cycle.steps.contains { $0.agentID == agent && ($0.state == .running || $0.state == .needsYou) } }
        }
        var running = cycles.flatMap(\.steps).filter { step in
            guard let agent = step.agentID, step.state == .running || step.state == .needsYou else { return false }
            return !waiting.contains(agent)
        }.count
        let cap = automation.limits.maxConcurrent
        var kept: [LoopRuntime.WaitingStep] = [], starting: [LoopRuntime.WaitingStep] = []
        for next in loopRuntime.waitingSteps {
            guard next.automationID == id else { kept.append(next); continue }
            // Stopped, failed or interrupted while it waited: nothing to start.
            guard live(next.agentID) else { continue }
            guard cap == 0 || running < cap else {
                var next = next
                next.waited = true
                kept.append(next)
                continue
            }
            running += 1
            starting.append(next)
        }
        // Out of the queue before anything below can come back here.
        loopRuntime.waitingSteps = kept
        for next in starting {
            // Its time budget runs from now, not from when it began to wait.
            if next.waited { _ = try? applyLoopEvent(id, cycleID: next.cycleID, .launched(next.agentID), now: now) }
            Task { @MainActor [weak self] in
                await self?.launchLoopStep(id, cycleID: next.cycleID, step: next.step, suggestionID: next.suggestionID,
                                           agentID: next.agentID, events: next.events, deliveryGuard: next.deliveryGuard,
                                           stopFence: next.stopFence)
            }
        }
    }

    /// A loop's banner, with what it is about for this Mac's app; else the host's own.
    @MainActor
    func notifyLoop(_ automationID: AutomationID, title: String, body: String, kind: AutomationNotifyKind) {
        if relayAutomationNotifyToLocalApp(title: title, body: body, kind: kind, automationID: automationID) { return }
        automationHosting?.notify(title, body)
    }

    // MARK: Step threads

    /// Starts a step's thread under its reserved id; a failure fails the step.
    @MainActor
    private func launchLoopStep(_ automationID: AutomationID, cycleID: UUID, step: LoopStep, suggestionID: String?,
                                agentID: AgentID, events: [AutomationEvent], deliveryGuard: StepDeliveryGuard? = nil,
                                stopFence: AutomationStopFence? = nil) async {
        do {
            guard let automation = state.automations.first(where: { $0.id == automationID }), let spec = automation.loop else {
                throw AgentStartFailure(message: "The loop no longer exists")
            }
            if let deliveryGuard {
                try await enqueue { try self.checkStepDelivery(deliveryGuard) }
            }
            // Suggest and Reflect work from a fresh reading (a recent one is reused); one that fails leaves a gap.
            if step == .suggest || step == .reflect { _ = try? await automationTriggers.readNow(automation, before: step) }
            // Stopped, changed, or its loop deleted while the reading ran.
            guard await enqueueValue({ self.loopStepStillWanted(automationID, cycleID: cycleID, agentID: agentID) }) else { return }
            let input = try await enqueue { () throws -> LoopPrompt.Input in
                if let deliveryGuard { try self.checkStepDelivery(deliveryGuard) }
                let cycles = try self.loopStore.cycles(automationID)
                guard let cycle = cycles.first(where: { $0.id == cycleID }) else { throw AgentStartFailure(message: "The cycle no longer exists") }
                return LoopPrompt.Input(
                    automation: automation, spec: spec, cycle: cycle, step: step, suggestionID: suggestionID,
                    journal: self.loopStore.journal(automationID, limit: 200).entries.reversed(),
                    readings: self.loopStore.readings(automationID),
                    signals: step == .suggest ? self.loopStore.inbox(automationID) : [],
                    events: events,
                    openPRs: cycles.filter { $0.prState == .open }.compactMap(\.pullRequestURL),
                    now: Date())
            }
            var prompt = LoopPrompt.step(input)
            // Build works toward the done check as a pi goal, so it keeps going until goal_finish.
            if step == .build, await enqueueValue({ self.goalsServed }) { prompt = NativeGoalAction.set(text: prompt).command }
            let origin = AutomationOrigin(automationID: automationID, trigger: "\(LoopWords.title(step)) · Cycle \(input.cycle.number)",
                                          loopStep: LoopStepRef(cycleID: cycleID, step: step, suggestionID: suggestionID))
            // A step's own model and thinking (a cheap triage model, say) over the loop's.
            let stepModel = spec.stepModels[step]
            // Placed across the Fleet: another Mac runs it and its report comes back (`loopStepDispatchChanged`).
            let ref = FleetLoopStep(automationID: automationID, cycleID: cycleID, step: step, suggestionID: suggestionID, agentID: agentID)
            if try await placeLoopStep(automation, spec: spec, ref, prompt: prompt,
                                       title: LoopPrompt.title(automation, step: step, cycle: input.cycle.number),
                                       model: stepModel?.model ?? automation.model, thinking: (stepModel?.thinking ?? automation.thinking)?.rawValue,
                                       deliveryGuard: deliveryGuard, stopFence: stopFence) {
                return
            }
            _ = try await startLoopThread(automation, prompt: prompt,
                                          name: LoopPrompt.title(automation, step: step, cycle: input.cycle.number),
                                          branch: LoopPrompt.branch(automation, step: step, cycle: input.cycle.number),
                                          origin: origin, reservedID: agentID, model: stepModel?.model, thinking: stepModel?.thinking,
                                          stepDeliveryGuard: deliveryGuard, stopFence: stopFence)
        } catch {
            let reason = "its thread didn't start (\(error))"
            let event: LoopCycles.Event
            if let startup = (error as? AgentStartFailure)?.automationAdmission ?? (error as? RecordedAutomationFailure)?.startup {
                event = .startup(agentID, startup, failure: reason)
            } else if (error as? AgentStartFailure)?.message == AutomationDeliveryReview.changed {
                event = .startup(agentID, AutomationStartup(phase: .admissionFailed, delivery: .notSent), failure: AutomationDeliveryReview.changed)
            } else {
                event = .stepFailed(agentID, reason: reason)
            }
            await enqueueValue { _ = try? self.applyLoopEvent(automationID, cycleID: cycleID, event) }
        }
    }

    /// A new thread for a loop: a Run loop's run, or a Goal loop's step. In the space holding the
    /// loop's folder, on a fresh worktree (`branch`) unless the loop works in the folder, with its model pin.
    @MainActor
    @discardableResult
    func startLoopThread(_ automation: Automation, prompt: String, name: String?, branch: String,
                         origin: AutomationOrigin, reservedID: AgentID? = nil,
                         model stepModel: String? = nil, thinking stepThinking: ThinkingLevel? = nil,
                         scope: AutomationDeliveryScope? = nil, stepDeliveryGuard: StepDeliveryGuard? = nil,
                         stopFence: AutomationStopFence? = nil) async throws -> AgentID {
        guard let hosting = automationHosting else { throw AgentStartFailure(message: "loops aren't served") }
        let cwd = (automation.cwd as NSString).expandingTildeInPath
        guard Self.folderExists(cwd) else { throw AgentStartFailure.missingAutomationFolder("\(automation.cwd) is not a directory") }
        let spaceID = try await triggeredRunSpace(cwd)
        let defaults = hosting.defaults()
        var config = automation.launchConfig(spaceID: spaceID, cwd: cwd, prompt: prompt, defaults: defaults,
                                             stepModel: stepModel, stepThinking: stepThinking)
        config.initialName = name
        config.deliveryScope = scope
        config.stepDeliveryGuard = stepDeliveryGuard
        config.automationStopFence = stopFence
        let attempt = reservedID ?? AgentID()
        config.reservedAgentID = attempt
        config.automationOrigin = origin
        var checkout: WorktreeStorage.LoopCheckout?
        let isRepository = await Task.detached { (try? GitWorktree.primaryCheckout(at: cwd)) != nil }.value
        if automation.workspace == .worktree, isRepository {
            // Check before creating a branch. Admission checks again after checkout.
            _ = try await admittedLaunch(config)
            let fetchFirst = defaults.worktreeFetchBeforeCreate
            let projectBase = state.spaces.first { $0.id == spaceID }?.worktreeBase
            let base = await Task.detached {
                let base = GitWorktree.resolveBase(repo: cwd, mode: .fresh, fetchFirst: fetchFirst, projectBase: projectBase)
                return (startPoint: base.startPoint, display: base.display)
            }.value
            // Stop, deletion, or consent change during fetch must not create a worktree.
            try await enqueue {
                if let stopFence { try self.checkStopFence(stopFence) }
                if let scope { try self.checkDelivery(scope) }
                if let stepDeliveryGuard { try self.checkStepDelivery(stepDeliveryGuard) }
                if let step = origin.loopStep, let reservedID {
                    guard self.loopStepStillWanted(origin.automationID, cycleID: step.cycleID, agentID: reservedID) else {
                        throw AgentStartFailure(message: "the step was stopped")
                    }
                }
            }
            let created = try await worktreeStorage.addLoopCheckout(repo: cwd, branch: branch, from: base.startPoint)
            checkout = created
            config.workingDirectory = created.path
            config.worktreeBranch = branch
            config.worktreeBase = base.display
            config.worktreePath = created.path
        }
        let receipt: AgentStartupReceipt
        do {
            guard await stepStillWanted(origin, reservedID) else {
                throw AgentStartFailure(message: "the step was stopped")
            }
            receipt = try await hosting.startAgent(config)
        } catch {
            // A throw precedes opening delivery. A failed receipt, on the other
            // hand, can still have a live process and must keep the checkout.
            if let checkout, !(await rollbackLoopCheckout(checkout)) {
                let instructions = "Cleanup required: inspect branch \(branch) and checkout \(checkout.path)."
                let message = "\(instructions) \(error)"
                if let recorded = error as? RecordedAutomationFailure {
                    if let ref = origin.loopStep {
                        await enqueueValue {
                            _ = try? self.applyLoopEvent(origin.automationID, cycleID: ref.cycleID,
                                                         .cleanupRequired(attempt, instructions: instructions))
                        }
                    }
                    throw RecordedAutomationFailure(description: message, startup: recorded.startup)
                }
                let prior = error as? AgentStartFailure
                var failure = AgentStartFailure(message: message, kind: prior?.kind ?? .refused)
                failure.automationAdmission = prior?.automationAdmission
                throw failure
            }
            throw error
        }
        let id = receipt.agentID
        // Stopped while the thread started: the Stop may have found no thread. It is stopped now rather than
        // deleted, since its row has been there for a person to send to.
        if await !stepStillWanted(origin, reservedID) { await enqueueValue { self.stopLoopThread(id) } }
        followAutomationStartup(receipt, automation: automation)
        hosting.triggersChanged()
        return id
    }

    @MainActor
    private func rollbackLoopCheckout(_ checkout: WorktreeStorage.LoopCheckout) async -> Bool {
        let path = PiHome.canonical(checkout.path)
        let queries = storageQueries ?? WorktreeQueries(server: self)
        do {
            try queries.verifyCheckoutAvailable(path)
            try queries.verifyCheckoutUnused(path, except: AgentID())
            queries.busy.insert(path)
            defer { queries.busy.remove(path) }
            try await worktreeStorage.rollbackLoopCheckout(checkout) { self.state }
            return true
        } catch {
            ShepherdLog.warning("Loop checkout rollback refused; inspect \(path) before retrying.")
            return false
        }
    }

    /// True for a Run loop's run, which has no step.
    @MainActor
    private func stepStillWanted(_ origin: AutomationOrigin, _ agentID: AgentID?) async -> Bool {
        guard let step = origin.loopStep, let agentID else { return true }
        return await enqueueValue { self.loopStepStillWanted(origin.automationID, cycleID: step.cycleID, agentID: agentID) }
    }

    /// Server queue: false once the step was stopped, failed or interrupted, or its cycle or loop is gone.
    func loopStepStillWanted(_ automationID: AutomationID, cycleID: UUID, agentID: AgentID) -> Bool {
        guard store.state.automations.contains(where: { $0.id == automationID && $0.loop != nil }),
              let cycle = try? loopStore.cycle(automationID, cycleID: cycleID) else { return false }
        return cycle.steps.contains { $0.agentID == agentID && [.running, .needsYou, .done].contains($0.state) }
    }

    // MARK: Steps across the Fleet

    /// Places a step on another Mac when the loop runs across the Fleet (`LoopPlacement.auto`, `.mac`). True when the step went (or
    /// waits for a Mac); false when it runs here. Build stays on the loop's Mac: its pull request, goal and merge fence are this Mac's.
    /// A named Mac that can't take it (gone, or a Shepherd without `fleet.dispatch.loop.v1`) fails the step with why.
    @MainActor
    func placeLoopStep(_ automation: Automation, spec: LoopSpec, _ step: FleetLoopStep, prompt: String, title: String,
                       model: String?, thinking: String?, deliveryGuard: StepDeliveryGuard? = nil,
                       stopFence: AutomationStopFence? = nil) async throws -> Bool {
        let host: String
        switch spec.placement {
        case .thisMac: return false
        case .auto: host = "auto"
        case .mac(let id): host = id.uuidString
        }
        guard step.step != .build else { return false }
        guard let fleet, fleet.isActive else {
            if case .auto = spec.placement { return false }
            throw AgentStartFailure(message: "Fleet isn't running on this Mac, so the loop's Mac can't be reached.")
        }
        let cwd = (automation.cwd as NSString).expandingTildeInPath
        let spaceID = try await triggeredRunSpace(cwd)
        let dispatch = fleet.dispatch
        let outcome: Result<FleetDispatchRecord?, Error>? = await withCheckedContinuation { continuation in
            queue.async {
                // Stopped or delivery evidence changed while its space was found.
                if let deliveryGuard {
                    do { try self.checkStepDelivery(deliveryGuard) } catch {
                        return continuation.resume(returning: .failure(error))
                    }
                }
                if let stopFence {
                    do { try self.checkStopFence(stopFence) } catch {
                        return continuation.resume(returning: .failure(error))
                    }
                }
                guard self.loopStepStillWanted(step.automationID, cycleID: step.cycleID, agentID: step.agentID) else {
                    return continuation.resume(returning: nil)
                }
                dispatch.dispatchLoopStep(step, loop: automation.name, spaceID: spaceID, task: prompt, title: title, host: host,
                                          model: model, thinking: thinking) {
                    continuation.resume(returning: $0.mapError { $0 as Error })
                }
            }
        }
        switch outcome {
        case nil: return true
        case .success(nil): return false
        case .success(let record?):
            if let name = record.targetHostName, record.targetHostID != dispatch.hostID {
                await enqueueValue { _ = try? self.applyLoopEvent(step.automationID, cycleID: step.cycleID, .placed(step.agentID, host: name)) }
            }
            return true
        case .failure(let error):
            if let refusal = error as? FleetDispatchRefusal { throw AgentStartFailure(message: refusal.message) }
            throw error
        }
    }

    /// Server queue: a step this Mac placed on another changed (`FleetDispatch.onLoopStep`). Where it runs names the step; its report
    /// moves the cycle as this Mac's own thread's would; a step that couldn't run, or was stopped there, fails and waits on a person.
    func loopStepDispatchChanged(_ record: FleetDispatchRecord) {
        guard let step = record.loopStep, store.state.automations.contains(where: { $0.id == step.automationID }) else { return }
        let (id, cycle, agent) = (step.automationID, step.cycleID, step.agentID)
        let place = record.targetHostName ?? "another Mac"
        switch record.state {
        case .preparing, .running, .waitingWake:
            if let name = record.targetHostName, record.targetHostID != fleet?.dispatch.hostID {
                _ = try? applyLoopEvent(id, cycleID: cycle, .placed(agent, host: name))
            }
        case .delivering, .done:
            let report = record.loopReport ?? LoopStepReport()
            let number = (try? loopStore.cycle(id, cycleID: cycle))?.number
            for note in report.notes where !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loopStore.append(id, LoopJournalEntry(at: Date().timeIntervalSince1970, kind: .note, cycle: number,
                                                      text: AutomationRunText.bounded(note, bytes: 4 * 1024),
                                                      detail: "from \(LoopWords.title(step.step)) on \(place)"))
            }
            func apply() {
                do throws(LoopCycles.Refusal) {
                    switch step.step {
                    case .suggest: if let list = report.suggestions { try applyLoopEvent(id, cycleID: cycle, .suggested(list, by: agent)) }
                    case .solutions: if let list = report.options { try applyLoopEvent(id, cycleID: cycle, .solved(list, by: agent)) }
                    case .reflect: if let reflection = report.reflection { try applyLoopEvent(id, cycleID: cycle, .reflected(reflection, by: agent)) }
                    case .pick, .build, .run: break
                    }
                } catch {
                    _ = try? applyLoopEvent(id, cycleID: cycle, .stepFailed(agent, reason: "its report from \(place) was refused: \(error.message)"))
                }
                // A step that ended with no report fails, as this Mac's own would.
                _ = try? applyLoopEvent(id, cycleID: cycle, .settled(agent))
            }
            // Reflect's reading goes in first, as its loop_metric would have before loop_reflect.
            if let value = report.metric, step.step == .reflect, let automation = store.state.automations.first(where: { $0.id == id }) {
                let triggers = automationTriggers
                Task { [weak self] in
                    try? await triggers.recordReading(automation, value: value, before: .reflect)
                    self?.queue.async { apply() }
                }
            } else {
                apply()
            }
        case .failed:
            let refusal = FleetDispatch.refusal(record.failure ?? FleetDispatchCode.refused, record.failureDetail)
            _ = try? applyLoopEvent(id, cycleID: cycle, .stepFailed(agent, reason: "it couldn't run on \(place): \(refusal.message)"))
        case .cancelled:
            _ = try? applyLoopEvent(id, cycleID: cycle, .stepFailed(agent, reason: "its thread on \(place) stopped"))
        case .placing, .waitingRoom, .heldLimit, .heldRestart, .waitingTurn:
            break
        }
    }

    /// Server queue: a `loop_*` call from a step thread this Mac runs for another Mac's loop. Its report is checked here, as the loop's
    /// Mac checks its own, and kept for the result; nothing here reads or changes the loop.
    private func serveRemoteLoopStep(_ message: ExtensionMessage, agentID: AgentID, owner: String,
                                     dispatch: FleetDispatch) throws(LoopCycles.Refusal) -> String {
        func mine(_ wanted: LoopStep, _ step: FleetLoopStep) throws(LoopCycles.Refusal) {
            guard step.step == wanted else {
                throw LoopCycles.Refusal("not_your_step", "Only the loop's \(LoopWords.title(wanted)) thread can send this.")
            }
        }
        switch message {
        case .loopSuggest(_, _, let suggestions):
            try dispatch.recordLoopReport(agentID) { (step, report) throws(LoopCycles.Refusal) in
                try mine(.suggest, step)
                guard report.suggestions == nil else { throw LoopCycles.Refusal("step_over", "This step already reported, so nothing was recorded.") }
                try LoopCycles.check(suggestions: suggestions)
                report.suggestions = suggestions
            }
            return suggestions.isEmpty ? "Recorded: nothing to do this cycle. You can stop here."
                : "Recorded \(suggestions.count) suggestion\(suggestions.count == 1 ? "" : "s"); they go to the loop on \(owner) when you stop. You can stop here."
        case .loopOptions(_, _, let options):
            try dispatch.recordLoopReport(agentID) { (step, report) throws(LoopCycles.Refusal) in
                try mine(.solutions, step)
                guard report.options == nil else { throw LoopCycles.Refusal("step_over", "This step already reported, so nothing was recorded.") }
                try LoopCycles.check(options: options)
                report.options = options
            }
            return "Recorded \(options.count) options; they go to the loop on \(owner) when you stop. You can stop here."
        case .loopReflect(_, _, let reflection):
            try dispatch.recordLoopReport(agentID) { (step, report) throws(LoopCycles.Refusal) in
                try mine(.reflect, step)
                guard report.reflection == nil else { throw LoopCycles.Refusal("step_over", "This step already reported, so nothing was recorded.") }
                try LoopCycles.check(reflection: reflection)
                report.reflection = reflection
            }
            return "Recorded the lesson; it goes to the loop on \(owner) when you stop. You can stop here."
        case .loopMetric(_, _, let value):
            guard value.isFinite else { throw LoopCycles.Refusal("invalid_report", "The metric must be a number.") }
            try dispatch.recordLoopReport(agentID) { (step, report) throws(LoopCycles.Refusal) in
                guard step.step == .reflect else { throw LoopCycles.Refusal("not_your_step", "Only a loop's Reflect thread reports a metric.") }
                report.metric = value
            }
            return "Recorded the reading; it goes to the loop on \(owner) with your report."
        case .loopNote(_, _, let text):
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw LoopCycles.Refusal("invalid_note", "A note needs some text.") }
            try dispatch.recordLoopReport(agentID) { (_, report) throws(LoopCycles.Refusal) in report.notes.append(text) }
            return "Kept the note; it goes to the loop's journal on \(owner) with your report."
        case .loopRead:
            return "This step runs here for a loop on \(owner). Your first message holds the loop's goal, its cycle and its journal digest."
        default:
            throw LoopCycles.Refusal("loop_scope", "A loop's step thread can't do that.")
        }
    }

    // MARK: Watching step threads

    /// Server queue, beside `runLog.record` at each commit: step threads that settled, ask, work
    /// again or went, and what they spent.
    func observeLoops(from old: ShepherdState, to new: ShepherdState) {
        guard new.automations.contains(where: { $0.loop != nil }) else { return }
        // A step this Mac runs for another Mac's loop is that Mac's to follow (`FleetDispatchLoop.swift`).
        func steps(_ state: ShepherdState) -> [AgentID: Agent] {
            Dictionary(state.agents.filter { $0.automationOrigin?.loopStep != nil && $0.dispatchedFrom == nil }.map { ($0.id, $0) },
                       uniquingKeysWith: { a, _ in a })
        }
        let before = steps(old), after = steps(new)
        guard !before.isEmpty || !after.isEmpty else { return }
        for (id, agent) in after {
            guard let origin = agent.automationOrigin, let ref = origin.loopStep,
                  let previous = before[id], previous.status != agent.status else { continue }
            var events: [LoopCycles.Event] = []
            if let tokens = rpcThread(forAgent: id)?.stats?.totalTokens { events.append(.usage(id, tokens: tokens)) }
            var settled = false
            switch agent.status {
            case .working:
                loopRuntime.buildSettled[id] = nil
                loopRuntime.heldSettles.remove(id)
                events.append(.works(id))
            case .blocked: events.append(.asks(id))
            case .done: settled = true
            case .idle where previous.status == .blocked && rpcThread(forAgent: id)?.startup != nil:
                // Dismissing a bootstrap dialog isn't a completed turn.
                events.append(.works(id))
            case .idle where previous.status == .working || previous.status == .blocked: settled = true
            case .idle: break
            }
            if settled {
                if isWaitingOnHelpers(id) { loopRuntime.heldSettles.insert(id) } else { events.append(.settled(id)) }
            }
            applyStepEvents(events, agentID: id, automationID: origin.automationID, ref: ref)
        }
        for (id, agent) in before where after[id] == nil {
            guard let origin = agent.automationOrigin, let ref = origin.loopStep else { continue }
            loopRuntime.buildSettled[id] = nil
            loopRuntime.heldSettles.remove(id)
            _ = try? applyLoopEvent(origin.automationID, cycleID: ref.cycleID, .gone(id))
        }
        // A step that ended makes room for one waiting.
        for id in Set(loopRuntime.waitingSteps.map(\.automationID)) { startWaitingSteps(id) }
    }

    func applyStepEvents(_ events: [LoopCycles.Event], agentID: AgentID, automationID: AutomationID, ref: LoopStepRef) {
        for event in events {
            do {
                let cycle = try applyLoopEvent(automationID, cycleID: ref.cycleID, event)
                if case .settled = event, ref.step == .build, cycle.pullRequestURL == nil,
                   cycle.steps.last(where: { $0.agentID == agentID }).map({ $0.state == .running || $0.state == .needsYou }) == true {
                    loopRuntime.buildSettled[agentID] = Date().timeIntervalSince1970
                }
            } catch {
                // A cycle that is gone or over has nothing to follow.
            }
        }
    }

    /// Server queue: a step's helpers ended and nothing woke it, so the settle it held counts now.
    func settleHeldLoopStep(_ agentID: AgentID) {
        guard loopRuntime.heldSettles.contains(agentID),
              let agent = store.state.agents.first(where: { $0.id == agentID }),
              agent.status == .done || agent.status == .idle, rpcThread(forAgent: agentID)?.running != true,
              let origin = agent.automationOrigin, let ref = origin.loopStep else { return }
        loopRuntime.heldSettles.remove(agentID)
        applyStepEvents([.settled(agentID)], agentID: agentID, automationID: origin.automationID, ref: ref)
        startWaitingSteps(origin.automationID)
    }

    /// Server queue: the clock's pass over open cycles: what live steps spent, step time budgets,
    /// a Build that never showed a pull request, and the wait after a merge. `asleep` is how long the Mac slept
    /// since the last pass, which counts against neither a step's time nor a Build's wait for its pull request.
    func tickLoops(now: Date = Date(), asleep: Double = 0) {
        let time = now.timeIntervalSince1970
        // One dated ahead (`loopBuildLookupFailed`) stays there.
        if asleep > 0 { loopRuntime.buildSettled = loopRuntime.buildSettled.mapValues { max($0, min($0 + asleep, time)) } }
        for (agentID, settled) in loopRuntime.buildSettled where time - settled >= Self.buildPullRequestGrace {
            loopRuntime.buildSettled[agentID] = nil
            guard let ref = store.state.agents.first(where: { $0.id == agentID })?.automationOrigin,
                  let step = ref.loopStep else { continue }
            _ = try? applyLoopEvent(ref.automationID, cycleID: step.cycleID, .noPullRequest(agentID), now: now)
        }
        for automation in store.state.automations where automation.loop != nil {
            guard let cycles = try? loopStore.cycles(automation.id) else { continue }
            for cycle in cycles where !cycle.phase.isEnded {
                if asleep > 0 { _ = try? applyLoopEvent(automation.id, cycleID: cycle.id, .slept(asleep), now: now) }
                for step in cycle.steps where step.state == .running || step.state == .needsYou {
                    if let agentID = step.agentID, let tokens = rpcThread(forAgent: agentID)?.stats?.totalTokens {
                        _ = try? applyLoopEvent(automation.id, cycleID: cycle.id, .usage(agentID, tokens: tokens), now: now)
                    }
                }
                _ = try? applyLoopEvent(automation.id, cycleID: cycle.id, .tick, now: now)
            }
        }
        for id in Set(loopRuntime.waitingSteps.map(\.automationID)) { startWaitingSteps(id, now: now) }
    }

    /// Starts the loop clock once; it stops with the server.
    @MainActor
    func startLoopClock() {
        guard loopClock == nil else { return }
        loopClock = Task { [weak self] in
            while !Task.isCancelled {
                // The continuous clock runs through sleep and the suspending one doesn't.
                let (all, awake) = (ContinuousClock.now, SuspendingClock.now)
                try? await Task.sleep(for: Self.loopClockInterval)
                guard let self else { return }
                let slept: Double = ((ContinuousClock.now - all) - (SuspendingClock.now - awake)) / .seconds(1)
                await self.enqueueValue { self.tickLoops(asleep: slept >= 1 ? slept : 0) }
            }
        }
    }

    /// Server queue, once the workspace is up: steps that were live when the host stopped are
    /// interrupted (unattended work never resumes); a cycle waiting on a person keeps waiting.
    func recoverLoopCycles() {
        for automation in store.state.automations where automation.loop != nil {
            guard let cycles = try? loopStore.cycles(automation.id) else { continue }
            for cycle in cycles where cycle.steps.contains(where: { $0.state == .running || $0.state == .needsYou }) {
                _ = try? applyLoopEvent(automation.id, cycleID: cycle.id, .restarted)
            }
        }
    }

    /// A Build thread's pull request as `PullRequestLinks` last saw it (main actor).
    @MainActor
    func loopPullRequestSeen(_ agentID: AgentID, _ link: ThreadPullRequest?) {
        guard let link, let origin = state.agents.first(where: { $0.id == agentID })?.automationOrigin,
              let ref = origin.loopStep, ref.step == .build else { return }
        let state = LoopCycle.PRState(link.state)
        let url = "https://github.com/\(link.ref.repo)/pull/\(link.ref.number)"
        queue.async { [self] in
            loopRuntime.buildSettled[agentID] = nil
            _ = try? applyLoopEvent(origin.automationID, cycleID: ref.cycleID, .pullRequest(url: url, state: state))
        }
    }

    /// GitHub couldn't be asked about a thread's pull request. True for a Build thread whose cycle still waits on
    /// one, which is then asked about again: not knowing is not "it opened no pull request".
    func loopBuildLookupFailed(_ agentID: AgentID) async -> Bool {
        await enqueueValue {
            guard let origin = self.store.state.agents.first(where: { $0.id == agentID })?.automationOrigin,
                  let ref = origin.loopStep, ref.step == .build,
                  let cycle = (try? self.loopStore.cycles(origin.automationID))?.first(where: { $0.id == ref.cycleID }),
                  cycle.prState == .open || (cycle.phase == .building && cycle.pullRequestURL == nil) else { return false }
            if self.loopRuntime.buildSettled[agentID] != nil {
                // Dated a grace ahead: restarted from now, it would run out before the next poll answers.
                self.loopRuntime.buildSettled[agentID] = Date().timeIntervalSince1970 + Self.buildPullRequestGrace
            }
            return true
        }
    }

    /// Cycles whose pull request is open and whose Build thread is gone: no thread's link will report them.
    func orphanedLoopPullRequests() async -> [OrphanedLoopPullRequest] {
        await enqueueValue {
            let agents = Set(self.store.state.agents.map(\.id))
            return self.store.state.automations.filter { $0.loop != nil }.flatMap { automation in
                ((try? self.loopStore.cycles(automation.id)) ?? []).compactMap { cycle -> OrphanedLoopPullRequest? in
                    guard cycle.prState == .open, let url = cycle.pullRequestURL else { return nil }
                    if let builder = cycle.steps.last(where: { $0.step == .build })?.agentID, agents.contains(builder) { return nil }
                    return OrphanedLoopPullRequest(automationID: automation.id, cycleID: cycle.id, url: url,
                                                   cwd: (automation.cwd as NSString).expandingTildeInPath)
                }
            }
        }
    }

    /// What GitHub says of an orphaned cycle's pull request.
    func orphanedLoopPullRequestSeen(_ orphan: OrphanedLoopPullRequest, _ link: ThreadPullRequest) async {
        let state = LoopCycle.PRState(link.state)
        await enqueueValue {
            _ = try? self.applyLoopEvent(orphan.automationID, cycleID: orphan.cycleID, .pullRequest(url: orphan.url, state: state))
        }
    }

    /// A metric reading (`AutomationTriggers.Host.loopReading`): a merged cycle waiting for one reflects.
    func loopReading(_ automationID: AutomationID, _ reading: LoopReading) async {
        await enqueueValue {
            guard let cycles = try? self.loopStore.cycles(automationID) else { return }
            for cycle in cycles where cycle.phase == .reflecting {
                _ = try? self.applyLoopEvent(automationID, cycleID: cycle.id, .reading(reading))
            }
        }
    }

    // MARK: Holding triggers

    /// Why a Goal loop's events must wait: a cycle is still before Pick, or today's cycles are
    /// spent. Nil for a Run loop, and when a cycle may start.
    @MainActor
    func loopHoldReason(_ automation: Automation) async -> String? {
        guard let spec = automation.loop else { return nil }
        return await enqueueValue {
            guard let cycles = try? self.loopStore.cycles(automation.id) else {
                return self.loopStore.problem(automation.id) ?? "The loop's cycles can't be read."
            }
            if let open = cycles.last(where: LoopCycles.isBeforePick) { return "Cycle \(open.number) is still before Pick; new events wait for it." }
            let cap = spec.budget.cyclesPerDay
            let today = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
            if cap > 0, cycles.filter({ $0.startedAt >= today }).count >= cap {
                return "It ran its \(cap) cycle\(cap == 1 ? "" : "s") today; events wait until tomorrow."
            }
            return nil
        }
    }

    // MARK: Cycle controls (clients and `loop_pick`)

    /// Server queue: a person's control on a cycle, fenced by the revision they saw.
    func loopControl(_ automationID: AutomationID, cycleID: UUID, revision: UInt64, _ event: LoopCycles.Event,
                     scope: AutomationDeliveryScope? = nil) throws(LoopCycles.Refusal) {
        try applyLoopEvent(automationID, cycleID: cycleID, event, revision: revision, scope: scope)
    }

    /// Server queue: Stop cycle on every cycle still open, before a loop goes: nothing would end or limit its step threads after.
    /// A damaged cycles file is skipped, so the loop can still be deleted. Invalidates in the same turn:
    /// a cycle created after this turn refuses (stale fence); one created before was just stopped above.
    func stopLoopCycles(_ automationID: AutomationID) {
        if let cycles = try? loopStore.cycles(automationID) {
            for cycle in cycles where !cycle.phase.isEnded {
                _ = try? applyLoopEvent(automationID, cycleID: cycle.id, .stop)
            }
        }
        automationStopGeneration[automationID, default: 0] &+= 1
    }

    // MARK: Agent tools

    /// Server queue: a `loop_*` request from a thread, answered on `client`.
    func serveLoopTool(_ message: ExtensionMessage, from client: ExtensionConnection) {
        guard let id = message.replyID, let agentID = message.speaksFor else { return }
        func fail(_ code: String, _ text: String) { reply(.error(id: id, code: code, message: text), to: client) }
        func answer(_ text: String) { reply(.loopResult(id: id, text: text), to: client) }
        let sender = store.state.agents.first { $0.id == agentID }
        let step = sender?.automationOrigin?.loopStep
        let automationThread = sender.map { Self.unattendedAgentIDs(in: store.state).contains($0.id) } ?? false
        // A step this Mac runs for another Mac's loop reports to that Mac.
        if sender?.dispatchedFrom != nil, step != nil, let dispatch = fleet?.dispatch, let record = dispatch.inboundLoopStep(of: agentID) {
            do throws(LoopCycles.Refusal) {
                return answer(try serveRemoteLoopStep(message, agentID: agentID, owner: record.parentHostName, dispatch: dispatch))
            } catch {
                return fail(error.code, error.message)
            }
        }
        do throws(LoopCycles.Refusal) {
            switch message {
            case .loopList:
                return answer(loopList())
            case .loopRead(_, _, let automationID):
                return answer(try loopContext(automationID))
            case .loopSignal(_, _, let automationID, let name, let text):
                // A Run loop's thread (a watcher that saw something) may wake a goal loop; a goal loop's own steps may not.
                guard !automationThread || runLoopThread(sender) else {
                    throw LoopCycles.Refusal("loop_scope", "A goal loop's step thread can't signal loops.")
                }
                guard let automation = store.state.automations.first(where: { $0.id == automationID && $0.loop != nil }),
                      let spec = automation.loop else {
                    throw LoopCycles.Refusal("not_a_loop", "Only a goal loop has an inbox.")
                }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LoopCycles.Refusal("invalid_signal", "A signal needs some text.") }
                do { try loopStore.addSignal(automationID, name: name ?? "signal", text: text) } catch {
                    throw LoopCycles.Refusal("failed", "\(error)")
                }
                guard spec.onSignal else { return answer("Saved the signal; the loop's next Suggest reads it.") }
                // The signal trigger: a cycle starts when the loop's limits allow; until then the signal waits in the inbox.
                let triggers = automationTriggers
                let title = "Signal: \((name ?? text).split(whereSeparator: \.isNewline).first.map { String($0.prefix(80)) } ?? "signal")"
                return answerOffQueue(id: id, client: client) { _ in
                    let queued = (try? await triggers.signal(automation, title: title)) ?? false
                    if queued { Task { await triggers.tick() } }
                    return .loopResult(id: id, text: queued ? "Saved the signal; it starts the loop's next cycle when its limits allow."
                        : "Saved the signal; the loop is off or paused, so its next Suggest reads it.")
                }
            case .createLoop(_, _, let name, let prompt, let cwd, let enabled, let settings):
                guard !automationThread else { throw LoopCycles.Refusal("loop_scope", "An automation's thread can't create loops.") }
                let name = name.trimmingCharacters(in: .whitespacesAndNewlines), prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !prompt.isEmpty, !cwd.isEmpty else { throw LoopCycles.Refusal("invalid", "name, prompt and cwd are required") }
                var automation = Automation(name: name, prompt: prompt, cwd: cwd, enabled: enabled)
                if let settings {
                    do { try settings.apply(to: &automation) } catch { throw LoopCycles.Refusal("invalid_automation", error.message) }
                }
                let created: AutomationID = automation.id
                let shape = automation.loop == nil ? "run" : "goal"
                return routeLoopRequest(.create(automation: automation, start: false), requestID: id, client: client,
                                        done: "created \(shape) loop \(created.rawValue): \(name)")
            case .updateLoop(_, _, let automationID, let name, let prompt, let cwd, let enabled, let settings, let paused):
                guard !automationThread else { throw LoopCycles.Refusal("loop_scope", "An automation's thread can't change loops.") }
                if paused != nil, store.state.automations.first(where: { $0.id == automationID })?.isTriggered != true {
                    throw LoopCycles.Refusal("invalid", "Only a loop with triggers can be paused or resumed.")
                }
                let triggers = automationTriggers
                return routeLoopRequest(.update(automationID: automationID, name: name, prompt: prompt, cwd: cwd, enabled: enabled, settings: settings),
                                        requestID: id, client: client, done: "updated loop \(automationID.rawValue)") {
                    guard let paused else { return }
                    if paused { try await self.pauseAutomationTriggers(automationID) }
                    else { try await triggers.resume(automationID) }
                }
            case .loopPick(_, _, let automationID, let cycleID, let revision, let optionID, let text):
                guard !automationThread else { throw LoopCycles.Refusal("loop_scope", "An automation's thread can't pick for a loop.") }
                try loopControl(automationID, cycleID: cycleID, revision: revision, .pick(optionID: optionID, text: text, by: .person))
                return answer("Picked; the cycle's Build thread starts now.")
            case .loopSuggest(_, _, let suggestions):
                guard let origin = sender?.automationOrigin, let step else { throw notAStep }
                let cycle = try applyLoopEvent(origin.automationID, cycleID: step.cycleID, .suggested(suggestions, by: agentID))
                return answer(cycle.suggestions.isEmpty ? "Recorded: nothing to do this cycle. You can stop here."
                    : "Recorded \(cycle.suggestions.count) suggestion\(cycle.suggestions.count == 1 ? "" : "s"); Solutions starts from the top one. You can stop here.")
            case .loopOptions(_, _, let options):
                guard let origin = sender?.automationOrigin, let step else { throw notAStep }
                let cycle = try applyLoopEvent(origin.automationID, cycleID: step.cycleID, .solved(options, by: agentID))
                return answer(cycle.phase == .building ? "Recorded; the loop builds the recommended option. You can stop here."
                    : "Recorded \(options.count) options; they wait for a pick. You can stop here.")
            case .loopReflect(_, _, let reflection):
                guard let origin = sender?.automationOrigin, let step else { throw notAStep }
                let cycle = try applyLoopEvent(origin.automationID, cycleID: step.cycleID, .reflected(reflection, by: agentID))
                return answer("Recorded the lesson (\(cycle.reflection?.outcome.rawValue ?? "")); the cycle is done. You can stop here.")
            case .loopMetric(_, _, let value):
                guard let origin = sender?.automationOrigin, let step, step.step == .reflect else {
                    throw LoopCycles.Refusal("not_your_step", "Only a loop's Reflect thread reports a metric.")
                }
                guard value.isFinite else { throw LoopCycles.Refusal("invalid_report", "The metric must be a number.") }
                guard let automation = store.state.automations.first(where: { $0.id == origin.automationID }), automation.loop?.metric != nil else {
                    throw LoopCycles.Refusal("no_metric", "This loop has no metric to report.")
                }
                let live = (try? loopStore.cycle(origin.automationID, cycleID: step.cycleID))?.steps
                    .last { $0.agentID == agentID }.map { $0.state == .running || $0.state == .needsYou } ?? false
                guard live else { throw LoopCycles.Refusal("step_over", "This Reflect step is over, so nothing was recorded.") }
                // Recorded like a reading the host took: it can meet or miss the goal.
                let triggers = automationTriggers
                return answerOffQueue(id: id, client: client) { _ in
                    do { try await triggers.recordReading(automation, value: value, before: .reflect) } catch {
                        return .error(id: id, code: "failed", message: "\(error)")
                    }
                    return .loopResult(id: id, text: "Recorded the reading.")
                }
            case .loopNote(_, _, let text):
                guard let origin = sender?.automationOrigin, let step else { throw notAStep }
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw LoopCycles.Refusal("invalid_note", "A note needs some text.") }
                let number = (try? loopStore.cycle(origin.automationID, cycleID: step.cycleID))?.number
                loopStore.append(origin.automationID, LoopJournalEntry(at: Date().timeIntervalSince1970, kind: .note, cycle: number,
                                                                       text: AutomationRunText.bounded(text, bytes: 4 * 1024),
                                                                       detail: "from \(LoopWords.title(step.step))"))
                return answer("Added the note to the loop's journal.")
            default:
                return
            }
        } catch {
            fail(error.code, error.message)
        }
    }

    /// A Run loop's thread: one a run started, or a watcher's, never a goal loop's step.
    private func runLoopThread(_ agent: Agent?) -> Bool {
        guard let agent, agent.automationOrigin?.loopStep == nil else { return false }
        let owner = agent.automationOrigin?.automationID ?? store.state.automations.first { $0.agentID == agent.id }?.id
        return store.state.automations.first { $0.id == owner }.map { $0.loop == nil } ?? false
    }

    private var notAStep: LoopCycles.Refusal { LoopCycles.Refusal("not_a_step", "Only a loop's step thread can report to its cycle.") }

    /// A `loop_create` or `loop_update` goes the way `automation_*` does (`handleAutomationRequest`),
    /// with the tool's own answer; `then` runs after a successful change.
    private func routeLoopRequest(_ request: AutomationRequest, requestID: Int, client: ExtensionConnection, done: String,
                                  then: (@Sendable () async throws -> Void)? = nil) {
        guard onAutomationRequest != nil else {
            reply(.error(id: requestID, code: "unsupported", message: "loops unavailable"), to: client)
            return
        }
        answerOffQueue(id: requestID, client: client) { server in
            let outcome = await server.handleAutomationRequest(request)
            guard outcome == .ok else { return outcome.withID(requestID) }
            do { try await then?() } catch { return .error(id: requestID, code: "failed", message: "\(error)") }
            return .loopResult(id: requestID, text: done)
        }
    }

    // MARK: Context

    /// Server queue: every loop, one line each (`loop_list`).
    func loopList() -> String {
        LoopContext.list(store.state.automations) { (try? loopStore.cycles($0))?.last }
    }

    /// Server queue: what `loop_read` returns (`LoopContext.text`).
    func loopContext(_ automationID: AutomationID) throws(LoopCycles.Refusal) -> String {
        guard let automation = store.state.automations.first(where: { $0.id == automationID }) else {
            throw LoopCycles.Refusal("no_such_automation", "There is no loop \(automationID.rawValue).")
        }
        guard automation.loop != nil else { return LoopContext.text(automation, cycles: [], readings: [], journal: [], now: Date()) }
        let cycles: [LoopCycle]
        do { cycles = try loopStore.cycles(automationID) } catch {
            throw LoopCycles.Refusal(RemoteAutomationRequest.loopDamagedCode, error.description)
        }
        return LoopContext.text(automation, cycles: cycles, readings: loopStore.readings(automationID),
                                journal: loopStore.journal(automationID, limit: LoopContext.journalLimit).entries.reversed(), now: Date())
    }
}
