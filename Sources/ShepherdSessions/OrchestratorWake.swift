import Foundation
import ShepherdCore
import ShepherdProtocol

/// The interrupted assignment belongs to the desk that found it, not whoever owns
/// the thread when a connection or prompt preparation eventually completes.
struct InterruptedWork: Sendable {
    let leadID: AgentID
    let worker: AgentID
    let pane: PaneID
    let conversation: String
    let reservedAtStartup: Bool
    let cancellation = Progress(totalUnitCount: 1)
    var item: OrchestratorWork
    var session: SessionID?
    var generation: String?

    init?(leadID: AgentID, item: OrchestratorWork, state: ShepherdState) {
        guard let worker = item.threadID, let agent = state.agents.first(where: { $0.id == worker }),
              let pane = agent.paneID else { return nil }
        self.leadID = leadID
        self.worker = worker
        self.item = item
        reservedAtStartup = item.continuation != nil
        self.pane = pane
        conversation = item.continuation?.conversation ?? agent.effectivePiSessionID
        session = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: pane)?.sessionID
        guard matches(state) else { return nil }
    }

    func matches(_ lead: OrchestratorLead) -> Bool {
        // A checks refresh, quiet reminder or detail change is not a new assignment.
        // A closed pull request is abandoned work: the lead decides what holds, never an old turn.
        guard !cancellation.isCancelled, !lead.stopped, let current = lead[item.id],
              current.state == .working, current.brief == nil, current.threadID == worker,
              current.createdAt == item.createdAt, current.updatedAt == item.updatedAt,
              current.continuation == item.continuation, current.spaceID == item.spaceID,
              current.branch == item.branch, current.reviews == item.reviews,
              current.reviewingHead == item.reviewingHead,
              current.pullRequest?.head == item.pullRequest?.head,
              current.pullRequest?.url == item.pullRequest?.url,
              current.pullRequest?.availability != .closed else { return false }
        return current.reviews == nil || (current.reviewingHead != nil && lead.isCurrentReviewer(current))
    }

    func matches(_ state: ShepherdState) -> Bool {
        guard let lead = state.agents.first(where: { $0.id == leadID })?.orchestrator, matches(lead),
              let agent = state.agents.first(where: { $0.id == worker }), agent.canHearWork,
              agent.paneID == pane, agent.spaceID == item.spaceID, agent.effectivePiSessionID == conversation,
              let leaf = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: pane) else { return false }
        return leaf.agentID == worker && leaf.sessionID == session
    }

    func reserve(in lead: inout OrchestratorLead, operation: UUID) -> OrchestratorWork? {
        guard matches(lead), let index = lead.work.firstIndex(where: { $0.id == item.id }) else { return nil }
        if item.continuation == nil {
            lead.work[index].continuation = .init(operation: operation, conversation: conversation)
        }
        return lead.work[index]
    }

    /// Unlike initial admission this runs also while our own preparation/dispatch is in flight.
    func authorized(on server: SessionServer, for id: AgentID, accepting: Bool = false) -> Bool {
        guard worker == id, !server.drainingForUpdate, matches(server.store.state),
              let thread = server.rpcThread(forAgent: id), thread.session.id == session, thread.session.isAlive,
              thread.generation == generation, thread.piSessionID == conversation, thread.isServable else { return false }
        // The prompt itself can have started running by the time its response arrives.
        return !thread.paused && !thread.stopRequested && !thread.handOffBegan && (accepting || !thread.running)
    }
}

/// A delivery receipt must match what we actually offered. Recheck on the server queue even on
/// the last connection retry: a user turn, held prompt, Stop or newer news takes precedence.
struct OrchestratorWake: Sendable {
    let operation: UUID
    let news: [OrchestratorUpdate]
    let reminders: [OrchestratorWork]
    private let revisions: [String]
    private(set) var interrupted: InterruptedWork?

    static func continuation(_ attempt: InterruptedWork) -> Self? {
        guard let stamp = attempt.item.continuation else { return nil }
        return Self(operation: stamp.operation, news: [], reminders: [], revisions: [], interrupted: attempt)
    }

    /// Stamp a batch before offering it. Later updates never join an already offered operation,
    /// even if some of the original rows were replaced while the host was down.
    static func reserve(_ lead: inout OrchestratorLead, reconcile: Bool, newID: UUID) -> Self? {
        guard !lead.stopped else { return nil }
        if !lead.updates.isEmpty {
            let existing = lead.updates.compactMap(\.deliveryID).first
            let id = existing ?? newID
            for i in lead.updates.indices where lead.updates[i].deliveryID == existing {
                lead.updates[i].deliveryID = id
            }
            let batch = lead.updates.filter { $0.deliveryID == id }
            return Self(operation: id, news: batch, reminders: [], revisions: reviewRevisions(batch, in: lead))
        }
        let left = lead.awaitingAttention
        guard reconcile, !left.isEmpty else { return nil }
        let existing = left.compactMap(\.reminderID).first
        let id = existing ?? newID
        let selected = Set(left.filter { $0.reminderID == existing }.map(\.id))
        for i in lead.work.indices where selected.contains(lead.work[i].id) { lead.work[i].reminderID = id }
        return Self(operation: id, news: [], reminders: lead.work.filter { selected.contains($0.id) }, revisions: [])
    }

    private static func reviewRevisions(_ news: [OrchestratorUpdate], in lead: OrchestratorLead) -> [String] {
        news.compactMap { update in lead[update.work].flatMap { OrchestratorText.reviewRevision($0, in: lead) } }
    }

    func matches(_ lead: OrchestratorLead) -> Bool {
        guard interrupted == nil, !lead.stopped else { return false }
        if !news.isEmpty {
            return news.allSatisfy(lead.updates.contains) && revisions == Self.reviewRevisions(news, in: lead)
        }
        let eligible = lead.awaitingAttention
        return reminders.allSatisfy(eligible.contains)
    }

    /// A replay after acceptance but before state.json was saved can find the operation in the
    /// recovered queue, the live transcript or its durable ThreadOriginStore records.
    func survived(in thread: RPCThreadState) -> Bool {
        thread.items.contains { $0.entry.id == operation } || thread.operationsByEntry.values.contains(operation)
            || thread.origins.values.contains { $0.operationID == operation }
            || thread.history.contains { $0.operationID == operation }
    }

    func allowed(on server: SessionServer, for id: AgentID) -> Bool {
        if let interrupted {
            guard interrupted.authorized(on: server, for: id), let thread = server.rpcThread(forAgent: id) else { return false }
            return thread.canRecoverCheckpoint() && !thread.historyUnread && !survived(in: thread)
        }
        guard !server.drainingForUpdate, let agent = server.store.state.agents.first(where: { $0.id == id }),
              agent.canHearWork, let lead = agent.orchestrator, matches(lead) else { return false }
        guard let thread = server.rpcThread(forAgent: id) else { return false }
        return !thread.paused && !thread.stopRequested && thread.canRecoverCheckpoint()
    }
}

/// Owned by a pending peer delivery on the server queue. Exit, disconnect or timeout
/// drops it without acknowledging the durable batch.
final class OrchestratorReceipt {
    let wake: OrchestratorWake
    private var reply: CheckedContinuation<Bool, Never>?

    init(_ wake: OrchestratorWake, _ reply: CheckedContinuation<Bool, Never>) {
        self.wake = wake
        self.reply = reply
    }

    func accepted() {
        reply?.resume(returning: true)
        reply = nil
    }

    deinit { reply?.resume(returning: false) }
}

extension Agent {
    var canHearWork: Bool {
        (status == .idle || status == .done) && waitingOn == nil && keptQuestion == nil
            && harnessStopped != true && lastFailure == nil && goalWaitingOn == nil
    }
}

extension SessionServer {
    /// A long review with ongoing tool traffic isn't quiet. Don't count sleep as silence.
    func reviewerSilence(_ id: AgentID) async -> TimeInterval? {
        await withCheckedContinuation { done in
            queue.async { [self] in
                guard let thread = rpcThread(forAgent: id) else { done.resume(returning: nil); return }
                let last = max(thread.lastEventAwake, thread.parkEndedAt ?? thread.lastEventAwake)
                done.resume(returning: Double(last.duration(to: thread.awakeNow()).components.seconds))
            }
        }
    }
}

extension ThreadPullRequest {
    var orchestratorPull: OrchestratorPullRequest {
        .init(number: ref.number, url: ref.url, merged: state == .merged, head: headRefOid.isEmpty ? nil : headRefOid,
              checks: checks, availability: state == .draft ? .draft : state == .open ? .open : .closed)
    }
}
