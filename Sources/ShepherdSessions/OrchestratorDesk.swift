import Foundation
import ShepherdCore
import ShepherdRemote
import ShepherdProtocol

/// Runs every Orchestrator's work (`Agent.orchestrator`): starts a thread per piece of work, each on its own branch in its own
/// worktree, tells the lead when one finishes or needs something, moves work off a limited provider, and closes threads GitHub says
/// are merged. The lead and its workers are ordinary threads, so everything else about them (tools, Stop, limits, recovery after a
/// restart) is what any thread has. Main actor, like the thread hosting it uses; the record lives in state.json.
@MainActor
final class OrchestratorDesk {
    /// Work without a sign of life for this long is mentioned to the lead, once.
    static let quietAfter: TimeInterval = 20 * 60
    static let tickInterval: Duration = .seconds(60)
    /// How long threads get after this host starts to go on by themselves, as ones an update parked do.
    static let restartGrace: TimeInterval = 45

    static let saveAttempts = 10

    /// Held while work is on its way; the server lets go of this as it stops.
    private let server: SessionServer
    private let hosting: ThreadHosting
    /// Threads whose turn was seen running in this host's run: only the end of one of those is news.
    private var working: Set<AgentID> = []
    private var lastSeen: [AgentID: Date] = [:]
    private let startedAt = Date()
    /// Only turns already underway before this host started can need continuation.
    private var interrupted: Set<AgentID> = []
    private var starting: [AgentID: Task<Void, Never>] = [:]
    /// Bounded concurrent worker launches. Claims return at once so a slow opening never holds the pump or a later
    /// dispatch; the launch itself waits here. Main actor only: acquiring suspends, releasing never does.
    private var launchAvailable = OrchestratorDesk.maxConcurrentStarts
    private var launchWaiters: [CheckedContinuation<Void, Never>] = []
    /// A receipt can race both the status extension and process exit. An idle
    /// report alone has no session identity and can belong to a previous attempt.
    struct OpeningEvents {
        var status: (AgentStatus, TurnFailure?)?
        var exited: SessionID?

        func result(boundTo session: SessionID?) -> (AgentStatus, TurnFailure?)? {
            if status?.0 == .done { return status }
            if let exited, exited == session { return (.idle, nil) }
            return status
        }
    }
    private var early: [AgentID: OpeningEvents] = [:]
    /// One persisted limit outcome may be observed by both takeover and the first reconciliation tick.
    private var resolvingLimits: Set<AgentID> = []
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
    private var pumpAgain: Set<AgentID> = []
    private var telling: Set<AgentID> = []
    private var ticker: Task<Void, Never>?
    /// The last change asked for, settled or not.
    private var saving: Task<Void, Never>?
    /// The last word from GitHub, until it is recorded and its thread closed.
    private var noting: Task<Void, Never>?
    /// Test hook fired right after a fallback move is persisted pending, before continuation delivery.
    var beforeFallbackContinuation: (@MainActor () async -> Void)?
    /// Test hook after an opening reports working, before that confirmation is committed to the lead.
    var beforeOpeningCommit: (@MainActor (AgentID) async -> Void)?
    /// Test hook for pausing Stop before its state transaction while a create callback is in flight.
    var beforeStopCommit: (@MainActor () async -> Void)?

    init(server: SessionServer, hosting: ThreadHosting, tookOver: Bool = false) {
        self.server = server
        self.hosting = hosting
        let status = server.onAgentStatus
        server.onAgentStatus = { [weak self] id, now, failure in
            status?(id, now, failure)
            MainActor.assumeIsolated { self?.statusChanged(id, now, failure) }
        }
        let exited = server.onSessionExited
        server.onSessionExited = { [weak self] session, exit in
            exited?(session, exit)
            guard exit.keepsAgent, exit.startProblem != nil else { return }
            MainActor.assumeIsolated { self?.workerExited(session) }
        }
        if tookOver {
            takeOver()
        } else {
            interrupted = Set(leads.flatMap { lead in
                (lead.orchestrator?.work ?? []).filter { $0.state == .working && $0.brief == nil }.compactMap(\.threadID)
            })
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: Self.tickInterval)
            }
        }
    }

    deinit { ticker?.cancel() }

    /// Threads the build before this one was watching. One still in its turn is watched from here; one whose turn ended while the
    /// builds changed over, or while the last one was asking GitHub about it, is heard now: nothing else would ever report it.
    private func takeOver() {
        for agent in leads {
            for item in agent.orchestrator?.work ?? [] {
                guard let thread = item.threadID else { continue }
                guard let worker = server.state.agents.first(where: { $0.id == thread }) else { continue }
                if item.brief == nil {
                    guard item.state == .working else { continue }
                    switch worker.status {
                    case .working, .blocked: working.insert(thread)
                    case .done, .idle:
                        Task { await recoverSettled(thread, item: item, worker: worker, lead: agent.id) }
                    }
                } else if item.state == .working || item.isPending || item.state == .needsYou {
                    // An opening in flight across the handoff: adopt a live turn. On a settled
                    // thread, persisted failure wins over the completion stamp.
                    switch worker.status {
                    case .working, .blocked: working.insert(thread)
                    case .done, .idle:
                        Task { await recoverSettled(thread, item: item, worker: worker, lead: agent.id) }
                    }
                }
            }
        }
    }

    private var leads: [Agent] { server.state.agents.filter { $0.orchestrator != nil } }
    private func lead(_ id: AgentID) -> OrchestratorLead? { server.state.agents.first { $0.id == id }?.orchestrator }
    private func leadID(of thread: AgentID) -> AgentID? { leads.first { $0.orchestrator?.work(of: thread) != nil }?.id }

    /// Changes one lead's record and saves it before anything acts on it. One at a time and in the order asked, so what a later change
    /// says is never undone by an earlier one that was slower to save.
    @discardableResult
    private func change<T: Sendable>(_ id: AgentID, _ body: @escaping @Sendable (inout OrchestratorLead, Date) throws -> T) async throws -> T {
        let now = Date()
        return try await enqueueSave { [server] in
            try await Self.save(id, on: server) { lead, _ in try body(&lead, now) }
        }.value
    }

    /// Reserve the position synchronously, even for callbacks that cannot await persistence.
    func enqueueSave<T: Sendable>(_ operation: @escaping @MainActor () async throws -> T) -> Task<T, Error> {
        let before = saving
        let save = Task { @MainActor in
            await before?.value
            return try await operation()
        }
        saving = Task { _ = await save.result }
        return save
    }

    /// A save that lost to other writes is made again: what a thread did happens once, so dropping it would leave its work standing
    /// still. `body` runs more than once for one save and must decide the same each time, so it is given the time.
    private static func save<T: Sendable>(_ id: AgentID, on server: SessionServer, _ body: @escaping @Sendable (inout OrchestratorLead, ShepherdState) throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await server.commitStateOffQueue { state in
                    guard let index = state.agents.firstIndex(where: { $0.id == id }), var lead = state.agents[index].orchestrator else {
                        throw OrchestratorRefusal("This thread is not an Orchestrator.")
                    }
                    let answer = try body(&lead, state)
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

    /// Order worker events by receipt, not by when a new unstructured task happens to run.
    private func record(_ id: AgentID, notify: Bool = false,
                        _ body: @escaping @Sendable (inout OrchestratorLead, Date, ShepherdState) -> Void) {
        let now = Date()
        _ = enqueueSave { [self] in
            do {
                try await Self.save(id, on: server) { lead, state in body(&lead, now, state) }
                if notify { tell(id) }
            } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
        }
    }

    // MARK: The lead's tools

    func perform(_ request: OrchestratorCall, from id: AgentID) async throws -> String {
        guard let current = lead(id) else { throw OrchestratorRefusal("This thread is not an Orchestrator.") }
        switch request {
        case .status(let work):
            if let work {
                guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
                return OrchestratorText.detail(item, in: current, agents: server.state.agents, lastMessage: item.threadID.flatMap(server.lastAssistantText))
            }
            return OrchestratorText.board(current, agents: server.state.agents, spaces: server.state.spaces.filter { !$0.hidden }, home: server.state.agents.first { $0.id == id }?.spaceID)
        case .dispatch(let drafts):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            let state = server.state
            guard let sender = state.agents.first(where: { $0.id == id }) else { throw OrchestratorRefusal("The lead is gone.") }
            let home = sender.spaceID
            var ready: [(work: OrchestratorWork.Draft, after: [String])] = []
            for draft in drafts {
                let space = try Self.space(draft.project, home: home, in: state)
                var model = draft.model
                var thinking = draft.thinking
                if draft.speed == .fast {
                    model = model ?? sender.model.map { (sender.engine ?? .pi).qualified($0) } ?? hosting.defaults().model
                    thinking = thinking ?? hosting.defaults().thinking
                }
                ready.append((.init(title: draft.title, brief: draft.brief, kind: draft.kind ?? .change, spaceID: space, model: model,
                                    thinking: thinking, speed: draft.speed, reviews: draft.reviews), draft.after ?? []))
            }
            guard !ready.isEmpty else { throw OrchestratorRefusal("Name at least one piece of work.") }
            // Dry-run even dependency and review accounting before the first confirmation.
            let pinned = ready.contains { $0.work.speed == .fast }
            var preview = current
            if pinned { _ = try preview.dispatch(ready, at: Date()) }
            for index in ready.indices where ready[index].work.speed == .fast {
                guard let model = ready[index].work.model else { throw OrchestratorRefusal("Fast requires a pinned model.") }
                ready[index].work.model = try await server.spawnModel(model).get()
                try await server.validateFastSpawn(model: ready[index].work.model)
            }
            let asked = ready
            preview = current
            let proposed = pinned ? try preview.dispatch(asked, at: Date()) : []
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
            let (made, approved) = try await change(id) { lead, now -> ([OrchestratorWork], [(OrchestratorWork, Approval)]) in
                guard !lead.stopped else {
                    throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.")
                }
                var next = lead
                let numbers = try next.dispatch(asked, at: now)
                let items = numbers.compactMap { next[$0] }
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
                return (items, carry)
            }
            for (item, scope) in approved {
                approvals[id, default: [:]][item] = scope
            }
            pump(id)
            return "Dispatched " + made.map { item in
                "W\(item.id) \(item.title)" + (item.after.isEmpty ? "" : " (after " + item.after.map { "W\($0)" }.joined(separator: ", ") + ")")
            }.joined(separator: "; ")
                + ". You will be told when each finishes. Don't poll: end your turn unless you have more to dispatch or tell the person."
        case .send(let work, let text):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
            guard let thread = item.threadID else { throw OrchestratorRefusal("W\(work) has no thread to write to. Dispatch new work instead.") }
            let name = server.state.agents.first { $0.id == id }?.name ?? "Orchestrator"
            guard starting[thread] == nil, !item.isPending else { throw OrchestratorRefusal("W\(work) is still starting. Wait for its update.") }
            if item.state != .working {
                try await change(id) { lead, now in lead.pending(thread, "Waiting for follow-up turn", at: now) }
            }
            switch await deliver(AgentMessageFraming.framed(from: name, text), to: thread) {
            case .sent:
                break
            case .refused(let reason):
                if item.state != .working {
                    await note(id) { lead, now in lead.needsPerson(thread, reason, tellLead: true, at: now) }
                    tell(id)
                }
                throw OrchestratorRefusal("W\(work): \(reason)")
            case .unavailable:
                if item.state != .working { await startFailed(work, thread, id, "Follow-up delivery failed.") }
                throw OrchestratorRefusal("W\(work)'s thread could not be started, so it did not get this. Try again in a moment, or dispatch new work from its branch.")
            }
            lastSeen[thread] = Date()
            return "Sent to W\(work)."
        case .finish(let work, let outcome, let note):
            guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
            let state: OrchestratorWork.State = switch outcome { case .done: .done; case .needsYou: .needsYou; case .stopped: .stopped }
            if state == .done, item.pullRequest.map({ !$0.merged }) == true {
                throw OrchestratorRefusal("W\(work)'s pull request #\(item.pullRequest?.number ?? 0) is not merged. Merge it, or finish it as stopped or needs_you.")
            }
            try await change(id) { lead, now in try lead.settle(work, state, note: note, at: now) }
            if state != .needsYou, let thread = item.threadID {
                starting[thread]?.cancel()
                if state == .stopped { server.stopThread(thread) }
                await close(thread, of: id)
            }
            pump(id)
            return "W\(work) is \(OrchestratorText.word(state))."
        case .review(let work, let head, let action, let evidence, let proof):
            guard !current.stopped, let thread = current[work]?.threadID,
                  let fresh = await server.pullRequestLinks?.freshPull(thread)?.orchestratorPull else {
                throw OrchestratorRefusal("Cannot confirm the PR head with GitHub. Check status before retrying.")
            }
            await noting?.value
            try await change(id) { lead, now in
                guard lead[work]?.pullRequest == fresh else { throw OrchestratorRefusal("PR changed. Check status again.") }
                try lead.markReview(work, head: head, action: action, evidence: evidence, proof: proof, at: now)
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
        let beforeCommit = beforeStopCommit
        let now = Date()
        let save: Task<(threads: [AgentID], pending: [AgentID]), Error> = enqueueSave { [server] in
            if let beforeCommit { await beforeCommit() }
            return try await Self.save(id, on: server) { lead, state in
                let pending = lead.work.compactMap(\.threadID)
                let bound = Set(state.agents.map(\.id))
                return (threads: lead.stop(bound: bound, at: now), pending: pending)
            }
        }
        let result = try await save.value
        approvals[id] = nil
        for thread in result.pending { starting[thread]?.cancel() }
        for thread in result.threads { working.remove(thread); server.stopThread(thread) }
        server.stopThread(id)
    }

    func resume(_ id: AgentID) async throws {
        let interrupted = try await change(id) { lead, now in lead.resume(at: now) }
        pump(id)
        if !interrupted.isEmpty { _ = await deliver(OrchestratorText.resumed(interrupted), to: id) }
    }

    /// The person clears settled history: only merged, done and stopped rows no open work references go.
    func clearPastWork(_ id: AgentID) async throws {
        _ = try await change(id) { lead, _ in lead.clearPastWork() }
    }

    /// The person wrote to a stopped Orchestrator: it may dispatch what they ask for now. What they stopped stays stopped.
    func personWrote(to id: AgentID) {
        guard lead(id)?.stopped == true else { return }
        Task { await note(id) { lead, _ in lead.stopped = false } }
    }

    // MARK: Starting work

    /// Starts what may start. One pass at a time per lead; a request during one runs another after it.
    func pump(_ id: AgentID) {
        guard pumping.insert(id).inserted else { pumpAgain.insert(id); return }
        Task {
            await startWork(id)
            pumping.remove(id)
            if pumpAgain.remove(id) != nil { pump(id) }
        }
    }

    /// Launches that run side by side: everything startable still starts, in waves, but no more than this many
    /// thread/worktree creations run at once, so dispatching a dozen independent items doesn't stampede git worktree
    /// locks and hook sockets. Only launches are bounded — how many workers run is still the Orchestrator's to decide.
    static let maxConcurrentStarts = 4

    private func startWork(_ id: AgentID) async {
        let batch = approvals.removeValue(forKey: id)
        guard !server.drainsForUpdate, let current = lead(id) else { return }
        let next = current.startable
        await withTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for item in next {
                if inFlight >= Self.maxConcurrentStarts {
                    _ = await group.next()
                    inFlight -= 1
                }
                let approval = batch?[item]
                group.addTask { await self.start(item, for: id, approval: approval) }
                inFlight += 1
            }
        }
    }

    private func start(_ item: OrchestratorWork, for id: AgentID, approval: Approval?) async {
        guard let sender = server.state.agents.first(where: { $0.id == id }), let current = sender.orchestrator else { return }
        let space = server.state.spaces.first { $0.id == item.spaceID }
        let thread = AgentID()
        let branch = space.flatMap { GitWorktree.isRepo($0.path) ? "orchestrator/w\(item.id)-\(GitWorktree.generatedBranch())" : nil }
        do {
            guard try await change(id, { lead, now in
                guard lead[item.id] == item else { return false }
                return lead.claim(item.id, thread: thread, branch: branch, at: now)
            }) else { return }
        } catch {
            // Still waiting, so the next tick tries again.
            ShepherdLog.warning("orchestrator \(id): W\(item.id) could not be claimed: \(error)")
            return
        }
        guard let assignment = lead(id)?[item.id], assignment.threadID == thread else { return }
        lastSeen[thread] = Date()
        starting[thread] = Task {
            defer {
                starting[thread] = nil
                early[thread] = nil
            }
            await launch(item, thread: thread, branch: branch, space: space, sender: sender, current: current,
                         assignment: assignment, approval: approval)
        }
    }

    private func acquireLaunchSlot() async {
        if launchAvailable > 0 { launchAvailable -= 1; return }
        await withCheckedContinuation { launchWaiters.append($0) }
    }

    private func releaseLaunchSlot() {
        guard !launchWaiters.isEmpty else { launchAvailable += 1; return }
        launchWaiters.removeFirst().resume()
    }

    private func launch(_ item: OrchestratorWork, thread: AgentID, branch: String?, space: Space?, sender: Agent,
                        current: OrchestratorLead, assignment: OrchestratorWork, approval: Approval?) async {
        let id = sender.id
        do {
            guard !Task.isCancelled, lead(id)?[item.id]?.isPending == true else { return }
            guard let space else { throw OrchestratorRefusal("Its project was removed from Shepherd.") }
            guard let create = server.onRemoteCreateAgent else { throw OrchestratorRefusal("This Mac can't start threads right now.") }
            let defaults = hosting.defaults()
            let model = item.model ?? sender.model.map { (sender.engine ?? .pi).qualified($0) } ?? defaults.model
            let scope = Approval(item, in: current, cwd: space.path)
            let prompt = OrchestratorText.brief(item, in: current)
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
            request.serviceTier = item.speed
            request.name = item.title
            request.agentID = thread
            request.orchestratorCreationAuthorization = { state in
                guard let lead = state.agents.first(where: { $0.id == id })?.orchestrator else { return false }
                return !lead.stopped && lead[assignment.id] == assignment
            }
            request.startedBy = StartedBy(agentID: id, agentTitle: sender.name, at: Date().timeIntervalSince1970 * 1000, depth: sender.threadDepth + 1,
                                          asksFirst: server.startsAskingThreads(sender, in: server.state))
            request.worktreeBranch = branch
            if let head = item.reviewingHead {
                guard branch != nil, GitWorktree.isCommitOID(head), let latest = lead(id), latest.isCurrentReviewer(item) else {
                    throw OrchestratorRefusal("Cannot create a pinned checkout for this review. Refresh the pull request.")
                }
                // Use the object, never the worker's moving (possibly unpushed) local branch.
                request.requiredReviewHead = head
                request.worktreeBase = head
                request.worktreeFetchFirst = false
            } else if branch != nil { request.worktreeBase = current.base(of: item) }
            // An earlier worker's branch is local, so work that follows it needs no push and no merge.
            guard let receipt = try await createWorker(request, create: create, item: item, thread: thread, id: id, model: model) else { return }
            let agent = server.state.agents.first { $0.id == thread }
            let admitted = agent?.model.map { (agent?.engine ?? .pi).rawValue + ":" + $0 }
            await note(id) { lead, _ in lead.admitted(item.id, thread: thread, model: admitted) }
            await followOpening(receipt, item: item, thread: thread, lead: id, admitted: admitted)
        } catch {
            let reason = (error as? RemoteCreateAgentError)?.message ?? String(describing: error)
            await startFailed(item.id, thread, id, reason)
        }
    }

    /// Creates the worker thread under the launch bound; the opening is followed after the slot is free, so a slow one
    /// never starves other launches. Throws without recording; the caller fails the work. Nil when stopped meanwhile.
    private func createWorker(_ request: RemoteCreateAgentRequest,
                              create: @escaping (RemoteCreateAgentRequest, @escaping (Result<AgentID, RemoteCreateAgentError>) -> Void) -> Void,
                              item: OrchestratorWork, thread: AgentID, id: AgentID, model: String?) async throws -> AgentStartupReceipt? {
        await acquireLaunchSlot()
        defer { releaseLaunchSlot() }
        // Stop during the slot wait must prevent creation: revalidate cancellation and the claim at the boundary.
        guard !Task.isCancelled, lead(id)?[item.id]?.threadID == thread else { return nil }
        let created = try await withCheckedThrowingContinuation { (done: CheckedContinuation<AgentID, Error>) in
            create(request) { done.resume(with: $0.mapError { $0 as Error }) }
        }
        guard !Task.isCancelled, created == thread, lead(id)?[item.id]?.threadID == thread else {
            server.stopThread(created)
            return nil
        }
        guard let receipt = server.takeStartupReceipt(for: thread) else {
            // A missing receipt is no evidence of a start: fail safe without relaunching.
            await startFailed(item.id, thread, id, "The opening was not confirmed. Delivery is uncertain.")
            return nil
        }
        return receipt
    }

    /// A cancellable wait for the opening's confirmed turn. Stop and finish end it; anything else it reports ends it.
    private func followOpening(_ receipt: AgentStartupReceipt, item: OrchestratorWork, thread: AgentID, lead id: AgentID, admitted: String?) async {
        await server.followChild(receipt, hosting: hosting, wanted: {
            !Task.isCancelled && self.lead(id)?[item.id]?.threadID == thread
        }) { status in
                switch status {
                case .pending:
                    if self.lead(id)?[item.id]?.state == .needsYou {
                        await self.note(id) { lead, now in lead.pending(thread, "Starting thread", at: now) }
                    }
                case .needsInput:
                    await self.note(id) { lead, now in
                        lead.needsPerson(thread, "Answer the startup question in the worker thread.", tellLead: true, at: now)
                    }
                    self.tell(id)
                case .handled:
                    await self.note(id) { lead, now in lead.handled(thread, model: admitted, at: now) }
                    self.tell(id)
                    self.pump(id)
                case .working:
                    if let hook = self.beforeOpeningCommit { await hook(thread) }
                    let started = await self.confirmOpening(item: item, thread: thread, lead: id, model: admitted)
                    guard started, self.lead(id)?[item.id]?.state == .working else { return }
                    self.working.insert(thread)
                    self.starting[thread] = nil
                    if let events = self.early.removeValue(forKey: thread),
                       let (last, failure) = events.result(boundTo: Self.boundSession(thread, in: self.server.state)) {
                        if last == .idle, let session = events.exited {
                            self.stoppedBeforeCompletion(thread, session: session, lead: id)
                        } else { self.statusChanged(thread, last, failure) }
                    }
                case .failed(let reason):
                    let state = self.server.state
                    let worker = state.agents.first { $0.id == thread }
                    await self.openingFailed(item.id, thread, id, reason,
                                             session: Self.boundSession(thread, in: state),
                                             completion: worker?.completedAt)
                case .cancelled, .ready:
                    await self.startFailed(item.id, thread, id, "Opening turn cancelled.")
                }
            }
    }

    private func startFailed(_ work: Int, _ thread: AgentID, _ id: AgentID, _ reason: String) async {
        let keep = server.state.agents.contains { $0.id == thread }
        let action = keep ? "Inspect the worker thread before retrying." : "Check the model and project, then dispatch again."
        await note(id) { lead, now in
            lead.couldNotStart(work, thread: thread, "\(reason) \(action)", keepThread: keep, at: now)
        }
        tell(id)
    }

    /// The first-turn receipt may race a durable completion or failure. Commit only while the
    /// claimed opening still belongs to this worker and no settled outcome has superseded it.
    private func confirmOpening(item: OrchestratorWork, thread: AgentID, lead id: AgentID, model: String?) async -> Bool {
        let now = Date()
        do {
            return try await enqueueSave { [server] in
                try await Self.save(id, on: server) { lead, state in
                    guard let work = lead[item.id], work.threadID == thread,
                          [.waiting, .needsYou, .working].contains(work.state),
                          let worker = state.agents.first(where: { $0.id == thread }),
                          worker.lastFailure == nil, worker.completedAt == nil else { return false }
                    return lead.started(item.id, thread: thread, model: model)
                }
            }.value
        } catch {
            ShepherdLog.warning("orchestrator \(id): opening confirmation could not be saved: \(error)")
            return false
        }
    }

    /// Reconcile a settled worker from the durable agent record. `lastFailure` is written
    /// independently of status and may coexist with `completedAt`; it is the outcome.
    private func recoverSettled(_ thread: AgentID, item: OrchestratorWork, worker: Agent, lead id: AgentID) async {
        if let reason = worker.lastFailure {
            if ProviderLimit.isLimit(reason) {
                await moveOffLimit(thread, lead: id, session: Self.boundSession(thread, in: server.state),
                                   completion: worker.completedAt)
            } else {
                let session = Self.boundSession(thread, in: server.state)
                let completedAt = worker.completedAt
                let status = worker.status
                let now = Date()
                do {
                    let saved = try await enqueueSave { [server] in
                        try await Self.save(id, on: server) { lead, state in
                            guard let current = state.agents.first(where: { $0.id == thread }),
                                  current.lastFailure == reason, current.completedAt == completedAt,
                                  current.status == status, current.status == .done || current.status == .idle,
                                  Self.boundSession(thread, in: state) == session,
                                  lead[item.id] == item else { return false }
                            if item.brief != nil {
                                if completedAt == nil {
                                    lead.couldNotStart(item.id, thread: thread,
                                                       "\(reason) Inspect the worker thread before retrying.", keepThread: true, at: now)
                                    return true
                                }
                                guard lead.started(item.id, thread: thread, model: item.model) else { return false }
                            }
                            lead.turnFailed(thread, reason, at: now)
                            return true
                        }
                    }.value
                    if saved {
                        tell(id)
                        pump(id)
                    }
                } catch { ShepherdLog.warning("orchestrator \(id): settled failure could not be saved: \(error)") }
            }
            return
        }
        if let stamp = worker.completedAt {
            await turnEnded(thread, lead: id, completedStamp: stamp)
        }
    }

    private func openingFailed(_ work: Int, _ thread: AgentID, _ id: AgentID, _ reason: String,
                               session: SessionID?, completion: Double?) async {
        if ProviderLimit.isLimit(reason) {
            await moveOffLimit(thread, lead: id, session: session, completion: completion)
        } else {
            await startFailed(work, thread, id, reason)
        }
    }

    // MARK: What threads do

    nonisolated private static func boundSession(_ thread: AgentID, in state: ShepherdState) -> SessionID? {
        guard let agent = state.agents.first(where: { $0.id == thread }), let pane = agent.paneID else { return nil }
        return state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: pane)?.sessionID
    }

    private func workerExited(_ session: SessionID) {
        // Only the pane that still owns this process may be failed. A stopped
        // first attempt must not poison its replacement on the same thread.
        let state = server.state
        guard !starting.isEmpty || !working.isEmpty,
              let thread = state.tabs.lazy.compactMap({ tab in
                  tab.layout.leaves.first(where: { $0.sessionID == session })?.agentID
              }).first, Self.boundSession(thread, in: state) == session else { return }
        if starting[thread] != nil {
            early[thread, default: OpeningEvents()].exited = session
        } else if let id = leadID(of: thread) {
            stoppedBeforeCompletion(thread, session: session, lead: id)
        }
    }

    private func stoppedBeforeCompletion(_ thread: AgentID, session: SessionID, lead id: AgentID) {
        // A real done already consumed this turn. Otherwise wait behind workingAgain
        // and recheck the pane in the snapshot replayed at commit, including retries.
        guard working.remove(thread) != nil else { return }
        record(id, notify: true) { lead, now, state in
            guard Self.boundSession(thread, in: state) == session,
                  let item = lead.work(of: thread), item.state == .working || item.state == .needsYou else { return }
            lead.couldNotStart(item.id, thread: thread,
                               "Worker stopped before reporting completion. Inspect the worker thread before retrying.",
                               keepThread: true, at: now)
        }
    }

    private func statusChanged(_ agent: AgentID, _ status: AgentStatus, _ failure: TurnFailure?) {
        lastSeen[agent] = Date()
        if lead(agent) != nil {
            if status == .done || status == .idle { leadRested(agent) }
            return
        }
        guard let id = leadID(of: agent) else { return }
        // Extension status can race pane binding. Only the opening receipt may
        // confirm the first turn; replay a fast end after its record commits.
        if starting[agent] != nil {
            if status != .idle { early[agent, default: OpeningEvents()].status = (status, failure) }
            return
        }
        let snapshot = server.state
        guard let session = Self.boundSession(agent, in: snapshot) else { return }
        switch status {
        case .working:
            working.insert(agent)
            interrupted.remove(agent)
            // A preceding blocked report may still be saving. Only the serialized
            // mutation knows whether this is a duplicate or a resume.
            record(id) { lead, now, state in
                guard Self.boundSession(agent, in: state) == session else { return }
                lead.workingAgain(agent, at: now)
            }
        case .blocked:
            record(id) { lead, now, state in
                guard Self.boundSession(agent, in: state) == session else { return }
                // The person answers in that thread; the lead can't, so it isn't woken for it.
                lead.needsPerson(agent, "Asked you a question in its thread", tellLead: false, at: now)
            }
        case .done:
            if working.remove(agent) == nil {
                // An opening turn that finished without ever being watched (a new desk across a handoff):
                // exact evidence only – the brief never confirmed and a completion stamp exists.
                guard lead(id)?.work(of: agent)?.brief != nil,
                      snapshot.agents.first(where: { $0.id == agent })?.completedAt != nil else { return }
            }
            // A live completion stands down restart recovery, like a live turn does: only this report ends it.
            interrupted.remove(agent)
            // Captured at the status edge, before the awaits below: only this turn is ever acknowledged, never a newer
            // one that lands while its report is being recorded.
            let stamp = server.state.agents.first(where: { $0.id == agent })?.completedAt
            guard let failure else {
                Task { await turnEnded(agent, lead: id, completedStamp: stamp) }
                return
            }
            let reason = failure.message ?? "Its turn failed."
            if ProviderLimit.isLimit(reason) {
                let before = saving
                Task {
                    await before?.value
                    await moveOffLimit(agent, lead: id, session: session, completion: stamp)
                }
            } else {
                record(id, notify: true) { lead, now, state in
                    guard Self.boundSession(agent, in: state) == session,
                          state.agents.first(where: { $0.id == agent })?.completedAt == stamp else { return }
                    if let item = lead.work(of: agent), item.brief != nil {
                        // A recovered fast failure confirms its opening as it fails, like a recovered completion.
                        _ = lead.started(item.id, thread: agent, model: item.model)
                    }
                    lead.turnFailed(agent, reason, at: now)
                }
                pump(id)
            }
        case .idle: break // Process exits are session-fenced by workerExited.
        }
    }

    private func turnEnded(_ agent: AgentID, lead id: AgentID, completedStamp: Double?) async {
        let text = server.lastAssistantText(agent) ?? ""
        // Only the lookup callback distinguishes an authoritative absence from an offline cached result.
        await server.pullRequestLinks?.refresh(agent)
        await noting?.value
        await note(id) { lead, now in
            if let item = lead.work(of: agent), item.brief != nil {
                // A recovered fast completion confirms its opening as it ends: the brief must not outlive its turn.
                _ = lead.started(item.id, thread: agent, model: item.model)
            }
            lead.turnEnded(agent, text: text, pullRequest: nil, at: now)
        }
        await markReportSeen(agent, lead: id, completedStamp: completedStamp)
        tell(id)
        pump(id)
    }

    /// A routine turn is the lead's to read: it leaves the worker out of the person's Done. Only work that still needs
    /// them stays unread (`OrchestratorLead.reportNeedsPerson`). Acknowledges exactly the consumed turn's stamp, captured
    /// when it ended: a newer turn across the awaits above stays unread. Never lowers what was seen.
    private func markReportSeen(_ agent: AgentID, lead id: AgentID, completedStamp: Double?) async {
        guard lead(id)?.reportNeedsPerson(agent) == false, let stamp = completedStamp else { return }
        try? await server.markCompletionSeen(agent, upTo: stamp)
    }

    /// A queued fallback can be revoked after its peer receipt but before the worker admits it.
    /// The queue's authorization check is synchronous; report that refusal on the main actor
    /// while the exact pending assignment still owns the row.
    private func fallbackAuthorizationWasRevoked(_ id: AgentID, agent: AgentID, assignment: OrchestratorWork) {
        let now = Date()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let changed = try await Self.save(id, on: server) { lead, _ in
                    guard !lead.stopped, lead[assignment.id] == assignment else { return false }
                    lead.needsPerson(agent,
                                     "The approved fallback was revoked before its continuation could start. Approve a fallback or continue after the limit resets.",
                                     tellLead: true, at: now)
                    return true
                }
                if changed { tell(id) }
            } catch { ShepherdLog.warning("orchestrator \(id): revoked fallback could not be saved: \(error)") }
        }
    }

    /// Goes on with the first model the person approved from another provider. With none, the work waits for them.
    /// Probe outside the save queue so Stop and changed approvals can win. Rejoin
    /// it for the switch, its saved result and delivery, never for a fresh launch.
    private func moveOffLimit(_ agent: AgentID, lead id: AgentID, session: SessionID?, completion: Double?) async {
        guard resolvingLimits.insert(agent).inserted else { return }
        defer { resolvingLimits.remove(agent) }
        guard let current = lead(id), !current.stopped, let item = current.work(of: agent),
              (item.state == .working || item.isPending) else { return }
        // A model fallback is a different assignment; never carry a Fast thread's tier across it.
        if item.speed == .fast || server.state.agents.first(where: { $0.id == agent })?.serviceTier == .fast {
            let reason = "Fast cannot move to another model automatically. Wait for the limit to reset or dispatch new work."
            await note(id) { lead, now in
                if item.brief != nil { lead.couldNotStart(item.id, thread: agent, reason, keepThread: true, at: now) }
                lead.needsPerson(agent, reason, tellLead: true, at: now)
            }
            tell(id)
            return
        }
        let currentModel = server.state.agents.first { $0.id == agent }.flatMap { thread in
            thread.model.flatMap { $0.isEmpty ? nil : (thread.engine ?? .pi).qualified($0) }
        } ?? item.model
        let limited = currentModel.map(ProviderLimit.provider)
        let otherProvider = current.fallbackModels.filter { ProviderLimit.provider($0) != limited }
        let candidates: [String]
        if otherProvider.isEmpty {
            candidates = []
        } else {
            let available = await availableFallbackModels(for: otherProvider)
            candidates = ProviderLimit.fallbacks(from: current.fallbackModels, off: currentModel, available: available)
        }
        let next = candidates.first
        let approvals = current.fallbackModels
        let unavailableReason = "Its provider's limit was reached. Tell the Orchestrator which other model it may use, or continue it once the limit resets"
        let ownsWork: @Sendable (ShepherdState) -> Bool = { state in
            guard let worker = state.agents.first(where: { $0.id == agent }),
                  let lead = state.agents.first(where: { $0.id == id })?.orchestrator,
                  let work = lead.work(of: agent) else { return false }
            return !lead.stopped && work.id == item.id && (work.state == .working || work.isPending)
                && work.updatedAt == item.updatedAt && work.model == item.model
                && worker.completedAt == completion && (worker.status == .done || worker.status == .idle)
        }
        let owns: @Sendable (ShepherdState, SessionID?) -> Bool = { state, bound in
            ownsWork(state) && Self.boundSession(agent, in: state) == bound
        }
        guard owns(server.state, session) else { return }
        _ = try? await enqueueSave { [self] in
            guard owns(server.state, session) else { return }
            let authorized: @Sendable (ShepherdState, SessionID?) -> Bool = { state, bound in
                owns(state, bound) && state.agents.first(where: { $0.id == id })?.orchestrator?.fallbackModels == approvals
            }
            @MainActor func recordNeedsPerson(expectedSession: SessionID?, allowAnySession: Bool = false) async {
                let now = Date()
                do {
                    try await Self.save(id, on: server) { lead, state in
                        guard allowAnySession ? ownsWork(state) : owns(state, expectedSession) else { return }
                        if item.brief != nil {
                            lead.couldNotStart(item.id, thread: agent, unavailableReason, keepThread: true, at: now)
                        }
                        lead.needsPerson(agent, unavailableReason, tellLead: true, at: now)
                    }
                    tell(id)
                } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
            }
            guard let session, let next, authorized(server.state, session) else {
                await recordNeedsPerson(expectedSession: session)
                return
            }
            let confirmed: SessionServer.ConfirmedThreadModel
            do {
                confirmed = try await server.setThreadModel(agent, to: next) { authorized($0, session) }
            } catch let failure as SessionServer.ThreadModelChangeFailure {
                // A failed harness switch or relaunch rolls back onto a new session (or none);
                // still report the limit failure while `ownsWork` holds rather than succeeding silently.
                await recordNeedsPerson(expectedSession: failure.attemptedMove ? failure.sessionAfterMove : session,
                                        allowAnySession: failure.attemptedMove)
                return
            } catch {
                await recordNeedsPerson(expectedSession: session)
                return
            }
            let now = Date()
            let pendingAssignment: OrchestratorWork?
            do {
                pendingAssignment = try await Self.save(id, on: server) { lead, state in
                    guard authorized(state, confirmed.sessionID),
                          let index = lead.work.firstIndex(where: { $0.id == item.id }) else { return nil }
                    lead.work[index].model = next
                    lead.work[index].brief = nil
                    lead.pending(agent, "Moved to \(next); waiting for a turn", at: now)
                    return lead.work[index]
                }
            } catch {
                await recordNeedsPerson(expectedSession: confirmed.sessionID, allowAnySession: true)
                return
            }
            guard let pendingAssignment else {
                await recordNeedsPerson(expectedSession: confirmed.sessionID, allowAnySession: true)
                return
            }
            if let hook = beforeFallbackContinuation { await hook() }
            let samePendingAssignment: @Sendable (ShepherdState) -> Bool = { state in
                guard let lead = state.agents.first(where: { $0.id == id })?.orchestrator,
                      let work = lead.work(of: agent) else { return false }
                return !lead.stopped && work == pendingAssignment && work.threadID == agent
                    && work.isPending && work.brief == nil && work.model == next
            }
            let pendingAuthorized: @Sendable (ShepherdState) -> Bool = { [weak self] state in
                guard let lead = state.agents.first(where: { $0.id == id })?.orchestrator,
                      samePendingAssignment(state) else { return false }
                guard lead.fallbackModels.contains(next) else {
                    Task { @MainActor [weak self] in
                        self?.fallbackAuthorizationWasRevoked(id, agent: agent, assignment: pendingAssignment)
                    }
                    return false
                }
                return true
            }
            let delivery = await server.pushBoundContinuation(
                toAgent: agent,
                text: OrchestratorText.moved(to: next),
                confirmed: confirmed,
                authorized: pendingAuthorized
            )
            guard delivery != .delivered else { return }
            let failureDetail = delivery == .mismatched
                ? "Fallback continuation refused because the worker session or model changed."
                : "Fallback delivery failed."
            let failedAt = Date()
            do {
                try await Self.save(id, on: server) { lead, state in
                    guard samePendingAssignment(state),
                          let index = lead.work.firstIndex(where: { $0.id == item.id }) else { return }
                    if !lead.fallbackModels.contains(next) {
                        lead.needsPerson(agent,
                                         "The approved fallback changed before its continuation was dispatched. Tell the Orchestrator which other model it may use.",
                                         tellLead: true, at: failedAt)
                        return
                    }
                    if delivery == .mismatched { lead.work[index].model = item.model }
                    lead.couldNotStart(item.id, thread: agent, failureDetail, keepThread: true, at: failedAt)
                }
                tell(id)
            } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
        }.value
    }

    func pullRequestLookupFailed(_ agent: AgentID) {
        guard let id = leadID(of: agent) else { return }
        let previous = noting
        noting = Task {
            await previous?.value
            guard let item = lead(id)?.work(of: agent),
                  item.pullRequest?.checks != nil || item.reviewMark?.action == .readyToMerge else { return }
            await note(id) { lead, _ in lead.lookupUnavailable(agent) }
        }
    }

    /// GitHub's word on a worker's pull request, from `PullRequestLinks`.
    func pullRequestSeen(_ agent: AgentID, _ link: ThreadPullRequest?) {
        guard let id = leadID(of: agent) else { return }
        let previous = noting
        noting = Task {
            await previous?.value
            guard let item = lead(id)?.work(of: agent), item.state != .merged else { return }
            guard let seen = link?.orchestratorPull else {
                if item.pullRequest != nil { await note(id) { lead, _ in lead.pullRequestAbsent(agent) } }
                return
            }
            guard seen != item.pullRequest || seen.merged else { return }
            guard (try? await change(id, { lead, now in lead.pullRequestSeen(agent, seen, at: now) })) == true else { return }
            await close(agent, of: id)
            pump(id)
        }
    }

    /// Why closing this checkout would lose work, or nil. Commits another branch here also has are kept by it, so a thread that only
    /// read, or whose work another one builds on, closes in a repository without a remote too.
    nonisolated static func closeBlocker(worktree: String, branch: String, pushedHead: String) throws -> String? {
        guard let reason = try GitWorktree.closeBlocker(worktree: worktree, pushedHead: pushedHead) else { return nil }
        return try GitWorktree.checkedUnreconciledWork(worktree: worktree, branch: branch, otherBranchesKeep: true) == nil ? nil : reason
    }

    /// Closes a settled thread with its checkout. One that holds work nothing else has is kept: `closeBlocker` says so.
    private func close(_ agent: AgentID, of id: AgentID) async {
        guard let current = lead(id), let work = current.work(of: agent), current.finishedThreads.contains(agent),
              let item = server.state.agents.first(where: { $0.id == agent }), item.status != .working, item.status != .blocked else { return }
        var retirement = AutomaticRetirement(owner: id, work: work, agent: item)
        do {
            if let path = item.worktreePath {
                guard let branch = item.worktreeOriginalBranch ?? item.worktreeBranch, !branch.isEmpty,
                      let repo = server.state.spaces.first(where: { $0.id == item.spaceID })?.path else { return }
                let head = server.pullRequestLinks?.links[agent]?.headRefOid ?? ""
                do {
                    retirement.checkout = try await Task.detached {
                        try GitWorktree.AutomaticClose(repo: repo, path: path, branch: branch, pushedHead: head, policy: .orchestrator)
                    }.value
                } catch {
                    let reason = error.localizedDescription
                    await note(id) { lead, _ in
                        guard let index = lead.work.firstIndex(where: { $0 == work }) else { return }
                        lead.work[index].detail = "Thread kept: \(reason)"
                    }
                    return
                }
            }
            try await server.retireAutomatically(retirement)
            await note(id) { lead, now in lead.threadGone(agent, at: now) }
        } catch {
            ShepherdLog.warning("orchestrator \(id): kept \(agent): \(error)")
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
    private func deliver(_ text: String, to id: AgentID, wake: OrchestratorWake? = nil) async -> DeliveryResult {
        func stillWanted() -> Bool {
            guard let wake else { return true }
            guard let agent = server.state.agents.first(where: { $0.id == id }), let current = agent.orchestrator else { return false }
            return agent.canHearWork && wake.matches(current) && server.orchestratorDesk === self
        }
        guard stillWanted(), let agent = server.state.agents.first(where: { $0.id == id }) else { return .unavailable }
        let work = leadID(of: id).flatMap { lead($0)?.work(of: id) }
        if let refusal = SpawnSpeed.deliveryRefusal(to: agent, requested: work?.speed, model: work?.model) {
            return .refused(refusal)
        }
        if await server.pushMessage(toAgent: id, text: text, wake: wake) { return .sent }
        let session = server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
        let runs = if let session { await server.sessionInfo(sessionID: session)?.isAlive == true } else { false }
        guard stillWanted() else { return .unavailable }
        if runs, wake != nil { return .unavailable } // retry undelivered news on the next idle event or tick
        if !runs { await server.startThreadPi(id, hosting: hosting) }
        // Its extensions connect a moment after it starts. Under the tools' own 30 seconds.
        let deadline = ContinuousClock.now + .seconds(25)
        for _ in 0..<50 {
            guard stillWanted(), ContinuousClock.now < deadline,
                  let live = server.state.agents.first(where: { $0.id == id }) else { return .unavailable }
            if let refusal = SpawnSpeed.deliveryRefusal(to: live, requested: work?.speed, model: work?.model) {
                return .refused(refusal)
            }
            if await server.pushMessage(toAgent: id, text: text, wake: wake) { return .sent }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return .unavailable
    }

    // MARK: Waking the lead

    /// Tells a resting lead everything new at once. A working one hears when its turn ends, so it is never interrupted by a result.
    private func tell(_ id: AgentID, reconcile: Bool = false) {
        let agents = server.state.agents
        guard let agent = agents.first(where: { $0.id == id }), agent.canHearWork,
              let current = agent.orchestrator, !current.stopped else { return }
        guard !current.updates.isEmpty || (reconcile && !current.awaitingAttention.isEmpty),
              telling.insert(id).inserted else { return }
        Task {
            defer { telling.remove(id) }
            let operation = UUID()
            guard let wake = try? await change(id, { lead, _ in
                OrchestratorWake.reserve(&lead, reconcile: reconcile, newID: operation)
            }), let latest = lead(id) else { return }
            let text = wake.report?.text ?? OrchestratorText.reminder(wake.reminders, in: latest, agents: agents)
            guard await deliver(text, to: id, wake: wake).delivered else { return }
            // A failed connection never consumes the reminder. Never acknowledge a replacement row.
            await note(id) { lead, _ in
                wake.acknowledgeNews(in: &lead)
                for index in lead.work.indices where wake.reminders.contains(lead.work[index]) {
                    lead.work[index].reminded = true
                }
            }
        }
    }

    private func leadRested(_ id: AgentID) {
        guard let current = lead(id) else { return }
        let hadNews = !current.updates.isEmpty || telling.contains(id)
        if !current.stopped, hadNews { tell(id) }
        Task {
            // The turn may have merged some: that is news now, not at the next poll, and nothing to be reminded of.
            for thread in current.work.filter({ $0.pullRequest?.merged == false }).compactMap(\.threadID) {
                await server.pullRequestLinks?.refresh(thread)
            }
            await noting?.value
            guard let current = lead(id), !current.stopped, current.updates.isEmpty else { return }
            for thread in current.finishedThreads { await close(thread, of: id) }
            // Do not follow news with a second prompt before its turn has started.
            if !hadNews { tell(id, reconcile: true) }
        }
    }

    /// Work whose turn went with the last host: its thread is back but idle, and with nobody watching nothing would continue it.
    func continueInterrupted(after grace: TimeInterval = restartGrace) async {
        guard Date().timeIntervalSince(startedAt) >= grace else { return }
        var threads: [AgentID] = []
        for case let current? in leads.map(\.orchestrator) where !current.stopped {
            for item in current.work where item.state == .working || item.isPending {
                guard item.reviews == nil || current.isCurrentReviewer(item),
                      let id = item.threadID, interrupted.contains(id),
                      let status = server.state.agents.first(where: { $0.id == id })?.status, status == .idle || status == .done else { continue }
                threads.append(id)
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for thread in threads {
                group.addTask { @MainActor in
                    guard let id = self.leadID(of: thread), let item = self.lead(id)?.work(of: thread),
                          self.interrupted.remove(thread) != nil else { return }
                    await self.note(id) { lead, now in
                        guard let work = lead.work(of: thread), work.isPending || work.state == .working else { return }
                        lead.pending(thread, "Waiting for restart continuation", at: now)
                    }
                    guard self.lead(id)?.work(of: thread)?.isPending == true else { return }
                    switch await self.deliver(OrchestratorText.interrupted, to: thread) {
                    case .sent: break
                    case .refused(let reason): await self.startFailed(item.id, thread, id, reason)
                    case .unavailable: await self.startFailed(item.id, thread, id, "Could not resume after restart.")
                    }
                }
            }
        }
    }

    /// Once a minute, and as the host starts: work that waited out a restart, deleted threads, quiet ones, and news not delivered yet.
    func tick() async {
        let agents = Dictionary(server.state.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for leadAgent in leads {
            guard let current = leadAgent.orchestrator else { continue }
            for item in current.work {
                guard let thread = item.threadID else { continue }
                guard starting[thread] == nil else { continue }
                if item.brief != nil && (item.state == .working || item.isPending || item.state == .needsYou) {
                    guard !pumping.contains(leadAgent.id) else { continue }
                    if let live = agents[thread], live.status == .working || live.status == .blocked {
                        // A live turn under a new desk: adopt it, never fail it.
                        working.insert(thread)
                        continue
                    }
                    if let worker = agents[thread], worker.lastFailure != nil || worker.completedAt != nil {
                        // A durable failure and completion are one settled outcome; recovery decides atomically.
                        await recoverSettled(thread, item: item, worker: worker, lead: leadAgent.id)
                        continue
                    }
                    await startFailed(item.id, thread, leadAgent.id, "Host restarted during startup. Delivery is uncertain.")
                    continue
                }
                if interrupted.contains(thread), let worker = agents[thread] {
                    switch worker.status {
                    case .working, .blocked, .done:
                        interrupted.remove(thread)
                        working.insert(thread)
                        statusChanged(thread, worker.status, nil)
                    case .idle:
                        if item.state == .working {
                            await note(leadAgent.id) { lead, now in
                                guard lead.work(of: thread)?.state == .working else { return }
                                lead.pending(thread, "Waiting for recovery after restart", at: now)
                            }
                        }
                    }
                    continue
                }
                if item.isPending && Date().timeIntervalSince(item.updatedAt) >= 60 {
                    await startFailed(item.id, thread, leadAgent.id, "No turn confirmed. Delivery is uncertain.")
                    continue
                }
                guard let agent = agents[thread] else {
                    if item.state == .working || item.isPending {
                        await startFailed(item.id, thread, leadAgent.id, "Worker thread no longer exists.")
                    } else {
                        await note(leadAgent.id) { lead, now in lead.threadGone(thread, at: now) }
                    }
                    continue
                }
                guard !current.stopped, item.state == .working, agent.status != .blocked, !item.reminded,
                      item.reviews == nil || current.isCurrentReviewer(item) else { continue }
                if lastSeen[thread] == nil { lastSeen[thread] = Date() }
                let elapsed = Date().timeIntervalSince(lastSeen[thread, default: Date()])
                let silence = item.reviews == nil ? nil : await server.reviewerSilence(thread)
                let quiet = min(elapsed, silence ?? elapsed)
                if (agent.status != .working || item.reviews != nil), quiet > Self.quietAfter {
                    await note(leadAgent.id) { lead, now in lead.quiet(thread, minutes: Int(quiet / 60), at: now) }
                }
            }
            tell(leadAgent.id, reconcile: true)
            pump(leadAgent.id)
        }
        await continueInterrupted()
    }
}

/// A provider's limit, from the words of a failed turn.
enum ProviderLimit {
    static func isLimit(_ message: String) -> Bool {
        message.range(of: #"rate.?limit|usage.?limit|quota|too many requests|\b429\b"#, options: [.regularExpression, .caseInsensitive]) != nil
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
