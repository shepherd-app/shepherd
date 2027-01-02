import Foundation
import ShepherdCore
import ShepherdRemote
import ShepherdProtocol

/// A Stop closes the gate immediately, before its state save can yield. Resume opens a new generation, so a
/// delivery queued before Stop cannot become valid again when `stopped` returns to false.
final class OrchestratorDeliveryFence: @unchecked Sendable {
    struct Permit: Sendable {
        fileprivate let leadID: AgentID
        fileprivate let generation: UInt64
    }

    struct SwitchPermit: Sendable {
        fileprivate let leadID: AgentID
        fileprivate let workID: Int
        fileprivate let model: String
        fileprivate let generation: UInt64
    }

    private struct Gate {
        var generation: UInt64 = 0
        var switchGeneration: UInt64 = 0
        var switchChangesPending = 0
        var stopped = false
    }

    private let lock = NSLock()
    private var gates: [AgentID: Gate] = [:]

    func permit(for leadID: AgentID) -> Permit? {
        lock.lock(); defer { lock.unlock() }
        let gate = gates[leadID] ?? Gate()
        guard !gate.stopped else { return nil }
        return Permit(leadID: leadID, generation: gate.generation)
    }

    func allows(_ permit: Permit) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let gate = gates[permit.leadID] else { return permit.generation == 0 }
        return !gate.stopped && gate.generation == permit.generation
    }

    func authorization(for permit: Permit) -> @Sendable () -> Bool {
        { [self] in allows(permit) }
    }

    func beginLeadChange(_ leadID: AgentID) {
        lock.lock(); defer { lock.unlock() }
        var gate = gates[leadID] ?? Gate()
        gate.switchGeneration &+= 1
        gate.switchChangesPending += 1
        gates[leadID] = gate
    }

    func endLeadChange(_ leadID: AgentID) {
        lock.lock(); defer { lock.unlock() }
        var gate = gates[leadID] ?? Gate()
        gate.switchChangesPending = max(0, gate.switchChangesPending - 1)
        gates[leadID] = gate
    }

    func switchPermit(for leadID: AgentID, workID: Int, model: String, approved: [String]) -> SwitchPermit? {
        lock.lock(); defer { lock.unlock() }
        let gate = gates[leadID] ?? Gate()
        guard !gate.stopped, gate.switchChangesPending == 0, approved.contains(model) else { return nil }
        return SwitchPermit(leadID: leadID, workID: workID, model: model, generation: gate.switchGeneration)
    }

    func allows(_ permit: SwitchPermit) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let gate = gates[permit.leadID] else { return permit.generation == 0 }
        return !gate.stopped && gate.switchChangesPending == 0 && gate.switchGeneration == permit.generation
    }

    func authorization(for permit: SwitchPermit) -> @Sendable () -> Bool {
        { [self] in allows(permit) }
    }

    func stop(_ leadID: AgentID) {
        lock.lock(); defer { lock.unlock() }
        var gate = gates[leadID] ?? Gate()
        gate.generation &+= 1
        gate.switchGeneration &+= 1
        gate.stopped = true
        gates[leadID] = gate
    }

    func resume(_ leadID: AgentID) {
        lock.lock(); defer { lock.unlock() }
        var gate = gates[leadID] ?? Gate()
        gate.generation &+= 1
        gate.switchGeneration &+= 1
        gate.stopped = false
        gates[leadID] = gate
    }
}

enum OrchestratorFallbackCheckpoint: Equatable, Sendable {
    case discovered
    case beforeSwitch(String)
    case switched(String)
    case candidateFailed(String)
    case waitingForLeadSave(String)
    case beforeDelivery(String)
}

private enum CreatedLaunchAdmission: Sendable {
    case admitted(OrchestratorWork)
    case progressed(OrchestratorWork)
    case revoked
}

private enum MissingStartupReceiptResolution: Sendable {
    case stopOwned
    case noWorker
    case progressed
    case revoked
}

/// Runs every Orchestrator's work (`Agent.orchestrator`): starts a thread per piece of work, each on its own branch in its own
/// worktree, tells the lead when one finishes or needs something, moves work off a limited provider, and closes threads GitHub says
/// are merged. The lead and its workers are ordinary threads, so everything else about them (tools, Stop, limits, recovery after a
/// restart) is what any thread has. Main actor, like the thread hosting it uses; the record lives in state.json.
@MainActor
final class OrchestratorDesk {
    /// Work without a sign of life for this long is mentioned to the lead, once.
    static let quietAfter: TimeInterval = 20 * 60
    /// A worker actively running a tool (e.g. a quiet build, test suite, or PR check wait) is not
    /// flagged at `quietAfter`; it only surfaces as stalled if completely silent past this bound.
    static let toolQuietAfter: TimeInterval = 60 * 60
    /// A follow-up or continuation with no turn after this long is uncertain: the lead hears once.
    static let pendingAfter: TimeInterval = 10 * 60
    static let tickInterval: Duration = .seconds(60)
    /// How long threads get after this host starts to go on by themselves, as ones an update parked do.
    static let restartGrace: TimeInterval = 45

    static let saveAttempts = 10

    /// Internal-only scheduling telemetry (in-memory, never persisted or shown in UI).
    struct SchedulingMetrics: Equatable, Sendable {
        var startedCount = 0
        var totalQueuedToStartSeconds: TimeInterval = 0
        var maxQueuedToStartSeconds: TimeInterval = 0
        var unblockedStartCount = 0
        var totalUnblockToStartSeconds: TimeInterval = 0
        var maxUnblockToStartSeconds: TimeInterval = 0
        var workerIdleCount = 0
        var totalWorkerIdleSeconds: TimeInterval = 0
        var maxWorkerIdleSeconds: TimeInterval = 0
        var stallsSurfaced = 0
        var activeToolWaitsSuppressed = 0
    }

    /// Adaptive retry delay when waiting for a newly started thread's extension or history to settle.
    /// Starts fast (25 ms) so ready threads connect immediately, then backs off to the 500 ms cap.
    nonisolated static func deliveryRetryDelay(attempt: Int) -> Duration {
        let clamped = max(0, min(attempt, 5))
        let ms = min(500, 25 << clamped)
        return .milliseconds(ms)
    }

    /// Distinguishes quiet build/check waits from real worker stalls.
    /// - Active tool/build/check waits (`hasRunningTools` or `hasActiveWait` on a live running session) are NOT
    ///   flagged at `quietAfter` (20 min); they only surface if completely silent past `toolQuietAfter` (60 min).
    /// - A live running session with NO running tools and NO active wait that is silent past `quietAfter` is a real
    ///   stall for both ordinary workers and reviewers.
    /// - A missing/dead/non-running session while work is `.working` and silent past `quietAfter` is a real stall.
    nonisolated static func assessWorkerStall(
        agentStatus: AgentStatus,
        isReview: Bool,
        wallElapsed: TimeInterval,
        activity: OrchestratorWorkerActivity?,
        quietAfter: TimeInterval = OrchestratorDesk.quietAfter,
        toolQuietAfter: TimeInterval = OrchestratorDesk.toolQuietAfter
    ) -> OrchestratorStallDecision {
        if let activity {
            let quiet = min(wallElapsed, activity.awakeSilence)
            if activity.isActiveBuildOrCheckWait {
                if quiet > toolQuietAfter {
                    return .stalled(minutes: Int(quiet / 60))
                }
                if quiet > quietAfter {
                    return .quietBuildOrCheckWait(minutes: Int(quiet / 60))
                }
                return .active
            }
            if !activity.sessionAlive || !activity.running {
                return quiet > quietAfter ? .stalled(minutes: Int(quiet / 60)) : .active
            }
            return quiet > quietAfter ? .stalled(minutes: Int(quiet / 60)) : .active
        }
        if (agentStatus != .working || isReview), wallElapsed > quietAfter {
            return .stalled(minutes: Int(wallElapsed / 60))
        }
        return .active
    }

    private(set) var schedulingMetrics = SchedulingMetrics()

    /// Held while work is on its way; the server lets go of this as it stops.
    let server: SessionServer
    private let hosting: ThreadHosting
    var deliveryFence: OrchestratorDeliveryFence { server.orchestratorDeliveryFence }
    var fallbackCheckpoint: (@MainActor @Sendable (OrchestratorFallbackCheckpoint) async -> Void)?
    var leadSaveCheckpoint: (@MainActor @Sendable (AgentID) async -> Void)?
    /// Test hook between a worker's opening receipt and the durable lead confirmation.
    var beforeOpeningCommit: (@MainActor (AgentID) async -> Void)?
    /// Test hook after Stop closes delivery authority and before its state commit.
    var beforeStopCommit: (@MainActor () async -> Void)?
    /// Threads whose turn was seen running in this host's run: only the end of one of those is news.
    private var working: Set<AgentID> = []
    /// The newest completion accepted per worker. A newer turn can finish while an older completion is suspended.
    private var latestCompletion: [AgentID: OrchestratorTurnCompletionKey] = [:]
    var lastSeen: [AgentID: Date] = [:]
    private let startedAt = Date()
    /// Told to go on after this host's start. Once each.
    private var continued: Set<AgentID> = []
    private var interrupted: [AgentID: InterruptedWork] = [:]
    private var continuing: Set<AgentID> = []
    /// Threads whose pull request was refreshed while reconciling unverified work. Once per host run each.
    private var refreshedPRs: Set<AgentID> = []
    /// Only for the first pump of a newly accepted batch. Never a property of persisted work.
    private struct Approval: Equatable, Sendable {
        let cwd: String
        let base: String?
        let reviewTitle: String?
        let reviewBranch: String?
        let reviewPullURL: String?

        init(_ item: OrchestratorWork, in lead: OrchestratorLead, cwd: String) {
            self.cwd = cwd
            base = lead.base(of: item)
            let target = item.reviews.flatMap { lead[$0] }
            reviewTitle = target?.title
            reviewBranch = target?.branch
            reviewPullURL = target?.pullRequest?.url
        }
    }
    private var approvals: [AgentID: [OrchestratorWork: Approval]] = [:]
    private var pumping: Set<AgentID> = []
    private var pumpGeneration: [AgentID: UUID] = [:]
    private var pumpAgain: Set<AgentID> = []
    /// Active `start(...)` slots per lead, keyed by work ID -> launch token.
    /// Token-keyed so a stale start winding down after Stop+Resume never clears a newer slot.
    private var startingWork: [AgentID: [Int: UUID]] = [:]
    /// Work IDs deferred within the current pump pass (e.g. Fleet capacity wait or transient save failure)
    /// so slot refill never spin-loops; cleared on the next external `pump` trigger.
    private var deferredWork: [AgentID: Set<Int>] = [:]
    /// Internal timestamps for queued→start and worker idle metrics (in-memory only).
    private var unblockedAt: [AgentID: [Int: Date]] = [:]
    private var workerBecameIdleAt: [AgentID: Date] = [:]
    private var closing: Set<AgentID> = []
    private var telling: Set<AgentID> = []
    var completionProcessed: (@MainActor (AgentID) -> Void)?
    /// Test seam for a harness that replies before delivery has returned to the desk.
    var reviewDelivered: (@MainActor (AgentID) async throws -> Void)?
    private var ticker: Task<Void, Never>?
    private var continuationTimer: Task<Void, Never>?
    private var workerReads: [UUID: Task<Void, Never>] = [:]
    /// The last change asked for, settled or not.
    private var saving: Task<Void, Never>?
    /// The last word from GitHub, until it is recorded and its thread closed.
    private var noting: Task<Void, Never>?

    init(server: SessionServer, hosting: ThreadHosting, tookOver: Bool = false) {
        self.server = server
        self.hosting = hosting
        for agent in server.state.agents where agent.orchestrator?.stopped == true {
            deliveryFence.stop(agent.id)
        }
        let status = server.onAgentStatus
        server.onAgentStatus = { [weak self] id, now, failure in
            status?(id, now, failure)
            MainActor.assumeIsolated { self?.statusChanged(id, now, failure) }
        }
        let state = server.state
        for agent in state.agents {
            for item in agent.orchestrator?.work ?? [] where item.state == .working {
                if let attempt = InterruptedWork(leadID: agent.id, item: item, state: state) {
                    interrupted[attempt.worker] = attempt
                }
            }
        }
        let completed = server.onOrchestratorTurnCompleted
        server.onOrchestratorTurnCompleted = { [weak self] id, completion in
            completed?(id, completion)
            MainActor.assumeIsolated { self?.turnCompleted(id, completion) }
        }
        let exited = server.onSessionExited
        server.onSessionExited = { [weak self] session, result in
            exited?(session, result)
            guard result.keepsAgent, result.startProblem != nil else { return }
            MainActor.assumeIsolated { self?.workerExited(session) }
        }
        if tookOver { takeOver() }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: Self.tickInterval)
            }
        }
        if !interrupted.isEmpty {
            continuationTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.restartGrace))
                guard !Task.isCancelled else { return }
                await self?.continueInterrupted()
            }
        }
    }

    deinit {
        ticker?.cancel()
        continuationTimer?.cancel()
    }

    /// Threads the build before this one was watching. One still in its turn is watched from here; one whose turn ended while the
    /// builds changed over, or while the last one was asking GitHub about it, is heard now: nothing else would ever report it.
    private func takeOver() {
        for agent in leads {
            for item in agent.orchestrator?.work ?? [] {
                guard let thread = item.threadID,
                      let worker = server.state.agents.first(where: { $0.id == thread }) else { continue }
                if item.brief != nil {
                    guard item.state == .working || item.isPending || item.state == .needsYou else { continue }
                    switch worker.status {
                    case .working, .blocked: working.insert(thread)
                    case .done, .idle:
                        Task { await recoverSettled(thread, item: item, worker: worker, lead: agent.id) }
                    }
                } else if item.state == .working {
                    let workUpdatedAt = item.updatedAt.timeIntervalSince1970 * 1000
                    let completionIsStale = worker.lastFailure == nil
                        && worker.completedAt.map { $0 <= workUpdatedAt } == true
                    switch worker.status {
                    case .working, .blocked:
                        cancelContinuation(thread)
                        working.insert(thread)
                        continued.insert(thread)
                    case .done:
                        if completionIsStale {
                            if interrupted[thread] == nil && item.continuation == nil {
                                cancelContinuation(thread)
                                Task { await markContinuationPending(item, thread: thread, lead: agent.id) }
                            }
                        } else {
                            cancelContinuation(thread)
                            Task { await recoverSettled(thread, item: item, worker: worker, lead: agent.id) }
                        }
                    case .idle:
                        if worker.lastFailure != nil || worker.completedAt.map({ $0 > workUpdatedAt }) == true {
                            Task { await recoverSettled(thread, item: item, worker: worker, lead: agent.id) }
                        } else if interrupted[thread] == nil && item.continuation == nil {
                            Task { await markContinuationPending(item, thread: thread, lead: agent.id) }
                        }
                    }
                }
            }
        }
    }

    private var leads: [Agent] { server.state.agents.filter { $0.orchestrator != nil } }

    private func markContinuationPending(_ item: OrchestratorWork, thread: AgentID, lead id: AgentID) async {
        do {
            try await change(id) { lead, now in
                guard !lead.stopped, lead[item.id] == item else { return }
                lead.pending(thread, "Waiting for the continuation", at: now)
            }
        } catch {
            ShepherdLog.warning("orchestrator \(id): interrupted continuation could not be saved: \(error)")
        }
    }

    func lead(_ id: AgentID) -> OrchestratorLead? { server.state.agents.first { $0.id == id }?.orchestrator }
    private func leadID(of thread: AgentID) -> AgentID? { leads.first { $0.orchestrator?.work(of: thread) != nil }?.id }

    /// Changes one lead's record and saves it before anything acts on it. One at a time and in the order asked, so what a later change
    /// says is never undone by an earlier one that was slower to save.
    @discardableResult
    func change<T: Sendable>(_ id: AgentID, checking projects: [Space] = [], _ body: @escaping @Sendable (inout OrchestratorLead, Date) throws -> T) async throws -> T {
        try await change(id, dispatchCall: nil, checking: projects) { lead, now, _ in try body(&lead, now) }
    }

    private func change<T: Sendable>(_ id: AgentID, dispatchCall: String?, checking projects: [Space] = [], _ body: @escaping @Sendable (inout OrchestratorLead, Date, Range<Int>?) throws -> T) async throws -> T {
        deliveryFence.beginLeadChange(id)
        defer { deliveryFence.endLeadChange(id) }
        let before = saving, now = Date()
        let checkpoint = leadSaveCheckpoint
        let save = Task { @MainActor [server] in
            await before?.value
            await checkpoint?(id)
            let lookup: DispatchHistory.LeadLookup?
            if let dispatchCall, let lead = server.state.agents.first(where: { $0.id == id })?.orchestrator,
               lead.dispatchWitness != nil || (lead.dispatchReceipts?.count ?? 0) >= DispatchHistory.LeadLookup.inlineLimit {
                let directory = server.supportDirectory
                lookup = try await Task.detached {
                    try DispatchHistory.LeadLookup(lead, owner: id, call: dispatchCall, directory: directory)
                }.value
            } else {
                lookup = nil
            }
            return try await Self.save(id, on: server, checking: projects) { lead in
                if dispatchCall != nil, lookup == nil, lead.dispatchWitness != nil {
                    throw OrchestratorRefusal("Dispatch history changed. Retry this call.")
                }
                let prior = try lookup?.apply(to: &lead)
                return try body(&lead, now, prior)
            }
        }
        saving = Task { _ = await save.result }
        return try await save.value
    }

    /// A state-aware change lets first-turn and restart recovery compare the worker evidence in the same commit as the lead row.
    @discardableResult
    private func changeState<T: Sendable>(_ id: AgentID,
                                          _ body: @escaping @Sendable (inout OrchestratorLead, inout ShepherdState, Date) throws -> T) async throws -> T {
        deliveryFence.beginLeadChange(id)
        defer { deliveryFence.endLeadChange(id) }
        let before = saving, now = Date()
        let checkpoint = leadSaveCheckpoint
        let save = Task { @MainActor [server] in
            await before?.value
            await checkpoint?(id)
            return try await Self.saveState(id, on: server) { lead, state in try body(&lead, &state, now) }
        }
        saving = Task { _ = await save.result }
        return try await save.value
    }

    /// A save that lost to other writes is made again: what a thread did happens once, so dropping it would leave its work standing
    /// still. `body` runs more than once for one save and must decide the same each time, so it is given the time.
    private static func save<T: Sendable>(_ id: AgentID, on server: SessionServer, checking projects: [Space] = [], _ body: @escaping @Sendable (inout OrchestratorLead) throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await server.commitStateOffQueue { state in
                    guard let index = state.agents.firstIndex(where: { $0.id == id }), var lead = state.agents[index].orchestrator else {
                        throw OrchestratorRefusal("This thread is not an Orchestrator.")
                    }
                    guard projects.allSatisfy({ state.spaces.contains($0) }) else {
                        throw OrchestratorRefusal("The project changed during validation.")
                    }
                    let answer = try body(&lead)
                    state.agents[index].orchestrator = lead
                    return answer
                }
            } catch SessionServerError.persistFailed(let reason) {
                guard attempt < saveAttempts else { throw SessionServerError.persistFailed(reason) }
                try await Task.sleep(for: .milliseconds(100 * attempt))
                attempt += 1
            }
        }
    }

    private static func saveState<T: Sendable>(_ id: AgentID, on server: SessionServer,
                                                _ body: @escaping @Sendable (inout OrchestratorLead, inout ShepherdState) throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await server.commitStateOffQueue { state in
                    guard let index = state.agents.firstIndex(where: { $0.id == id }), var lead = state.agents[index].orchestrator else {
                        throw OrchestratorRefusal("This thread is not an Orchestrator.")
                    }
                    let answer = try body(&lead, &state)
                    state.agents[index].orchestrator = lead
                    return answer
                }
            } catch SessionServerError.persistFailed(let reason) {
                guard attempt < saveAttempts else { throw SessionServerError.persistFailed(reason) }
                try await Task.sleep(for: .milliseconds(100 * attempt))
                attempt += 1
            }
        }
    }

    /// `change` for something that happened rather than something asked for: a lead deleted meanwhile is no failure.
    private func note(_ id: AgentID, _ body: @escaping @Sendable (inout OrchestratorLead, Date) -> Void) async {
        do { try await change(id) { body(&$0, $1) } } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
    }

    /// Testable serialization point for state changes that must follow earlier desk writes.
    func enqueueSave(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let before = saving
        let save = Task { @MainActor in
            await before?.value
            try await operation()
        }
        saving = Task { _ = await save.result }
        return save
    }

    // MARK: The lead's tools

    func perform(_ request: OrchestratorCall, from id: AgentID) async throws -> String {
        guard let current = lead(id) else { throw OrchestratorRefusal("This thread is not an Orchestrator.") }
        switch request {
        case .consult, .inbox, .resolve:
            throw OrchestratorRefusal("Consultations require a live tool connection.")
        case .models(let harness, let offset):
            return try await server.orchestratorModels(from: id, harness: harness, offset: offset ?? 0)
        case .status(let work, let report, let offset, let objective):
            if let objective {
                guard work == nil, report == nil, offset == nil else {
                    throw OrchestratorRefusal("Specify either work or objective.")
                }
                guard let obj = current.objective(objective) else {
                    throw OrchestratorRefusal("There is no O\(objective).")
                }
                let linked = Set(obj.workIDs)
                for item in current.work where linked.contains(item.id) {
                    if let remote = item.placement?.remote {
                        if item.followsRemote || item.needsOutcomeValidation { await workerChanged(id, remote.dispatchID) }
                        await refreshRemotePull(id, item.id)
                    }
                }
                guard let latest = lead(id), let refreshed = latest.objective(objective) else {
                    throw OrchestratorRefusal("There is no O\(objective).")
                }
                return OrchestratorObjectiveText.detail(refreshed, in: latest, agents: server.state.agents)
            }
            if let report {
                guard let work, let item = current[work], let archive = item.reviewArchive,
                      report > 0, (offset ?? 0) >= 0 else { throw OrchestratorRefusal("Specify work with retained reports and a positive report number.") }
                let store = OrchestratorReports(root: server.store.url.deletingLastPathComponent(), owner: id, archive: archive)
                let page: OrchestratorReports.Page = try await withCheckedThrowingContinuation { done in
                    server.reportFiles.async {
                        do { done.resume(returning: try store.page(work: item, number: report, offset: offset ?? 0)) }
                        catch { done.resume(throwing: error as? OrchestratorRefusal ?? OrchestratorReports.unavailable) }
                    }
                }
                guard let latest = lead(id), latest[work]?.reviewArchive == archive else {
                    throw OrchestratorRefusal("This review is no longer available.")
                }
                return page.render(in: latest)
            }
            guard offset == nil else { throw OrchestratorRefusal("Specify a report for this offset.") }
            for item in current.work where work == nil || work == item.id {
                if let remote = item.placement?.remote {
                    if item.followsRemote || item.needsOutcomeValidation { await workerChanged(id, remote.dispatchID) }
                    await refreshRemotePull(id, item.id)
                }
            }
            guard let current = lead(id) else { throw OrchestratorRefusal("The lead no longer exists.") }
            if let work {
                guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
                var firstReport: Int?
                if let archive = item.reviewArchive {
                    let store = OrchestratorReports(root: server.store.url.deletingLastPathComponent(), owner: id, archive: archive)
                    firstReport = await withCheckedContinuation { done in
                        server.reportFiles.async { done.resume(returning: store.first(work: item)) }
                    }
                }
                // The live conversation can already contain a private follow-up.
                let report = current.updates.last { $0.work == work && $0.kind == .finished }
                return OrchestratorText.detail(item, in: current, agents: server.state.agents,
                                               lastMessage: item.reviews == nil ? report?.text : nil, firstReport: firstReport)
            }
            return OrchestratorText.board(current, agents: server.state.agents, spaces: server.state.spaces.filter { !$0.hidden }, home: server.state.agents.first { $0.id == id }?.spaceID)
        case .dispatch(let drafts, let callID, let batchObjective):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            let state = server.state
            guard let sender = state.agents.first(where: { $0.id == id }) else { throw OrchestratorRefusal("The lead is gone.") }
            let home = sender.spaceID
            var ready: [(work: OrchestratorWork.Draft, after: [String])] = []
            for draft in drafts {
                let space = try Self.space(draft.project, home: home, in: state)
                let host = try await server.workerDestination(draft.host?.trimmingCharacters(in: .whitespacesAndNewlines), parent: id)
                if draft.speed != nil, host != "local" {
                    throw OrchestratorRefusal("Service tiers require a local worker. Choose local or omit the speed.")
                }
                var model = draft.model
                if draft.speed == .fast {
                    model = model ?? sender.model.map { (sender.engine ?? .pi).qualified($0) } ?? hosting.defaults().model
                }
                ready.append((.init(title: draft.title, brief: draft.brief, kind: draft.kind ?? .change, spaceID: space, model: model,
                                    thinking: draft.thinking, speed: draft.speed, reviews: draft.reviews, host: host, baseBranch: draft.baseBranch,
                                    objectiveID: draft.objective ?? batchObjective), draft.after ?? []))
            }
            guard !ready.isEmpty else { throw OrchestratorRefusal("Name at least one piece of work.") }
            let initial = ready
            var knownReplay = false
            if let callID {
                let key = OrchestratorLead.receiptKey(callID)
                if current.dispatchReceipts?[key] != nil {
                    knownReplay = true
                } else if current.dispatchWitness != nil || (current.dispatchReceipts?.count ?? 0) >= DispatchHistory.LeadLookup.inlineLimit {
                    let directory = server.supportDirectory
                    let lookup = try await Task.detached {
                        try DispatchHistory.LeadLookup(current, owner: id, call: callID, directory: directory)
                    }.value
                    knownReplay = lookup.prior != nil
                }
            }
            // Preflight on a copy so a failed lookup cannot charge a review
            // round or publish any siblings. Replays don't perform a new lookup.
            var discovered: [Int: OrchestratorPullRequest] = [:]
            if !knownReplay {
                for (draft, _) in initial {
                    guard let source = draft.reviews, let work = current[source], let remote = work.placement?.remote else { continue }
                    guard let project = state.spaces.first(where: { $0.id == draft.spaceID }), work.spaceID == project.id,
                          work.state == .inReview, let repository = work.repository,
                          let dependency = FleetWorkerDependency(work: source, remote: remote),
                          await verifiesSource(dependency, owner: id, target: remote.hostID, project: project, repository: repository),
                          let pr = await server.pullRequestLinks?.workerReview(branch: dependency.branch, cwd: repository.path),
                          pr.isOpen, pr.ref.kind == .pullRequest, "github.com/" + pr.ref.repo.lowercased() == repository.key,
                          pr.headRefName == dependency.branch, pr.headRefOid == dependency.head else {
                        throw OrchestratorRefusal("Cannot verify W\(source)'s result as the open pull request head.")
                    }
                    discovered[source] = .init(number: pr.ref.number, url: pr.ref.url, merged: false, head: pr.headRefOid)
                }
            }
            let remoteReviews = discovered
            var validationPreview = current
            let validationNumbers = knownReplay ? [] : try validationPreview.dispatchAfterLookup(initial, callID: callID, remoteReviews: remoteReviews, at: Date())
            // A restored board receipt alone is not evidence of execution.
            // Validate after edges against the live ledger before saving siblings.
            let checked = validationNumbers.compactMap { current[$0] == nil ? validationPreview[$0] : nil }.filter { item in
                item.requestedHost != "local" && (item.reviews != nil || !item.after.isEmpty)
            }
            for item in checked {
                guard let revision = try OrchestratorRevision.required(for: item, in: validationPreview, deferUnfinished: true) else { continue }
                guard let project = state.spaces.first(where: { $0.id == item.spaceID }) else {
                    throw OrchestratorRefusal("Missing dependency project.")
                }
                if item.reviews != nil {
                    _ = try await revision.verifyReview(in: project, links: server.pullRequestLinks)
                } else if let remote = revision.remote {
                    guard let repository = revision.repository,
                          let dependency = FleetWorkerDependency(work: revision.source, remote: remote),
                          await verifiesSource(dependency, owner: id, target: remote.hostID, project: project, repository: repository) else {
                        throw OrchestratorRefusal("Cannot confirm the original worker result and project.")
                    }
                } else {
                    _ = try await Task.detached {
                        guard let binding = OrchestratorRepository.verified(project) else {
                            throw OrchestratorRefusal("Cannot verify the dependency project.")
                        }
                        return try revision.pin(in: binding.path, repoKey: binding.key)
                    }.value
                }
            }
            let projects = state.spaces.filter { space in checked.contains { $0.spaceID == space.id } }
            // Dry-run dependency and review accounting before the first confirmation. A
            // replay has already passed this check and must not ask for approval again.
            let pinned = !knownReplay && ready.contains { $0.work.speed == .fast }
            for index in ready.indices where !knownReplay && ready[index].work.speed == .fast {
                guard let model = ready[index].work.model else { throw OrchestratorRefusal("Fast requires a pinned model.") }
                ready[index].work.model = try await server.spawnModel(model).get()
                try await server.validateFastSpawn(model: ready[index].work.model)
            }
            let asked = ready
            var preview = current
            let proposed = pinned ? try preview.dispatchAfterLookup(asked, callID: callID, remoteReviews: remoteReviews, at: Date()) : []
            var expectedScopes: [Int: (spaceID: SpaceID, scope: Approval, needsApproval: Bool)] = [:]
            for (offset, number) in proposed.enumerated() {
                guard let item = preview[number], item.speed == .fast else { continue }
                guard let model = item.model, let space = state.spaces.first(where: { $0.id == item.spaceID }) else {
                    throw OrchestratorRefusal("Missing Fast assignment model or project.")
                }
                let scope = Approval(item, in: preview, cwd: space.path)
                let prompt = OrchestratorText.brief(item, in: preview)
                let defaults = hosting.defaults()
                try await server.confirmFastSpawn(model: model, sender: id, cwd: scope.cwd, prompt: prompt, defaults: { defaults })
                expectedScopes[offset] = (item.spaceID, scope, defaults.serviceTier != .fast && preview.blocker(of: item) == nil)
            }
            for (_, expected) in expectedScopes {
                guard let liveSpace = server.state.spaces.first(where: { $0.id == expected.spaceID }),
                      liveSpace.path == expected.scope.cwd else {
                    throw OrchestratorRefusal("Work changed during dispatch. Check status before dispatching again.")
                }
            }
            let checkedScopes = expectedScopes
            let (numbers, made, approved) = try await change(id, dispatchCall: callID, checking: projects) { lead, now, prior -> ([Int], [OrchestratorWork], [(OrchestratorWork, Approval)]) in
                guard !lead.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
                guard checked.isEmpty || lead == current else {
                    throw OrchestratorRefusal("Work changed while validating the dependency. Refresh and retry.")
                }
                var next = lead
                let inlineReplay = callID.map { next.dispatchReceipts?[OrchestratorLead.receiptKey($0)] != nil } ?? false
                let numbers = try next.dispatchAfterLookup(asked, callID: callID, archived: prior, remoteReviews: remoteReviews, at: now)
                let items = numbers.compactMap { next[$0] }
                if prior != nil || inlineReplay {
                    lead = next
                    return (numbers, items, [])
                }
                guard items.count == asked.count else {
                    throw OrchestratorRefusal("Work changed during dispatch. Check status before dispatching again.")
                }
                var carry: [(OrchestratorWork, Approval)] = []
                for (offset, expected) in checkedScopes {
                    let item = items[offset]
                    guard Approval(item, in: next, cwd: expected.scope.cwd) == expected.scope else {
                        throw OrchestratorRefusal("Work changed during dispatch. Check status before dispatching again.")
                    }
                    if expected.needsApproval, next.blocker(of: item) == nil {
                        carry.append((item, expected.scope))
                    }
                }
                lead = next
                return (numbers, items, carry)
            }
            for (item, scope) in approved {
                approvals[id, default: [:]][item] = scope
            }
            if numbers.count != made.count {
                return "Already dispatched " + numbers.map { "W\($0)" }.joined(separator: ", ") + ". Older settled work has left the board."
            }
            pump(id)
            return "Dispatched " + made.map { item in
                "W\(item.id) \(item.title)" + (item.objectiveID.map { " [O\($0)]" } ?? "")
                    + (item.after.isEmpty ? "" : " (after " + item.after.map { "W\($0)" }.joined(separator: ", ") + ")")
                    + (item.baseBranch.map { " (from \($0))" } ?? "")
            }.joined(separator: "; ")
                + ". You will be told when each finishes. Don't poll: end your turn unless you have more to dispatch or tell the person."
        case .send(let work, let text):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
            if let remote = item.placement?.remote {
                throw OrchestratorRefusal("W\(work) is on \(remote.name). This host cannot send follow-ups to remote workers yet.")
            }
            guard item.reviewStorageFailed != true else { throw OrchestratorReports.unavailable }
            guard let thread = item.threadID else { throw OrchestratorRefusal("W\(work) has no thread to write to. Dispatch new work instead.") }
            let name = server.state.agents.first { $0.id == id }?.name ?? "Orchestrator"
            let reservation = item.reviews.map { _ in UUID() }
            if let reservation {
                try await change(id) { lead, _ in try lead.reserveReviewSend(thread, token: reservation) }
            }
            let sent = AgentMessageFraming.framedMessage(from: name, senderID: id.rawValue, text)
            let outcome = await deliver(sent.text, to: thread, review: reservation, agentMessage: sent.agent)
            if let reservation {
                if outcome.delivered { try await reviewDelivered?(thread) }
                try await change(id) { lead, now in
                    lead.resolveReviewSend(thread, token: reservation, accepted: outcome.delivered, at: now)
                }
            }
            switch outcome {
            case .sent:
                break
            case .refused(let reason):
                throw OrchestratorRefusal("W\(work): \(reason)")
            case .unavailable:
                throw OrchestratorRefusal("W\(work)'s thread could not be started, so it did not get this. Try again in a moment, or dispatch new work from its branch.")
            }
            if reservation == nil {
                try await change(id) { lead, now in
                    guard lead[work] == item else { return }
                    lead.pending(thread, "Waiting for the continuation", at: now)
                }
            }
            lastSeen[thread] = Date()
            return "Sent to W\(work)."
        case .finish(let work, let objective, let outcome, let note):
            if work != nil, objective != nil {
                throw OrchestratorRefusal("Specify either work or objective, not both.")
            }
            if let objective {
                guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
                let state: OrchestratorObjective.State = switch outcome { case .done: .done; case .needsYou: .needsYou; case .stopped: .stopped }
                try await change(id) { lead, now in
                    guard !lead.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
                    try lead.finishObjective(objective, state, note: note, at: now)
                }
                return "O\(objective) is \(OrchestratorObjectiveText.word(state))."
            }
            guard let work else {
                throw OrchestratorRefusal("Specify work or objective to finish.")
            }
            guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
            let state: OrchestratorWork.State = switch outcome { case .done: .done; case .needsYou: .needsYou; case .stopped: .stopped }
            if state == .done, item.pullRequest.map({ !$0.merged }) == true {
                throw OrchestratorRefusal("W\(work)'s pull request #\(item.pullRequest?.number ?? 0) is not merged. Merge it, or finish it as stopped or needs_you.")
            }
            try await change(id) { lead, now in try lead.settle(work, state, note: note, at: now) }
            if let remote = item.placement?.remote, item.followsRemote { await cancelWorker(remote.dispatchID, parent: id) }
            if state != .needsYou, let thread = item.threadID {
                if state == .stopped { server.stopThread(thread) }
                await close(thread, of: id)
            }
            pump(id)
            return "W\(work) is \(OrchestratorText.word(state))."
        case .objective(let objective, let title, let goal, let kind, let work, let attemptedSteps, let addStep, let blockers, let nextAction, let reopen, let callID):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            if let objective {
                let updated = try await change(id) { lead, now -> OrchestratorObjective in
                    guard !lead.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
                    try lead.updateObjective(objective, title: title, goal: goal, kind: kind, linkWork: work,
                                             attemptedSteps: attemptedSteps, addStep: addStep, blockers: blockers,
                                             nextAction: nextAction, reopen: reopen ?? false, at: now)
                    guard let obj = lead.objective(objective) else { throw OrchestratorRefusal("There is no O\(objective).") }
                    return obj
                }
                guard let latest = lead(id) else { return "Updated O\(objective)." }
                return "Updated " + OrchestratorObjectiveText.line(updated, in: latest, agents: server.state.agents)
            }
            guard let title, let goal else {
                throw OrchestratorRefusal("Give a new objective a title and the original goal.")
            }
            let resolvedKind = kind ?? .fix
            let (oid, created) = try await change(id) { lead, now -> (Int, OrchestratorObjective?) in
                guard !lead.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
                let oid = try lead.createObjective(title: title, goal: goal, kind: resolvedKind,
                                                   workIDs: work ?? [], attemptedSteps: attemptedSteps ?? [],
                                                   addStep: addStep, blockers: blockers ?? [],
                                                   nextAction: nextAction, callID: callID, at: now)
                return (oid, lead.objective(oid))
            }
            guard let created else {
                return "Already created O\(oid). Older settled objective has left the board."
            }
            guard let latest = lead(id) else { return "Created O\(created.id)." }
            return "Created " + OrchestratorObjectiveText.line(created, in: latest, agents: server.state.agents)
        case .review(let work, let head, let action, let evidence, let proof, let waitingOn):
            guard !current.stopped, let thread = current[work]?.threadID,
                  let fresh = await server.pullRequestLinks?.freshPull(thread)?.orchestratorPull else {
                throw OrchestratorRefusal("Cannot confirm the PR head with GitHub. Check status before retrying.")
            }
            await noting?.value
            try await change(id) { lead, now in
                guard lead[work]?.pullRequest == fresh else { throw OrchestratorRefusal("PR changed. Check status again.") }
                try lead.markReview(work, head: head, action: action, evidence: evidence, proof: proof, waitingOn: waitingOn, at: now)
            }
            if let waitingOn {
                return "Recorded \(action.rawValue) for W\(work) at \(head), waiting on W\(waitingOn). Re-mark when it settles; nothing continues on its own."
            }
            return "Recorded \(action.rawValue) for W\(work) at \(head)."
        case .setFallbacks(let models):
            let available = await availableFallbackModels(for: models)
            let normalized = try ProviderLimit.validatedFallbacks(models, available: available)
            try await change(id) { lead, _ in lead.fallbackModels = normalized }
            return normalized.isEmpty ? "Work waits when its provider is limited." : "When a provider is limited, work moves to \(normalized.joined(separator: ", then "))."
        }
    }

    /// All models currently offered across enabled harnesses (`SessionServer.offeredModels().forNewThreads.models`),
    /// fetched off the main actor and server queue because asking a harness may start a process.
    private func availableFallbackModels(for models: [String]) async -> Set<String> {
        guard !models.isEmpty else { return [] }
        let server = self.server
        let asked = Set(models.map { AgentEngine.parse($0).engine })
        let codex = asked.contains(.codex) ? server.harnessOffer.codex : nil
        let antigravity = asked.contains(.antigravity) ? server.harnessOffer.antigravity : nil
        return await Task.detached(priority: .userInitiated) {
            codex?.refresh()
            antigravity?.refresh()
            return Set(server.offeredModels().forNewThreads.models)
        }.value
    }

    /// The Space `named` (its name or folder), or the lead's own.
    static func space(_ named: String?, home: SpaceID?, in state: ShepherdState) throws -> SpaceID {
        let open = state.spaces.filter { !$0.hidden && !$0.holdsThreads }
        guard let named, !named.isEmpty else {
            if let home, open.contains(where: { $0.id == home }) { return home }
            throw OrchestratorRefusal("Name the project: \(open.map(\.name).joined(separator: ", ")).")
        }
        let path = (named as NSString).expandingTildeInPath
        let found = open.filter { $0.path == path || $0.name.caseInsensitiveCompare(named) == .orderedSame }
        guard found.count == 1 else {
            throw OrchestratorRefusal(found.isEmpty ? "There is no project \(named). Projects: \(open.map(\.name).joined(separator: ", "))."
                                      : "More than one project is named \(named). Use its folder.")
        }
        return found[0].id
    }

    // MARK: The person's controls

    func stop(_ id: AgentID) async throws {
        deliveryFence.stop(id)
        if let hook = beforeStopCommit { await hook() }
        let threads: [AgentID]
        do {
            threads = try await changeState(id) { lead, state, now in
                let bound = Set(lead.work.compactMap(\.threadID).filter { thread in state.agents.contains { $0.id == thread } })
                return lead.stop(bound: bound, at: now)
            }
        } catch {
            deliveryFence.resume(id)
            throw error
        }
        await finishStop(id, threads: threads)
    }

    func finishStop(_ id: AgentID, threads: [AgentID]) async {
        pumping.remove(id)
        pumpGeneration[id] = nil
        pumpAgain.remove(id)
        startingWork[id] = nil
        deferredWork[id] = nil
        unblockedAt[id] = nil
        for thread in threads { workerBecameIdleAt[thread] = nil }
        approvals[id] = nil
        await server.cancelOrchestratorDeliveries(authorizedBy: id)
        for thread in threads { server.stopThread(thread) }
        server.stopThread(id)
        for item in lead(id)?.work ?? [] where item.state == .stopped {
            if let remote = item.placement?.remote { await cancelWorker(remote.dispatchID, parent: id) }
        }
    }

    func resume(_ id: AgentID) async throws {
        let interrupted = try await change(id) { lead, now in lead.resume(at: now) }
        deliveryFence.resume(id)
        await finishResume(id, interrupted: interrupted)
    }

    /// Remote Resume persists the decision in the same server-queue turn as authorization.
    func finishResume(_ id: AgentID, interrupted: [OrchestratorWork]) async {
        pump(id)
        if !interrupted.isEmpty { _ = await deliver(OrchestratorText.resumed(interrupted), to: id) }
    }

    /// The person clears settled history: only merged, done and stopped rows no open work references go.
    func clearPastWork(_ id: AgentID) async throws {
        _ = try await change(id) { lead, now in lead.clearPastWork(at: now) }
    }

    /// The person wrote to a stopped Orchestrator: it may dispatch what they ask for now. What they stopped stays stopped.
    func personWrote(to id: AgentID) {
        guard lead(id)?.stopped == true else { return }
        Task {
            do {
                try await change(id) { lead, _ in lead.stopped = false }
                deliveryFence.resume(id)
            } catch {
                ShepherdLog.warning("orchestrator \(id): \(error)")
            }
        }
    }

    // MARK: Starting work

    private enum StartOutcome {
        case progressed
        case deferred
    }

    /// Starts what may start immediately within `maxConcurrentStarts` slots per lead.
    /// Newly ready or dispatched work fills any free slot right away without waiting for
    /// slower in-flight launches in an earlier wave to finish.
    func pump(_ id: AgentID) {
        deferredWork[id] = nil
        fillStartSlots(id)
    }

    /// Launches that run side by side: everything startable still starts promptly, but no more than this many
    /// thread/worktree creations run at once, so dispatching a dozen independent items doesn't stampede git worktree
    /// locks and hook sockets. Only launches are bounded — how many workers run is still the Orchestrator's to decide.
    static let maxConcurrentStarts = 4

    private func fillStartSlots(_ id: AgentID) {
        guard !server.drainsForUpdate, let current = lead(id), !current.stopped else { return }
        let active = startingWork[id] ?? [:]
        let available = Self.maxConcurrentStarts - active.count
        guard available > 0 else {
            pumpAgain.insert(id)
            return
        }
        let deferred = deferredWork[id] ?? []
        let candidates = current.startable.filter { active[$0.id] == nil && !deferred.contains($0.id) }.prefix(available)
        guard !candidates.isEmpty else {
            if active.isEmpty {
                pumping.remove(id)
                pumpGeneration[id] = nil
                pumpAgain.remove(id)
                pruneStaleApprovals(for: id, in: current)
            }
            return
        }
        pumping.insert(id)
        let generation = pumpGeneration[id] ?? {
            let next = UUID()
            pumpGeneration[id] = next
            return next
        }()
        for item in candidates {
            let token = UUID()
            startingWork[id, default: [:]][item.id] = token
            let approval = takeApproval(for: item, lead: id)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outcome = await self.start(item, for: id, approval: approval)
                self.finishStartSlot(lead: id, workID: item.id, token: token, generation: generation, outcome: outcome)
            }
        }
    }

    private func finishStartSlot(lead id: AgentID, workID: Int, token: UUID, generation: UUID, outcome: StartOutcome) {
        if startingWork[id]?[workID] == token {
            startingWork[id]?.removeValue(forKey: workID)
            if startingWork[id]?.isEmpty == true { startingWork[id] = nil }
        }
        guard pumpGeneration[id] == generation else { return }
        if outcome == .deferred {
            deferredWork[id, default: []].insert(workID)
        }
        if startingWork[id] == nil {
            pumping.remove(id)
            pumpGeneration[id] = nil
            let rerun = pumpAgain.remove(id) != nil
            if rerun {
                pump(id)
                return
            }
            deferredWork[id] = nil
            if let current = lead(id) { pruneStaleApprovals(for: id, in: current) }
            return
        }
        if pumpAgain.remove(id) != nil {
            deferredWork[id] = nil
        }
        fillStartSlots(id)
    }

    private func takeApproval(for item: OrchestratorWork, lead id: AgentID) -> Approval? {
        guard var table = approvals[id] else { return nil }
        let value = table.removeValue(forKey: item)
        approvals[id] = table.isEmpty ? nil : table
        return value
    }

    private func pruneStaleApprovals(for id: AgentID, in lead: OrchestratorLead) {
        guard var table = approvals[id] else { return }
        let ready = Set(lead.startable)
        table = table.filter { ready.contains($0.key) }
        approvals[id] = table.isEmpty ? nil : table
    }

    private func noteUnblockedDependents(for id: AgentID, before: OrchestratorLead?, after: OrchestratorLead?, at now: Date = Date()) {
        guard let after, !after.stopped else { return }
        let beforeStartable = Set(before?.startable.map(\.id) ?? [])
        for item in after.startable where !item.after.isEmpty && !beforeStartable.contains(item.id) {
            if unblockedAt[id]?[item.id] == nil {
                unblockedAt[id, default: [:]][item.id] = now
            }
        }
    }

    private func recordClaimMetrics(item: OrchestratorWork, lead id: AgentID, at now: Date) {
        let queuedSeconds = max(0, now.timeIntervalSince(item.createdAt))
        schedulingMetrics.startedCount += 1
        schedulingMetrics.totalQueuedToStartSeconds += queuedSeconds
        schedulingMetrics.maxQueuedToStartSeconds = max(schedulingMetrics.maxQueuedToStartSeconds, queuedSeconds)
        if let readyAt = unblockedAt[id]?.removeValue(forKey: item.id) {
            let unblockSeconds = max(0, now.timeIntervalSince(readyAt))
            schedulingMetrics.unblockedStartCount += 1
            schedulingMetrics.totalUnblockToStartSeconds += unblockSeconds
            schedulingMetrics.maxUnblockToStartSeconds = max(schedulingMetrics.maxUnblockToStartSeconds, unblockSeconds)
            if unblockedAt[id]?.isEmpty == true { unblockedAt[id] = nil }
        }
    }

    private func start(_ item: OrchestratorWork, for id: AgentID, approval: Approval?) async -> StartOutcome {
        guard let sender = server.state.agents.first(where: { $0.id == id }), let current = sender.orchestrator else { return .progressed }
        let space = server.state.spaces.first { $0.id == item.spaceID }
        let defaults = hosting.defaults()
        let model = item.model ?? sender.model.map { sender.engine?.qualified($0) ?? $0 } ?? defaults.model
        let localDetail: String
        do {
            switch try await startOnFleet(item, parent: sender, lead: current, space: space, model: model, defaults: defaults) {
            case .submitted: return .progressed
            case .local(let detail): localDetail = detail
            }
        } catch let wait as OrchestratorFlight.Deferred {
            if item.detail != wait.reason {
                await note(id) { lead, _ in
                    guard let index = lead.work.firstIndex(where: { $0.id == item.id && $0.state == .waiting }) else { return }
                    lead.work[index].detail = wait.reason
                }
            }
            return .deferred
        } catch {
            let reason = String(describing: error)
            await note(id) { lead, now in lead.refusePlacement(item.id, reason, at: now) }
            tell(id)
            return .progressed
        }
        let thread = AgentID()
        let review = item.reviews.map { _ in ReviewDispatch(thread: thread, token: UUID()) }
        let (branch, repository): (String?, OrchestratorRepository?) = await Task.detached {
            let isRepo = space.map { GitWorktree.isRepo($0.path) } ?? false
            let branch = isRepo ? "orchestrator/w\(item.id)-\(GitWorktree.generatedBranch())" : nil
            let repository = space.flatMap(OrchestratorRepository.verified)
            return (branch, repository)
        }.value
        let claimed: (work: OrchestratorWork, base: String?, requiredCommit: String?, snapshot: OrchestratorLead)
        do {
            guard let result = try await change(id, checking: [space].compactMap { $0 }, { lead, now -> (work: OrchestratorWork, base: String?, requiredCommit: String?, snapshot: OrchestratorLead)? in
                guard lead[item.id] == item else { return nil }
                if item.reviews != nil, item.requestedHost != "local" { _ = try OrchestratorRevision.required(for: item, in: lead) }
                // Its project is gone: fail inside this same mutation, so no running
                // assignment is ever persisted on the way to the refusal.
                guard let spaceName = space?.name else {
                    guard lead.claim(item.id, thread: thread, branch: nil, reviewToken: review?.token, at: now) else { return nil }
                    lead.couldNotStart(item.id, thread: thread, "Its project was removed from Shepherd.", at: now)
                    return nil
                }
                if branch == nil, let need = lead.base(of: item) ?? lead.requiredCommit(of: item) {
                    guard lead.claim(item.id, thread: thread, branch: nil, reviewToken: review?.token, at: now) else { return nil }
                    lead.couldNotStart(item.id, thread: thread, "W\(item.id) must start from \(need), but \(spaceName) is not a git checkout.", at: now)
                    return nil
                }
                guard lead.claim(item.id, thread: thread, branch: branch, repository: repository, detail: localDetail, reviewToken: review?.token, at: now),
                      let claimedWork = lead[item.id] else { return nil }
                return (claimedWork, lead.base(of: claimedWork), lead.requiredCommit(of: claimedWork), lead)
            }) else { return .deferred }
            claimed = result
        } catch {
            // Still waiting, so the next tick tries again.
            ShepherdLog.warning("orchestrator \(id): W\(item.id) could not be claimed: \(error)")
            return .deferred
        }
        let assignment = claimed.work
        let claimTime = Date()
        lastSeen[thread] = claimTime
        recordClaimMetrics(item: item, lead: id, at: claimTime)
        do {
            guard let space else { throw OrchestratorRefusal("Its project was removed from Shepherd.") }
            guard let create = server.onRemoteCreateAgent else { throw OrchestratorRefusal("This Mac can't start threads right now.") }
            let scope = Approval(item, in: claimed.snapshot, cwd: space.path)
            let prompt = OrchestratorText.brief(item, in: claimed.snapshot)
            if item.speed == .fast {
                guard let pinned = item.model else { throw OrchestratorRefusal("Fast requires a pinned model.") }
                if approval == scope {
                    try await server.validateFastSpawn(model: pinned)
                } else {
                    // Waiting, retry and restart carry intent, not a previous answer.
                    _ = try await server.authorizeSpawnSpeed(.fast, model: pinned, sender: id, cwd: space.path,
                                                             prompt: prompt, defaults: hosting.defaults)
                }
                guard let live = lead(id), !live.stopped, live[item.id]?.threadID == thread,
                      server.state.spaces.contains(where: { $0.id == item.spaceID && $0.path == space.path }),
                      Approval(item, in: live, cwd: space.path) == scope else { throw OrchestratorRefusal("Fast assignment changed before launch.") }
            }
            var request = RemoteCreateAgentRequest(spaceID: space.id, cwd: space.path, model: model,
                                                   thinking: item.thinking ?? defaults.thinking,
                                                   initialPrompt: prompt)
            // Only an explicit pick (including Off) is a requirement at launch admission.
            request.thinkingPicked = item.thinking != nil
            request.serviceTier = item.speed
            request.name = item.title
            request.agentID = thread
            request.orchestratorCreationAuthorization = { state in
                guard let lead = state.agents.first(where: { $0.id == id })?.orchestrator else { return false }
                return !lead.stopped && lead[assignment.id] == assignment
            }
            request.openingReview = review
            request.startedBy = StartedBy(agentID: id, agentTitle: sender.name, at: Date().timeIntervalSince1970 * 1000, depth: sender.threadDepth + 1,
                                          asksFirst: server.startsAskingThreads(sender, in: server.state))
            request.startedBy?.orchestratorWork = item.id
            request.worktreeBranch = branch
            if let head = item.reviewingHead {
                guard branch != nil, GitWorktree.isCommitOID(head), let latest = lead(id), latest.isCurrentReviewer(item) else {
                    throw OrchestratorRefusal("Cannot create a pinned checkout for this review. Refresh the pull request.")
                }
                // Use the object, never the worker's moving (possibly unpushed) local branch.
                request.requiredReviewHead = head
                request.worktreeBase = head
                request.worktreeFetchFirst = false
            } else if branch != nil {
                request.worktreeBase = claimed.base
                request.requiredBaseCommit = claimed.requiredCommit
            }
            let created = try await withCheckedThrowingContinuation { (done: CheckedContinuation<AgentID, Error>) in
                create(request) { done.resume(with: $0.mapError { $0 as Error }) }
            }
            guard created == thread else { throw OrchestratorRefusal("The worker creation callback returned a different thread.") }
            // Receipt ownership transfers before the lead save. If that save exhausts retries, keep
            // supervising this exact process instead of failing it while its opening may still run.
            let receipt = server.takeStartupReceipt(for: thread)
            let admission: CreatedLaunchAdmission
            do {
                admission = try await change(id) { lead, _ in
                    guard !lead.stopped, let current = lead[item.id], current.threadID == thread else { return .revoked }
                    guard current == assignment, current.isPending else { return .progressed(current) }
                    lead.admitted(item.id, thread: thread, model: model)
                    guard let admitted = lead[item.id] else { return .revoked }
                    return .admitted(admitted)
                }
            } catch {
                let reason = "The worker was created, but launch admission could not be saved. Delivery is uncertain; inspect the worker before retrying."
                guard let receipt else {
                    let workerExists = server.state.agents.contains { $0.id == thread }
                    await reconcileMissingStartupReceipt(itemID: item.id, expected: assignment, thread: thread,
                                                         lead: id, workerExists: workerExists, reason: reason)
                    return .progressed
                }
                guard let supervision = await retainCreatedLaunchAfterAdmissionFailure(itemID: item.id, assignment: assignment,
                                                                                       thread: thread, lead: id, reason: reason) else {
                    stopCreatedLaunchIfUnowned(thread, by: id)
                    return .progressed
                }
                guard supervision.work.threadID == thread, lead(id)?.stopped != true else {
                    stopCreatedLaunchIfUnowned(thread, by: id)
                    return .progressed
                }
                if supervision.warningRecorded { tell(id) }
                if supervision.observeReceipt {
                    Task { @MainActor [weak self] in
                        await self?.observeOpening(item: item, assignment: supervision.work, receipt: receipt,
                                                   thread: thread, lead: id, model: supervision.work.model ?? model)
                    }
                }
                return .progressed
            }
            let current: OrchestratorWork
            switch admission {
            case .admitted(let work): current = work
            case .progressed:
                // A same-thread completion or approved fallback already owns the opening. Its observer
                // must not replay the original receipt and start that completion a second time.
                return .progressed
            case .revoked:
                stopCreatedLaunchIfUnowned(thread, by: id)
                return .progressed
            }
            guard current.threadID == thread else {
                stopCreatedLaunchIfUnowned(thread, by: id)
                return .progressed
            }
            guard let receipt else {
                let workerExists = server.state.agents.contains { $0.id == thread }
                await reconcileMissingStartupReceipt(itemID: item.id, expected: current, thread: thread,
                                                     lead: id, workerExists: workerExists,
                                                     reason: "No first-turn receipt was recorded. Delivery is uncertain; inspect the worker before retrying.")
                return .progressed
            }
            Task { @MainActor [weak self] in
                await self?.observeOpening(item: item, assignment: current, receipt: receipt,
                                           thread: thread, lead: id, model: current.model ?? model)
            }
            return .progressed
        } catch {
            // A checkout the base check refused is the parent's doing, not this work's: hold it and invalidate the
            // stale evidence instead of failing it. Anything else failed on its own.
            if let stale = await staleEvidence(item, for: id), !stale.isEmpty {
                await note(id) { lead, now in
                    for parent in stale where lead[parent.work]?.verifiedCommit == parent.required {
                        lead.invalidateCommit(parent.thread, at: now)
                    }
                    if let index = lead.work.firstIndex(where: { $0.id == item.id }), lead.work[index].threadID == thread {
                        lead.work[index].wait(at: now)
                    }
                }
            } else {
                let refusal = error as? RemoteCreateAgentError
                let hint = refusal?.cause?.reason == .modelGone ? " Use orchestrator_models to check exact IDs before dispatching." : ""
                let reason = (refusal?.message ?? String(describing: error)) + hint
                await note(id) { lead, now in lead.couldNotStart(item.id, thread: thread, reason, at: now) }
            }
            tell(id)
            return .progressed
        }
    }

    private func stopCreatedLaunchIfUnowned(_ thread: AgentID, by leadID: AgentID) {
        let stopped = lead(leadID)?.stopped == true
        let owned = leads.contains { $0.orchestrator?.work(of: thread) != nil }
        let ownedByLead = lead(leadID)?.work(of: thread) != nil
        if !owned || (stopped && ownedByLead) { server.stopThread(thread) }
    }

    /// A failed admission write is an uncertain save, not proof that the worker failed. Keep the opening
    /// pending and person-visible while the already-captured receipt supervises its eventual outcome.
    private func retainCreatedLaunchAfterAdmissionFailure(itemID: Int, assignment: OrchestratorWork,
                                                           thread: AgentID, lead id: AgentID, reason: String) async -> (work: OrchestratorWork, observeReceipt: Bool, warningRecorded: Bool)? {
        do {
            return try await change(id) { lead, now in
                guard !lead.stopped, let current = lead[itemID], current.threadID == thread else { return nil }
                if current == assignment && current.isPending {
                    lead.needsPerson(thread, reason, tellLead: true, at: now)
                    guard let retained = lead[itemID] else { return nil }
                    return (retained, true, true)
                }
                return (current, false, false)
            }
        } catch {
            ShepherdLog.warning("orchestrator \(id): launch admission failed and uncertainty could not be saved: \(error)")
            guard let currentLead = lead(id), !currentLead.stopped,
                  let current = currentLead[itemID], current.threadID == thread else { return nil }
            return (current, current == assignment && current.isPending, false)
        }
    }

    /// Without a receipt, fail closed only if the exact pending launch still owns the row. A live worker is
    /// stopped and left needsYou with its thread attached; a same-thread completion/fallback wins unchanged.
    private func reconcileMissingStartupReceipt(itemID: Int, expected: OrchestratorWork, thread: AgentID,
                                                lead id: AgentID, workerExists: Bool, reason: String) async {
        let resolution: MissingStartupReceiptResolution
        do {
            resolution = try await change(id) { lead, now in
                guard !lead.stopped, let current = lead[itemID], current.threadID == thread else { return .revoked }
                guard current == expected else { return .progressed }
                if workerExists {
                    lead.needsPerson(thread, reason, tellLead: true, at: now)
                    return .stopOwned
                }
                lead.couldNotStart(itemID, thread: thread, reason, at: now)
                return .noWorker
            }
        } catch {
            ShepherdLog.warning("orchestrator \(id): missing startup receipt could not be recorded: \(error)")
            guard lead(id)?.stopped != true,
                  let current = lead(id)?[itemID], current.threadID == thread, current == expected else {
                stopCreatedLaunchIfUnowned(thread, by: id)
                return
            }
            if workerExists { server.stopThread(thread) }
            await note(id) { lead, now in
                guard !lead.stopped, lead[itemID] == expected else { return }
                if workerExists { lead.needsPerson(thread, reason, tellLead: true, at: now) }
                else { lead.couldNotStart(itemID, thread: thread, reason, at: now) }
            }
            tell(id)
            return
        }
        switch resolution {
        case .stopOwned:
            server.stopThread(thread)
            tell(id)
        case .noWorker:
            tell(id)
        case .progressed:
            break
        case .revoked:
            stopCreatedLaunchIfUnowned(thread, by: id)
        }
    }

    /// Creation returns when the pane is bound. The buffered startup receipt, not that callback or a status label,
    /// proves whether this opening started a turn.
    private func observeOpening(item: OrchestratorWork, assignment: OrchestratorWork, receipt: AgentStartupReceipt,
                                thread: AgentID, lead id: AgentID, model: String?) async {
        var outcome: AgentStartupReceipt.Status?
        for await status in receipt.updates {
            switch status {
            case .working, .handled, .failed, .cancelled: outcome = status
            case .pending, .needsInput, .ready: continue
            }
        }
        guard let outcome else {
            await failOpening(item: assignment, thread: thread, session: receipt.sessionID, lead: id,
                              reason: "The worker did not confirm its opening. Delivery is uncertain; inspect the worker before retrying.")
            return
        }
        switch outcome {
        case .working:
            if let hook = beforeOpeningCommit { await hook(thread) }
            let confirmedModel = ProviderLimit.confirmedModel(await server.currentThreadModel(thread), requested: model)
            guard await confirmOpening(item: item, thread: thread, session: receipt.sessionID, lead: id, model: confirmedModel) else {
                if let worker = server.state.agents.first(where: { $0.id == thread }),
                   worker.lastFailure != nil || worker.completedAt != nil {
                    await recoverSettled(thread, item: assignment, worker: worker, lead: id)
                } else if lead(id)?.work(of: thread)?.threadID == thread {
                    await failOpening(item: assignment, thread: thread, session: receipt.sessionID, lead: id,
                                      reason: "The worker's opening could not be confirmed. Delivery is uncertain; inspect the worker before retrying.")
                }
                // A newer exact assignment may already own this worker (for example, a fast provider-limit
                // completion moved it to an approved model). Stop only when no row still owns the thread.
                if lead(id)?.work(of: thread)?.threadID != thread { server.stopThread(thread) }
                return
            }
        case .handled:
            let confirmedModel = ProviderLimit.confirmedModel(await server.currentThreadModel(thread), requested: model)
            do {
                let handled = try await changeState(id) { lead, state, now in
                    guard !lead.stopped, lead[item.id] == assignment,
                          Self.boundSession(thread, in: state) == receipt.sessionID else { return false }
                    lead.handled(thread, model: confirmedModel, at: now)
                    return true
                }
                if handled { tell(id) }
            } catch { ShepherdLog.warning("orchestrator \(id): handled opening could not be saved: \(error)") }
            return
        case .failed(let reason):
            if let worker = server.state.agents.first(where: { $0.id == thread }),
               worker.lastFailure != nil || worker.completedAt != nil {
                await recoverSettled(thread, item: assignment, worker: worker, lead: id)
            } else {
                let detail = reason.localizedCaseInsensitiveContains("retry")
                    ? reason : "\(reason) Inspect the worker before retrying."
                await failOpening(item: assignment, thread: thread, session: receipt.sessionID, lead: id, reason: detail)
            }
            return
        case .cancelled:
            await failOpening(item: assignment, thread: thread, session: receipt.sessionID, lead: id,
                              reason: "The worker stopped before confirming its opening. Delivery is uncertain; inspect the worker before retrying.")
            return
        case .pending, .needsInput, .ready: return
        }
    }

    private func failOpening(item: OrchestratorWork, thread: AgentID, session: SessionID, lead id: AgentID, reason: String) async {
        do {
            let changed = try await changeState(id) { lead, state, now in
                guard !lead.stopped, lead[item.id] == item,
                      Self.boundSession(thread, in: state) == session else { return false }
                lead.couldNotStart(item.id, thread: thread, reason, keepThread: true, at: now)
                return true
            }
            if changed { tell(id) }
        } catch { ShepherdLog.warning("orchestrator \(id): opening failure could not be saved: \(error)") }
    }

    /// A first-turn receipt can race a durable completion or failure. Confirm only while the same reserved worker
    /// still owns the row and no settled outcome has already superseded its opening.
    private func confirmOpening(item: OrchestratorWork, thread: AgentID, session: SessionID,
                                lead id: AgentID, model: String?) async -> Bool {
        do {
            return try await changeState(id) { lead, state, _ in
                guard let work = lead[item.id], work.threadID == thread,
                      [.waiting, .needsYou, .working].contains(work.state),
                      let worker = state.agents.first(where: { $0.id == thread }),
                      worker.lastFailure == nil, worker.completedAt == nil,
                      Self.boundSession(thread, in: state) == session else { return false }
                return lead.started(item.id, thread: thread, model: model)
            }
        } catch {
            ShepherdLog.warning("orchestrator \(id): opening confirmation could not be saved: \(error)")
            return false
        }
    }

    /// Reconcile a settled worker from durable state. `lastFailure` is authoritative even when a completion stamp also exists.
    private func recoverSettled(_ thread: AgentID, item: OrchestratorWork, worker: Agent, lead id: AgentID) async {
        if worker.lastFailure == nil && worker.completedAt == nil {
            let server = self.server
            let running = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: thread)?.running == true }
            guard !running else {
                working.insert(thread)
                continued.insert(thread)
                return
            }
        }
        let session = Self.boundSession(thread, in: server.state)
        if let reason = worker.lastFailure {
            let completedAt = worker.completedAt
            let status = worker.status
            let accepted: Bool
            do {
                accepted = try await changeState(id) { lead, state, now in
                    guard !lead.stopped, lead[item.id] == item,
                          let current = state.agents.first(where: { $0.id == thread }),
                          current.lastFailure == reason, current.completedAt == completedAt,
                          current.status == status, current.status == .done || current.status == .idle,
                          Self.boundSession(thread, in: state) == session else { return false }
                    if item.brief != nil {
                        if ProviderLimit.isLimit(reason) {
                            guard lead.started(item.id, thread: thread, model: item.model) else { return false }
                        } else if completedAt == nil {
                            lead.couldNotStart(item.id, thread: thread,
                                               "\(reason) Delivery is uncertain. Inspect the worker thread before retrying.",
                                               keepThread: true, at: now)
                        } else {
                            guard lead.started(item.id, thread: thread, model: item.model) else { return false }
                        }
                    }
                    if ProviderLimit.isLimit(reason) {
                        return true
                    }
                    if completedAt == nil, item.brief != nil { return true }
                    lead.turnFailed(thread, reason, at: now)
                    return true
                }
            } catch {
                ShepherdLog.warning("orchestrator \(id): settled failure could not be saved: \(error)")
                return
            }
            guard accepted else { return }
            if ProviderLimit.isLimit(reason) {
                let completion = OrchestratorTurnCompletion(turnSequence: nil, completedAt: completedAt,
                                                            failure: TurnFailure(message: reason), quotaExhaustion: false,
                                                            assistantText: nil)
                guard registerRecoveredCompletion(completion, for: thread) else { return }
                _ = await moveOffLimit(thread, completion, lead: id, work: item.id)
            } else {
                tell(id)
                pump(id)
            }
            return
        }

        guard let stamp = worker.completedAt else {
            let now = Date()
            do {
                let refused = try await changeState(id) { lead, state, _ in
                    guard !lead.stopped, lead[item.id] == item,
                          let current = state.agents.first(where: { $0.id == thread }),
                          current.lastFailure == nil, current.completedAt == nil,
                          current.status == .done || current.status == .idle,
                          Self.boundSession(thread, in: state) == session else { return false }
                    lead.couldNotStart(item.id, thread: thread,
                                       "No first-turn receipt was recorded. Delivery is uncertain; inspect the worker thread before retrying.",
                                       keepThread: true, at: now)
                    return true
                }
                if refused { tell(id) }
            } catch { ShepherdLog.warning("orchestrator \(id): uncertain opening could not be saved: \(error)") }
            return
        }
        let accepted: Bool
        do {
            accepted = try await changeState(id) { lead, state, _ in
                guard !lead.stopped, lead[item.id] == item,
                      let current = state.agents.first(where: { $0.id == thread }),
                      current.lastFailure == nil, current.completedAt == stamp,
                      current.status == .done || current.status == .idle,
                      Self.boundSession(thread, in: state) == session else { return false }
                guard lead.started(item.id, thread: thread, model: item.model) else { return false }
                return true
            }
        } catch {
            ShepherdLog.warning("orchestrator \(id): settled completion could not be saved: \(error)")
            return
        }
        guard accepted else { return }
        let completion = OrchestratorTurnCompletion(turnSequence: nil, completedAt: stamp,
                                                    failure: nil, quotaExhaustion: false,
                                                    assistantText: nil)
        guard registerRecoveredCompletion(completion, for: thread) else { return }
        await turnEnded(thread, completion, lead: id, work: item.id)
    }

    /// A completion recovered from durable thread state has no live turn sequence, but still needs
    /// an identity before the ordinary completion path can apply it. Never replace sequenced or
    /// newer evidence already observed by this desk.
    private func registerRecoveredCompletion(_ completion: OrchestratorTurnCompletion, for agent: AgentID) -> Bool {
        let key = OrchestratorTurnCompletionKey(rpcLifetime: completion.rpcLifetime,
                                                sequence: completion.turnSequence, completedAt: completion.completedAt)
        if let previous = latestCompletion[agent] {
            guard key.follows(previous) else { return false }
        }
        latestCompletion[agent] = key
        return true
    }

    nonisolated private static func boundSession(_ thread: AgentID, in state: ShepherdState) -> SessionID? {
        guard let agent = state.agents.first(where: { $0.id == thread }), let pane = agent.paneID else { return nil }
        return state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: pane)?.sessionID
    }

    /// After a checkout failed to start, the after-parents whose branch no longer has their verified commit. Each
    /// carries the evidence it was checked against, so fresher evidence recorded meanwhile is never invalidated.
    private func staleEvidence(_ item: OrchestratorWork, for id: AgentID) async -> [(work: Int, thread: AgentID, required: String)]? {
        guard let current = lead(id) else { return nil }
        var stale: [(work: Int, thread: AgentID, required: String)] = []
        for parentID in item.after {
            guard let parent = current[parentID], let required = parent.verifiedCommit, let thread = parent.threadID,
                  let branch = parent.branch,
                  let repo = server.state.spaces.first(where: { $0.id == parent.spaceID })?.path else { continue }
            let contains = await Task.detached(priority: .userInitiated) {
                GitWorktree.branchContains(repo: repo, branch: branch, commit: required)
            }.value
            if !contains { stale.append((parentID, thread, required)) }
        }
        return stale
    }

    // MARK: What threads do

    /// A harness start failure belongs to the pane that owned the exiting session, never a later replacement.
    private func workerExited(_ session: SessionID) {
        let state = server.state
        guard let thread = state.tabs.lazy.compactMap({ tab in
            tab.layout.leaves.first(where: { $0.sessionID == session })?.agentID
        }).first,
        Self.boundSession(thread, in: state) == session else { return }
        let hadRunningTurn = working.remove(thread) != nil
        guard let worker = state.agents.first(where: { $0.id == thread }),
              let id = leadID(of: thread), let item = lead(id)?.work(of: thread),
              hadRunningTurn || item.brief != nil else { return }
        let completedAtBeforeExit = worker.completedAt
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let changed = try await self.changeState(id) { lead, state, now in
                    // The ordered `.working` save may have committed after the exit callback captured the row.
                    guard !lead.stopped, let currentWork = lead[item.id],
                          currentWork.threadID == thread, currentWork.createdAt == item.createdAt,
                          currentWork.spaceID == item.spaceID, currentWork.branch == item.branch,
                          currentWork == item || (item.state == .waiting && currentWork.state == .working),
                          Self.boundSession(thread, in: state) == session,
                          let current = state.agents.first(where: { $0.id == thread }),
                          current.completedAt == completedAtBeforeExit else { return false }
                    lead.couldNotStart(item.id, thread: thread,
                                       "Worker stopped before reporting completion. Inspect the worker thread before retrying.",
                                       keepThread: true, at: now)
                    return true
                }
                if changed { self.tell(id) }
            } catch { ShepherdLog.warning("orchestrator \(id): stopped worker could not be saved: \(error)") }
        }
    }

    private func statusChanged(_ agent: AgentID, _ status: AgentStatus, _ failure: TurnFailure?) {
        lastSeen[agent] = Date()
        if lead(agent) != nil {
            if status == .done || status == .idle { leadRested(agent) }
            return
        }
        guard let id = leadID(of: agent) else { return }
        switch status {
        case .working:
            cancelContinuation(agent)
            working.insert(agent)
            continued.insert(agent)
            if let idleSince = workerBecameIdleAt.removeValue(forKey: agent) {
                let idleSeconds = max(0, Date().timeIntervalSince(idleSince))
                schedulingMetrics.workerIdleCount += 1
                schedulingMetrics.totalWorkerIdleSeconds += idleSeconds
                schedulingMetrics.maxWorkerIdleSeconds = max(schedulingMetrics.maxWorkerIdleSeconds, idleSeconds)
            }
            guard let work = lead(id)?.work(of: agent), work.brief == nil, work.state != .working else { return }
            Task { await note(id) { lead, now in lead.workingAgain(agent, at: now) } }
        case .blocked:
            cancelContinuation(agent)
            Task {
                let proof = await verifyCommit(agent, lead: id)
                // The person answers in that thread; the lead can't, so it isn't woken for it.
                do {
                    let changed = try await changeState(id) { lead, state, now in
                        guard !lead.stopped,
                              state.agents.first(where: { $0.id == agent })?.status == .blocked,
                              lead.work(of: agent) != nil else { return false }
                        lead.needsPerson(agent, "Asked you a question in its thread", tellLead: false, at: now)
                        _ = Self.record(proof, for: agent, in: &lead, at: now)
                        return true
                    }
                    if changed, case .verified = proof { pump(id) }
                } catch { ShepherdLog.warning("orchestrator \(id): blocked worker status could not be saved: \(error)") }
            }
        case .done:
            // The matching OrchestratorTurnCompletion arrives beside this status callback, already tied to the exact
            // turn on the server queue. It owns the work transition and report acknowledgement.
            break
        case .idle: break
        }
    }

    /// What the host could prove about a parent's branch. Nil means there is nothing to prove (no branch).
    private enum ParentProof: Sendable {
        /// Its owned checkout is ahead of its recorded start, at `tip`, on `liveBranch`.
        case verified(tip: String, liveBranch: String?)
        /// Its owned checkout has no commit beyond its start.
        case empty
        /// Its checkout is detached or switched away from its recorded branch: holds without releasing.
        case mismatched
        /// Nothing could be proved (no recorded start, no checkout, git failed): never evidence.
        case unprovable
    }

    /// Proves what the thread's branch carries against the commit its checkout actually started from. Git runs off
    /// the main actor against the owned checkout itself, never a possibly renamed or moved branch name — and a
    /// missing start is unprovable, never silently replaced with another base.
    private func verifyCommit(_ agent: AgentID, lead id: AgentID) async -> ParentProof? {
        guard let item = lead(id)?.work(of: agent), let recorded = item.branch else { return nil }
        guard let repo = server.state.spaces.first(where: { $0.id == item.spaceID })?.path,
              let thread = server.state.agents.first(where: { $0.id == agent }),
              let checkout = thread.worktreePath, let start = thread.worktreeBaseCommit else { return .unprovable }
        let proof = await Task.detached(priority: .userInitiated) {
            GitWorktree.verifyCheckout(repo: repo, worktree: checkout, startCommit: start, recordedBranch: recorded)
        }.value
        guard let proof else { return .unprovable }
        if proof.mismatched { return .mismatched }
        return proof.ahead ? .verified(tip: proof.tip, liveBranch: proof.branch) : .empty
    }

    /// Records `proof` on the thread's work: the record follows a live rename, and only a verified tip releases
    /// dependents. The thread's assignment is rechecked — a thread reassigned or gone meanwhile keeps nothing.
    /// Returns whether the proof verified. Callers that surface empty/unprovable set the row's detail themselves.
    private static nonisolated func record(_ proof: ParentProof?, for agent: AgentID, in lead: inout OrchestratorLead, at now: Date) -> Bool {
        guard let proof, lead.work(of: agent) != nil else { return false }
        switch proof {
        case .verified(let tip, let liveBranch):
            if let liveBranch { lead.reconcileBranch(agent, to: liveBranch, at: now) }
            lead.commitVerified(agent, commit: tip)
            return true
        case .empty, .mismatched, .unprovable:
            return false
        }
    }

    private static nonisolated func setDetail(_ detail: String, for agent: AgentID, in lead: inout OrchestratorLead) {
        guard let index = lead.work.firstIndex(where: { $0.threadID == agent }),
              lead.work[index].detail != detail else { return }
        lead.work[index].detail = detail
    }
    private func turnCompleted(_ agent: AgentID, _ completion: OrchestratorTurnCompletion) {
        guard lead(agent) == nil, let id = leadID(of: agent),
              let item = lead(id)?.work(of: agent) else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  completion.matches(await self.server.currentOrchestratorRPCIdentity(agent)) else { return }
            let key = OrchestratorTurnCompletionKey(rpcLifetime: completion.rpcLifetime,
                                                    sequence: completion.turnSequence, completedAt: completion.completedAt)
            if let previous = self.latestCompletion[agent], !key.follows(previous) { return }
            self.latestCompletion[agent] = key
            self.working.remove(agent)
            defer { self.completionProcessed?(agent) }
            guard await self.isCurrentCompletion(agent, completion, lead: id, work: item.id) else { return }
            await self.turnEnded(agent, completion, lead: id, work: item.id)
            guard await self.isCurrentCompletion(agent, completion, lead: id, work: item.id) else { return }
        }
    }

    private func isCurrentCompletion(_ agent: AgentID, _ completion: OrchestratorTurnCompletion,
                                     lead id: AgentID, work workID: Int) async -> Bool {
        let key = OrchestratorTurnCompletionKey(rpcLifetime: completion.rpcLifetime,
                                                sequence: completion.turnSequence, completedAt: completion.completedAt)
        guard latestCompletion[agent] == key, server.orchestratorDesk === self else { return false }
        guard completion.matches(await server.currentOrchestratorRPCIdentity(agent)) else { return false }
        // Recheck desk and assignment after the server-queue await: either can change while it yields.
        guard latestCompletion[agent] == key, server.orchestratorDesk === self, leadID(of: agent) == id,
              let current = lead(id), !current.stopped,
              let item = current.work(of: agent), item.id == workID else { return false }
        return true
    }

    private func turnEnded(_ agent: AgentID, _ completion: OrchestratorTurnCompletion, lead id: AgentID, work workID: Int) async {
        guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
        if lead(id)?.work(of: agent)?.reviews != nil {
            await server.flushReviewReports()
            guard await isCurrentCompletion(agent, completion, lead: id, work: workID),
                  let item = lead(id)?.work(of: agent) else { return }
            if item.reviewStorageFailed == true {
                let server = self.server
                await note(id) { lead, now in
                    guard !lead.stopped, lead.work(of: agent)?.id == workID,
                          completion.matches(server.currentOrchestratorRPCIdentityOnQueue(agent)) else { return }
                    lead.needsPerson(agent, OrchestratorReports.unavailable.description, tellLead: true, at: now)
                }
                guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
                if lead(id)?.stopped == false { tell(id); pump(id) }
                return
            }
            if completion.quotaExhaustion {
                _ = await moveOffLimit(agent, completion, lead: id, work: workID)
                return
            }
            guard completion.failure != nil, item.reviewOperations?.isEmpty == true, item.state == .working else {
                if completion.failure == nil, item.state == .done {
                    await markReportSeen(agent, lead: id, completedStamp: completion.completedAt)
                    guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
                }
                guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
                if lead(id)?.stopped == false { tell(id); pump(id) }
                return
            }
        }
        if completion.quotaExhaustion {
            _ = await moveOffLimit(agent, completion, lead: id, work: workID)
            return
        }
        if let failure = completion.failure {
            let reason = failure.message ?? "Its turn failed."
            if ProviderLimit.isLimit(reason) {
                _ = await moveOffLimit(agent, completion, lead: id, work: workID)
                return
            }
            let server = self.server
            await note(id) { lead, now in
                guard !lead.stopped, lead.work(of: agent)?.id == workID,
                      completion.matches(server.currentOrchestratorRPCIdentityOnQueue(agent)) else { return }
                if let item = lead[workID], item.brief != nil,
                   !lead.started(workID, thread: agent, model: item.model) { return }
                lead.turnFailed(agent, reason, at: now)
            }
        } else {
            let text = completion.assistantText
            let needsArchive = (text?.count ?? 0) > OrchestratorUpdate.textLimit
            guard let assignment = lead(id)?.work(of: agent),
                  assignment.state.isOpen || assignment.awaitingMergedTurn == true else { return }
            // Overlap local git commit verification with GitHub PR refresh for changes;
            // non-change work (e.g. research) never attaches a pull request so skip the gh lookup.
            async let proofTask = verifyCommit(agent, lead: id)
            if assignment.kind == .change {
                // Only the lookup callback distinguishes an authoritative absence from an offline cached result.
                await server.pullRequestLinks?.automaticRefresh(agent)
                guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
                await noting?.value
                guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
            }
            let proof = await proofTask
            guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
            let server = self.server
            let leadBeforeCommit = lead(id)
            // Return only the assignment that actually accepted this exact completion. A
            // prior archive on the same thread never authorizes a later personal reply.
            guard let accepted = try? await changeState(id, { lead, state, now -> OrchestratorWork? in
                guard !lead.stopped, let item = lead.work(of: agent), item.id == workID,
                      completion.matches(server.currentOrchestratorRPCIdentityOnQueue(agent)),
                      let worker = state.agents.first(where: { $0.id == agent }) else { return nil }
                if completion.rpcLifetime != nil || completion.turnSequence != nil {
                    guard worker.completedAt == completion.completedAt,
                          worker.startedBy?.agentID == id, worker.startedBy?.orchestratorWork == workID else { return nil }
                }
                if item.brief != nil, !lead.started(workID, thread: agent, model: item.model) { return nil }
                // A queued or personal input can replace an admitted dispatch on the
                // same thread. Check before writing even the summary to the lead.
                let binding = server.rpcThread(forAgent: agent)?.workerReply
                let authorized = !needsArchive || (binding?.owner == id && binding?.turn == completion.turnSequence)
                guard lead.turnEnded(agent, text: authorized ? text : nil, pullRequest: nil, at: now),
                      let accepted = lead[workID] else { return nil }
                guard !Self.record(proof, for: agent, in: &lead, at: now) else { return accepted }
                // Fallback details explain why followers hold; with no followers the turn's
                // own report stays on the row.
                guard lead.work.contains(where: { $0.after.contains(workID) }) else { return accepted }
                switch proof {
                case .empty: Self.setDetail(OrchestratorWork.noCommitsDetail, for: agent, in: &lead)
                case .mismatched: Self.setDetail(OrchestratorWork.offBranchDetail, for: agent, in: &lead)
                case .unprovable: Self.setDetail(OrchestratorWork.unprovableDetail, for: agent, in: &lead)
                case .verified, .none: break
                }
                return accepted
            }) else { return }
            workerBecameIdleAt[agent] = Date()
            noteUnblockedDependents(for: id, before: leadBeforeCommit, after: lead(id))
            if lead(id)?.stopped == false { pump(id) }
            guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
            if let text, needsArchive, let work = lead(id)?.work(of: agent),
               work.reviews == nil, let archive = accepted.reviewArchive, work.reviewArchive == archive,
               work.reportedAt == accepted.reportedAt, accepted.reportedAt != nil, accepted.reportDigests != nil {
                let store = OrchestratorReports(root: server.store.url.deletingLastPathComponent(), owner: id, archive: archive)
                let saved = await withCheckedContinuation { done in
                    server.reportFiles.async {
                        do {
                            try store.append(reviewer: work.id, thread: agent, target: work.id, head: nil, status: .finished, body: text)
                            done.resume(returning: true)
                        } catch { done.resume(returning: false) }
                    }
                }
                if !saved {
                    await note(id) { lead, _ in
                        guard let index = lead.work.firstIndex(where: { $0.threadID == agent && $0.id == work.id }) else { return }
                        lead.work[index].retirementIssue = OrchestratorReports.missingReport.description
                    }
                }
                guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
            }
            await markReportSeen(agent, lead: id, completedStamp: completion.completedAt)
        }
        guard await isCurrentCompletion(agent, completion, lead: id, work: workID) else { return }
        if lead(id)?.stopped == false { tell(id); pump(id) }
    }

    /// A routine turn is the lead's to read: it leaves the worker out of the person's Done. Only work that still needs
    /// them stays unread (`OrchestratorLead.reportNeedsPerson`). Acknowledges exactly the consumed turn's stamp, captured
    /// when it ended: a newer turn across the awaits above stays unread. Never lowers what was seen.
    private func markReportSeen(_ agent: AgentID, lead id: AgentID, completedStamp: Double?) async {
        guard lead(id)?.reportNeedsPerson(agent) == false, let stamp = completedStamp else { return }
        try? await server.markCompletionSeen(agent, upTo: stamp)
    }

    /// A queued fallback can lose its approval or thread identity after peer receipt. Record the refusal only while
    /// the exact pending assignment still owns the work; Stop, Resume, and a newer assignment therefore win.
    private func fallbackAuthorizationWasRejected(_ id: AgentID, agent: AgentID, assignment: OrchestratorWork, model: String,
                                                  originalModel: String?, confirmedSession: SessionID,
                                                  expectedTurn: OrchestratorRPCIdentity?, reason: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let server = self.server
            let live = await server.enqueueValue { @Sendable in
                (server.rpcThread(forAgent: agent)?.session.id, server.currentThreadModelOnQueue(agent))
            }
            let revoked = self.lead(id)?.fallbackModels.contains(model) != true
            let turn = await server.currentOrchestratorRPCIdentity(agent)
            let turnMatches = expectedTurn.map { turn?.namesSameTurn(as: $0) == true } ?? false
            if revoked, live.0 == confirmedSession, live.1 == model,
               let originalModel, let expectedTurn, let turn, turnMatches {
                let rollbackAuthorization: @Sendable () -> Bool = {
                    guard let current = server.state.agents.first(where: { $0.id == id })?.orchestrator,
                          !current.stopped, current[assignment.id] == assignment,
                          !current.fallbackModels.contains(model),
                          server.rpcThread(forAgent: agent)?.session.id == confirmedSession,
                          server.currentThreadModelOnQueue(agent) == model,
                          server.currentOrchestratorRPCIdentityOnQueue(agent)?.namesSameTurn(as: expectedTurn) == true else {
                        return false
                    }
                    return true
                }
                do {
                    try await server.setThreadModel(agent, to: originalModel, expectedTurnSequence: turn.turnSequence,
                                                    authorization: rollbackAuthorization)
                } catch {
                    ShepherdLog.warning("orchestrator \(id): revoked fallback could not be restored to \(originalModel): \(error)")
                }
            }
            let current = await server.enqueueValue { @Sendable in
                (server.rpcThread(forAgent: agent)?.session.id, server.currentThreadModelOnQueue(agent))
            }
            do {
                let changed = try await self.change(id) { lead, now in
                    guard !lead.stopped, lead[assignment.id] == assignment else { return false }
                    if live.0 != confirmedSession || live.1 != model ||
                        (revoked && current.0 == confirmedSession && current.1 == originalModel),
                       let index = lead.work.firstIndex(where: { $0 == assignment }) {
                        lead.work[index].model = originalModel
                    }
                    let detail = lead.fallbackModels.contains(model)
                        ? "The fallback thread changed before its continuation could start. Check the worker before resuming it."
                        : "The approved fallback was revoked before its continuation could start. Approve another fallback or continue after the limit resets."
                    lead.needsPerson(agent, "\(detail) \(reason)", tellLead: true, at: now)
                    return true
                }
                if changed { self.tell(id) }
            } catch { ShepherdLog.warning("orchestrator \(id): rejected fallback could not be saved: \(error)") }
        }
    }

    /// Goes on with the first model the person approved from another provider. With none, the work waits for them.
    private func moveOffLimit(_ agent: AgentID, _ completion: OrchestratorTurnCompletion,
                              lead id: AgentID, work workID: Int) async -> Bool {
        guard await isCurrentCompletion(agent, completion, lead: id, work: workID),
              let item = lead(id)?.work(of: agent),
              let permit = deliveryFence.permit(for: id) else { return false }
        let server = self.server
        let authorization = deliveryFence.authorization(for: permit)
        var turnFence = await server.currentOrchestratorRPCIdentity(agent)
        guard completion.matches(turnFence) else { return false }
        func stillWanted() async -> Bool {
            guard server.orchestratorDesk === self, authorization() else { return false }
            if let turnFence {
                guard let live = await server.currentOrchestratorRPCIdentity(agent), live.namesSameTurn(as: turnFence) else {
                    return false
                }
            } else if let sequence = completion.turnSequence, await server.currentTurnSequence(agent) != sequence {
                return false
            }
            guard server.orchestratorDesk === self, leadID(of: agent) == id,
                  let current = lead(id), !current.stopped,
                  let currentWork = current.work(of: agent), currentWork.id == workID else { return false }
            return true
        }

        func needsPerson(_ message: String, exactAssignment: OrchestratorWork? = nil) async -> Bool {
            guard await stillWanted() else { return false }
            let server = self.server
            let expectedTurn = turnFence
            await note(id) { lead, now in
                let live = server.currentOrchestratorRPCIdentityOnQueue(agent)
                let matchesTurn = expectedTurn.map { live?.namesSameTurn(as: $0) == true } ?? completion.matches(live)
                guard !lead.stopped, let work = lead.work(of: agent), work.id == workID,
                      exactAssignment.map({ work == $0 }) ?? true,
                      authorization(), matchesTurn else { return }
                if work.brief != nil { _ = lead.started(workID, thread: agent, model: work.model) }
                lead.needsPerson(agent, message, tellLead: true, at: now)
            }
            guard await stillWanted() else { return false }
            if lead(id)?.stopped == false { tell(id); pump(id) }
            return true
        }

        func recordPendingFallback(_ model: String, from expected: OrchestratorWork) async -> OrchestratorWork? {
            do {
                return try await change(id) { lead, now -> OrchestratorWork? in
                    guard !lead.stopped, lead[workID] == expected,
                          lead.started(workID, thread: agent, model: model) else { return nil }
                    lead.pending(agent, "Moved to \(model); waiting for the continuation", at: now)
                    return lead[workID]
                }
            } catch {
                ShepherdLog.warning("orchestrator \(id): fallback assignment could not be saved: \(error)")
                return nil
            }
        }

        // A model fallback is a different assignment; never carry a Fast thread's tier across it.
        if item.speed == .fast || server.state.agents.first(where: { $0.id == agent })?.serviceTier == .fast {
            return await needsPerson("Fast cannot move to another model automatically. Wait for the limit to reset or dispatch new work.")
        }
        let currentModel = server.state.agents.first { $0.id == agent }.flatMap { thread in
            thread.model.flatMap { $0.isEmpty ? nil : (thread.engine ?? .pi).qualified($0) }
        } ?? item.model
        let originalEngine = server.state.agents.first { $0.id == agent }?.engine ?? .pi
        let approvedAtDiscovery = lead(id)?.fallbackModels ?? []
        var discoveredApprovals = approvedAtDiscovery
        var available = await availableFallbackModels(for: discoveredApprovals)
        await fallbackCheckpoint?(.discovered)
        guard await stillWanted() else { return false }
        var attempted = Set<String>()
        while true {
            guard await stillWanted() else { return false }
            guard let liveLead = lead(id), let liveWork = liveLead.work(of: agent), liveWork.id == workID else { return false }
            if liveLead.fallbackModels != discoveredApprovals {
                discoveredApprovals = liveLead.fallbackModels
                available = await availableFallbackModels(for: discoveredApprovals)
                guard await stillWanted() else { return false }
                continue
            }
            let modelNow = server.state.agents.first { $0.id == agent }.flatMap { thread in
                thread.model.flatMap { $0.isEmpty ? nil : (thread.engine ?? .pi).qualified($0) }
            } ?? liveWork.model ?? item.model ?? currentModel
            let next = ProviderLimit.fallbacks(from: liveLead.fallbackModels, off: modelNow, available: available)
                .first(where: { !attempted.contains($0) })
            guard let next else {
                // No model left to try: the worker waits for the person, but a proven
                // commit still releases dependents.
                let proof = await verifyCommit(agent, lead: id)
                guard await stillWanted() else { return false }
                await note(id) { lead, now in
                    guard !lead.stopped, lead.work(of: agent)?.id == workID else { return }
                    _ = Self.record(proof, for: agent, in: &lead, at: now)
                }
                let moved = await needsPerson(OrchestratorText.limitUnmoved)
                if case .verified = proof, moved, lead(id)?.stopped == false { pump(id) }
                return moved
            }
            attempted.insert(next)
            await fallbackCheckpoint?(.beforeSwitch(next))
            guard await stillWanted(), let refreshedLead = lead(id),
                  let refreshedWork = refreshedLead.work(of: agent), refreshedWork.id == workID else { return false }
            // Assignment changes during the checkpoint start this pass over with the live model.
            guard refreshedWork.model == liveWork.model else { continue }
            guard refreshedLead.fallbackModels.contains(next),
                  ProviderLimit.fallbacks(from: refreshedLead.fallbackModels, off: modelNow, available: available).contains(next) else {
                continue
            }
            guard let switchPermit = deliveryFence.switchPermit(for: id, workID: workID,
                                                                 model: next, approved: refreshedLead.fallbackModels) else {
                await fallbackCheckpoint?(.waitingForLeadSave(next))
                guard await stillWanted() else { return false }
                attempted.remove(next)
                await saving?.value
                guard await stillWanted() else { return false }
                continue
            }
            do {
                try await server.setThreadModel(agent, to: next,
                                                expectedTurnSequence: turnFence?.turnSequence ?? completion.turnSequence,
                                                authorization: deliveryFence.authorization(for: switchPermit))
                let actual = await server.currentThreadModel(agent)
                guard actual == next else { return await needsPerson("The fallback model could not be confirmed on the worker thread.") }
                guard let postSwitch = await server.currentOrchestratorRPCIdentity(agent) else { return false }
                if let turnFence {
                    guard postSwitch.completedAt == turnFence.completedAt else { return false }
                    if postSwitch.lifetime == turnFence.lifetime {
                        guard postSwitch.turnSequence == turnFence.turnSequence || postSwitch.turnSequence == 0 else { return false }
                    } else {
                        guard !postSwitch.running else { return false }
                    }
                }
                turnFence = postSwitch
                guard let pendingAssignment = await recordPendingFallback(next, from: refreshedWork) else { return false }
                let confirmedSession = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: agent)?.session.id }
                guard let confirmedSession else {
                    return await needsPerson("Moved to \(next), but the worker session could not be confirmed.", exactAssignment: pendingAssignment)
                }
                let deliveryTurn = turnFence
                let fallbackAuthorization: @Sendable () -> Bool = { [weak self] in
                    guard let liveLead = server.state.agents.first(where: { $0.id == id })?.orchestrator,
                          !liveLead.stopped, liveLead[workID] == pendingAssignment,
                          pendingAssignment.threadID == agent, pendingAssignment.isPending,
                          pendingAssignment.brief == nil, pendingAssignment.model == next,
                          server.rpcThread(forAgent: agent)?.session.id == confirmedSession,
                          server.currentThreadModelOnQueue(agent) == next,
                          deliveryTurn.map({ server.currentOrchestratorRPCIdentityOnQueue(agent)?.namesSameTurn(as: $0) == true })
                            ?? completion.matches(server.currentOrchestratorRPCIdentityOnQueue(agent)) else {
                        Task { @MainActor [weak self] in
                            self?.fallbackAuthorizationWasRejected(id, agent: agent, assignment: pendingAssignment,
                                                                   model: next, originalModel: modelNow,
                                                                   confirmedSession: confirmedSession,
                                                                   expectedTurn: deliveryTurn,
                                                                   reason: "The worker session or model changed.")
                        }
                        return false
                    }
                    guard liveLead.fallbackModels.contains(next) else {
                        Task { @MainActor [weak self] in
                            self?.fallbackAuthorizationWasRejected(id, agent: agent, assignment: pendingAssignment,
                                                                   model: next, originalModel: modelNow,
                                                                   confirmedSession: confirmedSession,
                                                                   expectedTurn: deliveryTurn,
                                                                   reason: "Approve a fallback before the worker continues.")
                        }
                        return false
                    }
                    return true
                }
                func pendingStillWanted() async -> Bool {
                    guard authorization(), server.orchestratorDesk === self,
                          let liveLead = lead(id), !liveLead.stopped,
                          liveLead[workID] == pendingAssignment else { return false }
                    guard await server.enqueueValue({ @Sendable in fallbackAuthorization() }) else { return false }
                    let turnStillCurrent = await server.enqueueValue { @Sendable in
                        deliveryTurn.map { server.currentOrchestratorRPCIdentityOnQueue(agent)?.namesSameTurn(as: $0) == true }
                            ?? completion.matches(server.currentOrchestratorRPCIdentityOnQueue(agent))
                    }
                    if !turnStillCurrent {
                        fallbackAuthorizationWasRejected(id, agent: agent, assignment: pendingAssignment, model: next,
                                                         originalModel: modelNow, confirmedSession: confirmedSession,
                                                         expectedTurn: deliveryTurn,
                                                         reason: "A newer worker turn changed the fallback assignment.")
                        return false
                    }
                    return true
                }
                guard await pendingStillWanted() else { return false }
                await fallbackCheckpoint?(.switched(next))
                guard await pendingStillWanted() else { return false }
                await fallbackCheckpoint?(.beforeDelivery(next))
                guard await pendingStillWanted() else { return false }
                let delivered = await deliver(OrchestratorText.moved(to: next), to: agent,
                                              expectedTurnSequence: deliveryTurn?.turnSequence ?? completion.turnSequence,
                                              additionalAuthorization: fallbackAuthorization).delivered
                if !delivered {
                    guard await pendingStillWanted() else { return false }
                    let liveSession = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: agent)?.session.id }
                    let liveModel = await server.currentThreadModel(agent)
                    if liveSession != confirmedSession || liveModel != next {
                        let restored: OrchestratorWork?
                        do {
                            restored = try await change(id) { lead, now -> OrchestratorWork? in
                                guard !lead.stopped, lead[workID] == pendingAssignment,
                                      let index = lead.work.firstIndex(where: { $0.id == workID }) else { return nil }
                                lead.work[index].model = item.model
                                lead.work[index].detail = "Fallback continuation refused because the worker session or model changed."
                                lead.work[index].updatedAt = now
                                return lead.work[index]
                            }
                        } catch {
                            ShepherdLog.warning("orchestrator \(id): fallback drift could not be saved: \(error)")
                            restored = nil
                        }
                        guard let restored else { return false }
                        return await needsPerson("Fallback continuation refused because the worker session or model changed.",
                                                 exactAssignment: restored)
                    }
                    let reason = lead(id)?.fallbackModels.contains(next) == true
                        ? "Fallback delivery failed. Check the worker thread before resuming the work."
                        : "The approved fallback was revoked before its continuation could start. Approve another fallback or continue after the limit resets."
                    return await needsPerson(reason, exactAssignment: pendingAssignment)
                }
                return true
            } catch {
                ShepherdLog.warning("orchestrator \(id): \(agent) could not move to \(next): \(error)")
                await fallbackCheckpoint?(.candidateFailed(next))
                let afterFailure = await server.enqueueValue { @Sendable in
                    let thread = server.rpcThread(forAgent: agent)
                    return (server.currentOrchestratorRPCIdentityOnQueue(agent), thread?.running == true, thread != nil,
                            server.currentThreadModelOnQueue(agent))
                }
                let completionKey = OrchestratorTurnCompletionKey(rpcLifetime: completion.rpcLifetime,
                                                                  sequence: completion.turnSequence,
                                                                  completedAt: completion.completedAt)
                let completionCurrent = latestCompletion[agent] == completionKey
                let permitCurrent = authorization()
                let deskCurrent = server.orchestratorDesk === self
                let currentLead = lead(id)
                let assignmentCurrent = currentLead?.stopped == false && currentLead?.work(of: agent) == refreshedWork
                if let priorFence = turnFence, let restored = afterFailure.0,
                   restored.lifetime != priorFence.lifetime,
                   restored.completedAt == priorFence.completedAt, !restored.running,
                   (restored.turnSequence == priorFence.turnSequence || restored.turnSequence == 0),
                   assignmentCurrent, afterFailure.3 != next,
                   (server.state.agents.first { $0.id == agent }?.engine ?? .pi) == originalEngine {
                    turnFence = restored
                }
                guard completionCurrent, permitCurrent, deskCurrent, assignmentCurrent, !afterFailure.1 else { return false }
                if afterFailure.2 && afterFailure.3 == modelNow {
                    turnFence = afterFailure.0
                    discoveredApprovals = lead(id)?.fallbackModels ?? []
                    available = await availableFallbackModels(for: discoveredApprovals)
                    guard await stillWanted() else { return false }
                    continue
                }
                return await needsPerson(OrchestratorText.limitUnmoved, exactAssignment: refreshedWork)
            }
        }
        return false
    }

    func pollRemotePulls() async {
        for agent in leads {
            for item in agent.orchestrator?.work ?? [] where item.placement?.remote != nil {
                await refreshRemotePull(agent.id, item.id)
            }
        }
    }

    /// Join status, turn-end and periodic reads. Recheck the receipt inside
    /// the serialized save; a follow-up or Stop can win while gh is running.
    private func refreshRemotePull(_ id: AgentID, _ work: Int) async {
        guard let read = server.pullRequestLinks?.workerRead, let current = lead(id), !current.stopped,
              let item = current[work], let dispatch = item.placement?.remote?.dispatchID,
              let request = RemoteWorkerPull(item) else { return }
        if let active = workerReads[dispatch] { return await active.value }
        let task = Task {
            defer { workerReads[dispatch] = nil }
            let seen = request.read(await read(request.command))
            guard server.orchestratorDesk === self, var preview = lead(id),
                  preview.observeRemotePull(item, seen, at: Date()) else { return }
            if (try? await change(id, { lead, now in lead.observeRemotePull(item, seen, at: now) })) == true,
               seen?.merged == true { pump(id) }
        }
        workerReads[dispatch] = task
        await task.value
    }

    func pullRequestLookupFailed(_ agent: AgentID) {
        guard let id = leadID(of: agent) else { return }
        let previous = noting
        noting = Task {
            await previous?.value
            guard let item = lead(id)?.work(of: agent), item.kind == .change,
                  item.pullRequest?.baseRefName != nil || item.pullRequest?.checks != nil || item.reviewMark?.action == .readyToMerge else { return }
            await note(id) { lead, _ in lead.lookupUnavailable(agent) }
        }
    }

    /// GitHub's word on a worker's pull request, from `PullRequestLinks`. Only a change listens.
    /// Ownership needs a name: only a head matching the owned branch attaches or replaces, and
    /// only a merge of the exact recorded pull request settles wherever the checkout is. A headless
    /// answer never establishes work identity. The thread's link itself is kept regardless.
    func pullRequestSeen(_ agent: AgentID, _ link: ThreadPullRequest?) {
        guard let id = leadID(of: agent) else { return }
        let site = Self.callbackSite(of: agent, on: server)
        let previous = noting
        noting = Task {
            await previous?.value
            guard let item = lead(id)?.work(of: agent), item.kind == .change, item.state != .merged else { return }
            guard let link else {
                // Absence counts only where it was heard: the noting wait may have outlasted the
                // checkout the lookup asked in, so the callback-time site must still hold.
                guard let site, site.branch != nil, let fresh = Self.callbackSite(of: agent, on: server), fresh == site else { return }
                if item.pullRequest != nil { await note(id) { lead, _ in lead.pullRequestAbsent(agent) } }
                return
            }
            let seen = link.orchestratorPull
            let recordedMerge = seen.merged && !link.headRefName.isEmpty
                && item.pullRequest.map({ $0.number == seen.number && $0.url == seen.url }) == true
            if !recordedMerge {
                // Only a head matching the owned branch attaches or replaces: an empty head —
                // however it arrived — never establishes work identity.
                guard let site, let fresh = Self.callbackSite(of: agent, on: server), fresh == site,
                      let branch = fresh.branch, branch == link.headRefName else { return }
            }
            // A head adopts only when the live branch still contains it: a cached head from
            // before a reset must never restore an invalidated commit. A contained new head
            // supersedes the old verified one when it descends from it — or when the old one
            // is gone from the branch, which is recovery, not an overwrite. Anything else
            // (diverged, older, uncontained) fails closed on the recorded evidence.
            var adopt: String? = nil
            let checked = item.verifiedCommit
            if let head = seen.head, GitWorktree.isCommitOID(head), head != checked,
               let branch = item.branch,
               let repo = server.state.spaces.first(where: { $0.id == item.spaceID })?.path {
                let decision = await Task.detached(priority: .userInitiated) {
                    guard GitWorktree.branchContains(repo: repo, branch: branch, commit: head) else { return false }
                    guard let verified = checked else { return true }
                    if !GitWorktree.branchContains(repo: repo, branch: branch, commit: verified) { return true }
                    return GitWorktree.isAncestor(repo: repo, ancestor: verified, commit: head)
                }.value
                if decision { adopt = head }
            }
            // An unchanged pull request with a newly verifiable head still reconciles.
            guard seen != item.pullRequest || seen.merged || adopt != nil else { return }
            let outcome = try? await change(id, { lead, now in
                let merged = lead.pullRequestSeen(agent, seen, at: now)
                // Revalidate after the awaits: same thread on the same branch, and the
                // evidence we checked is still the evidence on record.
                if let adopt, let live = lead.work(of: agent), live.threadID == agent,
                   live.branch == item.branch, live.verifiedCommit == checked {
                    lead.commitVerified(agent, commit: adopt)
                }
                return (merged, lead.work(of: agent)?.verifiedCommit != checked)
            })
            guard let outcome else { return }
            if outcome.0 { await close(agent, of: id) }
            if outcome.0 || outcome.1 { pump(id) }
        }
    }

    /// Where a pull-request callback may act: the checkout and live feature branch the worker sits on.
    /// Captured when the lookup answers and verified again after the noting wait: a move or switch
    /// between them rejects the late mutation. A MainActor state read, never a queue hop.
    private static func callbackSite(of agent: AgentID, on server: SessionServer) -> (cwd: String, branch: String?)? {
        let state = server.state
        guard let agent = state.agents.first(where: { $0.id == agent }) else { return nil }
        let branch: String?
        if PullRequestLinks.isFeatureBranchCheckout(agent, spaces: state.spaces) {
            branch = agent.checkout?.branch ?? agent.worktreeBranch
        } else {
            branch = nil
        }
        return (PullRequestLinks.cwd(of: agent, in: state), branch)
    }

    /// Why closing this checkout would lose work, or nil. Commits another branch here also has are kept by it, so a thread that only
    /// read, or whose work another one builds on, closes in a repository without a remote too.
    nonisolated static func closeBlocker(worktree: String, branch: String, pushedHead: String) throws -> String? {
        guard let reason = try GitWorktree.closeBlocker(worktree: worktree, pushedHead: pushedHead) else { return nil }
        return try GitWorktree.checkedUnreconciledWork(worktree: worktree, branch: branch, otherBranchesKeep: true) == nil ? nil : reason
    }

    /// The same pass runs after delivery, at idle and on the startup tick. Before
    /// receipts were recorded on work rows, merge could silently drop an update.
    /// Only a host-authenticated report after that worker's last turn can fill the gap.
    private func reconcileRetirement(_ id: AgentID, recover: Bool = false) async {
        guard let current = lead(id), !current.stopped else { return }
        // Merge can precede the final callback. Only an already delivered, authenticated
        // report can settle this gap silently. Never synthesize a second wake on restart.
        let merged = current.work.filter { item in
            item.awaitingMergedTurn == true && item.state == .merged && item.pullRequest?.merged == true
                && item.placement == .local && item.reviews == nil && item.threadID != nil
                && item.brief == nil && item.continuation == nil && !item.reviewProtected
                && !current.updates.contains { $0.work == item.id }
        }
        let legacy = current.retirementCandidates.filter { $0.reportedAt == nil } + merged
        if recover, !legacy.isEmpty, let owner = server.state.agents.first(where: { $0.id == id }) {
            let messages = await server.retirementReports(for: owner)
            for item in legacy {
                guard let thread = item.threadID,
                      let worker = server.state.agents.first(where: { $0.id == thread }) else { continue }
                guard worker.startedBy?.agentID == id, worker.startedBy?.orchestratorWork == item.id,
                      worker.spaceID == item.spaceID, worker.status == .idle || worker.status == .done,
                      worker.lastFailure == nil else { continue }
                let end = worker.completedAt
                let receipt = messages.last(where: { row in
                    guard let end, let time = row.timestamp, time >= end,
                          let operation = row.workReportBatch?.id, row.operationID == operation,
                          item.reportReceipt == nil || item.reportReceipt == operation else { return false }
                    return row.workReports.contains {
                        $0.threadID == thread && $0.work == item.id && $0.status == .finished
                            && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && (item.awaitingMergedTurn != true || (item.pullRequest?.number == $0.pullRequestNumber
                                && Date(timeIntervalSince1970: end / 1000) >= item.updatedAt))
                            // While awaiting the callback, existing digests can only prove prior turns.
                            && (($0.clippedSummary == nil && $0.body.count < OrchestratorUpdate.textLimit)
                                || (item.awaitingMergedTurn != true && (item.reviews != nil || item.reportDigests != nil)))
                    }
                })?.workReportBatch?.id
                let issue = "Thread kept: Could not verify the lead received the final report."
                guard receipt != nil || item.retirementIssue != issue else { continue }
                _ = try? await changeState(id) { lead, state, _ in
                    guard !lead.stopped, let index = lead.work.firstIndex(of: item),
                          state.agents.first(where: { $0.id == id })?.effectivePiSessionID == owner.effectivePiSessionID,
                          state.agents.first(where: { $0.id == thread }) == worker,
                          !lead.updates.contains(where: { $0.work == item.id }) else { return }
                    if let receipt, let end {
                        lead.work[index].awaitingMergedTurn = nil
                        lead.work[index].reportReceipt = receipt
                        lead.work[index].reportedAt = Date(timeIntervalSince1970: end / 1000)
                        lead.work[index].retirementIssue = nil
                    } else {
                        lead.work[index].retirementIssue = issue
                    }
                }
            }
        }
        for thread in lead(id)?.retirableThreads ?? [] { await close(thread, of: id) }
    }

    private func close(_ agent: AgentID, of id: AgentID) async {
        guard server.orchestratorDesk === self, let current = lead(id), let work = current.work(of: agent),
              current.retirableThreads.contains(agent), let permit = deliveryFence.permit(for: id),
              let item = server.state.agents.first(where: { $0.id == agent }), item.canHearWork,
              closing.insert(agent).inserted else { return }
        defer { closing.remove(agent) }
        var retirement = AutomaticRetirement(owner: id, work: work, agent: item)
        let issue: String?
        var retained: (path: String, reason: String)?
        do {
            if work.reviews != nil || work.reportDigests != nil {
                guard let archive = work.reviewArchive else { throw OrchestratorReports.missingReport }
                let store = OrchestratorReports(root: server.store.url.deletingLastPathComponent(), owner: id, archive: archive)
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    server.reportFiles.async {
                        do { try store.verifyRetainedFindings(work); done.resume() }
                        catch { done.resume(throwing: work.reviews == nil ? OrchestratorReports.missingReport : OrchestratorReports.unavailable) }
                    }
                }
            }
            if let path = item.worktreePath {
                guard let branch = work.branch, item.worktreeBranch == branch, item.worktreeOriginalBranch == nil,
                      work.spaceID == item.spaceID,
                      let repo = server.state.spaces.first(where: { $0.id == item.spaceID })?.path else {
                    throw OrchestratorRefusal("Checkout ownership changed.")
                }
                let head = work.pullRequest?.merged == true ? work.pullRequest?.head ?? "" : ""
                do {
                    retirement.checkout = try await Task.detached {
                        try GitWorktree.AutomaticClose(repo: repo, path: path, branch: branch, pushedHead: head, policy: .orchestrator,
                                                       createdBefore: work.reportedAt ?? work.updatedAt,
                                                       createdAfter: item.startedBy.map { Date(timeIntervalSince1970: $0.at / 1000) },
                                                       workerIdentity: item.workerCheckoutIdentity)
                    }.value
                } catch let failure as GitWorktree.Failure where failure.contentBlocked {
                    // Ownership proven, contents block disposal: the settled thread still retires from the
                    // sidebar while its checkout and branch stay exactly as they are. The exact path and
                    // reason stay in lead history below. Anything else keeps the thread too.
                    retirement.retained = RetainedCheckout(repo: repo, path: path, branch: branch,
                                                           workerIdentity: item.workerCheckoutIdentity)
                    retained = (path, String(failure.message.prefix(256)))
                }
            }
            let kept = try await server.retireAutomatically(retirement) {
                self.server.orchestratorDesk === self && self.deliveryFence.allows(permit)
            }
            if let retained {
                issue = "Checkout kept: " + retained.reason
            } else {
                issue = kept.map { "Kept local branch " + $0 }
            }
        } catch {
            let reason = (error as? OrchestratorRefusal)?.description ?? error.localizedDescription
            let goneAlready = !server.state.agents.contains { $0.id == agent }
            if goneAlready {
                // The thread retired before disposal failed: keep the exact checkout path with the
                // reason instead of only the reason. A content block already recorded its own.
                if retained == nil, retirement.checkout != nil, let path = item.worktreePath {
                    retained = (path, String(reason.prefix(256)))
                }
            } else {
                // The thread stays, so nothing is retained: its checkout is still its own.
                retained = nil
            }
            let kept = goneAlready ? "Checkout kept: " : "Thread kept: "
            issue = kept + String(reason.prefix(256))
        }
        let gone = !server.state.agents.contains { $0.id == agent }
        if gone { workerBecameIdleAt[agent] = nil }
        guard gone || issue != work.retirementIssue else { return }
        let retainedPath = retained?.path
        await note(id) { lead, now in
            guard let index = lead.work.firstIndex(of: work) else { return }
            lead.work[index].retirementIssue = issue
            if let retainedPath { lead.work[index].retainedCheckoutPath = retainedPath }
            if gone { lead.threadGone(agent, at: now) }
        }
    }

    private enum DeliveryResult {
        case sent
        case refused(String)
        case unavailable

        var delivered: Bool {
            if case .sent = self { return true }
            return false
        }
    }

    /// Writes to a thread, starting its agent first when none runs: after a restart a resting thread has none until someone opens it.
    private func deliver(_ text: String, to id: AgentID, wake: OrchestratorWake? = nil, review: UUID? = nil,
                         expectedTurnSequence: Int? = nil, agentMessage: NativeAgentMessage? = nil,
                         additionalAuthorization: (@Sendable () -> Bool)? = nil) async -> DeliveryResult {
        // Provider fallback and restart continuations are also dispatched review work.
        if review == nil, wake == nil, let owner = leadID(of: id), lead(owner)?.work(of: id)?.reviews != nil {
            let token = UUID()
            do {
                try await change(owner) { lead, _ in try lead.reserveReviewSend(id, token: token) }
                let sent = await deliver(text, to: id, review: token, expectedTurnSequence: expectedTurnSequence,
                                         agentMessage: agentMessage, additionalAuthorization: additionalAuthorization)
                try await change(owner) { lead, now in lead.resolveReviewSend(id, token: token, accepted: sent.delivered, at: now) }
                return sent
            } catch { return .unavailable }
        }
        guard let ownerID = leadID(of: id) ?? (lead(id) == nil ? nil : id),
              let permit = deliveryFence.permit(for: ownerID) else { return .unavailable }
        let authorization = deliveryFence.authorization(for: permit)
        let dispatchAuthorization: @Sendable () -> Bool = { [weak server] in
            guard let server else { return false }
            guard let expectedTurnSequence else { return true }
            return server.currentTurnSequenceOnQueue(id) == expectedTurnSequence
        }
        func stillWanted() async -> Bool {
            guard authorization(), server.orchestratorDesk === self else { return false }
            if let expectedTurnSequence, await server.currentTurnSequence(id) != expectedTurnSequence { return false }
            guard authorization(), server.orchestratorDesk === self,
                  let owner = lead(ownerID), !owner.stopped else { return false }
            if let review, owner.work(of: id)?.reviewSending != review { return false }
            guard let wake else { return true }
            guard let agent = server.state.agents.first(where: { $0.id == id }), let current = agent.orchestrator else { return false }
            return agent.canHearWork && wake.matches(current)
        }
        func additionalAuthorizationHolds() async -> Bool {
            guard let additionalAuthorization else { return true }
            return await server.enqueueValue { @Sendable in additionalAuthorization() }
        }
        guard await stillWanted(), let agent = server.state.agents.first(where: { $0.id == id }) else { return .unavailable }
        let work = leadID(of: id).flatMap { lead($0)?.work(of: id) }
        if let refusal = SpawnSpeed.deliveryRefusal(to: agent, requested: work?.speed, model: work?.model) {
            return .refused(refusal)
        }
        let authorizeDispatch: @Sendable () -> Bool = {
            authorization() && dispatchAuthorization() && (additionalAuthorization?() ?? true)
        }
        if await server.pushMessage(toAgent: id, text: text, agentMessage: agentMessage, wake: wake, review: review,
                                    authorizedBy: ownerID, authorization: authorizeDispatch) { return .sent }
        guard await additionalAuthorizationHolds() else { return .unavailable }
        let session = server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
        let runs = if let session { await server.sessionInfo(sessionID: session)?.isAlive == true } else { false }
        guard await stillWanted() else { return .unavailable }
        if runs, wake != nil || review != nil { return .unavailable } // retry undelivered news on the next idle event or tick
        if !runs { await server.startThreadPi(id, hosting: hosting) }
        // Its extensions connect a moment after it starts. Under the tools' own 30 seconds.
        let deadline = ContinuousClock.now + .seconds(25)
        var retryAttempt = 0
        while ContinuousClock.now < deadline {
            guard await stillWanted(),
                  let live = server.state.agents.first(where: { $0.id == id }) else { return .unavailable }
            if let refusal = SpawnSpeed.deliveryRefusal(to: live, requested: work?.speed, model: work?.model) {
                return .refused(refusal)
            }
            if await server.pushMessage(toAgent: id, text: text, agentMessage: agentMessage, wake: wake, review: review,
                                        authorizedBy: ownerID, authorization: authorizeDispatch) { return .sent }
            guard await additionalAuthorizationHolds() else { return .unavailable }
            try? await Task.sleep(for: Self.deliveryRetryDelay(attempt: retryAttempt))
            retryAttempt += 1
        }
        return .unavailable
    }

    // MARK: Waking the lead

    private var wakingForConsultations: [AgentID: Set<UUID>] = [:]

    /// Same launch as ordinary result delivery, but never inject the question as
    /// a user message. The server binds the live attempt after registration.
    func wakeForConsultation(_ id: AgentID, ticket: UUID) {
        let starting = wakingForConsultations[id] != nil
        wakingForConsultations[id, default: []].insert(ticket)
        guard !starting else { return }
        Task { [weak self] in await self?.drainConsultationWakes(id) }
    }

    private func drainConsultationWakes(_ id: AgentID) async {
        defer { wakingForConsultations[id] = nil }
        // A successful spawn binds all concurrent waiters. A withdrawn ticket
        // cannot authorize a spawn, but must not swallow another worker's wake.
        while let ticket = wakingForConsultations[id]?.popFirst() {
            guard server.orchestratorDesk === self, lead(id)?.stopped == false else { return }
            guard await server.enqueueValue({ self.server.canWakeForConsultation(id, ticket: ticket) }) else { continue }
            await server.startThreadPi(id, hosting: hosting, consultationTicket: ticket)
        }
    }

    /// Tells a resting lead everything new at once. A working one hears when its turn ends, so it is never interrupted by a result.
    func tell(_ id: AgentID, reconcile: Bool = false) {
        let agents = server.state.agents
        guard let agent = agents.first(where: { $0.id == id }), agent.canHearWork,
              let current = agent.orchestrator, !current.stopped else { return }
        guard !current.updates.isEmpty || (reconcile && (!current.awaitingAttention.isEmpty || !current.objectivesAwaitingAttention.isEmpty)),
              telling.insert(id).inserted else { return }
        Task {
            defer { telling.remove(id) }
            let operation = UUID()
            guard let wake = try? await change(id, { lead, _ in
                OrchestratorWake.reserve(&lead, reconcile: reconcile, newID: operation)
            }), let latest = lead(id) else { return }
            let text = wake.report?.text ?? OrchestratorText.reminder(wake.reminders, objectives: wake.objectiveReminders, in: latest, agents: agents)
            guard await deliver(text, to: id, wake: wake).delivered else { return }
            // A failed connection never consumes the reminder. Never acknowledge a replacement or post-Stop row.
            await note(id) { lead, _ in
                wake.acknowledgeNews(in: &lead)
                guard !lead.stopped else { return }
                for index in lead.work.indices where wake.reminders.contains(lead.work[index])
                    && lead.work[index].reminderID == wake.operation {
                    lead.work[index].reminded = true
                }
                for index in lead.objectives.indices where wake.objectiveReminders.contains(lead.objectives[index])
                    && lead.objectives[index].reminderID == wake.operation
                    && lead.objectives[index].stoppedByPerson != true {
                    lead.objectives[index].reminded = true
                }
            }
            Task {
                // Another worker can finish while this batch is in flight. Offer
                // only fresh news once the current delivery has released its gate.
                if let next = lead(id), next.updates.contains(where: { !wake.news.contains($0) }) {
                    tell(id)
                }
                await reconcileRetirement(id)
            }
        }
    }

    private func leadRested(_ id: AgentID) {
        guard let current = lead(id) else { return }
        let hadNews = !current.updates.isEmpty || telling.contains(id)
        if !current.stopped, hadNews { tell(id) }
        Task {
            // The turn may have opened or merged some — the lead opens pull requests for workers without
            // `gh` auth — so watched workers with none recorded are asked too, now and not at the next
            // poll. The same eligibility the poll watches by, asked at once: a slow gh must not hold
            // each worker's lookup behind the last, delaying the cleanup and reconciliation below.
            let watched = PullRequestLinks.watchedWorkers(in: server.state, links: server.pullRequestLinks?.links ?? [:])
            let threads = current.work.filter {
                $0.pullRequest?.merged == false || ($0.pullRequest == nil && $0.threadID.map(watched.contains) == true)
            }.compactMap(\.threadID)
            await withTaskGroup(of: Void.self) { group in
                for thread in threads {
                    group.addTask { await self.server.pullRequestLinks?.automaticRefresh(thread) }
                }
            }
            for item in current.work where item.placement?.remote != nil {
                await refreshRemotePull(id, item.id)
            }
            await noting?.value
            guard let current = lead(id), !current.stopped, current.updates.isEmpty else { return }
            await reconcileRetirement(id)
            // Do not follow news with a second prompt before its turn has started.
            if !hadNews { tell(id, reconcile: true) }
        }
    }

    func cancelContinuations() {
        for attempt in interrupted.values { attempt.cancellation.cancel() }
        interrupted.removeAll()
    }

    private func cancelContinuation(_ worker: AgentID) {
        interrupted.removeValue(forKey: worker)?.cancellation.cancel()
    }

    /// Work whose turn went with the last host: its thread is back but idle, and with nobody watching nothing would continue it.
    func continueInterrupted(after grace: TimeInterval = restartGrace) async {
        guard Date().timeIntervalSince(startedAt) >= grace else { return }
        await withTaskGroup(of: Void.self) { group in
            for (worker, attempt) in interrupted {
                guard let current = lead(attempt.leadID), let item = current.work(of: worker),
                      !item.reviewProtected, item.reviews == nil || current.isCurrentReviewer(item),
                      attempt.matches(server.state), continuing.insert(worker).inserted else { continue }
                group.addTask { @MainActor in
                    defer { self.continuing.remove(worker) }
                    await self.continueWorker(worker)
                }
            }
        }
    }

    private func continueWorker(_ worker: AgentID) async {
        guard var attempt = interrupted[worker], let permit = deliveryFence.permit(for: attempt.leadID) else { return }
        let fenceAuthorization = deliveryFence.authorization(for: permit)
        func wanted(_ candidate: InterruptedWork) -> Bool {
            fenceAuthorization() && server.orchestratorDesk === self && candidate.matches(server.state)
        }
        guard wanted(attempt) else { cancelContinuation(worker); return }
        guard let agent = server.state.agents.first(where: { $0.id == worker }) else { cancelContinuation(worker); return }
        if let refusal = SpawnSpeed.deliveryRefusal(to: agent, requested: attempt.item.speed, model: attempt.item.model) {
            await note(attempt.leadID) { lead, now in
                lead.needsPerson(worker, refusal, tellLead: true, at: now)
            }
            cancelContinuation(worker)
            return
        }
        let live = if let session = attempt.session { await server.sessionInfo(sessionID: session)?.isAlive == true } else { false }
        let saved = await server.enqueueValue { [server] in server.handOffCheckpoint(for: worker) }
        guard wanted(attempt) else { cancelContinuation(worker); return }
        let expectedSession = attempt.session
        let currentGeneration = await server.enqueueValue { [server] () -> String? in
            guard let expectedSession, let thread = server.rpcThread(forAgent: worker),
                  thread.session.id == expectedSession, thread.session.isAlive else { return nil }
            return thread.generation
        }
        guard wanted(attempt) else { cancelContinuation(worker); return }
        if let currentGeneration {
            attempt.generation = currentGeneration
            interrupted[worker] = attempt
        }
        let checkpoint = saved?.sessionID == attempt.conversation ? saved : nil
        if let wake = OrchestratorWake.continuation(attempt),
           await server.enqueueValue({ [server] in
               guard wake.receiptCurrent(on: server, for: worker), let thread = server.rpcThread(forAgent: worker) else { return false }
               return wake.survived(in: thread)
           }) {
            cancelContinuation(worker)
            return
        }
        let queuedContinuation = attempt.item.continuation.map { continuation in
            checkpoint?.items.contains { $0.entry.id == continuation.operation } == true
        } ?? false
        // A paused queue with no consumed receipt is uncertain, even if it contains this operation ID.
        // Keep the queue intact and ask the person before any continuation can be sent.
        if checkpoint?.paused == true || (checkpoint?.attempts ?? 0) >= AgentRecoveryStore.attemptLimit
            || checkpoint?.pending.isEmpty == false || checkpoint?.operationID != nil
            || (checkpoint?.items.isEmpty == false && !queuedContinuation) {
            let original = attempt
            await note(attempt.leadID) { lead, now in
                guard original.matches(lead) else { return }
                lead.needsPerson(worker, "Recovery paused. Check the worker’s last actions and queue before sending a message to continue.",
                                 tellLead: true, at: now)
            }
            cancelContinuation(worker)
            return
        }
        // An unpaused queue already owns this operation. It is not transcript delivery evidence,
        // but it still must not be replayed as a second continuation.
        if queuedContinuation { cancelContinuation(worker); return }
        if attempt.item.continuation == nil {
            let original = attempt, operation = UUID()
            guard let reserved = try? await change(attempt.leadID, { lead, _ in
                original.reserve(in: &lead, operation: operation)
            }) else {
                if !wanted(attempt) { cancelContinuation(worker) }
                return
            }
            attempt.item = reserved
            guard wanted(attempt) else { cancelContinuation(worker); return }
            interrupted[worker] = attempt
        }

        if !live {
            // A dead session can leave a stale generation; only this fenced start may replace it.
            attempt.generation = nil
            interrupted[worker] = attempt
            guard let session = await server.startThreadPi(worker, hosting: hosting, interrupted: attempt) else {
                if !wanted(attempt) { cancelContinuation(worker) }
                return
            }
            attempt.session = session
            guard wanted(attempt) else { cancelContinuation(worker); return }
            interrupted[worker] = attempt
        }
        let deadline = ContinuousClock.now + .seconds(25)
        var retryAttempt = 0
        repeat {
            guard wanted(attempt) else { cancelContinuation(worker); return }
            let expectedSession = attempt.session
            let currentGeneration = await server.enqueueValue { [server] () -> String? in
                guard let thread = server.rpcThread(forAgent: worker), thread.session.id == expectedSession else { return nil }
                return thread.generation
            }
            if let currentGeneration {
                if attempt.generation != currentGeneration {
                    attempt.generation = currentGeneration
                    interrupted[worker] = attempt
                }
            } else {
                guard wanted(attempt) else { cancelContinuation(worker); return }
                return
            }
            guard wanted(attempt), let wake = OrchestratorWake.continuation(attempt) else {
                cancelContinuation(worker)
                return
            }
            let reviewToken = attempt.item.reviews.map { _ in UUID() }
            if let reviewToken {
                do {
                    try await change(attempt.leadID) { lead, _ in
                        try lead.reserveReviewSend(worker, token: reviewToken)
                    }
                } catch {
                    return
                }
            }
            let dispatchAttempt = attempt
            let server = self.server
            let historyWasUnread = await server.enqueueValue { [server] in
                guard let thread = server.rpcThread(forAgent: worker),
                      thread.session.id == dispatchAttempt.session,
                      thread.generation == dispatchAttempt.generation,
                      thread.piSessionID == dispatchAttempt.conversation else { return false }
                return thread.historyUnread
            }
            let dispatchAuthorization: @Sendable () -> Bool = { [server, fence = deliveryFence] in
                guard fence.allows(permit), dispatchAttempt.matches(server.state),
                      let thread = server.rpcThread(forAgent: worker),
                      thread.session.id == dispatchAttempt.session,
                      thread.generation == dispatchAttempt.generation,
                      thread.piSessionID == dispatchAttempt.conversation,
                      thread.isServable, !thread.historyUnread, !thread.paused,
                      !thread.stopRequested, !thread.handOffBegan, !thread.inputOutcomeUnknown else { return false }
                if let reviewToken, !server.state.agents.contains(where: {
                    $0.orchestrator?.work(of: worker)?.expectsReview(reviewToken) == true
                }) { return false }
                return true
            }
            let accepted = await server.pushMessage(toAgent: worker, text: OrchestratorText.interrupted, wake: wake,
                                                    review: reviewToken, authorizedBy: attempt.leadID,
                                                    authorization: dispatchAuthorization)
            if let reviewToken {
                if accepted { try? await reviewDelivered?(worker) }
                try? await change(attempt.leadID) { lead, now in
                    lead.resolveReviewSend(worker, token: reviewToken, accepted: accepted, at: now)
                }
            }
            if accepted {
                cancelContinuation(worker)
                return
            }
            // A live worker can retry on its next idle event. Give a newly started extension time to connect.
            guard !Task.isCancelled else { return }
            guard wanted(attempt) else { cancelContinuation(worker); return }
            let historyStillUnread = await server.enqueueValue { [server] in
                guard let thread = server.rpcThread(forAgent: worker),
                      thread.session.id == dispatchAttempt.session,
                      thread.generation == dispatchAttempt.generation,
                      thread.piSessionID == dispatchAttempt.conversation else { return false }
                return thread.historyUnread
            }
            guard wanted(attempt) else { cancelContinuation(worker); return }
            if historyStillUnread {
                try? await Task.sleep(for: Self.deliveryRetryDelay(attempt: retryAttempt))
                retryAttempt += 1
                continue
            }
            if historyWasUnread { continue }
            guard !live else { return }
            try? await Task.sleep(for: Self.deliveryRetryDelay(attempt: retryAttempt))
            retryAttempt += 1
        } while ContinuousClock.now < deadline
    }

    /// Work resting without a verified commit reconciles from safe evidence: a recorded pull-request head the
    /// live branch still contains is adopted, otherwise its pull request is refreshed once per host run and its
    /// checkout verified. What stays unprovable says so on its row, with what to do — never a silent wait.
    private func reconcileUnverified(_ id: AgentID) async {
        guard let current = lead(id), !current.stopped else { return }
        let candidates = current.work.filter {
            [.inReview, .needsYou].contains($0.state) && $0.branch != nil && $0.verifiedCommit == nil
        }
        guard !candidates.isEmpty else { return }
        for item in candidates where item.pullRequest?.head != nil {
            guard let thread = item.threadID,
                  let head = item.pullRequest?.head, GitWorktree.isCommitOID(head),
                  let branch = item.branch,
                  let repo = server.state.spaces.first(where: { $0.id == item.spaceID })?.path else { continue }
            // A cached head adopts only while the branch contains it: after local ancestry loss
            // the same head comes back every tick and must never restore what was invalidated.
            let contains = await Task.detached(priority: .userInitiated) {
                GitWorktree.branchContains(repo: repo, branch: branch, commit: head)
            }.value
            guard contains else { continue }
            let before = lead(id)
            await note(id) { lead, _ in
                // Revalidate after the await: same thread on the same branch, still unverified.
                guard lead[item.id]?.threadID == thread, lead[item.id]?.branch == branch,
                      lead[item.id]?.verifiedCommit == nil else { return }
                lead.commitVerified(thread, commit: head)
            }
            if lead(id)?[item.id]?.verifiedCommit != nil {
                noteUnblockedDependents(for: id, before: before, after: lead(id))
                pump(id)
            }
        }
        let rest = (lead(id)?.work ?? []).filter {
            [.inReview, .needsYou].contains($0.state) && $0.branch != nil && $0.verifiedCommit == nil && $0.pullRequest?.head == nil
        }
        guard !rest.isEmpty else { return }
        Task {
            for item in rest {
                guard let thread = item.threadID else { continue }
                if refreshedPRs.insert(thread).inserted {
                    await server.pullRequestLinks?.refresh(thread)
                    await noting?.value
                }
                guard let fresh = lead(id)?[item.id], fresh.threadID == thread, fresh.verifiedCommit == nil else { continue }
                let proof = await verifyCommit(thread, lead: id)
                switch proof {
                case .verified:
                    await note(id) { lead, now in
                        guard lead[item.id]?.threadID == thread, lead[item.id]?.verifiedCommit == nil else { return }
                        _ = Self.record(proof, for: thread, in: &lead, at: now)
                    }
                    pump(id)
                case .empty where lead(id)?[item.id]?.detail != OrchestratorWork.noCommitsDetail:
                    await note(id) { lead, _ in Self.setDetail(OrchestratorWork.noCommitsDetail, for: thread, in: &lead) }
                case .mismatched where lead(id)?[item.id]?.detail != OrchestratorWork.offBranchDetail:
                    await note(id) { lead, _ in Self.setDetail(OrchestratorWork.offBranchDetail, for: thread, in: &lead) }
                case .unprovable where lead(id)?[item.id]?.detail != OrchestratorWork.unprovableDetail:
                    await note(id) { lead, _ in Self.setDetail(OrchestratorWork.unprovableDetail, for: thread, in: &lead) }
                case .verified, .empty, .mismatched, .unprovable, .none:
                    break
                }
            }
        }
    }

    /// A pending follow-up or continuation (waiting with a thread, brief consumed) reconciles from
    /// live turn evidence, even with no fresh status or completion event. A working worker reopens
    /// without interruption; a settled turn recovers; an idle worker past the timeout is uncertain
    /// and the lead hears once. Accepted operations are never resent; sends without an operation
    /// are never retried automatically.
    private func reconcilePending(thread: AgentID, item: OrchestratorWork, lead id: AgentID) async {
        guard let current = lead(id), !current.stopped, current[item.id] == item,
              item.isPending, item.brief == nil, item.placement?.remote == nil else { return }
        guard let worker = server.state.agents.first(where: { $0.id == thread }) else {
            await note(id) { lead, now in
                guard !lead.stopped, lead[item.id] == item else { return }
                lead.needsPerson(thread, "Its thread is gone. Inspect the checkout before dispatching new work from its branch.",
                                 tellLead: true, at: now)
            }
            tell(id)
            return
        }
        if let startedBy = worker.startedBy, startedBy.agentID == id,
           startedBy.orchestratorWork != item.id {
            return
        }
        switch worker.status {
        case .working:
            working.insert(thread)
            continued.insert(thread)
            do {
                let changed = try await changeState(id) { lead, state, now in
                    guard !lead.stopped, lead[item.id] == item,
                          state.agents.first(where: { $0.id == thread })?.status == .working else { return false }
                    lead.workingAgain(thread, at: now)
                    return true
                }
                if changed { pump(id) }
            } catch {
                ShepherdLog.warning("orchestrator \(id): pending worker could not be reopened: \(error)")
            }
        case .blocked:
            do {
                let proof = await verifyCommit(thread, lead: id)
                let changed = try await changeState(id) { lead, state, now in
                    guard !lead.stopped, lead[item.id] == item,
                          state.agents.first(where: { $0.id == thread })?.status == .blocked else { return false }
                    lead.needsPerson(thread, "Asked you a question in its thread", tellLead: false, at: now)
                    _ = Self.record(proof, for: thread, in: &lead, at: now)
                    return true
                }
                if changed, case .verified = proof { pump(id) }
            } catch {
                ShepherdLog.warning("orchestrator \(id): blocked pending worker could not be saved: \(error)")
            }
        case .idle, .done:
            let workUpdatedAt = item.updatedAt.timeIntervalSince1970 * 1000
            // lastFailure is retained until the next working/done report, so a bare failure proves
            // nothing about this follow-up — acting on it would re-report a failure the lead already
            // heard, or re-drive a quota fallback. Only a stamp newer than the pending row shows a
            // turn ended for it; anything else waits for the timeout below.
            if worker.completedAt.map({ $0 > workUpdatedAt }) == true {
                await recoverSettled(thread, item: item, worker: worker, lead: id)
                return
            }
            let running = await server.enqueueValue { [server] in
                server.rpcThread(forAgent: thread)?.running == true
            }
            if running {
                working.insert(thread)
                await note(id) { lead, now in
                    guard !lead.stopped, lead[item.id] == item else { return }
                    lead.workingAgain(thread, at: now)
                }
                return
            }
            if let operation = item.continuation?.operation {
                let accepted = await server.enqueueValue { [server] in
                    guard let threadState = server.rpcThread(forAgent: thread) else { return false }
                    return threadState.operationsByEntry.values.contains(operation)
                        || threadState.origins.values.contains { $0.operationID == operation }
                        || threadState.history.contains { $0.operationID == operation }
                }
                if accepted {
                    guard Date().timeIntervalSince(item.updatedAt) > Self.pendingAfter else { return }
                    cancelContinuation(thread)
                    await note(id) { lead, now in
                        guard !lead.stopped, lead[item.id] == item else { return }
                        lead.needsPerson(thread, "The continuation was accepted but no turn started. Inspect the worker thread before retrying.",
                                         tellLead: true, at: now)
                    }
                    tell(id)
                    return
                }
                guard Date().timeIntervalSince(item.updatedAt) > Self.pendingAfter else { return }
                cancelContinuation(thread)
                await note(id) { lead, now in
                    guard !lead.stopped, lead[item.id] == item else { return }
                    lead.needsPerson(thread, "No turn started after the continuation. Delivery is uncertain; inspect the worker thread before retrying.",
                                     tellLead: true, at: now)
                }
                tell(id)
                return
            }
            guard Date().timeIntervalSince(item.updatedAt) > Self.pendingAfter else { return }
            await note(id) { lead, now in
                guard !lead.stopped, lead[item.id] == item else { return }
                lead.needsPerson(thread, "No turn started after the follow-up. Delivery is uncertain; inspect the worker thread before retrying.",
                                 tellLead: true, at: now)
            }
            tell(id)
        }
    }

    /// Once a minute, and as the host starts: work that waited out a restart, deleted threads, quiet ones, and news not delivered yet.
    func tick() async {
        server.queue.async { [server] in server.pruneReviewReports() }
        let agents = Dictionary(server.state.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for leadAgent in leads {
            guard let current = leadAgent.orchestrator else { continue }
            if !current.startable.isEmpty { pump(leadAgent.id) }
            for item in current.work {
                if let remote = item.placement?.remote {
                    if item.followsRemote || item.needsOutcomeValidation || item.state == .stopped || remote.result != nil {
                        await workerChanged(leadAgent.id, remote.dispatchID)
                    }
                    continue
                }
                guard let thread = item.threadID else { continue }
                guard let agent = agents[thread] else {
                    // A live launch still owns the reservation. After restart, a missing worker has no receipt
                    // proving the brief ran, so keep the checkout reference and ask before anyone retries it.
                    if item.brief != nil, item.state == .working || item.isPending {
                        guard startingWork[leadAgent.id]?[item.id] == nil else { continue }
                        do {
                            let changed = try await changeState(leadAgent.id) { lead, _, now in
                                guard lead[item.id] == item else { return false }
                                lead.couldNotStart(item.id, thread: thread,
                                                   "No worker or first-turn receipt was found after restart. Delivery is uncertain; preserve the checkout and inspect before retrying.",
                                                   keepThread: true, at: now)
                                return true
                            }
                            if changed { tell(leadAgent.id) }
                        } catch {
                            ShepherdLog.warning("orchestrator \(leadAgent.id): missing opening could not be saved: \(error)")
                        }
                    } else if item.isPending, item.brief == nil {
                        await reconcilePending(thread: thread, item: item, lead: leadAgent.id)
                    } else if item.state == .needsYou,
                              current.updates.contains(where: { $0.work == item.id }) {
                        // Already surfaced; leave it for the person.
                    } else {
                        await note(leadAgent.id) { lead, now in lead.threadGone(thread, at: now) }
                    }
                    continue
                }
                if item.brief != nil, item.state == .working || item.isPending || item.state == .needsYou {
                    if agent.lastFailure != nil || agent.completedAt != nil {
                        await recoverSettled(thread, item: item, worker: agent, lead: leadAgent.id)
                        continue
                    }
                    if agent.status == .working || agent.status == .blocked {
                        if item.state == .working { working.insert(thread) }
                        continue
                    }
                    guard !current.stopped, startingWork[leadAgent.id]?[item.id] == nil else { continue }
                    let now = Date()
                    await note(leadAgent.id) { lead, _ in
                        guard lead[item.id] == item else { return }
                        lead.couldNotStart(item.id, thread: thread,
                                           "No first-turn receipt was recorded. Delivery is uncertain; inspect the worker thread before retrying.",
                                           keepThread: true, at: now)
                    }
                    tell(leadAgent.id)
                    continue
                }
                if item.isPending, item.brief == nil {
                    await reconcilePending(thread: thread, item: item, lead: leadAgent.id)
                    continue
                }
                if item.state == .working, item.brief == nil, agent.status == .idle || agent.status == .done {
                    let workUpdatedAt = item.updatedAt.timeIntervalSince1970 * 1000
                    if agent.lastFailure != nil || agent.completedAt.map({ $0 > workUpdatedAt }) == true {
                        await recoverSettled(thread, item: item, worker: agent, lead: leadAgent.id)
                    } else if interrupted[thread] == nil && item.continuation == nil {
                        await markContinuationPending(item, thread: thread, lead: leadAgent.id)
                    }
                    continue
                }
                guard !current.stopped, item.state == .working, agent.status != .blocked, !item.reminded,
                      item.reviews == nil || current.isCurrentReviewer(item) else { continue }
                if lastSeen[thread] == nil { lastSeen[thread] = Date() }
                let elapsed = Date().timeIntervalSince(lastSeen[thread, default: Date()])
                let activity = await server.workerActivity(thread)
                switch Self.assessWorkerStall(agentStatus: agent.status, isReview: item.reviews != nil,
                                              wallElapsed: elapsed, activity: activity) {
                case .active:
                    break
                case .quietBuildOrCheckWait:
                    schedulingMetrics.activeToolWaitsSuppressed += 1
                case .stalled(let minutes):
                    schedulingMetrics.stallsSurfaced += 1
                    await note(leadAgent.id) { lead, now in lead.quiet(thread, minutes: minutes, at: now) }
                }
            }
            await reconcileUnverified(leadAgent.id)
            tell(leadAgent.id, reconcile: true)
            pump(leadAgent.id)
            await reconcileRetirement(leadAgent.id, recover: true)
        }
        await continueInterrupted()
    }
}

/// A provider's limit, from the words of a failed turn.
enum ProviderLimit {
    /// Pi and some adapters report only the model ID, while a dispatched assignment retains `provider/id`. Keep the
    /// provider from that assignment when the live ID confirms it; otherwise use the live model as authoritative.
    static func confirmedModel(_ live: String?, requested: String?) -> String? {
        guard let live, !live.isEmpty else { return requested.map(canonical) }
        guard let requested, !requested.isEmpty else { return canonical(live) }
        let actual = AgentEngine.parse(live)
        let assigned = AgentEngine.parse(requested)
        let assignedID = assigned.model.split(separator: "/").last.map(String.init)
        let sameModel = actual.model == assigned.model
            || (!actual.model.contains("/") && assignedID == actual.model)
        return actual.engine == assigned.engine && sameModel ? canonical(requested) : canonical(live)
    }

    static func isLimit(_ message: String) -> Bool {
        message.range(of: #"rate.?limit|usage.?limit|quota|too many requests|\b429\b|resource.?exhausted|out of (usage )?credits"#,
                      options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A limit a harness printed as the turn's last words instead of failing it (Antigravity's "Individual quota
    /// reached. Please upgrade your subscription to increase your limits. Resets in ..."). Only a notice that runs
    /// to the end of the message counts: a worker's own prose can mention quotas and rate limits in passing
    /// ("Fixed handling of Too Many Requests and added tests"), quote them, fence them as examples, report a limit
    /// of its own ("I hit the usage limit, so I stopped here"), or show one mid-message and go on to succeed.
    static func isQuotaExhaustion(_ text: String) -> Bool {
        let lines = noticeLines(text)
        guard !lines.isEmpty else { return false }
        var head = lines.count - 1
        while head > 0, isAntigravityTail(lines[head]) { head -= 1 }
        return isNoticeLine(lines[head])
    }

    private static func isAntigravityTail(_ line: String) -> Bool {
        line.range(of: #"^(please upgrade your subscription\b.*|to increase your limits\.?|increase your limits\.?|resets? in\b.*)$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func noticeLines(_ text: String) -> [String] {
        var lines: [String] = []
        var fence: Character? = nil
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = fence {
                let stripped = line.filter { $0 != " " && $0 != "\t" }
                if stripped.count >= 3, stripped.allSatisfy({ $0 == open }) { fence = nil }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let mark = line.first!
                let rest = line.dropFirst(line.prefix(while: { $0 == mark }).count)
                if !rest.contains(String(repeating: mark, count: 3)) { fence = mark }
                continue
            }
            if !line.isEmpty { lines.append(line) }
        }
        return lines
    }

    private static func isNoticeLine(_ line: String) -> Bool {
        line.range(of: #"^(individual quota reached|quota (reached|exceeded|exhausted)|you('ve| have)? (hit|exceeded)\b.{0,28}\b((usage|rate).?limits?|quota)|(your |the )?usage limits?\b.{0,8}(reached|exceeded|exhausted)|(your |the )?rate limits?\b.{0,8}(reached|exceeded)|too many requests|out of (usage )?credits|(error[\s:]+)?(429[\s:]+)?resource.?exhausted|insufficient[_\s-]?quota)[.!]?$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "anthropic" of "kestrel:anthropic/claude" or "meta" of "muse:meta/muse-spark-1.3".
    static func provider(_ model: String) -> String {
        let bare = AgentEngine.parse(model).model
        return (bare.split(separator: "/").first.map(String.init) ?? bare).lowercased()
    }

    /// Canonicalizes `"pi:provider/id"` to `"provider/id"` while preserving non-Pi harness prefixes.
    static func canonical(_ model: String) -> String {
        let parsed = AgentEngine.parse(model)
        return parsed.engine.qualified(parsed.model)
    }

    /// Validates approved fallback models against the offered multi-harness catalog.
    static func validatedFallbacks(_ models: [String], available: Set<String>) throws(OrchestratorRefusal) -> [String] {
        var normalized: [String] = []
        for model in models {
            let candidate = canonical(model)
            guard available.contains(candidate) else {
                throw OrchestratorRefusal("\(model) is not an available model.")
            }
            normalized.append(candidate)
        }
        return normalized
    }

    /// Eligible fallback models in preference order: available and on a different provider from `currentModel`.
    static func fallbacks(from candidates: [String], off currentModel: String?, available: Set<String>) -> [String] {
        let limited = currentModel.map(provider)
        var seen = Set<String>()
        return candidates.compactMap { candidate in
            let normalized = canonical(candidate)
            guard available.contains(normalized), provider(normalized) != limited, seen.insert(normalized).inserted else { return nil }
            return normalized
        }
    }
}
