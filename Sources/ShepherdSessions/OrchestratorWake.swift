import Foundation
import ShepherdCore
import ShepherdProtocol

/// A delivery receipt must match what we actually offered. Recheck on the server queue even on
/// the last connection retry: a user turn, held prompt, Stop or newer news takes precedence.
struct OrchestratorWake: Sendable {
    let operation: UUID
    let news: [OrchestratorUpdate]
    let reminders: [OrchestratorWork]
    let report: (text: String, batch: NativeWorkReportBatch)?
    private let workers: [AgentID?]

    /// Stamp a batch before offering it. Later updates never join an already offered operation,
    /// even if some of the original rows were replaced while the host was down.
    static func reserve(_ lead: inout OrchestratorLead, reconcile: Bool, newID: UUID) -> Self? {
        guard !lead.stopped else { return nil }
        if !lead.updates.isEmpty {
            // A verdict that became stale while the receipt was in flight needs a
            // separate warning. Never re-send its unchanged siblings under a new ID.
            let existing = lead.updates.compactMap(\.deliveryID).first
            var id = existing ?? newID
            for i in lead.updates.indices where lead.updates[i].deliveryID == existing {
                let revision = reviewRevision(lead.updates[i], in: lead)
                if existing == nil || lead.updates[i].deliveryRevision != revision {
                    lead.updates[i].deliveryID = newID
                    lead.updates[i].deliveryRevision = revision
                    id = newID
                }
            }
            let batch = lead.updates.filter { $0.deliveryID == id }
            return Self(operation: id, news: batch, reminders: [], report: OrchestratorText.updates(batch, in: lead),
                        workers: batch.map { lead[$0.work]?.threadID })
        }
        let left = lead.awaitingAttention
        guard reconcile, !left.isEmpty else { return nil }
        let existing = left.compactMap(\.reminderID).first
        let id = existing ?? newID
        let selected = Set(left.filter { $0.reminderID == existing }.map(\.id))
        for i in lead.work.indices where selected.contains(lead.work[i].id) { lead.work[i].reminderID = id }
        return Self(operation: id, news: [], reminders: lead.work.filter { selected.contains($0.id) },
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
        lead.updates.removeAll { accepted.contains($0) }
    }

    func matches(_ lead: OrchestratorLead) -> Bool {
        guard !lead.stopped else { return false }
        if !news.isEmpty {
            return news.allSatisfy(lead.updates.contains) && workers == news.map({ lead[$0.work]?.threadID })
                && news.allSatisfy { $0.deliveryRevision == Self.reviewRevision($0, in: lead) }
        }
        let eligible = lead.awaitingAttention
        return reminders.allSatisfy(eligible.contains)
    }

    /// Only a consumed live user row or validated history projection proves a worker
    /// return was read. Raw origins can outlive a replaced row; pending rows are not receipts.
    func survived(in thread: RPCThreadState) -> Bool {
        guard !thread.historyUnread else { return false }
        if let report {
            func proves(_ batch: NativeWorkReportBatch?, text: String) -> Bool {
                guard let batch, batch.id == operation else { return false }
                if batch == report.batch { return text.utf8.elementsEqual(report.text.utf8) }
                // A sibling was replaced or re-reserved. The original, larger
                // receipt must still validate and include every remaining card.
                let delivered = batch.reports(in: text)
                guard delivered.count > news.count else { return false }
                return Set(delivered).isSuperset(of: report.batch.reports(in: report.text))
            }
            func matches(_ row: NativeThreadMessage) -> Bool {
                guard row.operationID == operation, row.role == "user" else { return false }
                return proves(row.workReportBatch, text: row.blocks.filter { $0.kind == .text }.map(\.text).joined())
            }
            return thread.items.contains { $0.entry.id == operation && proves($0.workReportBatch, text: $0.entry.text) }
                || thread.live.contains { $0.kind == .user && matches($0.value) }
                || thread.history.contains(where: matches)
        }
        // A continuation has no worker envelope; only it may use an origin ID alone.
        return thread.items.contains { $0.entry.id == operation } || thread.operationsByEntry.values.contains(operation)
            || thread.origins.values.contains { $0.operationID == operation }
            || thread.history.contains { $0.operationID == operation }
    }

    func current(on server: SessionServer, for id: AgentID) -> Bool {
        guard !server.drainingForUpdate, let agent = server.store.state.agents.first(where: { $0.id == id }),
              agent.canHearWork, let lead = agent.orchestrator, matches(lead) else { return false }
        return true
    }

    func allowed(on server: SessionServer, for id: AgentID) -> Bool {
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
