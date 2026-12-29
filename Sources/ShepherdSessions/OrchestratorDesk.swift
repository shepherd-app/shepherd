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
    /// Told to go on after this host's start. Once each.
    private var continued: Set<AgentID> = []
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
    private var pumpAgain: Set<AgentID> = []
    private var telling: Set<AgentID> = []
    /// Test seam for a harness that replies before delivery has returned to the desk.
    var reviewDelivered: (@MainActor (AgentID) async throws -> Void)?
    private var ticker: Task<Void, Never>?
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
    private func lead(_ id: AgentID) -> OrchestratorLead? { server.state.agents.first { $0.id == id }?.orchestrator }
    private func leadID(of thread: AgentID) -> AgentID? { leads.first { $0.orchestrator?.work(of: thread) != nil }?.id }

    /// Changes one lead's record and saves it before anything acts on it. One at a time and in the order asked, so what a later change
    /// says is never undone by an earlier one that was slower to save.
    @discardableResult
    private func change<T: Sendable>(_ id: AgentID, _ body: @escaping @Sendable (inout OrchestratorLead, Date) throws -> T) async throws -> T {
        let before = saving, now = Date()
        let save = Task { @MainActor [server] in
            await before?.value
            return try await Self.save(id, on: server) { try body(&$0, now) }
        }
        saving = Task { _ = await save.result }
        return try await save.value
    }

    /// A save that lost to other writes is made again: what a thread did happens once, so dropping it would leave its work standing
    /// still. `body` runs more than once for one save and must decide the same each time, so it is given the time.
    private static func save<T: Sendable>(_ id: AgentID, on server: SessionServer, _ body: @escaping @Sendable (inout OrchestratorLead) throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await server.commitStateOffQueue { state in
                    guard let index = state.agents.firstIndex(where: { $0.id == id }), var lead = state.agents[index].orchestrator else {
                        throw OrchestratorRefusal("This thread is not an Orchestrator.")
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
        case .status(let work, let report, let offset):
            if let report {
                guard let work, let item = current[work], let archive = item.reviewArchive,
                      report > 0, (offset ?? 0) >= 0 else { throw OrchestratorRefusal("Specify work with retained reviews and a positive report number.") }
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
            if let work {
                guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
                var firstReport: Int?
                if let archive = item.reviewArchive {
                    let store = OrchestratorReports(root: server.store.url.deletingLastPathComponent(), owner: id, archive: archive)
                    firstReport = await withCheckedContinuation { done in
                        server.reportFiles.async { done.resume(returning: store.first(work: item)) }
                    }
                }
                return OrchestratorText.detail(item, in: current, agents: server.state.agents, lastMessage: item.reviews == nil ? item.threadID.flatMap(server.lastAssistantText) : nil, firstReport: firstReport)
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
                                    thinking: thinking, speed: draft.speed, reviews: draft.reviews, baseBranch: draft.baseBranch), draft.after ?? []))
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
                    + (item.baseBranch.map { " (from \($0))" } ?? "")
            }.joined(separator: "; ")
                + ". You will be told when each finishes. Don't poll: end your turn unless you have more to dispatch or tell the person."
        case .send(let work, let text):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
            guard item.reviewStorageFailed != true else { throw OrchestratorReports.unavailable }
            guard let thread = item.threadID else { throw OrchestratorRefusal("W\(work) has no thread to write to. Dispatch new work instead.") }
            let name = server.state.agents.first { $0.id == id }?.name ?? "Orchestrator"
            let reservation = item.reviews.map { _ in UUID() }
            if let reservation {
                try await change(id) { lead, _ in try lead.reserveReviewSend(thread, token: reservation) }
            }
            let outcome = await deliver(AgentMessageFraming.framed(from: name, text), to: thread, review: reservation)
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
            if reservation == nil { try await change(id) { lead, now in try lead.resumed(work, at: now) } }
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
        let threads = try await change(id) { lead, now in lead.stop(at: now) }
        approvals[id] = nil
        for thread in threads { working.remove(thread); server.stopThread(thread) }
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
        let review = item.reviews.map { _ in ReviewDispatch(thread: thread, token: UUID()) }
        let branch = space.flatMap { GitWorktree.isRepo($0.path) ? "orchestrator/w\(item.id)-\(GitWorktree.generatedBranch())" : nil }
        do {
            guard try await change(id, { lead, now in
                guard lead[item.id] == item else { return false }
                // Its project is gone: fail inside this same mutation, so no running
                // assignment is ever persisted on the way to the refusal.
                guard let spaceName = space?.name else {
                    guard lead.claim(item.id, thread: thread, branch: nil, reviewToken: review?.token, at: now) else { return false }
                    lead.couldNotStart(item.id, thread: thread, "Its project was removed from Shepherd.", at: now)
                    return false
                }
                // No git checkout to start a constrained base from: claim and refuse atomically
                // instead of starting silently in the project's live files. Decided here, on the
                // fresh record, so a parent that just merged still starts — and anything undecided
                // never launches. The recorded update goes out on the next trigger; telling now
                // would start the lead's harness mid-pump and race sibling launches.
                if branch == nil, let need = lead.base(of: item) ?? lead.requiredCommit(of: item) {
                    guard lead.claim(item.id, thread: thread, branch: nil, reviewToken: review?.token, at: now) else { return false }
                    lead.couldNotStart(item.id, thread: thread, "W\(item.id) must start from \(need), but \(spaceName) is not a git checkout.", at: now)
                    return false
                }
                return lead.claim(item.id, thread: thread, branch: branch, reviewToken: review?.token, at: now)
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
            request.openingReview = review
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
            } else if branch != nil {
                request.worktreeBase = current.base(of: item)
                request.requiredBaseCommit = current.requiredCommit(of: item)
            }
            _ = try await withCheckedThrowingContinuation { (done: CheckedContinuation<AgentID, Error>) in
                create(request) { done.resume(with: $0.mapError { $0 as Error }) }
            }
            if (try? await change(id, { lead, _ in lead.started(item.id, thread: thread, model: model) })) != true {
                // The assignment disappeared during launch. Stop, but without a live
                // assignment we cannot prove the checkout safe for automatic deletion.
                server.stopThread(thread)
            }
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
                let reason = (error as? RemoteCreateAgentError)?.message ?? String(describing: error)
                await note(id) { lead, now in lead.couldNotStart(item.id, thread: thread, reason, at: now) }
            }
            tell(id)
        }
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
                let proof = await verifyCommit(agent, lead: id)
                // The person answers in that thread; the lead can't, so it isn't woken for it.
                await note(id) { lead, now in
                    lead.needsPerson(agent, "Asked you a question in its thread", tellLead: false, at: now)
                    _ = Self.record(proof, for: agent, in: &lead, at: now)
                }
                if case .verified = proof { pump(id) }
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

    private func turnEnded(_ agent: AgentID, _ failure: TurnFailure?, lead id: AgentID, completedStamp: Double?) async {
        if lead(id)?.work(of: agent)?.reviews != nil {
            await server.flushReviewReports()
            guard let item = lead(id)?.work(of: agent) else { return }
            if item.reviewStorageFailed == true {
                await note(id) { lead, now in
                    lead.needsPerson(agent, OrchestratorReports.unavailable.description, tellLead: true, at: now)
                }
                tell(id)
                return
            }
            // Only the operation-bound file completion can settle a successful review. A settled
            // review is routine (#1577): acknowledge it exactly like an ordinary consumed turn.
            guard failure != nil, item.reviewOperations?.isEmpty == true, item.state == .working else {
                if failure == nil, item.state == .done {
                    await markReportSeen(agent, lead: id, completedStamp: completedStamp)
                }
                tell(id)
                pump(id)
                return
            }
        }
        if let failure {
            let reason = failure.message ?? "Its turn failed."
            if ProviderLimit.isLimit(reason), await moveOffLimit(agent, lead: id, reason: reason) { return }
            await note(id) { lead, now in lead.turnFailed(agent, reason, at: now) }
        } else {
            let text = server.lastAssistantText(agent) ?? ""
            // Only the lookup callback distinguishes an authoritative absence from an offline cached result.
            await server.pullRequestLinks?.automaticRefresh(agent)
            await noting?.value
            let proof = await verifyCommit(agent, lead: id)
            await note(id) { lead, now in
                lead.turnEnded(agent, text: text, pullRequest: nil, at: now)
                guard !Self.record(proof, for: agent, in: &lead, at: now) else { return }
                switch proof {
                case .empty: Self.setDetail(OrchestratorWork.noCommitsDetail, for: agent, in: &lead)
                case .mismatched: Self.setDetail(OrchestratorWork.offBranchDetail, for: agent, in: &lead)
                case .unprovable: Self.setDetail(OrchestratorWork.unprovableDetail, for: agent, in: &lead)
                case .verified, .none: break
                }
            }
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
            let proof = await verifyCommit(agent, lead: id)
            await note(id) { lead, now in
                lead.needsPerson(agent, "Its provider's limit was reached. Tell the Orchestrator which other model it may use, or continue it once the limit resets", tellLead: true, at: now)
                _ = Self.record(proof, for: agent, in: &lead, at: now)
            }
            tell(id)
            if case .verified = proof { pump(id) }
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
            guard let item = lead(id)?.work(of: agent), item.kind == .change,
                  item.pullRequest?.checks != nil || item.reviewMark?.action == .readyToMerge else { return }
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
    private func deliver(_ text: String, to id: AgentID, wake: OrchestratorWake? = nil, review: UUID? = nil) async -> DeliveryResult {
        // Provider fallback and restart continuations are also dispatched review work.
        if review == nil, wake == nil, let owner = leadID(of: id), lead(owner)?.work(of: id)?.reviews != nil {
            let token = UUID()
            do {
                try await change(owner) { lead, _ in try lead.reserveReviewSend(id, token: token) }
                let sent = await deliver(text, to: id, review: token)
                try await change(owner) { lead, now in lead.resolveReviewSend(id, token: token, accepted: sent.delivered, at: now) }
                return sent
            } catch { return .unavailable }
        }
        func stillWanted() -> Bool {
            if let review { return leadID(of: id).flatMap { lead($0)?.work(of: id)?.reviewSending } == review }
            guard let wake else { return true }
            guard let agent = server.state.agents.first(where: { $0.id == id }), let current = agent.orchestrator else { return false }
            return agent.canHearWork && wake.matches(current) && server.orchestratorDesk === self
        }
        guard stillWanted(), let agent = server.state.agents.first(where: { $0.id == id }) else { return .unavailable }
        let work = leadID(of: id).flatMap { lead($0)?.work(of: id) }
        if let refusal = SpawnSpeed.deliveryRefusal(to: agent, requested: work?.speed, model: work?.model) {
            return .refused(refusal)
        }
        if await server.pushMessage(toAgent: id, text: text, wake: wake, review: review) { return .sent }
        let session = server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
        let runs = if let session { await server.sessionInfo(sessionID: session)?.isAlive == true } else { false }
        guard stillWanted() else { return .unavailable }
        if runs, wake != nil || review != nil { return .unavailable } // retry undelivered news on the next idle event or tick
        if !runs { await server.startThreadPi(id, hosting: hosting) }
        // Its extensions connect a moment after it starts. Under the tools' own 30 seconds.
        let deadline = ContinuousClock.now + .seconds(25)
        for _ in 0..<50 {
            guard stillWanted(), ContinuousClock.now < deadline,
                  let live = server.state.agents.first(where: { $0.id == id }) else { return .unavailable }
            if let refusal = SpawnSpeed.deliveryRefusal(to: live, requested: work?.speed, model: work?.model) {
                return .refused(refusal)
            }
            if await server.pushMessage(toAgent: id, text: text, wake: wake, review: review) { return .sent }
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
                guard !item.reviewProtected, item.reviews == nil || current.isCurrentReviewer(item),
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
            await note(id) { lead, _ in
                // Revalidate after the await: same thread on the same branch, still unverified.
                guard lead[item.id]?.threadID == thread, lead[item.id]?.branch == branch,
                      lead[item.id]?.verifiedCommit == nil else { return }
                lead.commitVerified(thread, commit: head)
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

    /// Once a minute, and as the host starts: work that waited out a restart, deleted threads, quiet ones, and news not delivered yet.
    func tick() async {
        server.queue.async { [server] in server.pruneReviewReports() }
        let agents = Dictionary(server.state.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for leadAgent in leads {
            guard let current = leadAgent.orchestrator else { continue }
            for item in current.work {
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
            await reconcileUnverified(leadAgent.id)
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
