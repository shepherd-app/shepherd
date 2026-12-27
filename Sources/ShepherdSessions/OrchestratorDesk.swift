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
            for item in agent.orchestrator?.work ?? [] where item.state == .working && item.brief == nil {
                guard let thread = item.threadID, let status = server.state.agents.first(where: { $0.id == thread })?.status else { continue }
                switch status {
                case .working, .blocked: working.insert(thread)
                case .done: Task { await turnEnded(thread, lead: agent.id) }
                case .idle: break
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
                return OrchestratorText.detail(item, in: current, lastMessage: item.threadID.flatMap(server.lastAssistantText))
            }
            return OrchestratorText.board(current, spaces: server.state.spaces.filter { !$0.hidden }, home: server.state.agents.first { $0.id == id }?.spaceID)
        case .dispatch(let drafts):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            let state = server.state
            let home = state.agents.first { $0.id == id }?.spaceID
            var ready: [(work: OrchestratorWork.Draft, after: [String])] = []
            for draft in drafts {
                let space = try Self.space(draft.project, home: home, in: state)
                ready.append((.init(title: draft.title, brief: draft.brief, kind: draft.kind ?? .change, spaceID: space, model: draft.model,
                                    thinking: draft.thinking, reviews: draft.reviews), draft.after ?? []))
            }
            guard !ready.isEmpty else { throw OrchestratorRefusal("Name at least one piece of work.") }
            let asked = ready
            // All or none: a refused item leaves nothing half dispatched.
            let made = try await change(id) { lead, now in try lead.dispatch(asked, at: now).compactMap { lead[$0] } }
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
            guard await deliver(AgentMessageFraming.framed(from: name, text), to: thread) else {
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
                server.stopThread(thread)
                await close(thread, of: id)
            }
            pump(id)
            return "W\(work) is \(OrchestratorText.word(state))."
        case .setFallbacks(let models):
            var approved: [String] = []
            for model in models {
                do { approved.append(try await server.resolveLaunch(model).choice.qualified) }
                catch { throw OrchestratorRefusal("\(model): \(error.localizedDescription)") }
            }
            let pinned = approved
            try await change(id) { lead, _ in lead.fallbackModels = pinned }
            return models.isEmpty ? "Work waits when its provider is limited." : "When a provider is limited, work moves to \(models.joined(separator: ", then "))."
        }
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
        let bound = Set(server.state.agents.map(\.id))
        let pending = lead(id)?.work.compactMap(\.threadID) ?? []
        let threads = try await change(id) { lead, now in lead.stop(bound: bound, at: now) }
        for thread in pending { starting[thread]?.cancel() }
        for thread in threads { working.remove(thread); server.stopThread(thread) }
        server.stopThread(id)
    }

    func resume(_ id: AgentID) async throws {
        let interrupted = try await change(id) { lead, now in lead.resume(at: now) }
        pump(id)
        if !interrupted.isEmpty { _ = await deliver(OrchestratorText.resumed(interrupted), to: id) }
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

    private func startWork(_ id: AgentID) async {
        guard !(await server.drainsForUpdate), let current = lead(id) else { return }
        // Everything that can start does: how much to run at once is the person's and the Orchestrator's to decide, not a number here.
        let next = current.startable
        await withTaskGroup(of: Void.self) { group in
            for item in next { group.addTask { await self.start(item, for: id) } }
        }
    }

    private func start(_ item: OrchestratorWork, for id: AgentID) async {
        guard let sender = server.state.agents.first(where: { $0.id == id }), let current = sender.orchestrator else { return }
        let space = server.state.spaces.first { $0.id == item.spaceID }
        let thread = AgentID()
        let branch = space.flatMap { GitWorktree.isRepo($0.path) ? "orchestrator/w\(item.id)-\(GitWorktree.generatedBranch())" : nil }
        do {
            guard try await change(id, { lead, now in lead.claim(item.id, thread: thread, branch: branch, at: now) }) else { return }
        } catch {
            // Still waiting, so the next tick tries again.
            ShepherdLog.warning("orchestrator \(id): W\(item.id) could not be claimed: \(error)")
            return
        }
        lastSeen[thread] = Date()
        starting[thread] = Task {
            defer {
                starting[thread] = nil
                early[thread] = nil
            }
            await launch(item, thread: thread, branch: branch, space: space, sender: sender, current: current)
        }
    }

    private func launch(_ item: OrchestratorWork, thread: AgentID, branch: String?, space: Space?, sender: Agent, current: OrchestratorLead) async {
        let id = sender.id
        do {
            guard !Task.isCancelled, lead(id)?[item.id]?.isPending == true else { return }
            guard let space else { throw OrchestratorRefusal("Its project was removed from Shepherd.") }
            var request = RemoteCreateAgentRequest(spaceID: space.id, cwd: space.path, model: item.model,
                                                   thinking: item.thinking,
                                                   initialPrompt: OrchestratorText.brief(item, in: current))
            request.name = item.title
            request.agentID = thread
            request.startedBy = StartedBy(agentID: id, agentTitle: sender.name, at: Date().timeIntervalSince1970 * 1000, depth: sender.threadDepth + 1,
                                          asksFirst: server.startsAskingThreads(sender, in: server.state))
            request.worktreeBranch = branch
            // An earlier worker's branch is local, so work that follows it needs no push and no merge.
            if branch != nil { request.worktreeBase = current.base(of: item) }
            let receipt = try await server.startHostedThread(request, hosting: hosting, source: .worker)
            guard !Task.isCancelled, lead(id)?[item.id]?.threadID == thread else {
                server.stopThread(thread)
                return
            }
            let agent = server.state.agents.first { $0.id == thread }
            let admitted = agent?.model.map { (agent?.engine ?? .pi).rawValue + ":" + $0 }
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
                    await self.note(id) { lead, _ in _ = lead.started(item.id, thread: thread, model: admitted) }
                    guard self.lead(id)?[item.id]?.state == .working else { return }
                    self.working.insert(thread)
                    self.starting[thread] = nil
                    if let events = self.early.removeValue(forKey: thread),
                       let (last, failure) = events.result(boundTo: Self.boundSession(thread, in: self.server.state)) {
                        if last == .idle, let session = events.exited {
                            self.stoppedBeforeCompletion(thread, session: session, lead: id)
                        } else { self.statusChanged(thread, last, failure) }
                    }
                case .failed(let reason):
                    await self.startFailed(item.id, thread, id, reason)
                case .cancelled, .ready:
                    await self.startFailed(item.id, thread, id, "Opening turn cancelled.")
                }
            }
        } catch {
            let reason = (error as? RemoteCreateAgentError)?.message ?? String(describing: error)
            await startFailed(item.id, thread, id, reason)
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
            record(id, notify: true) { lead, now, state in
                guard Self.boundSession(agent, in: state) == session else { return }
                lead.needsPerson(agent, "Answer the question in its thread", tellLead: true, at: now)
            }
        case .done:
            guard working.remove(agent) != nil else { return }
            guard let failure else {
                Task { await turnEnded(agent, lead: id) }
                return
            }
            let reason = failure.message ?? "Its turn failed."
            let completion = snapshot.agents.first { $0.id == agent }?.completedAt
            if ProviderLimit.isLimit(reason) {
                let before = saving
                Task {
                    await before?.value
                    await moveOffLimit(agent, lead: id, session: session, completion: completion)
                }
            } else {
                record(id, notify: true) { lead, now, state in
                    guard Self.boundSession(agent, in: state) == session,
                          state.agents.first(where: { $0.id == agent })?.completedAt == completion else { return }
                    lead.turnFailed(agent, reason, at: now)
                }
                pump(id)
            }
        case .idle: break // Process exits are session-fenced by workerExited.
        }
    }

    private func turnEnded(_ agent: AgentID, lead id: AgentID) async {
        let text = server.lastAssistantText(agent) ?? ""
        let link = await server.pullRequestLinks?.refresh(agent)
        let seen = link.map { OrchestratorPullRequest(number: $0.ref.number, url: $0.ref.url, merged: $0.state == .merged) }
        await note(id) { lead, now in lead.turnEnded(agent, text: text, pullRequest: seen, at: now) }
        tell(id)
        pump(id)
    }

    /// Probe outside the save queue so Stop and changed approvals can win. Rejoin
    /// it for the switch, its saved result and delivery, never for a fresh launch.
    private func moveOffLimit(_ agent: AgentID, lead id: AgentID, session: SessionID, completion: Double?) async {
        guard let current = lead(id), !current.stopped, let item = current.work(of: agent),
              item.state == .working else { return }
        let provider = item.model.map(ProviderLimit.provider)
        let next = current.fallbackModels.first { ProviderLimit.provider($0) != provider }
        let approvals = current.fallbackModels
        let ownsWork: @Sendable (ShepherdState) -> Bool = { state in
            guard let worker = state.agents.first(where: { $0.id == agent }),
                  let lead = state.agents.first(where: { $0.id == id })?.orchestrator,
                  let work = lead.work(of: agent) else { return false }
            return !lead.stopped && work.id == item.id && work.state == .working
                && work.updatedAt == item.updatedAt && work.model == item.model
                && worker.completedAt == completion && (worker.status == .done || worker.status == .idle)
        }
        let owns: @Sendable (ShepherdState, SessionID?) -> Bool = { state, bound in
            ownsWork(state) && Self.boundSession(agent, in: state) == bound
        }
        guard owns(server.state, session) else { return }
        let model: String?
        if let next {
            // Legacy bare approvals are Pi rows, even on a non-Pi worker.
            let parsed = AgentEngine.parse(next)
            model = try? await server.resolveLaunch(parsed.model, engine: parsed.engine, thinking: item.thinking).choice.qualified
        } else { model = nil }
        let unavailableReason = next == nil
            ? "Its provider's limit was reached. Tell the Orchestrator which other model it may use, or continue it once the limit resets"
            : "Provider limit reached. Could not confirm an approved fallback. Check its sign-in or choose another model."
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
                        lead.needsPerson(agent, unavailableReason, tellLead: true, at: now)
                    }
                    tell(id)
                } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
            }
            guard let next, let model, authorized(server.state, session) else {
                await recordNeedsPerson(expectedSession: session)
                return
            }
            let confirmed: SessionServer.ConfirmedThreadModel
            do {
                confirmed = try await server.setThreadModel(agent, to: model) { authorized($0, session) }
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
            let saved: Bool
            do {
                saved = try await Self.save(id, on: server) { lead, state in
                    guard authorized(state, confirmed.sessionID),
                          let index = lead.work.firstIndex(where: { $0.id == item.id }) else { return false }
                    lead.work[index].model = next
                    lead.pending(agent, "Moved to \(next); waiting for a turn", at: now)
                    return true
                }
            } catch {
                await recordNeedsPerson(expectedSession: confirmed.sessionID, allowAnySession: true)
                return
            }
            guard saved else {
                await recordNeedsPerson(expectedSession: confirmed.sessionID, allowAnySession: true)
                return
            }
            if let hook = beforeFallbackContinuation { await hook() }
            let pendingAuthorized: @Sendable (ShepherdState) -> Bool = { state in
                guard let lead = state.agents.first(where: { $0.id == id })?.orchestrator,
                      let work = lead.work(of: agent) else { return false }
                return !lead.stopped && work.id == item.id && work.isPending && work.updatedAt == now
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
                    guard pendingAuthorized(state),
                          let index = lead.work.firstIndex(where: { $0.id == item.id }) else { return }
                    if delivery == .mismatched { lead.work[index].model = item.model }
                    lead.couldNotStart(item.id, thread: agent, failureDetail, keepThread: true, at: failedAt)
                }
                tell(id)
            } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
        }.value
    }

    /// GitHub's word on a worker's pull request, from `PullRequestLinks`.
    func pullRequestSeen(_ agent: AgentID, _ link: ThreadPullRequest?) {
        guard let link, let id = leadID(of: agent) else { return }
        let seen = OrchestratorPullRequest(number: link.ref.number, url: link.ref.url, merged: link.state == .merged)
        noting = Task {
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
        guard let item = server.state.agents.first(where: { $0.id == agent }), item.status != .working, item.status != .blocked else { return }
        do {
            if let path = item.worktreePath {
                let head = server.pullRequestLinks?.links[agent]?.headRefOid ?? ""
                let branch = item.worktreeOriginalBranch ?? item.worktreeBranch ?? ""
                if let reason = try await Task.detached(operation: { try Self.closeBlocker(worktree: path, branch: branch, pushedHead: head) }).value {
                    await note(id) { lead, _ in
                        guard let index = lead.work.firstIndex(where: { $0.threadID == agent }) else { return }
                        lead.work[index].detail = "Thread kept: \(reason)"
                    }
                    return
                }
                try await server.deleteAgentRemovingWorktree(agent)
            } else {
                try await server.deleteAgent(agent)
            }
            await note(id) { lead, now in lead.threadGone(agent, at: now) }
        } catch {
            ShepherdLog.warning("orchestrator \(id): kept \(agent): \(error)")
        }
    }

    /// Writes to a thread, starting its agent first when none runs: after a restart a resting thread has none until someone opens it.
    private func deliver(_ text: String, to id: AgentID) async -> Bool {
        if await server.pushMessage(toAgent: id, text: text) { return true }
        guard let agent = server.state.agents.first(where: { $0.id == id }) else { return false }
        let session = server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
        let runs = if let session { await server.sessionInfo(sessionID: session)?.isAlive == true } else { false }
        if !runs { await server.startThreadPi(id, hosting: hosting) }
        // Its extensions connect a moment after it starts. Under the tools' own 30 seconds.
        for _ in 0..<50 {
            if await server.pushMessage(toAgent: id, text: text) { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    // MARK: Waking the lead

    /// Tells a resting lead everything new at once. A working one hears when its turn ends, so it is never interrupted by a result.
    private func tell(_ id: AgentID) {
        guard let agent = server.state.agents.first(where: { $0.id == id }), let current = agent.orchestrator, !current.stopped,
              !current.updates.isEmpty, agent.status == .done || agent.status == .idle, telling.insert(id).inserted else { return }
        let sent = current.updates
        Task {
            guard await deliver(OrchestratorText.updates(sent, in: current), to: id) else {
                telling.remove(id)
                return
            }
            // Only what was sent goes: something newer may have arrived since.
            await note(id) { lead, _ in lead.updates.removeAll { sent.contains($0) } }
            telling.remove(id)
            tell(id)
        }
    }

    private func leadRested(_ id: AgentID) {
        guard let current = lead(id) else { return }
        if !current.stopped, !current.updates.isEmpty { tell(id) }
        Task {
            // The turn may have merged some: that is news now, not at the next poll, and nothing to be reminded of.
            for thread in current.work.filter({ $0.pullRequest?.merged == false }).compactMap(\.threadID) {
                await server.pullRequestLinks?.refresh(thread)
            }
            await noting?.value
            guard let current = lead(id), !current.stopped, current.updates.isEmpty else { return }
            for thread in current.finishedThreads { await close(thread, of: id) }
            guard let left = try? await change(id, { lead, _ in lead.unattended() }), !left.isEmpty else { return }
            _ = await deliver(OrchestratorText.reminder(left), to: id)
        }
    }

    /// Work whose turn went with the last host: its thread is back but idle, and with nobody watching nothing would continue it.
    func continueInterrupted(after grace: TimeInterval = restartGrace) async {
        guard Date().timeIntervalSince(startedAt) >= grace else { return }
        var threads: [AgentID] = []
        for case let current? in leads.map(\.orchestrator) where !current.stopped {
            for item in current.work where item.state == .working || item.isPending {
                guard let id = item.threadID, interrupted.contains(id),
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
                    if !(await self.deliver(OrchestratorText.interrupted, to: thread)) {
                        await self.startFailed(item.id, thread, id, "Could not resume after restart.")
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
                let quiet = Date().timeIntervalSince(lastSeen[thread, default: Date()])
                if lastSeen[thread] == nil { lastSeen[thread] = Date() }
                if item.state == .working, agent.status != .working, agent.status != .blocked, quiet > Self.quietAfter {
                    await note(leadAgent.id) { lead, now in lead.quiet(thread, minutes: Int(quiet / 60), at: now) }
                }
            }
            tell(leadAgent.id)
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

    /// "anthropic" of "kestrel:anthropic/claude".
    static func provider(_ model: String) -> String {
        AgentEngine.parse(model).model.split(separator: "/").first.map(String.init) ?? model
    }
}
