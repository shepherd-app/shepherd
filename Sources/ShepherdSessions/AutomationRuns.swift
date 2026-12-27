import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension AgentStartFailure {
    static func missingAutomationFolder(_ message: String) -> Self {
        var failure = Self(message: message, kind: .folderMissing)
        failure.automationAdmission = AutomationStartup(phase: .admissionFailed, delivery: .notSent, recovery: .locateFolder)
        return failure
    }

    static func admission(_ problem: LaunchInventory.Problem, config: NewAgentConfig) -> Self {
        var failure = Self(message: problem.localizedDescription)
        guard config.isAutomation else { return failure }
        let target: AutomationStartup.Recovery? = switch problem {
        case .disabled: .enableHarness
        case .notInstalled: .installHarness
        case .unknownThinking, .unsupportedThinking: .editThinking
        case .invalidModel, .conflictingHarness, .unknownHarness, .incompatible, .ambiguous, .unavailable: .editModel
        case .checking, .noModels: nil // Neither proves that a sign-in will help.
        }
        failure.automationAdmission = AutomationStartup(phase: .admissionFailed, delivery: .notSent, recovery: target,
                                                      engine: config.launchEngine ?? config.model.flatMap { AgentEngine.parseLaunch($0).engine })
        return failure
    }
}

extension AutomationStartup {
    /// A failed receipt is not evidence of exit or non-delivery.
    init(_ status: AgentStartupReceipt.Status, problem: NativeStartProblem.Kind? = nil, engine: AgentEngine? = nil) {
        let phase: Phase = switch status {
        case .pending: .pending
        case .needsInput: .needsInput
        case .ready: .ready
        case .working: .active
        case .handled: .handled
        case .failed: .failed
        case .cancelled: .cancelled
        }
        let recovery: Recovery? = switch problem {
        case .notSignedIn: .signIn
        case .engineMissing, .harnessMissing: .installHarness
        case .folderMissing: .locateFolder
        default: nil
        }
        self.init(phase: phase, delivery: phase == .active || phase == .handled ? .confirmed : .uncertain,
                  recovery: phase == .failed ? recovery : nil, engine: engine)
    }
}

/// The runs of each automation, kept by the server so a remote client can read how the last
/// ones went after their agents are gone (`automation-runs.json` in the support directory,
/// newest `limit` per automation). A run opens when an automation gains an agent and closes
/// when it loses it, or when its pi stops on its own (the agent stays); in between it follows the
/// agent's status. Confined to the server queue,
/// except `openRuns` and `problem`; writes go to disk off it, in order.
///
/// Only a missing file means no history. A file that can't be read (`damage`) is not rewritten:
/// every change is refused and the host starts no run (a run couldn't be recorded, and the live
/// count that gates the next one comes from here) until a re-read is clean again. The check is a
/// read before an atomic rename, not a conditional replace, so an outside editor that saves
/// between the two can still be overwritten.
final class AutomationRunLog: @unchecked Sendable {
    static let limit = 30

    fileprivate struct File: Codable {
        var version = 1
        var runs: [String: [AutomationRun]] = [:]
    }

    let url: URL
    /// Oldest first, by automation.
    private(set) var runs: [AutomationID: [AutomationRun]] = [:]
    let writes = DispatchQueue(label: "shepherd.automation-runs", qos: .utility)
    private let openLock = NSLock()
    /// Makes the writer's last generation check and rename one step against the server's read and
    /// generation bump, so a restore the server saw can't be written over by a writer that checked
    /// earlier. Held only for that check and the rename; the writer reads, encodes and stages its
    /// replacement before taking it. Taken before `openLock`, never the other way round.
    private let fileLock = NSLock()
    /// Where a test can hold the queued writer: after its first generation check, after it staged its
    /// replacement and before the commit, and after it read damage and before it reports it.
    enum WriterPoint { case checked, staged, readDamage }
    var writerPaused: (WriterPoint) -> Void = { _ in }
    private var published: [AutomationID: AutomationRun] = [:]
    private var publishedProblem: String?
    /// Damage the queued writer saw, taken over by the next `refresh` (guarded by `openLock`).
    private var writerDamage: AutomationFileDamage?
    /// Bumped each time the writer or the server finds damage (guarded by `openLock`). A write queued under an
    /// older number was built before that was known and is dropped, so it can't replace a restore.
    private var generation = 0
    /// Why the file can't be read; changes are refused while it is set.
    private var damage: AutomationFileDamage?
    /// The history when the file went bad, written back if the file is then removed. Nil when it
    /// was bad from the start.
    private var lastGood: [AutomationID: [AutomationRun]]?
    /// After every change, on the server queue (`startLocalListener`: this Mac's app reads the runs again).
    var changed: () -> Void = {}

    init(url: URL) {
        self.url = url
        reload()
    }

    /// Startup rereads under workspace ownership, including a retry after another owner stopped.
    func reload() {
        runs = [:]
        damage = nil
        lastGood = nil
        switch PersistedFile<File>.load(from: url) {
        case .loaded(let file): runs = file.history
        case .missing: break
        case .damaged(let original, let error): setDamage(AutomationFileDamage("run history", at: url, original: original, error: error))
        }
        publishProblem()
        publish()
    }

    /// Why the file can't be read, in words to show a person, from any thread. It says the file is
    /// untouched and how to fix it; the log re-reads the file on its own once that's done.
    var problem: String? {
        openLock.withLock { publishedProblem }
    }

    /// The same, after reading the file again (server queue): damage that came up while the host
    /// ran shows here, and so does a repair. `reading: false` reads only while it is damaged, for
    /// the page's frequent reads; a write, a start or a trigger check always reads.
    func recheck(reading: Bool = true) -> String? {
        _ = refresh(reading: reading)
        return problem
    }

    /// Each automation's latest run while it is open, or ended unsettled with its agent kept (its
    /// pi stopped on its own, its thread stays), from any thread without waiting for the server
    /// queue. Published before the state that moved it is broadcast, so a GUI adopting that state
    /// finds its run here.
    var openRuns: [AutomationID: AutomationRun] {
        openLock.withLock { published }
    }

    /// The automation's runs, oldest first, as a client sees them: a run's agent only while
    /// that agent still exists in `state`.
    func runs(for automationID: AutomationID, in state: ShepherdState) -> [AutomationRun] {
        _ = refresh(reading: false)
        let agents = Set(state.agents.map(\.id))
        return (runs[automationID] ?? []).map { run in
            var run = run
            if let agentID = run.agentID, !agents.contains(agentID) { run.agentID = nil }
            return run
        }
    }

    /// Records what moved between two committed states: runs that started (an automation
    /// gained an agent), ended (it lost one), or changed state, and forgets the runs of removed
    /// automations. Saves when anything changed.
    func record(from old: ShepherdState, to new: ShepherdState, now: Date = Date(),
                failure: (Agent) -> String? = { $0.lastFailure }) {
        guard !old.automations.isEmpty || !new.automations.isEmpty else { return }
        let time = now.timeIntervalSince1970
        let before = Dictionary(old.automations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let oldAgents = Dictionary(old.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let agents = Dictionary(new.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var triggered: [AutomationID: [Agent]] = [:]
        for agent in new.agents {
            if let origin = agent.automationOrigin, oldAgents[agent.id]?.automationOrigin == nil {
                triggered[origin.automationID, default: []].append(agent)
            }
        }
        mutate { next in
            for automation in new.automations {
                let previous = before[automation.id]?.agentID
                var list = next[automation.id] ?? []
                if previous != automation.agentID {
                    if let previous, let index = list.lastIndex(where: { $0.agentID == previous }) {
                        if list[index].endedAt == nil {
                            list[index] = Self.closed(list[index], status: oldAgents[previous]?.status, at: time, result: nil)
                        } else {
                            // Its pi stopped on its own and it ended then: only the thread it kept goes now.
                            list[index].agentID = nil
                        }
                    }
                    if let agentID = automation.agentID {
                        let status = agents[agentID]?.status ?? .idle
                        list.append(Self.following(AutomationRun(startedAt: time, result: .running, agentID: agentID),
                                                   status: status, at: time, failure: agents[agentID].flatMap(failure)))
                    }
                } else if let agentID = automation.agentID,
                          let index = list.lastIndex(where: { $0.agentID == agentID && $0.endedAt == nil }),
                          let agent = agents[agentID], agent.status != oldAgents[agentID]?.status {
                    list[index] = Self.following(list[index], status: agent.status, at: time, failure: failure(agent))
                }
                list = Self.recordTriggered(automation, list: list, before: oldAgents, agents: agents,
                                            triggered: triggered[automation.id] ?? [], projects: new.projects, at: time, failure: failure)
                next[automation.id] = Array(list.suffix(Self.limit))
            }
            let kept = Set(new.automations.map(\.id))
            for id in next.keys where !kept.contains(id) { next[id] = nil }
            next = next.filter { !$0.value.isEmpty }
            return next != runs
        }
    }

    /// Triggered runs: a thread an automation started (`Agent.automationOrigin`) opens a run
    /// when it appears and closes when it goes; a run delivered to an existing thread
    /// (`openThreadRun`) closes when that thread settles. Both follow their thread's status and
    /// turn unread when it settles or asks.
    private static func recordTriggered(_ automation: Automation, list: [AutomationRun], before: [AgentID: Agent],
                                        agents: [AgentID: Agent], triggered: [Agent], projects: [Project],
                                        at time: Double, failure: (Agent) -> String?) -> [AutomationRun] {
        var list = list
        // A Project automation's run is a Project task: it follows the task, whose worker may not exist yet.
        let tasks = automation.projectID.map { id in
            Dictionary((projects.first { $0.id == id }?.tasks ?? []).map { ($0.workerAgentID, $0) }, uniquingKeysWith: { _, b in b })
        } ?? [:]
        for index in list.indices where list[index].endedAt == nil {
            guard let agentID = list[index].agentID, agentID != automation.agentID else { continue }
            if let task = tasks[agentID] {
                let previous = list[index]
                var run = previous
                switch task.phase {
                case .queued, .reserved, .running, .unknown: run.result = .running
                case .waiting: run.result = .needsYou
                case .settled, .resolved:
                    run.result = .finished
                    run.settledAt = run.settledAt ?? time
                    run.endedAt = time
                case .failed:
                    run.result = .failed
                    run.failure = task.error
                    run.endedAt = time
                }
                if run.result != previous.result, run.result == .finished || run.result == .needsYou || run.result == .failed { run.unread = true }
                list[index] = run
                continue
            }
            guard let agent = agents[agentID] else {
                list[index] = closed(list[index], status: before[agentID]?.status, at: time, result: nil)
                continue
            }
            let previous = list[index]
            guard before[agentID]?.status != agent.status else { continue }
            if previous.deliveryID != nil {
                // Generic completion is for the thread, not a queued operation.
                // Only a consumed message owns this turn's question.
                if previous.startup?.phase == .active {
                    if agent.status == .blocked {
                        list[index].result = .needsYou
                        list[index].unread = true
                    } else if agent.status == .working {
                        list[index].result = .running
                    }
                }
                continue
            }
            var run = following(previous, status: agent.status, at: time, failure: failure(agent))
            if run.result != previous.result, run.result == .finished || run.result == .needsYou || run.result == .failed { run.unread = true }
            // A run delivered to an existing thread ends with that thread's turn; the thread stays.
            if agent.automationOrigin?.automationID != automation.id, run.result == .finished || run.result == .failed {
                run.endedAt = time
            }
            list[index] = run
        }
        for agent in triggered {
            guard !list.contains(where: { $0.agentID == agent.id }) else { continue }
            let origin = agent.automationOrigin
            list.append(following(AutomationRun(startedAt: time, result: .running, agentID: agent.id,
                                                trigger: origin?.trigger, triggerURL: origin?.triggerURL,
                                                cycleID: origin?.loopStep?.cycleID, step: origin?.loopStep?.step),
                                  status: agent.status, at: time, failure: failure(agent)))
        }
        return list
    }

    /// A run delivered to an existing thread (a `.thread` destination) opens here; it closes when
    /// the thread's turn settles.
    func openThreadRun(_ automationID: AutomationID, agentID: AgentID, trigger: String?, triggerURL: String?, now: Date = Date(), runID: UUID? = nil) {
        mutate { next in
            var list = next[automationID] ?? []
            var run = AutomationRun(id: runID ?? UUID(), startedAt: now.timeIntervalSince1970, result: .running, agentID: agentID,
                                    trigger: trigger, triggerURL: triggerURL)
            run.deliveryID = runID
            if runID != nil { run.startup = AutomationStartup(phase: .pending) }
            list.append(run)
            next[automationID] = Array(list.suffix(Self.limit))
            return true
        }
    }

    /// An admitted follow-up goes alone. Associate the exact operation with the
    /// consuming RPC turn, even when several automations target the same agent.
    @discardableResult
    func delivery(_ operation: UUID, agentID: AgentID, status: DeliveryEvent, now: Date = Date()) -> Bool {
        guard let id = runs.first(where: { $0.value.contains { $0.deliveryID == operation && $0.agentID == agentID } })?.key else {
            return false
        }
        return mutate { next in
            guard var list = next[id],
                  let i = list.firstIndex(where: { $0.agentID == agentID && $0.deliveryID == operation && $0.endedAt == nil }) else { return false }
            var run = list[i]
            switch status {
            case .consumed:
                guard run.startup?.phase == .pending else { return false }
                run.startup = AutomationStartup(.working)
            case .withdrawn:
                guard run.startup?.phase == .pending else { return false }
                run.startup = AutomationStartup(phase: .cancelled, delivery: .notSent)
                run.result = .stopped
                run.endedAt = now.timeIntervalSince1970
            case .refusedNotSent(let message):
                guard run.startup?.phase == .pending else { return false }
                run.startup = AutomationStartup(phase: .failed, delivery: .notSent)
                run.result = .failed
                run.failure = String(message.prefix(500))
                run.unread = true
                run.endedAt = now.timeIntervalSince1970
            case .refused(let message):
                guard run.startup?.phase == .pending else { return false }
                run.startup = AutomationStartup(.failed(message))
                run.result = .failed
                run.failure = String(message.prefix(500))
                run.unread = true
                run.endedAt = now.timeIntervalSince1970
            case .settled(let failure, let stopped):
                guard run.startup?.phase == .active else { return false }
                run.result = stopped ? .stopped : failure == nil ? .finished : .failed
                run.failure = failure.map { String(($0.message ?? "The turn failed.").prefix(500)) }
                run.unread = !stopped
                run.endedAt = now.timeIntervalSince1970
                if !stopped { run.settledAt = run.endedAt }
            }
            list[i] = run
            next[id] = list
            return true
        }
    }

    func ownsDelivery(_ operation: UUID, agentID: AgentID) -> Bool {
        runs.values.contains { list in
            list.contains { $0.deliveryID == operation && ($0.agentID == nil || $0.agentID == agentID) }
        }
    }

    func isPendingDelivery(_ operation: UUID, agentID: AgentID) -> Bool {
        runs.values.contains { list in
            list.contains { $0.deliveryID == operation && $0.agentID == agentID && $0.endedAt == nil && $0.startup?.phase == .pending }
        }
    }

    func automationOwningDelivery(_ operation: UUID) -> AutomationID? {
        runs.first { $0.value.contains { $0.deliveryID == operation } }?.key
    }

    func pendingDeliveries(forAutomation automationID: AutomationID) -> [(operation: UUID, agentID: AgentID)] {
        (runs[automationID] ?? []).compactMap { run in
            guard let operation = run.deliveryID, let agentID = run.agentID,
                  run.endedAt == nil, run.startup?.phase == .pending else { return nil }
            return (operation, agentID)
        }
    }

    enum DeliveryEvent {
        case consumed
        case withdrawn
        case refusedNotSent(String)
        case refused(String)
        case settled(TurnFailure?, stopped: Bool)
    }

    /// A buffered receipt can arrive after a fast turn, exit or restart.
    func startup(_ status: AgentStartupReceipt.Status, automationID: AutomationID, agentID: AgentID,
                 current: AgentStatus, now: Date = Date(), runID: UUID? = nil, evidence: AutomationStartup? = nil,
                 completesCommand: Bool = false) {
        mutate { next in
            guard var list = next[automationID],
                  let index = list.lastIndex(where: { $0.agentID == agentID && (runID == nil || runID == $0.id) }) else { return false }
            var run = list[index]
            let info = evidence ?? AutomationStartup(status)
            // Exit or a fast turn can win the queue race. Preserve the result and
            // attach late evidence only; never reopen a closed or settled attempt.
            guard run.startup?.delivery != .confirmed, run.startup?.phase != .failed,
                  run.startup?.phase != .cancelled, run.result != .interrupted else { return false }
            if run.endedAt != nil || run.settledAt != nil {
                guard info.delivery == .confirmed || (run.result == .failed && info.phase == .failed) else { return false }
                next[automationID]?[index].startup = info
                return true
            }
            run.startup = info
            switch status {
            case .failed(let reason):
                run.failure = String(reason.prefix(500))
                run.result = .failed
                run.endedAt = now.timeIntervalSince1970
                run.unread = true
            case .cancelled:
                run.result = .stopped
                run.endedAt = now.timeIntervalSince1970
            case .needsInput:
                run.result = .needsYou
                run.unread = true
            case .handled:
                if completesCommand {
                    run.result = .finished
                    run.settledAt = now.timeIntervalSince1970
                    run.unread = true
                }
            case .pending, .ready, .working:
                if current != .blocked { run.result = .running }
            }
            guard run != list[index] else { return false }
            list[index] = run
            next[automationID] = list
            return true
        }
    }

    /// The agent's pi stopped on its own: each run of it that had not settled ends as failed with
    /// `failure`. The agent stays (`agentID` is kept, so the run still opens its thread), and
    /// neither Run now nor a trigger waits on a run that is over. A run that already settled
    /// stays finished. True when a run changed.
    @discardableResult
    func agentStopped(_ agentID: AgentID, failure: String, now: Date = Date()) -> Bool {
        let time = now.timeIntervalSince1970
        return mutate { next in
            var changed = false
            for (id, list) in next {
                next[id] = list.map { run in
                    guard run.agentID == agentID, run.endedAt == nil, run.settledAt == nil else { return run }
                    changed = true
                    var run = run
                    run.result = .failed
                    run.failure = String(failure.prefix(500))
                    run.endedAt = time
                    run.unread = true
                    return run
                }
            }
            return changed
        }
    }

    /// A run that never started (its thread or worktree couldn't be made).
    func recordFailure(_ automationID: AutomationID, trigger: String?, triggerURL: String?, message: String, now: Date = Date(), startup: AutomationStartup? = nil) {
        let time = now.timeIntervalSince1970
        mutate { next in
            var list = next[automationID] ?? []
            list.append(AutomationRun(startedAt: time, endedAt: time, result: .failed, trigger: trigger, triggerURL: triggerURL,
                                      unread: true, failure: String(message.prefix(500)), startup: startup))
            next[automationID] = Array(list.suffix(Self.limit))
            return true
        }
    }

    /// Clears unread dots: one run, or every run of a thread the user opened. True when any changed.
    @discardableResult
    func markRead(runID: UUID? = nil, agentID: AgentID? = nil) -> Bool {
        mutate { next in
            var changed = false
            for (id, list) in next {
                next[id] = list.map { run in
                    guard run.unread, run.id == runID || (agentID != nil && run.agentID == agentID) else { return run }
                    changed = true
                    var run = run
                    run.unread = false
                    return run
                }
            }
            return changed
        }
    }

    /// The pull request a run's thread opened. `onlySettledWithout` leaves a run still working, and one that has
    /// its pull request.
    func setPullRequest(agentID: AgentID, url: String, onlySettledWithout: Bool = false) {
        mutate { next in
            var changed = false
            for (id, list) in next {
                next[id] = list.map { run in
                    guard run.agentID == agentID, run.pullRequestURL != url,
                          !onlySettledWithout || (run.settledAt != nil && run.pullRequestURL == nil) else { return run }
                    changed = true
                    var run = run
                    run.pullRequestURL = url
                    return run
                }
            }
            return changed
        }
    }

    /// Closes every run still open: the host is starting, and their agents died with the last
    /// launch. A run that had finished its turn stays finished; any other was interrupted.
    /// Threads in `keeping` (triggered runs, which outlive a relaunch) stay linked to their run.
    func closeOpenRuns(keeping: Set<AgentID> = [], now: Date = Date()) {
        let time = now.timeIntervalSince1970
        mutate { next in
            var changed = false
            for (id, list) in next {
                next[id] = list.map { run in
                    guard run.endedAt == nil else { return run }
                    changed = true
                    var closed = Self.closed(run, status: nil, at: time, result: run.settledAt == nil ? .interrupted : .finished)
                    if let agentID = run.agentID, keeping.contains(agentID) { closed.agentID = agentID }
                    return closed
                }
            }
            return changed
        }
    }

    /// Waits for every write queued so far (the server stopping, and tests).
    func flush() {
        writes.sync {}
    }

    /// An open run following its agent's status.
    static func following(_ run: AutomationRun, status: AgentStatus, at time: Double, failure: String? = nil) -> AutomationRun {
        guard run.result != .failed else { return run }
        var run = run
        switch status {
        case .working: run.result = .running
        case .blocked: run.result = .needsYou
        case .done:
            if let failure {
                run.result = .failed
                run.failure = String(failure.prefix(500))
                run.unread = true
            } else {
                run.result = .finished
            }
            if run.settledAt == nil { run.settledAt = time }
        case .idle:
            // pi starting reports idle before its first turn; after one, idle is still finished.
            run.result = run.settledAt == nil ? .running : .finished
        }
        return run
    }

    /// A run whose agent went away: finished if its agent had finished its turn, else stopped
    /// (or `result`, when the caller knows better).
    static func closed(_ run: AutomationRun, status: AgentStatus?, at time: Double, result: AutomationRunResult?) -> AutomationRun {
        var run = run
        run.endedAt = time
        run.agentID = nil
        if run.result == .failed { return run }
        if let result {
            run.result = result
        } else {
            let finished = status == .done || (status == .idle && run.settledAt != nil)
            run.result = finished ? .finished : .stopped
        }
        return run
    }

    private var writerGeneration: Int { openLock.withLock { generation } }

    private func publish() {
        var open: [AutomationID: AutomationRun] = [:]
        for (id, list) in runs {
            // An ended run that never settled and keeps its agent is one whose pi stopped on its own
            // (`agentStopped`): published so the GUI sees the thread is over, not starting.
            if let run = list.last, run.endedAt == nil || (run.agentID != nil && run.settledAt == nil) { open[id] = run }
        }
        openLock.withLock { published = open }
    }

    /// Applies `change` to a copy of the history and saves it; `change` returns false when it
    /// has nothing to change. False, with nothing changed, while the file is damaged or when
    /// `change` had nothing to do. The disk is checked before the save because it can go bad while
    /// the host runs. If the queued writer found damage meanwhile, the check may have recovered a
    /// restored file under the copy, so `change` is applied again to that history until none is
    /// found, and the write carries the generation its copy was built under. A change that finds
    /// nothing to do never reads the file. `change` runs on a copy and may run more than once.
    @discardableResult
    private func mutate(_ change: (inout [AutomationID: [AutomationRun]]) -> Bool) -> Bool {
        var seen: Int
        var next: [AutomationID: [AutomationRun]]
        repeat {
            seen = writerGeneration
            guard refresh(reading: false) else { return false }
            next = runs
            guard change(&next) else { return false }
            guard refresh(reading: true) else { return false }
        } while writerGeneration != seen
        runs = next
        publish()
        changed()
        writeAll(built: seen)
        return true
    }

    /// Whether the file is readable. While damaged, reads it again and recovers once it is clean:
    /// a file that reads takes over, and a removed one gets the last good history back. When
    /// healthy it reads only if `reading`, and otherwise trusts what is in memory (a save may not
    /// have landed yet).
    private func refresh(reading: Bool) -> Bool {
        if let seen = openLock.withLock({ () -> AutomationFileDamage? in defer { writerDamage = nil }; return writerDamage }), damage == nil {
            lastGood = runs
            setDamage(seen)
        }
        guard damage != nil || reading else { return true }
        // The read and the bump are one step against the writer's final check and rename.
        let loaded = fileLock.withLock { () -> PersistedFile<File> in
            let loaded = PersistedFile<File>.load(from: url)
            if case .damaged = loaded, damage == nil { openLock.withLock { generation += 1 } }
            return loaded
        }
        switch loaded {
        case .loaded(let file):
            guard damage != nil else { return true }
            runs = file.history
        case .missing:
            guard damage != nil else { return true }
            runs = lastGood ?? [:]
            if lastGood != nil { writeAll(built: writerGeneration) }
        case .damaged(let original, let error):
            if damage == nil {
                // The generation was bumped with the read: queued writes predate the damage and must not replace a restore.
                lastGood = runs
            }
            setDamage(AutomationFileDamage("run history", at: url, original: original, error: error))
            return false
        }
        ShepherdLog.info("Automation run history recovered: \(url.path)")
        damage = nil
        lastGood = nil
        publish()
        publishProblem()
        changed()
        return true
    }

    private func setDamage(_ new: AutomationFileDamage) {
        guard new != damage else { return }
        ShepherdLog.error("Automation run history unreadable and left untouched: \(new)")
        damage = new
        publishProblem()
        changed()
    }

    private func publishProblem() {
        let text = damage.map {
            "\($0). Shepherd left the file as it is, so nothing starts and no run is recorded until it reads cleanly. "
                + "Fix the JSON, restore a backup, or move the file aside to start with no history; Shepherd checks again on its own."
        }
        openLock.withLock { publishedProblem = text }
    }

    /// `built` is the generation the history was built under; the write is dropped if the writer has found damage since.
    private func writeAll(built: Int) {
        let file = File(runs: Dictionary(uniqueKeysWithValues: runs.map { ($0.key.rawValue, $0.value) }))
        let url = url
        writes.async { [self] in
            // Built before the writer found damage: the history it holds predates a possible restore.
            guard built == writerGeneration else { return }
            writerPaused(.checked)
            // The file can go bad after the change was accepted, before this write runs. The log
            // learns of it below, so the next change recovers from a restore instead of overwriting it.
            if case .damaged(let original, let error) = PersistedFile<File>.load(from: url) {
                reportDamage(AutomationFileDamage("run history", at: url, original: original, error: error), built: built)
                return
            }
            // Staged off the lock; only the generation check and the rename are serialized with the server.
            let staged = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(file).write(to: staged)
            } catch {
                ShepherdLog.warning("automation runs not saved: \(error)")
                try? FileManager.default.removeItem(at: staged)
                return
            }
            writerPaused(.staged)
            let renamed: Int32? = fileLock.withLock {
                // The server may have found damage, and a restore may have followed, since the first check.
                guard built == writerGeneration else { return nil }
                return rename(staged.path, url.path) == 0 ? 0 : errno
            }
            if renamed != 0 {
                try? FileManager.default.removeItem(at: staged)
                if let renamed { ShepherdLog.warning("automation runs not saved: rename failed (errno \(renamed))") }
            }
        }
    }

    private func reportDamage(_ damaged: AutomationFileDamage, built: Int) {
        ShepherdLog.warning("automation runs not saved: the file is unreadable and was not rewritten")
        writerPaused(.readDamage)
        openLock.withLock {
            // The server may have found this damage meanwhile, recovered and queued changes under a newer generation.
            guard built == generation else { return }
            writerDamage = damaged
            generation += 1
        }
    }
}

extension AutomationRunLog.File {
    var history: [AutomationID: [AutomationRun]] {
        Dictionary(uniqueKeysWithValues: runs.map { (AutomationID(rawValue: $0.key), $0.value) })
    }

    /// Every file this app wrote has `runs` (empty is `{}`), so an object without it is some other
    /// file, not no history. Older files may omit `version`; a present null is damage, not an omission.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.contains(.version) ? c.decode(Int.self, forKey: .version) : 1
        runs = try c.decode([String: [AutomationRun]].self, forKey: .runs)
    }
}
