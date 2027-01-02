import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// When a local thread's turns and questions post a banner (NotifCatalog, NotifMac). The app and
/// a host with no app decide alike; each passes where banners go, whether someone is watching,
/// and its settings. `AgentBanners` words them.
@MainActor
public final class ThreadBanners {
    public struct Sink {
        public var post: @MainActor (AgentBanner) -> Void
        public var remove: @MainActor ([String]) -> Void
        /// The thing is on screen with Shepherd in front: its turns and questions stay quiet.
        public var isWatching: @MainActor (BannerTarget) -> Bool
        /// Settings ▸ Agents ▸ Notify when a turn finishes: the one banner that can be muted.
        public var notifyOnTurnFinished: @MainActor () -> Bool
        /// Someone else posts the turns and questions for now (the background host's own app,
        /// connected): only the notify tool's banners post here.
        public var quiet: @MainActor () -> Bool = { false }
        /// VoiceOver's word for what a watched thread posts no banner for.
        public var announce: @MainActor (ThreadAnnouncement) -> Void

        public init(post: @escaping @MainActor (AgentBanner) -> Void, remove: @escaping @MainActor ([String]) -> Void,
                    isWatching: @escaping @MainActor (BannerTarget) -> Bool,
                    notifyOnTurnFinished: @escaping @MainActor () -> Bool,
                    announce: @escaping @MainActor (ThreadAnnouncement) -> Void = { _ in }) {
            self.announce = announce
            self.post = post
            self.remove = remove
            self.isWatching = isWatching
            self.notifyOnTurnFinished = notifyOnTurnFinished
        }
    }

    /// The host's server, observed by `observeServer`; nil in the app, which reports to it.
    private let server: SessionServer?
    private let state: @MainActor () -> ShepherdState
    /// The threads' requests: the server's, or the background host's for its app.
    private let request: @MainActor (AgentID, NativeThreadRequest) async throws -> NativeThreadResult
    private let sink: Sink
    /// The question each thread asks, so it posts once and goes when answered.
    public private(set) var asks = ThreadAsks<AgentID>()
    private var statusReports: [AgentID: UUID] = [:]
    /// Threads whose turn or goal banner may be in Notification Center, so each is taken down once.
    private var statusUp: Set<AgentID> = []
    /// Whether the first adopted state has taken down what was left from before this launch.
    private var swept = false
    /// Each thread's goal state as last reported, so meeting it posts once.
    private var goalStates: [AgentID: String] = [:]
    /// Whether the goals already waiting at the first look have been taken as posted (`takeWaitingGoalsAsPosted`).
    private var tookWaitingGoals = false
    /// The "Goal met" banner being worded.
    private var goalReports: [AgentID: UUID] = [:]
    /// Threads whose next finished turn "Goal met" already stands for.
    private var metTurns: Set<AgentID> = []
    /// Suppresses routine worker completions and intermediate lead wakes while keeping
    /// shipped outcomes, actionable blockers, user chat, and genuine failures visible.
    private var orchestratorNotifications = OrchestratorNotificationPolicy()
    private var seededOrchestratorNotifications = false
    /// How long a blocked thread waits for its question before "Waiting on your answer." posts.
    var waitingDelay: Duration = .seconds(2)
    /// How long a failed turn's banner waits for the checkpoint its Continue needs.
    var checkpointDelay: Duration = .seconds(2)

    /// `state` is the workspace as its host last adopted it (the app's copy, or the server's).
    public init(server: SessionServer, state: @escaping @MainActor () -> ShepherdState, sink: Sink,
                request: (@MainActor (AgentID, NativeThreadRequest) async throws -> NativeThreadResult)? = nil) {
        self.server = server
        self.state = state
        self.sink = sink
        self.request = request ?? { [server] in try await server.nativeThread(agentID: $0, request: $1) }
    }

    /// The app's, whose threads' requests go to its host.
    public init(state: @escaping @MainActor () -> ShepherdState, sink: Sink,
                request: @escaping @MainActor (AgentID, NativeThreadRequest) async throws -> NativeThreadResult) {
        self.server = nil
        self.state = state
        self.sink = sink
        self.request = request
    }

    /// Whether an agent's turns and questions post as a thread's. A design's agent never does:
    /// its chat is the design's, and every banner here words and acts on a thread. Nor does a side chat (`/btw`): it
    /// answers in the side pane of the thread you asked from, and no thread list holds it to open.
    public static func notifiesAsThread(_ agentID: AgentID, in state: ShepherdState) -> Bool {
        guard let agent = state.agents.first(where: { $0.id == agentID }) else { return !state.isDesignAgent(agentID) }
        return state.isOrdinaryThread(agent) && agent.sideChatOf == nil
    }

    /// A status report: a turn that finished (with its closing line) or failed, and an asking
    /// tool that never opened a question.
    public func status(_ agent: Agent, from old: AgentStatus, failure: TurnFailure?) {
        guard Self.notifiesAsThread(agent.id, in: state()) else { return }
        noteGoal(agent, posting: failure == nil)
        guard !sink.quiet() else { return }
        let target = BannerTarget.agent(agent.id)
        // A new turn: the last one's banner is old news.
        if agent.status == .working, old != .working {
            metTurns.remove(agent.id)
            takeDownStatus(agent.id)
        }
        let report = UUID()
        // A report sent again changes nothing a banner being worded depends on.
        if agent.status != old { statusReports[agent.id] = report }
        let watching = sink.isWatching(target)
        if agent.status == .blocked, old == .working, !watching { postWaitingIfNoQuestion(agent.id) }
        // No longer waiting: a "Waiting on your answer." banner (never a question's) comes down.
        if old == .blocked, agent.status != .blocked, !asks.isAsking(agent.id) {
            sink.remove([AgentBanners.identifier("question", target)])
        }
        guard let banner = AgentBanners.status(of: agent, from: old, failure: failure, watching: false) else { return }
        // "Goal met" stands for this turn's end.
        if metTurns.remove(agent.id) != nil, failure == nil, !watching { return }
        guard !watching else {
            if failure == nil { orchestratorNotifications.noteSeen(agent: agent) }
            if failure != nil { sink.announce(.turnFailed) }
            else if sink.notifyOnTurnFinished() { sink.announce(.turnFinished) }
            return
        }
        guard failure == nil else {
            Task { [weak self] in
                guard let self else { return }
                let thread = await self.failedSnapshot(agent.id, report: report)
                guard self.statusReports[agent.id] == report, !self.sink.isWatching(target),
                      Self.notifiesAsThread(agent.id, in: self.state()),
                      self.state().agents.first(where: { $0.id == agent.id })?.piSessionID == agent.piSessionID else { return }
                var stamped = banner
                stamped.recovery = thread.flatMap(AgentBanners.recovery(in:))
                self.postStatus(stamped, of: agent.id)
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let thread = await self.snapshot(agent.id)
            let hostProvenance = await self.hostTurnProvenance(for: agent.id)
            let currentState = self.state()
            let current = currentState.agents.first { $0.id == agent.id } ?? agent
            let reply = thread.flatMap { AgentBanners.closingReply(in: $0.messages) }
            let result = AgentBanners.result(reply)
            guard self.statusReports[agent.id] == report, !self.sink.isWatching(target),
                  self.sink.notifyOnTurnFinished() else { return }
            let provenance = OrchestratorNotificationPolicy.provenance(
                for: current, in: currentState, messages: thread?.messages,
                lastInputFromPerson: hostProvenance.lastInputFromPerson,
                workerOpeningTurn: hostProvenance.workerOpeningTurn
            )
            guard self.orchestratorNotifications.shouldNotifyFinishedTurn(
                agent: current, in: currentState, provenance: provenance
            ) else { return }
            if let finished = AgentBanners.status(of: current, from: old, failure: nil, result: result, watching: false) {
                self.postStatus(finished, of: agent.id)
            }
        }
    }

    /// A failed turn's page, once its checkpoint is known: the host records the turn and asks pi for the
    /// checkpoint just after pi settles, so the report can come first. Past `checkpointDelay` it goes without.
    private func failedSnapshot(_ id: AgentID, report: UUID) async -> NativeThreadSnapshot? {
        let deadline = ContinuousClock.now + checkpointDelay
        var thread = await snapshot(id)
        while let current = thread, AgentBanners.awaitsCheckpoint(current), statusReports[id] == report, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            thread = await snapshot(id)
        }
        return thread
    }

    private func postStatus(_ banner: AgentBanner, of id: AgentID) {
        statusUp.insert(id)
        sink.post(banner)
    }

    /// Takes down the thread's turn or goal banner, and any still being worded.
    private func takeDownStatus(_ id: AgentID) {
        statusReports.removeValue(forKey: id)
        goalReports.removeValue(forKey: id)
        if statusUp.remove(id) != nil { sink.remove([AgentBanners.identifier("status", .agent(id))]) }
    }

    /// The thread is on screen with Shepherd in front: its turn or goal banner was read.
    /// Viewing a working lead briefly does not consume unseen milestones.
    public func shown(_ id: AgentID) {
        takeDownStatus(id)
        if let agent = state().agents.first(where: { $0.id == id }),
           agent.status != .working, agent.orchestrator?.updates.isEmpty != false {
            orchestratorNotifications.noteSeen(agent: agent)
        }
    }

    private func hostTurnProvenance(for id: AgentID) async -> (lastInputFromPerson: Bool?, workerOpeningTurn: Bool) {
        guard let server else { return (nil, false) }
        return await server.enqueueValue { [server] in
            guard let thread = server.rpcThread(forAgent: id) else { return (nil, false) }
            let opening = thread.workerReply.map { $0.turn == thread.turnSequence } ?? false
            return (thread.lastInputFromPerson, opening)
        }
    }

    /// A goal just met posts "Goal met" under the turn's identifier, whatever the turn setting says.
    private func noteGoal(_ agent: Agent, posting: Bool) {
        let before = goalStates[agent.id]
        goalStates[agent.id] = agent.goalState
        let target = BannerTarget.agent(agent.id)
        guard posting, agent.goalState == NativeGoalState.met.rawValue,
              before == NativeGoalState.working.rawValue || before == NativeGoalState.checking.rawValue,
              !sink.quiet(), !sink.isWatching(target) else { return }
        metTurns.insert(agent.id)
        // A turn's banner still being worded would replace this one.
        statusReports.removeValue(forKey: agent.id)
        let report = UUID()
        goalReports[agent.id] = report
        Task { [weak self] in
            guard let self else { return }
            let goal = await self.snapshot(agent.id)?.goal
            guard self.goalReports[agent.id] == report, !self.sink.isWatching(target) else { return }
            self.postStatus(AgentBanners.goalMet(agent, label: goal?.state == .met ? goal?.notificationLabel : nil),
                            of: agent.id)
        }
    }

    /// An asking tool set `blocked`; its question usually follows as `waitingOn`. If none comes,
    /// the thread still waits on you, so say that much.
    private func postWaitingIfNoQuestion(_ id: AgentID) {
        Task { [weak self] in
            guard let delay = self?.waitingDelay else { return }
            try? await Task.sleep(for: delay)
            guard let self, let agent = self.state().agents.first(where: { $0.id == id }), agent.status == .blocked,
                  !self.asks.isAsking(id), !self.sink.isWatching(.agent(id)) else { return }
            self.sink.post(AgentBanners.waiting(agent))
        }
    }

    /// The questions threads ask, from each adopted state: a new one posts, an answered one
    /// comes down, and a deleted agent's go with it. A turn's banner comes down once its completion is
    /// seen on any device.
    public func questions() {
        let state = state()
        if !seededOrchestratorNotifications {
            seededOrchestratorNotifications = true
            orchestratorNotifications.seed(state)
        } else {
            orchestratorNotifications.prune(in: state)
        }
        takeWaitingGoalsAsPosted(state)
        let threads = state.agents.filter { Self.notifiesAsThread($0.id, in: state) }
        for agent in threads { noteGoal(agent, posting: true) }
        guard !sink.quiet() else { return }
        sweepStatus(threads)
        for agent in threads where agent.orchestrator != nil && agent.status != .working {
            let newlyMerged = orchestratorNotifications.consumeConfirmedMerges(for: agent)
            guard !newlyMerged.isEmpty, !sink.isWatching(.agent(agent.id)),
                  sink.notifyOnTurnFinished() else { continue }
            let summary = newlyMerged.map { item in
                let pr = item.pullRequest.map { " (PR #\($0.number))" } ?? ""
                return "Merged W\(item.id) \(item.title)\(pr)"
            }.joined(separator: "; ")
            let target = BannerTarget.agent(agent.id)
            let banner = AgentBanner(identifier: AgentBanners.identifier("status", target), target: target,
                                     title: agent.name, subtitle: "Turn finished", body: summary,
                                     level: .passive, actions: [.open], group: AgentBanners.group(target))
            postStatus(banner, of: agent.id)
        }
        for agent in threads {
            let target = BannerTarget.agent(agent.id)
            switch asks.update(agent.id, waitingOn: agent.waitingOn) {
            case .asked(let question):
                guard !sink.isWatching(target) else {
                    sink.announce(.question(question))
                    continue
                }
                let automation = state.automations.contains { $0.agentID == agent.id }
                postQuestion(agent.id, asked: question, title: agent.name, automation: automation)
            case .answered:
                sink.remove([AgentBanners.identifier("question", target)])
            case nil:
                break
            }
        }
        let live = Set(state.agents.map(\.id))
        let gone = asks.prune { !live.contains($0) }
        sink.remove(gone.map { AgentBanners.identifier("question", .agent($0)) })
        for id in statusUp where !live.contains(id) { takeDownStatus(id) }
        goalStates = goalStates.filter { live.contains($0.key) }
    }

    /// A goal already waiting at the first look was posted when it stopped: a restart, which restores its wait, is no
    /// new question.
    private func takeWaitingGoalsAsPosted(_ state: ShepherdState) {
        guard !tookWaitingGoals else { return }
        tookWaitingGoals = true
        for agent in state.agents where agent.goalWaitingOn != nil && agent.waitingOn == agent.goalWaitingOn {
            _ = asks.update(agent.id, waitingOn: agent.waitingOn)
        }
    }

    /// The first time, any thread may have a banner from before this launch: a seen or working one's goes
    /// now, the rest are kept track of. After that, those seen since.
    private func sweepStatus(_ threads: [Agent]) {
        guard swept else {
            swept = true
            statusUp.formUnion(threads.map(\.id))
            let old = threads.filter { $0.completionSeen == true || $0.status == .working }.map(\.id)
            statusUp.subtract(old)
            if !old.isEmpty { sink.remove(old.map { AgentBanners.identifier("status", .agent($0)) }) }
            return
        }
        // A working thread's `completionSeen` speaks of its turn before this one.
        for agent in threads where agent.completionSeen == true && agent.status != .working && statusUp.contains(agent.id) {
            takeDownStatus(agent.id)
        }
    }

    /// A thread's question with the dock's choices: its dialog read from the thread.
    private func postQuestion(_ id: AgentID, asked: String, title: String, automation: Bool) {
        Task { [weak self] in
            guard let self else { return }
            let thread = await self.snapshot(id)
            let dialogs = thread?.dialogs ?? []
            guard self.asks.current(id) == asked else { return }
            // A stopped goal asks with no dialog: one banner, worded as the goal's.
            if dialogs.isEmpty, self.state().agents.first(where: { $0.id == id })?.goalState == NativeGoalState.needsYou.rawValue {
                self.sink.post(AgentBanners.goalNeedsYou(title: title, label: thread?.goal?.notificationLabel, target: .agent(id)))
                return
            }
            self.sink.post(Self.question(dialogs, asked: asked, title: title, target: .agent(id), automation: automation))
        }
    }

    /// The question's banner, with the dialog that asked it (or the first) for its choices.
    public static func question(_ dialogs: [NativeThreadDialog], asked: String, title: String, target: BannerTarget,
                                automation: Bool) -> AgentBanner {
        let dialog = dialogs.first { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == asked } ?? dialogs.first
        if let dock = dialog?.consultation {
            return AgentBanners.question(nil, asked: "Worker question W\(dock.address.work)", title: title,
                                         target: target, automation: automation)
        }
        // A hook's consent is given in its thread, where the whole command shows (`NotificationAnswer.request` refuses it here).
        let consent = dialog.map(NativeHookPrompt.isConsent) ?? asked.hasPrefix(NativeHookProposal.marker)
        return AgentBanners.question(dialog.map(NativeQuestionPrompt.init(dialog:)), asked: asked, title: title,
                                     target: target, automation: automation, consent: consent ? NativeHookPrompt.spoken(dialog) : nil)
    }

    /// The agent is gone: its banners go with it.
    public func forget(_ id: AgentID) {
        asks.forget(id)
        orchestratorNotifications.forget(id)
        statusReports.removeValue(forKey: id)
        goalReports.removeValue(forKey: id)
        goalStates.removeValue(forKey: id)
        metTurns.remove(id)
        statusUp.remove(id)
        sink.remove([AgentBanners.identifier("question", .agent(id)), AgentBanners.identifier("status", .agent(id))])
    }

    /// A host with no app acts on a banner's answer or Retry itself: an option or Reply…'s words
    /// go to the dialog that asked, and Retry continues the exact checkpoint the banner captured.
    /// Anything stale (answered elsewhere, another checkpoint) does nothing.
    public func respond(_ id: AgentID, action: BannerAction, question: String?, text: String?,
                        recovery: NativeThreadRequest?) async {
        guard let thread = await snapshot(id) else { return }
        let request: NativeThreadRequest
        switch action {
        case .option, .reply:
            let given: NotificationAnswer.Given = if case .option(let number, _) = action { .option(number) } else { .words(text ?? "") }
            guard let question, let answer = try? NotificationAnswer.request(given, to: .dialog(question), in: thread) else { return }
            request = answer
        case .retry:
            guard let recovery, AgentBanners.matchesRecovery(recovery, in: thread) else { return }
            request = recovery
        case .open, .review, .reconnect:
            return
        }
        if case .failure(let code, _)? = try? await self.request(id, request) {
            ShepherdLog.info("banner action on \(id) refused: \(code)")
        }
    }

    /// The thread's newest page, as its view would pull it.
    private func snapshot(_ id: AgentID) async -> NativeThreadSnapshot? {
        guard case .snapshot(let value)? = try? await request(id, .snapshot()) else { return nil }
        return value
    }
}

extension ThreadBanners {
    /// A host with no app: banners come from the server's own status reports and states, and the
    /// notify tool's always post. Wraps the server's `onAgentStatus`, `onStateChanged` and
    /// `onNotify` (whatever they were set to still runs first).
    public func observeServer() {
        guard let server else { return }
        var statuses = Dictionary(server.state.agents.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
        for agent in server.state.agents { goalStates[agent.id] = agent.goalState }
        if !seededOrchestratorNotifications {
            seededOrchestratorNotifications = true
            orchestratorNotifications.seed(server.state)
        }
        takeWaitingGoalsAsPosted(server.state)
        // The build before this one posted these; a question opening during the switch is not among them.
        for (id, question) in server.adoptedQuestions { _ = asks.update(id, waitingOn: question) }
        let (onStatus, onState, onNotify) = (server.onAgentStatus, server.onStateChanged, server.onNotify)
        server.onAgentStatus = { [weak self, weak server] id, status, failure in
            onStatus?(id, status, failure)
            MainActor.assumeIsolated {
                guard let self, let server, var agent = server.state.agents.first(where: { $0.id == id }) else { return }
                let old = statuses[id] ?? agent.status
                statuses[id] = status
                agent.status = status
                self.status(agent, from: old, failure: failure)
            }
        }
        server.onStateChanged = { [weak self] state in
            onState?(state)
            MainActor.assumeIsolated {
                let live = Set(state.agents.map(\.id))
                statuses = statuses.filter { live.contains($0.key) }
                self?.questions()
            }
        }
        server.onNotify = { [weak self, weak server] id, title, body in
            onNotify?(id, title, body)
            MainActor.assumeIsolated {
                guard let self, let server, let agent = server.state.agents.first(where: { $0.id == id }) else { return }
                // The app showing these threads as its own posts it, and its click opens the thread there.
                if self.sink.quiet(), server.relayNotifyToLocalApp(agentID: id, title: title, body: body) { return }
                self.sink.post(AgentBanners.agentNotify(agent, title: title, body: body))
            }
        }
    }
}
