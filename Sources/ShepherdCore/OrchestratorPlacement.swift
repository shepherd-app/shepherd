import Foundation

public enum OrchestratorPlacement: Codable, Hashable, Sendable {
    case local
    case fleet(OrchestratorRemote)

    public var remote: OrchestratorRemote? {
        if case .fleet(let value) = self { return value }
        return nil
    }
}

/// The sender's durable receipt. Only the Fleet ledger owns transport retries; the desk never
/// interprets a missing record (including a crash between claim and send) as permission to send.
public struct OrchestratorRemote: Codable, Hashable, Sendable {
    public let dispatchID: UUID
    public var assignmentAttempt: UUID?
    public var previousAttempt: UUID?
    public var previousWasSend: Bool?
    public var heldUnsent: Bool?
    public let hostID: UUID
    public let name: String
    public let repoKey: String
    public let commit: String
    public var agentID: AgentID?
    public var branch: String?
    public var result: String?
    /// An offered wake is not proof of consumption. Old enqueue-only receipts
    /// intentionally decode without this proof and cannot authorize retirement.
    public struct Report: Codable, Hashable, Sendable {
        public let operation: UUID
        public let owner: AgentID
        let work: Int
        let dispatch: UUID
        let agent: AgentID
        let revision: UInt64
        public fileprivate(set) var consumed = false
    }
    public var report: Report?
    /// The durable point of no return, saved by the owner after receiver preflight.
    public var retirementRevision: UInt64?
    /// True until Fleet durably settles the cancellation. False is a receipt, not the
    /// same as nil: older stopped rows predate this field and still need reconciliation.
    public var stopRequested: Bool?
    public var revision: UInt64?
    public var turn: UUID?
    public var followUpCalls: [String: UUID]?
    /// Distinguishes interrupted delivery from a user-set needsYou outcome.
    public var uncertain: Bool?

    public init(dispatchID: UUID, hostID: UUID, name: String, repoKey: String, commit: String) {
        self.dispatchID = dispatchID
        self.hostID = hostID
        self.name = name
        self.repoKey = repoKey
        self.commit = commit
    }
}

extension OrchestratorWork {
    public var awaitsRemoteStop: Bool {
        guard let remote = placement?.remote else { return false }
        return remote.stopRequested ?? (state == .stopped)
    }

    public var followsRemote: Bool {
        guard let remote = placement?.remote else { return false }
        return state == .waiting || state == .working || (state == .needsYou && remote.uncertain == true)
    }
}

extension OrchestratorLead {
    /// True while any work item has a live or stop-pending remote assignment on another Mac.
    public var hasActiveRemoteAssignments: Bool {
        work.contains { $0.followsRemote || $0.awaitsRemoteStop }
    }

    /// True when whole-lead Stop or Resume would affect remote Fleet work.
    public var hasRemoteAssignments: Bool {
        hasActiveRemoteAssignments || work.contains {
            ($0.state == .waiting || $0.state == .stopped)
                && ($0.placement?.remote != nil || ($0.requestedHost != nil && $0.requestedHost != "local"))
        }
    }

    /// Called only after the matching terminal Fleet record has been persisted.
    public mutating func confirmRemoteStop(_ id: Int, dispatch: UUID) {
        guard let i = work.firstIndex(where: { $0.id == id }), work[i].awaitsRemoteStop,
              var remote = work[i].placement?.remote, remote.dispatchID == dispatch else { return }
        remote.stopRequested = false
        work[i].placement = .fleet(remote)
    }

    public mutating func offerReports(_ sent: [OrchestratorUpdate], owner: AgentID, operation: UUID) {
        guard !stopped else { return }
        for update in sent where update.kind == .finished && updates.contains(update) {
            guard let index = work.firstIndex(where: { $0.id == update.work }),
                  var remote = work[index].placement?.remote, remote.result == update.text,
                  remote.stopRequested == nil, remote.uncertain != true,
                  let revision = remote.revision, let agent = remote.agentID,
                  remote.retirementRevision == nil,
                  !(remote.report?.consumed == true && remote.report?.revision == revision) else { continue }
            remote.report = .init(operation: operation, owner: owner, work: update.work,
                                  dispatch: remote.dispatchID, agent: agent, revision: revision)
            work[index].placement = .fleet(remote)
        }
    }

    public mutating func consumedReport(owner: AgentID, operation: UUID) {
        guard !stopped else { return }
        for i in work.indices {
            guard var remote = work[i].placement?.remote, let offer = remote.report,
                  offer.owner == owner, offer.operation == operation, offer.work == work[i].id,
                  offer.dispatch == remote.dispatchID, offer.agent == remote.agentID,
                  offer.revision == remote.revision, remote.stopRequested == nil, remote.uncertain != true else { continue }
            remote.report?.consumed = true
            work[i].placement = .fleet(remote)
        }
    }

    public func canRetire(_ record: FleetDispatchRecord) -> Bool {
        guard !stopped, let number = record.orchestratorWork, number > 0, let item = self[number],
              item.state == .done || item.state == .merged, item.detail != Self.stoppedByPerson,
              item.pullRequest?.merged != false, item.threadID == nil, let remote = item.placement?.remote,
              remote.stopRequested == nil, remote.uncertain != true,
              remote.dispatchID == record.id, remote.hostID == record.targetHostID,
              remote.agentID != nil, remote.agentID == record.remoteAgentID,
              let branch = record.branch, !branch.isEmpty, remote.branch == branch,
              !record.repoKey.isEmpty, remote.repoKey == record.repoKey,
              let commit = record.commitSHA, !commit.isEmpty, remote.commit == commit,
              record.kind == .agentDispatch, record.state == .done, record.workerStarted == true,
              record.movedOn == nil, record.closeReport == nil,
              record.failure == nil, record.failureDetail == nil,
              record.cancelPending != true, record.checkingDelivery != true,
              record.resultBranchFacts?.branch == branch,
              let revision = remote.revision, let resultRevision = record.workerResultRevision,
              resultRevision > 0, resultRevision <= revision,
              let report = remote.report, report.consumed,
              report.revision == revision, report.owner == record.parentAgentID, report.work == number,
              report.dispatch == record.id, report.agent == record.remoteAgentID,
              remote.retirementRevision == nil || remote.retirementRevision == revision,
              revision == record.workerRevision, let text = record.resultText,
              remote.result == String(text.suffix(OrchestratorUpdate.textLimit)),
              !updates.contains(where: { $0.work == number }) else { return false }
        return !work.contains {
            $0.state.isOpen && ($0.after.contains(number) || $0.reviews == number)
        }
    }

    public mutating func claimRemote(_ id: Int, remote: OrchestratorRemote, model: String, thinking: ThinkingLevel, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].state == .waiting,
              blocker(of: work[i]) == nil, work[i].placement == nil, work[i].requestedHost != "local" else { return false }
        work[i].placement = .fleet(remote)
        work[i].model = model
        work[i].thinking = thinking
        work[i].brief = nil
        work[i].set(.waiting, "Preparing dispatch", at: now)
        return true
    }

    /// A deliberate placement consumes the old attempt, even when sending to the same Mac.
    public mutating func replaceHeldAssignment(_ id: Int, remote: OrchestratorRemote, at now: Date) {
        guard let i = work.firstIndex(where: { $0.id == id }) else { return }
        updates.removeAll { $0.work == id && $0.kind == .needsYou }
        work[i].placement = .fleet(remote)
        work[i].requestedHost = remote.hostID.uuidString
        if remote.heldUnsent == true {
            work[i].set(.needsYou, "Not sent. Choose Send it to dispatch.", at: now)
        } else {
            work[i].set(.waiting, "Preparing dispatch", at: now)
        }
    }

    /// Undo a claim whose ledger submit failed. Restores the settled receipt so the
    /// lead can retry, with the same call ID or a new one; the abandoned
    /// operation never reached the ledger, so no duplicate can follow. Never
    /// undoes a Stop or a state another update has since settled.
    public mutating func abandonFollowUp(_ id: Int, operation: UUID, restoring prior: OrchestratorRemote, at now: Date) {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].state == .waiting,
              let current = work[i].placement?.remote, current.turn == operation, current.result == nil,
              current.stopRequested == nil, current.dispatchID == prior.dispatchID else { return }
        work[i].placement = .fleet(prior)
        let state: OrchestratorWork.State = work[i].kind == .change ? .inReview : .done
        work[i].set(state, OrchestratorWork.firstLine(prior.result ?? ""), at: now)
    }

    /// A crash between the desk claim and the ledger submit leaves a turn the
    /// ledger never saw. Reset to the ledger's settled receipt so a retried send
    /// chains from what actually ran. The abandoned operation was never submitted.
    /// Never undoes a Stop or a state the person must resolve.
    public mutating func rescueUnsubmittedFollowUp(_ id: Int, stuck: OrchestratorRemote,
                                                   settledTurn: UUID?, settledRevision: UInt64?,
                                                   settledResult: String?, settledAgent: AgentID?,
                                                   settledBranch: String?, at now: Date) -> OrchestratorRemote? {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].state == .waiting,
              work[i].placement?.remote == stuck, stuck.result == nil, stuck.turn != nil,
              stuck.stopRequested == nil, stuck.uncertain != true,
              let settledResult, !settledResult.isEmpty else { return nil }
        var remote = stuck
        remote.turn = settledTurn
        remote.revision = settledRevision
        remote.result = String(settledResult.suffix(OrchestratorUpdate.textLimit))
        if let settledAgent { remote.agentID = settledAgent }
        if let settledBranch { remote.branch = settledBranch }
        work[i].placement = .fleet(remote)
        let state: OrchestratorWork.State = work[i].kind == .change ? .inReview : .done
        work[i].set(state, OrchestratorWork.firstLine(settledResult), at: now)
        return remote
    }

    /// Compare the exact result the lead saw. A concurrent send, Stop, or a replay of an
    /// earlier tool invocation cannot claim another run, even after a restart.
    public mutating func claimFollowUp(_ id: Int, after prior: OrchestratorRemote, callID: String,
                                       operation: UUID, at now: Date) throws {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }),
              [.done, .inReview].contains(work[i].state), work[i].placement?.remote == prior,
              prior.stopRequested == nil, prior.uncertain != true, prior.result != nil,
              prior.agentID != nil, prior.revision != nil, !callID.isEmpty, callID.utf8.count <= 1024,
              prior.followUpCalls?[callID] == nil else {
            throw OrchestratorRefusal("W\(id) has no settled result for this follow-up or the call was already submitted.")
        }
        var remote = prior
        remote.turn = operation
        remote.result = nil
        if remote.followUpCalls == nil { remote.followUpCalls = [:] }
        remote.followUpCalls?[callID] = operation
        work[i].placement = .fleet(remote)
        work[i].set(.waiting, "Checking follow-up delivery; not resending", at: now)
        updates.removeAll { $0.work == id }
    }

    /// State, receipt and lead news commit together. A replay after a save or restart cannot recreate
    /// an update even when the lead already consumed it. Remote branch names are not local Git refs.
    @discardableResult
    public mutating func observeRemote(_ id: Int, dispatch: UUID, record: FleetDispatchRecord?, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].followsRemote,
              var remote = work[i].placement?.remote, remote.dispatchID == dispatch else { return false }
        guard let record else {
            if remote.uncertain == true { return false }
            work[i].set(.waiting, "Checking delivery; no receipt, not resending", at: now)
            return true
        }
        guard record.id == dispatch, record.assignmentAttempt == remote.assignmentAttempt, record.workerTurn == remote.turn, record.orchestratorWork == id, record.targetHostID == remote.hostID,
              record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
              remote.agentID == nil || remote.agentID == record.remoteAgentID,
              (record.workerRevision ?? 0) >= (remote.revision ?? 0) else { return false }
        if remote.uncertain == true {
            guard [.running, .delivering, .done, .failed, .cancelled].contains(record.state) else { return false }
            updates.removeAll { $0.work == id && $0.kind == .needsYou }
            remote.uncertain = nil
        }
        remote.revision = record.workerRevision
        remote.agentID = record.remoteAgentID ?? remote.agentID
        remote.branch = record.branch ?? remote.branch
        switch record.state {
        case .delivering, .done:
            guard let text = record.resultText else { return false }
            remote.report = nil
            remote.result = String(text.suffix(OrchestratorUpdate.textLimit))
            work[i].set(work[i].kind == .change ? .inReview : .done, OrchestratorWork.firstLine(text), at: now)
            tell(id, .finished, text, at: now)
        case .failed, .cancelled:
            let failure = record.failure == FleetDispatchCode.hostNotReady ? "Receiver unable to launch" : record.failure
            let reason = [failure ?? record.state.rawValue, record.failureDetail].compactMap { $0 }.joined(separator: ": ")
            work[i].set(.failed, OrchestratorWork.firstLine(reason), at: now)
            tell(id, .failed, reason, at: now)
        case .heldRestart:
            remote.uncertain = true
            remote.heldUnsent = record.workerUnsent
            let reason = record.workerUnsent == true ? "Not sent. Choose Send it to dispatch." : "Fleet paused this dispatch on restart; verify its status before replacing it."
            work[i].set(.needsYou, reason, at: now)
            tell(id, .needsYou, reason, at: now)
        default:
            let executing = record.state == .running && record.workerStarted == true && remote.agentID != nil
            var detail = record.checkingDelivery == true ? "Checking" : record.state == .running && !executing ? "Preparing thread" : record.state.rawValue
            if let activity = record.deliveryActivity { detail += ": " + OrchestratorWork.firstLine(activity) }
            if let bytes = record.snapshotBytes, let sent = record.snapshotProgress { detail += " (\(sent)/\(bytes) bytes)" }
            work[i].set(executing ? .working : .waiting, detail, at: now)
        }
        work[i].placement = .fleet(remote)
        return true
    }
}
