import Foundation
import ShepherdCore
import ShepherdProtocol

/// A continuation belongs to the host that captured this assignment. Every async boundary
/// rechecks its work row, pane, conversation, and live RPC generation before sending.
struct InterruptedWork: Sendable {
    let leadID: AgentID
    let worker: AgentID
    let pane: PaneID
    let conversation: String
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
        self.pane = pane
        conversation = item.continuation?.conversation ?? agent.effectivePiSessionID
        session = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: pane)?.sessionID
        guard matches(state) else { return nil }
    }

    func matches(_ lead: OrchestratorLead) -> Bool {
        let samePR: Bool
        switch (item.pullRequest, lead[item.id]?.pullRequest) {
        case (nil, nil): samePR = true
        case let (.some(expected), .some(current)):
            samePR = expected.number == current.number && expected.url == current.url
        default: samePR = false
        }
        let currentHead = lead[item.id]?.pullRequest?.head
        let headMatches = item.pullRequest?.head == currentHead
            || (item.pullRequest?.head == nil && currentHead != nil && samePR)
        guard !cancellation.isCancelled, !lead.stopped, let current = lead[item.id],
              current.state == .working, current.brief == nil, current.threadID == worker,
              current.createdAt == item.createdAt, current.updatedAt == item.updatedAt,
              current.continuation == item.continuation, current.spaceID == item.spaceID,
              current.branch == item.branch, current.reviews == item.reviews,
              current.reviewingHead == item.reviewingHead,
              samePR, headMatches,
              current.pullRequest?.availability != .closed else { return false }
        return current.reviews == nil || (current.reviewingHead != nil && lead.isCurrentReviewer(current))
    }

    func matches(_ state: ShepherdState) -> Bool {
        guard matchesAssignment(state),
              state.agents.first(where: { $0.id == worker })?.canHearWork == true else { return false }
        return true
    }

    private func matchesAssignment(_ state: ShepherdState) -> Bool {
        guard let lead = state.agents.first(where: { $0.id == leadID })?.orchestrator, matches(lead),
              let agent = state.agents.first(where: { $0.id == worker }),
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

    /// A continuation can only enter an idle, readable worker on the exact process generation
    /// captured by this attempt. The caller's own recovery preparation is allowed after admission.
    func authorized(on server: SessionServer, for id: AgentID) -> Bool {
        guard worker == id, !server.drainingForUpdate, matches(server.store.state),
              let thread = server.rpcThread(forAgent: id), thread.session.id == session, thread.session.isAlive,
              thread.generation == generation, thread.piSessionID == conversation, thread.isServable,
              !thread.historyUnread, !thread.paused, !thread.stopRequested,
              !thread.handOffBegan, !thread.inputOutcomeUnknown, !thread.running else { return false }
        return true
    }

    /// Receipt inspection remains valid after the worker starts consuming a previously sent
    /// continuation. Sending still goes through `authorized`, which requires an idle worker.
    func receiptCurrent(on server: SessionServer, for id: AgentID) -> Bool {
        guard worker == id, matchesAssignment(server.store.state),
              let thread = server.rpcThread(forAgent: id), thread.session.id == session, thread.session.isAlive,
              thread.generation == generation, thread.piSessionID == conversation, thread.isServable else { return false }
        return true
    }
}

/// A delivery receipt must match what we actually offered. Recheck on the server queue even on
/// the last connection retry: a user turn, held prompt, Stop or newer news takes precedence.
struct OrchestratorWake: Sendable {
    let operation: UUID
    let news: [OrchestratorUpdate]
    let reminders: [OrchestratorWork]
    let objectiveReminders: [OrchestratorObjective]
    let report: (text: String, batch: NativeWorkReportBatch)?
    private let workers: [AgentID?]
    private(set) var interrupted: InterruptedWork? = nil

    static func continuation(_ attempt: InterruptedWork) -> Self? {
        guard let reservation = attempt.item.continuation else { return nil }
        return Self(operation: reservation.operation, news: [], reminders: [], objectiveReminders: [], report: nil, workers: [], interrupted: attempt)
    }

    /// Stamp a batch before offering it. Later updates never join an already offered operation,
    /// even if some of the original rows were replaced while the host was down.
    static func reserve(_ lead: inout OrchestratorLead, reconcile: Bool, newID: UUID) -> Self? {
        guard !lead.stopped else { return nil }
        // Quarantined rows keep their news until validation delivers it.
        let sendable = lead.updates.indices.filter { lead[lead.updates[$0].work]?.needsOutcomeValidation != true }
        if !sendable.isEmpty {
            // A verdict that became stale while the receipt was in flight needs a
            // separate warning. Never re-send its unchanged siblings under a new ID.
            let existing = sendable.compactMap({ lead.updates[$0].deliveryID }).first
            var id = existing ?? newID
            for i in sendable where lead.updates[i].deliveryID == existing {
                let revision = reviewRevision(lead.updates[i], in: lead)
                // Before deliveryRevision, the prompt already named the pinned head.
                // Backfill a still-current label without losing its in-flight receipt.
                if existing != nil, lead.updates[i].deliveryRevision == nil, let revision,
                   let reviewer = lead[lead.updates[i].work], lead.isCurrentReviewer(reviewer) {
                    lead.updates[i].deliveryRevision = revision
                }
                if existing == nil || lead.updates[i].deliveryRevision != revision {
                    lead.updates[i].deliveryID = newID
                    lead.updates[i].deliveryRevision = revision
                    id = newID
                }
            }
            let batch = sendable.map({ lead.updates[$0] }).filter { $0.deliveryID == id }
            return Self(operation: id, news: batch, reminders: [], objectiveReminders: [], report: OrchestratorText.updates(batch, in: lead),
                        workers: batch.map { lead[$0.work]?.threadID })
        }
        let left = lead.awaitingAttention
        let leftObjectives = lead.objectivesAwaitingAttention
        guard reconcile, !left.isEmpty || !leftObjectives.isEmpty else { return nil }
        let existing = left.compactMap(\.reminderID).first ?? leftObjectives.compactMap(\.reminderID).first
        let id = existing ?? newID
        let selected = Set(left.filter { $0.reminderID == existing }.map(\.id))
        let selectedObjectives = Set(leftObjectives.filter { $0.reminderID == existing }.map(\.id))
        for i in lead.work.indices where selected.contains(lead.work[i].id) { lead.work[i].reminderID = id }
        for i in lead.objectives.indices where selectedObjectives.contains(lead.objectives[i].id) { lead.objectives[i].reminderID = id }
        return Self(operation: id, news: [], reminders: lead.work.filter { selected.contains($0.id) },
                    objectiveReminders: lead.objectives.filter { selectedObjectives.contains($0.id) },
                    report: nil, workers: [])
    }

    private static func reviewRevision(_ update: OrchestratorUpdate, in lead: OrchestratorLead) -> String? {
        lead[update.work].flatMap { OrchestratorText.reviewRevision($0, in: lead) }
    }

    /// Recheck in the state writer too: the head can move after admission but before ACK.
    func acknowledgeNews(in lead: inout OrchestratorLead) {
        guard !lead.stopped, !news.isEmpty else { return }
        let accepted = Set(zip(news, workers).compactMap { update, worker in
            lead[update.work]?.threadID == worker && Self.reviewRevision(update, in: lead) == update.deliveryRevision
                ? update : nil
        })
        for update in lead.updates where accepted.contains(update) && update.kind == .finished {
            if let index = lead.work.firstIndex(where: { $0.id == update.work && $0.threadID != nil }) {
                guard !update.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    lead.work[index].reportDigests = []
                    lead.work[index].retirementIssue = "Thread kept: Missing final reply."
                    continue
                }
                lead.work[index].reportReceipt = operation
                // Older pending updates predate the per-work timestamp. Never use the
                // acknowledgement time, which might cover a subsequent worker turn.
                let legacyTail = lead.work[index].reportedAt == nil && update.text.count == OrchestratorUpdate.textLimit
                if lead.work[index].reportedAt == nil {
                    lead.work[index].reportedAt = update.at
                }
                if legacyTail || update.clippedSummary != nil, lead.work[index].reviews == nil,
                   lead.work[index].reportDigests == nil {
                    // A pre-upgrade tail cannot prove a full archive.
                    lead.work[index].reportDigests = []
                }
            }
        }
        lead.updates.removeAll { accepted.contains($0) }
    }

    func matches(_ lead: OrchestratorLead) -> Bool {
        guard interrupted == nil, !lead.stopped else { return false }
        if !news.isEmpty {
            return news.allSatisfy(lead.updates.contains) && workers == news.map({ lead[$0.work]?.threadID })
                && news.allSatisfy { $0.deliveryRevision == Self.reviewRevision($0, in: lead) }
        }
        let eligible = lead.awaitingAttention
        let eligibleObjectives = lead.objectivesAwaitingAttention
        return reminders.allSatisfy(eligible.contains) && objectiveReminders.allSatisfy(eligibleObjectives.contains)
    }

    /// A consumed user row, validated history projection, or still-executable durable queue row
    /// proves delivery. Rows with missing or revoked runtime authority are not receipts.
    func survived(in thread: RPCThreadState) -> Bool {
        guard !thread.historyUnread else { return false }
        if let report {
            func proves(_ batch: NativeWorkReportBatch?, text: String) -> Bool {
                guard let batch, batch.id == operation else { return false }
                if batch == report.batch { return text.utf8.elementsEqual(report.text.utf8) }
                // The PR number is a board lookup, not part of the worker's return.
                // Rebuild with the validated receipt's numbers, never its prose or verdict.
                let delivered = batch.reports(in: text)
                let expected = report.batch.reports(in: report.text)
                guard delivered.count >= news.count, expected.count == news.count else { return false }
                let cards = Dictionary(grouping: delivered, by: \.work)
                let offered = Dictionary(uniqueKeysWithValues: expected.map { ($0.work, $0) })
                let original = OrchestratorText.updates(news) { update in
                    let card = offered[update.work]
                    return (card?.title ?? "", card?.threadID, cards[update.work]?.first?.pullRequestNumber,
                            update.deliveryRevision)
                }
                if delivered.count == news.count {
                    return batch == original.batch && text.utf8.elementsEqual(original.text.utf8)
                }
                // A sibling was replaced or re-reserved. Require every remaining card.
                return Set(delivered).isSuperset(of: original.batch.reports(in: original.text))
            }
            func matches(_ row: NativeThreadMessage) -> Bool {
                guard row.operationID == operation, row.role == "user" else { return false }
                return proves(row.workReportBatch, text: row.blocks.filter { $0.kind == .text }.map(\.text).joined())
            }
            let queued = thread.items.contains { item in
                item.entry.id == operation && item.entry.state == .queued
                    && !item.isAutomationDelivery && item.review == nil
                    && proves(item.workReportBatch, text: item.entry.text)
                    && thread.queueAuthorization([item])()
            }
            return queued || thread.live.contains { $0.kind == .user && matches($0.value) }
                || thread.history.contains(where: matches)
        }
        if interrupted != nil {
            // Queue presence can be paused and unsent. The caller inspects its checkpoint separately;
            // only the operation map, durable origin, or transcript proves this continuation landed.
            return thread.operationsByEntry.values.contains(operation)
                || thread.origins.values.contains { $0.operationID == operation }
                || thread.history.contains { $0.operationID == operation }
        }
        return thread.items.contains { item in
            item.entry.id == operation && item.entry.state == .queued
                && !item.isAutomationDelivery && item.review == nil
                && thread.queueAuthorization([item])()
        } || thread.operationsByEntry.values.contains(operation)
            || thread.origins.values.contains { $0.operationID == operation }
            || thread.history.contains { $0.operationID == operation }
    }

    func current(on server: SessionServer, for id: AgentID) -> Bool {
        if let interrupted { return interrupted.authorized(on: server, for: id) }
        guard !server.drainingForUpdate, let agent = server.store.state.agents.first(where: { $0.id == id }),
              agent.canHearWork, let lead = agent.orchestrator, matches(lead) else { return false }
        return true
    }

    /// Receipt admission can have a different fence from a fresh continuation send after a worker starts.
    func receiptCurrent(on server: SessionServer, for id: AgentID) -> Bool {
        if let interrupted { return interrupted.receiptCurrent(on: server, for: id) }
        return current(on: server, for: id)
    }

    func allowed(on server: SessionServer, for id: AgentID) -> Bool {
        if let interrupted {
            guard interrupted.authorized(on: server, for: id), let thread = server.rpcThread(forAgent: id) else { return false }
            return thread.canRecoverCheckpoint()
        }
        guard current(on: server, for: id), let thread = server.rpcThread(forAgent: id) else { return false }
        return !thread.historyUnread && !thread.paused && !thread.stopRequested && !thread.inputOutcomeUnknown && thread.canRecoverCheckpoint()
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

/// Live execution snapshot of a worker's RPC thread, captured on `SessionServer.queue`.
/// Separates active tool/build/check/compaction waits from genuinely silent, stuck turns.
struct OrchestratorWorkerActivity: Equatable, Sendable {
    let sessionAlive: Bool
    let running: Bool
    /// Awake seconds since the last RPC event (or end of update park).
    let awakeSilence: TimeInterval
    /// True when one or more tool executions (e.g. bash build/test/check) are currently in flight.
    let hasRunningTools: Bool
    /// True when the thread is intentionally waiting on a dialog, retry, hook, compaction, background work, or update park.
    let hasActiveWait: Bool

    /// Whether the worker is in a quiet tool/build/check or host-managed wait rather than stuck idle on the model.
    var isActiveBuildOrCheckWait: Bool {
        sessionAlive && running && (hasRunningTools || hasActiveWait)
    }
}

enum OrchestratorStallDecision: Equatable, Sendable {
    /// Worker is making progress or within its silence bound.
    case active
    /// Worker has been quiet past `quietAfter`, but is actively running a tool (e.g. build/test/check) or host wait.
    case quietBuildOrCheckWait(minutes: Int)
    /// Worker has exceeded its applicable silence threshold with no signs of life; surface once.
    case stalled(minutes: Int)
}

extension SessionServer {
    /// Live activity snapshot for a worker thread, read on `SessionServer.queue`. Don't count sleep as silence.
    func workerActivity(_ id: AgentID) async -> OrchestratorWorkerActivity? {
        await withCheckedContinuation { done in
            queue.async { [self] in
                guard let thread = rpcThread(forAgent: id) else { done.resume(returning: nil); return }
                let last = max(thread.lastEventAwake, thread.parkEndedAt ?? thread.lastEventAwake)
                let silence = Double(last.duration(to: thread.awakeNow()).components.seconds)
                let hasActiveWait = !thread.dialogs.isEmpty || thread.retry != nil || thread.hookStatus != nil
                    || thread.compactingRun != nil || thread.backgroundWork != nil || thread.parkedForUpdate
                done.resume(returning: OrchestratorWorkerActivity(
                    sessionAlive: thread.session.isAlive,
                    running: thread.running,
                    awakeSilence: max(0, silence),
                    hasRunningTools: !thread.runningTools.isEmpty,
                    hasActiveWait: hasActiveWait
                ))
            }
        }
    }

    /// A long review with ongoing tool traffic isn't quiet. Don't count sleep as silence.
    func reviewerSilence(_ id: AgentID) async -> TimeInterval? {
        await workerActivity(id)?.awakeSilence
    }
}

extension ThreadPullRequest {
    var orchestratorPull: OrchestratorPullRequest {
        .init(number: ref.number, url: ref.url, merged: state == .merged, head: headRefOid.isEmpty ? nil : headRefOid,
              checks: checks, availability: state == .draft ? .draft : state == .open ? .open : .closed,
              baseRefName: baseRefName)
    }
}
