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
    let server: SessionServer
    private let hosting: ThreadHosting
    /// Threads whose turn was seen running in this host's run: only the end of one of those is news.
    private var working: Set<AgentID> = []
    private var lastSeen: [AgentID: Date] = [:]
    private let startedAt = Date()
    /// Told to go on after this host's start. Once each.
    private var continued: Set<AgentID> = []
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
    private var workerReads: [UUID: Task<Void, Never>] = [:]
    /// The last change asked for, settled or not.
    private var saving: Task<Void, Never>?
    /// The last word from GitHub, until it is recorded and its thread closed.
    private var noting: Task<Void, Never>?

    init(server: SessionServer, hosting: ThreadHosting, tookOver: Bool = false) {
        self.server = server
        self.hosting = hosting
        let status = server.onAgentStatus
        server.onAgentStatus = { [weak self] id, now, failure in
            status?(id, now, failure)
            MainActor.assumeIsolated { self?.statusChanged(id, now, failure) }
        }
        if tookOver { takeOver() }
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
                case .working, .blocked: working.insert(thread); continued.insert(thread)
                case .done:
                    let stamp = server.state.agents.first(where: { $0.id == thread })?.completedAt
                    Task { await turnEnded(thread, nil, lead: agent.id, completedStamp: stamp) }
                case .idle: break
                }
            }
        }
    }

    private var leads: [Agent] { server.state.agents.filter { $0.orchestrator != nil } }
    func lead(_ id: AgentID) -> OrchestratorLead? { server.state.agents.first { $0.id == id }?.orchestrator }
    private func leadID(of thread: AgentID) -> AgentID? { leads.first { $0.orchestrator?.work(of: thread) != nil }?.id }

    /// Changes one lead's record and saves it before anything acts on it. One at a time and in the order asked, so what a later change
    /// says is never undone by an earlier one that was slower to save.
    @discardableResult
    func change<T: Sendable>(_ id: AgentID, checking projects: [Space] = [], _ body: @escaping @Sendable (inout OrchestratorLead, Date) throws -> T) async throws -> T {
        try await change(id, dispatchCall: nil, checking: projects) { lead, now, _ in try body(&lead, now) }
    }

    private func change<T: Sendable>(_ id: AgentID, dispatchCall: String?, checking projects: [Space] = [], _ body: @escaping @Sendable (inout OrchestratorLead, Date, Range<Int>?) throws -> T) async throws -> T {
        let before = saving, now = Date()
        let save = Task { @MainActor [server] in
            await before?.value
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

    /// `change` for something that happened rather than something asked for: a lead deleted meanwhile is no failure.
    private func note(_ id: AgentID, _ body: @escaping @Sendable (inout OrchestratorLead, Date) -> Void) async {
        do { try await change(id) { body(&$0, $1) } } catch { ShepherdLog.warning("orchestrator \(id): \(error)") }
    }

    // MARK: The lead's tools

    func perform(_ request: OrchestratorCall, from id: AgentID) async throws -> String {
        guard let current = lead(id) else { throw OrchestratorRefusal("This thread is not an Orchestrator.") }
        switch request {
        case .consult, .inbox, .resolve:
            throw OrchestratorRefusal("Consultations require a live tool connection.")
        case .status(let work):
            for item in current.work where work == nil || work == item.id {
                if let remote = item.placement?.remote {
                    if item.followsRemote || item.needsOutcomeValidation { await workerChanged(id, remote.dispatchID) }
                    await refreshRemotePull(id, item.id)
                }
            }
            guard let current = lead(id) else { throw OrchestratorRefusal("The lead no longer exists.") }
            if let work {
                guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
                return OrchestratorText.detail(item, in: current, agents: server.state.agents, lastMessage: item.threadID.flatMap(server.lastAssistantText))
            }
            return OrchestratorText.board(current, agents: server.state.agents, spaces: server.state.spaces.filter { !$0.hidden }, home: server.state.agents.first { $0.id == id }?.spaceID)
        case .dispatch(let drafts, let callID):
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
                var thinking = draft.thinking
                if draft.speed == .fast {
                    model = model ?? sender.model.map { (sender.engine ?? .pi).qualified($0) } ?? hosting.defaults().model
                    thinking = thinking ?? hosting.defaults().thinking
                }
                ready.append((.init(title: draft.title, brief: draft.brief, kind: draft.kind ?? .change, spaceID: space, model: model,
                                    thinking: thinking, speed: draft.speed, reviews: draft.reviews, host: host), draft.after ?? []))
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
                item.reviews != nil || !item.after.isEmpty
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
            var preview = current
            for index in ready.indices where !knownReplay && ready[index].work.speed == .fast {
                guard let model = ready[index].work.model else { throw OrchestratorRefusal("Fast requires a pinned model.") }
                ready[index].work.model = try await server.spawnModel(model).get()
                try await server.validateFastSpawn(model: ready[index].work.model)
            }
            let asked = ready
            preview = current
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
                "W\(item.id) \(item.title)" + (item.after.isEmpty ? "" : " (after " + item.after.map { "W\($0)" }.joined(separator: ", ") + ")")
            }.joined(separator: "; ")
                + ". You will be told when each finishes. Don't poll: end your turn unless you have more to dispatch or tell the person."
        case .send(let work, let text):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
            if let remote = item.placement?.remote {
                throw OrchestratorRefusal("W\(work) is on \(remote.name). This host cannot send follow-ups to remote workers yet.")
            }
            guard let thread = item.threadID else { throw OrchestratorRefusal("W\(work) has no thread to write to. Dispatch new work instead.") }
            let name = server.state.agents.first { $0.id == id }?.name ?? "Orchestrator"
            switch await deliver(AgentMessageFraming.framed(from: name, text), to: thread) {
            case .sent:
                break
            case .refused(let reason):
                throw OrchestratorRefusal("W\(work): \(reason)")
            case .unavailable:
                throw OrchestratorRefusal("W\(work)'s thread could not be started, so it did not get this. Try again in a moment, or dispatch new work from its branch.")
            }
            try await change(id) { lead, now in try lead.resumed(work, at: now) }
            lastSeen[thread] = Date()
            return "Sent to W\(work)."
        case .finish(let work, let outcome, let note):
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
            if let remote = item.placement?.remote, item.followsRemote { await cancelWorker(remote.dispatchID, parent: id) }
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
        let threads = try await change(id) { lead, now in lead.stop(at: now) }
        approvals[id] = nil
        for thread in threads { working.remove(thread); server.stopThread(thread) }
        server.stopThread(id)
        for item in lead(id)?.work ?? [] where item.state == .stopped {
            if let remote = item.placement?.remote { await cancelWorker(remote.dispatchID, parent: id) }
        }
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
        let defaults = hosting.defaults()
        let model = item.model ?? sender.model.map { sender.engine?.qualified($0) ?? $0 } ?? defaults.model
        let localDetail: String
        do {
            switch try await startOnFleet(item, parent: sender, lead: current, space: space, model: model, defaults: defaults) {
            case .submitted: return
            case .local(let detail): localDetail = detail
            }
        } catch let wait as OrchestratorFlight.Deferred {
            if item.detail != wait.reason {
                await note(id) { lead, _ in
                    guard let index = lead.work.firstIndex(where: { $0.id == item.id && $0.state == .waiting }) else { return }
                    lead.work[index].detail = wait.reason
                }
            }
            return
        } catch {
            let reason = String(describing: error)
            await note(id) { lead, now in lead.refusePlacement(item.id, reason, at: now) }
            tell(id)
            return
        }
        let thread = AgentID()
        let branch = space.flatMap { GitWorktree.isRepo($0.path) ? "orchestrator/w\(item.id)-\(GitWorktree.generatedBranch())" : nil }
        let repository = await Task.detached { space.flatMap(OrchestratorRepository.verified) }.value
        do {
            guard try await change(id, checking: [space].compactMap { $0 }, { lead, now in
                guard lead[item.id] == item else { return false }
                if item.reviews != nil { _ = try OrchestratorRevision.required(for: item, in: lead) }
                return lead.claim(item.id, thread: thread, branch: branch, repository: repository, detail: localDetail, at: now)
            }) else { return }
        } catch {
            // Still waiting, so the next tick tries again.
            ShepherdLog.warning("orchestrator \(id): W\(item.id) could not be claimed: \(error)")
            return
        }
        lastSeen[thread] = Date()
        do {
            guard let space else { throw OrchestratorRefusal("Its project was removed from Shepherd.") }
            guard let create = server.onRemoteCreateAgent else { throw OrchestratorRefusal("This Mac can't start threads right now.") }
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
            } else if branch != nil { request.worktreeBase = current.base(of: item) }
            _ = try await withCheckedThrowingContinuation { (done: CheckedContinuation<AgentID, Error>) in
                create(request) { done.resume(with: $0.mapError { $0 as Error }) }
            }
            if (try? await change(id, { lead, _ in lead.started(item.id, thread: thread, model: model) })) != true {
                // The assignment disappeared during launch. Stop, but without a live
                // assignment we cannot prove the checkout safe for automatic deletion.
                server.stopThread(thread)
            }
        } catch {
            let reason = (error as? RemoteCreateAgentError)?.message ?? String(describing: error)
            await note(id) { lead, now in lead.couldNotStart(item.id, thread: thread, reason, at: now) }
            tell(id)
        }
    }

    // MARK: What threads do

    private func statusChanged(_ agent: AgentID, _ status: AgentStatus, _ failure: TurnFailure?) {
        lastSeen[agent] = Date()
        if lead(agent) != nil {
            if status == .done || status == .idle { leadRested(agent) }
            return
        }
        guard let id = leadID(of: agent) else { return }
        switch status {
        case .working:
            working.insert(agent)
            continued.insert(agent)
            guard let state = lead(id)?.work(of: agent)?.state, state != .working else { return }
            Task { await note(id) { lead, now in lead.workingAgain(agent, at: now) } }
        case .blocked:
            Task {
                // Native human gates stay here. Routine consultations use a separate host tool, never this status.
                await note(id) { lead, now in lead.needsPerson(agent, "Asked you a question in its thread", tellLead: false, at: now) }
            }
        case .done:
            guard working.remove(agent) != nil else { return }
            // Captured at the status edge, before the awaits below: only this turn is ever acknowledged, never a newer
            // one that lands while its report is being recorded.
            let stamp = server.state.agents.first(where: { $0.id == agent })?.completedAt
            Task { await turnEnded(agent, failure, lead: id, completedStamp: stamp) }
        case .idle: break
        }
    }

    private func turnEnded(_ agent: AgentID, _ failure: TurnFailure?, lead id: AgentID, completedStamp: Double?) async {
        if let failure {
            let reason = failure.message ?? "Its turn failed."
            if ProviderLimit.isLimit(reason), await moveOffLimit(agent, lead: id, reason: reason) { return }
            await note(id) { lead, now in lead.turnFailed(agent, reason, at: now) }
        } else {
            let text = server.lastAssistantText(agent) ?? ""
            // Only the lookup callback distinguishes an authoritative absence from an offline cached result.
            await server.pullRequestLinks?.refresh(agent)
            await noting?.value
            await note(id) { lead, now in lead.turnEnded(agent, text: text, pullRequest: nil, at: now) }
            await markReportSeen(agent, lead: id, completedStamp: completedStamp)
        }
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

    /// Goes on with the first model the person approved from another provider. With none, the work waits for them.
    private func moveOffLimit(_ agent: AgentID, lead id: AgentID, reason: String) async -> Bool {
        guard let current = lead(id), let item = current.work(of: agent) else { return false }
        // A model fallback is a different assignment; never carry a Fast thread's tier across it.
        if item.speed == .fast || server.state.agents.first(where: { $0.id == agent })?.serviceTier == .fast {
            await note(id) { lead, now in lead.needsPerson(agent, "Fast cannot move to another model automatically. Wait for the limit to reset or dispatch new work.", tellLead: true, at: now) }
            tell(id)
            return true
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
        guard !candidates.isEmpty else {
            await note(id) { lead, now in lead.needsPerson(agent, "Its provider's limit was reached. Tell the Orchestrator which other model it may use, or continue it once the limit resets", tellLead: true, at: now) }
            tell(id)
            return true
        }
        for next in candidates {
            do {
                try await server.setThreadModel(agent, to: next)
                guard await deliver(OrchestratorText.moved(to: next), to: agent).delivered else { return false }
                await note(id) { lead, date in
                    guard let index = lead.work.firstIndex(where: { $0.threadID == agent }) else { return }
                    lead.work[index].model = next
                    lead.work[index].detail = "Moved to \(next): the other provider's limit was reached"
                    lead.work[index].updatedAt = date
                }
                return true
            } catch {
                ShepherdLog.warning("orchestrator \(id): \(agent) could not move to \(next): \(error)")
            }
        }
        return false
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
        // No thread, no receipt to reconcile against: the wake gate would refuse a thread-less
        // agent forever, so its news goes plain. Agents with a thread keep wake delivery.
        var wake = wake
        if wake != nil, server.queue.sync(execute: { server.rpcThread(forAgent: id) }) == nil { wake = nil }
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
            for item in current.work where item.placement?.remote != nil {
                await refreshRemotePull(id, item.id)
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
            for item in current.work where item.state == .working && item.brief == nil {
                guard item.reviews == nil || current.isCurrentReviewer(item),
                      let id = item.threadID, !continued.contains(id),
                      let status = server.state.agents.first(where: { $0.id == id })?.status, status == .idle || status == .done else { continue }
                threads.append(id)
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for thread in threads {
                group.addTask { @MainActor in
                    // One that couldn't be reached is tried again next tick; a deterministic policy refusal is not retried.
                    switch await self.deliver(OrchestratorText.interrupted, to: thread) {
                    case .sent, .refused: self.continued.insert(thread)
                    case .unavailable: break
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
                if let remote = item.placement?.remote {
                    if item.followsRemote || item.needsOutcomeValidation || item.state == .stopped || remote.result != nil {
                        await workerChanged(leadAgent.id, remote.dispatchID)
                    }
                    continue
                }
                guard let thread = item.threadID else { continue }
                guard let agent = agents[thread] else {
                    // Being made now, or the host went before it was: then it goes back in line.
                    if item.brief != nil, item.state == .working {
                        guard !pumping.contains(leadAgent.id) else { continue }
                        await note(leadAgent.id) { lead, now in
                            guard let index = lead.work.firstIndex(where: { $0.threadID == thread }), lead.work[index].brief != nil else { return }
                            lead.work[index].wait(at: now)
                        }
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
