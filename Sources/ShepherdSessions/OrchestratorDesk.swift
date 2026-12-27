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
    private var pumping: Set<AgentID> = []
    private var pumpAgain: Set<AgentID> = []
    private var telling: Set<AgentID> = []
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
                case .done: Task { await turnEnded(thread, nil, lead: agent.id) }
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
        let before = saving, now = Date()
        let save = Task { @MainActor [server] in
            await before?.value
            return try await Self.save(id, on: server, checking: projects) { try body(&$0, now) }
        }
        saving = Task { _ = await save.result }
        return try await save.value
    }

    /// A save that lost to other writes is made again: what a thread did happens once, so dropping it would leave its work standing
    /// still. `body` runs more than once for one save and must decide the same each time, so it is given the time.
    private static func save<T: Sendable>(_ id: AgentID, on server: SessionServer, checking projects: [Space], _ body: @escaping @Sendable (inout OrchestratorLead) throws -> T) async throws -> T {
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
                if let remote = item.placement?.remote, item.followsRemote { await workerChanged(id, remote.dispatchID) }
            }
            guard let current = lead(id) else { throw OrchestratorRefusal("The lead no longer exists.") }
            if let work {
                guard let item = current[work] else { throw OrchestratorRefusal("There is no W\(work).") }
                return OrchestratorText.detail(item, in: current, lastMessage: item.threadID.flatMap(server.lastAssistantText))
            }
            return OrchestratorText.board(current, spaces: server.state.spaces.filter { !$0.hidden }, home: server.state.agents.first { $0.id == id }?.spaceID)
        case .dispatch(let drafts, let callID):
            guard !current.stopped else { throw OrchestratorRefusal("The person stopped this work. Wait for them to write to you.") }
            let state = server.state
            let home = state.agents.first { $0.id == id }?.spaceID
            var ready: [(work: OrchestratorWork.Draft, after: [String])] = []
            for draft in drafts {
                let space = try Self.space(draft.project, home: home, in: state)
                let host = try await server.workerDestination(draft.host?.trimmingCharacters(in: .whitespacesAndNewlines), parent: id)
                ready.append((.init(title: draft.title, brief: draft.brief, kind: draft.kind ?? .change, spaceID: space, model: draft.model,
                                    thinking: draft.thinking, reviews: draft.reviews, host: host), draft.after ?? []))
            }
            guard !ready.isEmpty else { throw OrchestratorRefusal("Name at least one piece of work.") }
            let asked = ready
            // Preflight on a copy so a failed lookup cannot charge a review
            // round or publish any siblings. Replays don't perform a new lookup.
            var discovered: [Int: OrchestratorPullRequest] = [:]
            if !current.hasDispatched(callID) {
                for (draft, _) in asked {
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
            var preview = current
            let numbers = try preview.dispatch(asked, callID: callID, remoteReviews: remoteReviews, at: Date())
            // A restored board receipt alone is not evidence of execution.
            // Validate after edges against the live ledger before saving siblings.
            let checked = numbers.compactMap { current[$0] == nil ? preview[$0] : nil }.filter { item in
                item.reviews != nil || !item.after.isEmpty
            }
            for item in checked {
                guard let revision = try OrchestratorRevision.required(for: item, in: preview, deferUnfinished: true) else { continue }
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
            // All or none: a refused item leaves nothing half dispatched.
            let projects = state.spaces.filter { space in checked.contains { $0.spaceID == space.id } }
            let made = try await change(id, checking: projects) { lead, now in
                guard !lead.stopped else { throw OrchestratorRefusal("The person stopped this work.") }
                guard checked.isEmpty || lead == current else {
                    throw OrchestratorRefusal("Work changed while validating the dependency. Refresh and retry.")
                }
                return try lead.dispatch(asked, callID: callID, remoteReviews: remoteReviews, at: now).compactMap { lead[$0] }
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
            guard await deliver(AgentMessageFraming.framed(from: name, text), to: thread) else {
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
            if state != .needsYou, let thread = item.threadID { server.stopThread(thread); await close(thread, of: id) }
            pump(id)
            return "W\(work) is \(OrchestratorText.word(state))."
        case .setFallbacks(let models):
            let known = Set(server.modelListing().models)
            if let unknown = models.first(where: { !known.contains($0) }) { throw OrchestratorRefusal("\(unknown) is not an available model.") }
            try await change(id) { lead, _ in lead.fallbackModels = models }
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
        let threads = try await change(id) { lead, now in lead.stop(at: now) }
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
        guard !server.drainsForUpdate, let current = lead(id) else { return }
        // Everything that can start does: how much to run at once is the person's and the Orchestrator's to decide, not a number here.
        let next = current.startable
        await withTaskGroup(of: Void.self) { group in
            for item in next { group.addTask { await self.start(item, for: id) } }
        }
    }

    private func start(_ item: OrchestratorWork, for id: AgentID) async {
        guard let sender = server.state.agents.first(where: { $0.id == id }), let current = sender.orchestrator else { return }
        let space = server.state.spaces.first { $0.id == item.spaceID }
        let defaults = hosting.defaults()
        let model = item.model ?? sender.model.map { sender.engine?.qualified($0) ?? $0 } ?? defaults.model
        do {
            if try await startOnFleet(item, parent: sender, lead: current, space: space, model: model, defaults: defaults) { return }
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
                if item.reviews != nil { _ = try OrchestratorRevision.required(for: item, in: lead) }
                return lead.claim(item.id, thread: thread, branch: branch, repository: repository, at: now)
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
            var request = RemoteCreateAgentRequest(spaceID: space.id, cwd: space.path, model: model,
                                                   thinking: item.thinking ?? defaults.thinking,
                                                   initialPrompt: OrchestratorText.brief(item, in: current))
            request.name = item.title
            request.agentID = thread
            request.startedBy = StartedBy(agentID: id, agentTitle: sender.name, at: Date().timeIntervalSince1970 * 1000, depth: sender.threadDepth + 1,
                                          asksFirst: server.startsAskingThreads(sender, in: server.state))
            request.startedBy?.orchestratorWork = item.id
            request.worktreeBranch = branch
            // An earlier worker's branch is local, so work that follows it needs no push and no merge.
            if let head = item.reviewingHead {
                guard branch != nil else { throw OrchestratorRefusal("Cannot create a pinned review checkout.") }
                request.requiredReviewHead = head
                request.worktreeBase = head
                request.worktreeFetchFirst = false
            } else if branch != nil { request.worktreeBase = current.base(of: item) }
            _ = try await withCheckedThrowingContinuation { (done: CheckedContinuation<AgentID, Error>) in
                create(request) { done.resume(with: $0.mapError { $0 as Error }) }
            }
            if (try? await change(id, { lead, _ in lead.started(item.id, thread: thread, model: model) })) != true {
                // Stopped, or the lead was deleted, while the checkout was made: nothing of it is wanted.
                server.stopThread(thread)
                try await server.deleteAgentRemovingWorktree(thread)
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
            Task { await turnEnded(agent, failure, lead: id) }
        case .idle: break
        }
    }

    private func turnEnded(_ agent: AgentID, _ failure: TurnFailure?, lead id: AgentID) async {
        if let failure {
            let reason = failure.message ?? "Its turn failed."
            if ProviderLimit.isLimit(reason), await moveOffLimit(agent, lead: id, reason: reason) { return }
            await note(id) { lead, now in lead.turnFailed(agent, reason, at: now) }
        } else {
            let text = server.lastAssistantText(agent) ?? ""
            let link = await server.pullRequestLinks?.refresh(agent)
            let seen = link.map { OrchestratorPullRequest(number: $0.ref.number, url: $0.ref.url, merged: $0.state == .merged, head: $0.headRefOid) }
            await note(id) { lead, now in lead.turnEnded(agent, text: text, pullRequest: seen, at: now) }
        }
        tell(id)
        pump(id)
    }

    /// Goes on with the first model the person approved from another provider. With none, the work waits for them.
    private func moveOffLimit(_ agent: AgentID, lead id: AgentID, reason: String) async -> Bool {
        guard let current = lead(id), let item = current.work(of: agent) else { return false }
        let now = item.model.map(ProviderLimit.provider)
        guard let next = current.fallbackModels.first(where: { ProviderLimit.provider($0) != now }) else {
            await note(id) { lead, now in lead.needsPerson(agent, "Its provider's limit was reached. Tell the Orchestrator which other model it may use, or continue it once the limit resets", tellLead: true, at: now) }
            tell(id)
            return true
        }
        do {
            try await server.setThreadModel(agent, to: next)
            guard await deliver(OrchestratorText.moved(to: next), to: agent) else { return false }
        } catch {
            ShepherdLog.warning("orchestrator \(id): \(agent) could not move to \(next): \(error)")
            return false
        }
        await note(id) { lead, date in
            guard let index = lead.work.firstIndex(where: { $0.threadID == agent }) else { return }
            lead.work[index].model = next
            lead.work[index].detail = "Moved to \(next): the other provider's limit was reached"
            lead.work[index].updatedAt = date
        }
        return true
    }

    /// GitHub's word on a worker's pull request, from `PullRequestLinks`.
    func pullRequestSeen(_ agent: AgentID, _ link: ThreadPullRequest?) {
        guard let link, let id = leadID(of: agent) else { return }
        let seen = OrchestratorPullRequest(number: link.ref.number, url: link.ref.url, merged: link.state == .merged, head: link.headRefOid)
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
    func tell(_ id: AgentID) {
        guard let agent = server.state.agents.first(where: { $0.id == id }), let current = agent.orchestrator, !current.stopped,
              !current.updates.isEmpty, agent.status == .done || agent.status == .idle, telling.insert(id).inserted else { return }
        let sent = current.updates
        Task {
            defer { telling.remove(id) }
            guard await deliver(OrchestratorText.updates(sent, in: current), to: id) else { return }
            // Only what was sent goes: something newer may have arrived since.
            await note(id) { lead, _ in lead.updates.removeAll { sent.contains($0) } }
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
            for item in current.work where item.state == .working && item.brief == nil {
                guard let id = item.threadID, !continued.contains(id),
                      let status = server.state.agents.first(where: { $0.id == id })?.status, status == .idle || status == .done else { continue }
                threads.append(id)
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for thread in threads {
                group.addTask { @MainActor in
                    // One that couldn't be reached is tried again next tick.
                    if await self.deliver(OrchestratorText.interrupted, to: thread) { self.continued.insert(thread) }
                }
            }
        }
    }

    /// Once a minute, and as the host starts: work that waited out a restart, deleted threads, quiet ones, and news not delivered yet.
    private func tick() async {
        let agents = Dictionary(server.state.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for leadAgent in leads {
            guard let current = leadAgent.orchestrator else { continue }
            for item in current.work {
                if let remote = item.placement?.remote {
                    if item.followsRemote || item.state == .stopped || remote.result != nil {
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
