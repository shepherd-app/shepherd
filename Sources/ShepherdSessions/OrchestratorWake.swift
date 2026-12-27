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
    private let revisions: [String]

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
            return Self(operation: id, news: batch, reminders: [], report: OrchestratorText.updates(batch, in: lead),
                        workers: batch.map { lead[$0.work]?.threadID }, revisions: reviewRevisions(batch, in: lead))
        }
        let left = lead.awaitingAttention
        guard reconcile, !left.isEmpty else { return nil }
        let existing = left.compactMap(\.reminderID).first
        let id = existing ?? newID
        let selected = Set(left.filter { $0.reminderID == existing }.map(\.id))
        for i in lead.work.indices where selected.contains(lead.work[i].id) { lead.work[i].reminderID = id }
        return Self(operation: id, news: [], reminders: lead.work.filter { selected.contains($0.id) },
                    report: nil, workers: [], revisions: [])
    }

    private static func reviewRevisions(_ news: [OrchestratorUpdate], in lead: OrchestratorLead) -> [String] {
        news.compactMap { update in lead[update.work].flatMap { OrchestratorText.reviewRevision($0, in: lead) } }
    }

    func matches(_ lead: OrchestratorLead) -> Bool {
        guard !lead.stopped else { return false }
        if !news.isEmpty {
            return news.allSatisfy(lead.updates.contains) && workers == news.map({ lead[$0.work]?.threadID })
                && revisions == Self.reviewRevisions(news, in: lead)
        }
        let eligible = lead.awaitingAttention
        return reminders.allSatisfy(eligible.contains)
    }

    /// Only a consumed live user row or validated history projection proves a worker
    /// return was read. Raw origins can outlive a replaced row; pending rows are not receipts.
    func survived(in thread: RPCThreadState) -> Bool {
        if let report {
            func matches(_ row: NativeThreadMessage) -> Bool {
                row.operationID == operation && row.role == "user" && row.workReportBatch?.id == report.batch.id
            }
            return thread.items.contains { $0.entry.id == operation && $0.workReportBatch?.id == report.batch.id }
                || thread.live.contains { $0.kind == .user && matches($0.value) }
                || thread.history.contains(where: matches)
        }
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
        return !thread.paused && !thread.stopRequested && !thread.inputOutcomeUnknown && thread.canRecoverCheckpoint()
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
