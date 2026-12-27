import Foundation

/// A receipt selector, never a ref to resolve in the sender's checkout.
public struct FleetWorkerDependency: Codable, Hashable, Sendable {
    public let dispatchID: UUID
    public let work: Int
    public let agentID: AgentID
    public let revision: UInt64
    public let branch: String
    public let head: String
    public let base: String

    public init?(work: Int, remote: OrchestratorRemote) {
        guard let agent = remote.agentID, let revision = remote.revision, revision > 0,
              let branch = remote.branch, let head = remote.head, remote.result != nil else { return nil }
        self.work = work
        dispatchID = remote.dispatchID
        agentID = agent
        self.revision = revision
        self.branch = branch
        self.head = head
        base = remote.commit
    }
}

/// The local checkout verified when this producer was claimed. A space can
/// later be repointed, so its current repo key alone cannot authorize export.
public struct OrchestratorRepository: Codable, Hashable, Sendable {
    public let key: String
    public let path: String

    public init(key: String, path: String) {
        self.key = key
        self.path = path
    }
}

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
    public let hostID: UUID
    public let name: String
    public let repoKey: String
    public let commit: String
    public var agentID: AgentID?
    public var branch: String?
    /// Receiver-observed branch tip, distinct from the immutable dispatch base.
    public var head: String?
    public var result: String?
    public var revision: UInt64?
    /// Distinguishes interrupted delivery from a user-set needsYou outcome.
    public var uncertain: Bool?
    /// Last-known hint only. Retrieve the live dialog from the owning host before offering an answer.
    public var waitingForAnswer: Bool?

    public init(dispatchID: UUID, hostID: UUID, name: String, repoKey: String, commit: String) {
        self.dispatchID = dispatchID
        self.hostID = hostID
        self.name = name
        self.repoKey = repoKey
        self.commit = commit
    }
}

extension OrchestratorRemote {
    /// Restart reads the sender ledger directly, without the live wire validator.
    /// Only downgrade a terminal result for this exact assignment. Keep earlier
    /// verified identity, never the purported result or a replacement branch.
    public func checkedOutcome(_ record: FleetDispatchRecord, work: Int) -> FleetDispatchRecord {
        guard record.state == .delivering || record.state == .done,
              record.id == dispatchID, record.orchestratorWork == work,
              record.targetHostID == hostID, record.repoKey == repoKey, record.commitSHA == commit else { return record }
        if let sequence = record.workerRevision, sequence > 0, sequence < (revision ?? 0) { return record } // stale
        if record.kind == .agentDispatch, record.movedOn == nil,
           record.failure == nil, record.failureDetail == nil,
           record.workerStarted == true, (record.workerRevision ?? 0) > (revision ?? 0),
           let agent = record.remoteAgentID, agentID == nil || agentID == agent,
           let assigned = record.branch, !assigned.isEmpty, branch == nil || branch == assigned,
           let facts = record.resultBranchFacts, facts.branch == assigned, record.resultText != nil,
           facts.head.map({ ($0.count == 40 || $0.count == 64) && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }) ?? true {
            return record
        }

        var failed = record
        failed.state = .failed
        failed.failure = FleetDispatchCode.turnFailed
        failed.failureDetail = "Fleet could not verify the worker's execution and assigned branch outcome."
        failed.remoteAgentID = agentID
        failed.branch = branch
        failed.workerRevision = max(revision ?? 0, record.workerRevision ?? 0)
        failed.resultText = nil
        failed.resultBranchFacts = nil
        return failed
    }
}

extension OrchestratorWork {
    public var followsRemote: Bool {
        guard let remote = placement?.remote else { return false }
        return state == .waiting || state == .working || (state == .needsYou && remote.uncertain == true)
    }
}

extension OrchestratorLead {
    public mutating func claimRemote(_ id: Int, remote: OrchestratorRemote, model: String, thinking: ThinkingLevel, repository: OrchestratorRepository? = nil, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].state == .waiting,
              blocker(of: work[i]) == nil, work[i].placement == nil, work[i].requestedHost != "local" else { return false }
        work[i].placement = .fleet(remote)
        work[i].repository = repository
        work[i].model = model
        work[i].thinking = thinking
        work[i].brief = nil
        work[i].set(.waiting, "Preparing dispatch", at: now)
        return true
    }

    /// State, receipt and lead news commit together. A replay after a save or restart cannot recreate
    /// an update even when the lead already consumed it. Remote branch names are not local Git refs.
    @discardableResult
    public mutating func observeRemote(_ id: Int, dispatch: UUID, record: FleetDispatchRecord?, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].followsRemote,
              var remote = work[i].placement?.remote, remote.dispatchID == dispatch else { return false }
        remote.waitingForAnswer = nil
        guard let record = record.map({ remote.checkedOutcome($0, work: id) }) else {
            if remote.uncertain == true { return false }
            work[i].set(.waiting, "Checking delivery; no receipt, not resending", at: now)
            work[i].placement = .fleet(remote)
            return true
        }
        guard record.id == dispatch, record.orchestratorWork == id, record.targetHostID == remote.hostID,
              record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
              remote.agentID == nil || remote.agentID == record.remoteAgentID,
              remote.branch == nil || remote.branch == record.branch,
              record.resultBranchFacts == nil || record.resultBranchFacts?.branch == record.branch,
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
            remote.head = record.resultBranchFacts?.head
            remote.result = String(text.suffix(OrchestratorUpdate.textLimit))
            work[i].set(work[i].kind == .change ? .inReview : .done, OrchestratorWork.firstLine(text), at: now)
            tell(id, .finished, text, at: now)
        case .failed, .cancelled:
            let reason = [record.failure ?? record.state.rawValue, record.failureDetail].compactMap { $0 }.joined(separator: ": ")
            work[i].set(.failed, OrchestratorWork.firstLine(reason), at: now)
            tell(id, .failed, reason, at: now)
        case .heldRestart:
            remote.uncertain = true
            let reason = "Fleet paused this dispatch on restart; verify its status before replacing it."
            work[i].set(.needsYou, reason, at: now)
            tell(id, .needsYou, reason, at: now)
        default:
            let executing = record.state == .running && record.workerStarted == true && remote.agentID != nil
            var detail = record.checkingDelivery == true ? "Checking" : record.state == .running && !executing ? "Preparing thread" : record.state.rawValue
            if executing, record.deliveryActivity == "consulting" { remote.waitingForAnswer = true }
            if let activity = record.deliveryActivity { detail += ": " + OrchestratorWork.firstLine(activity) }
            if let bytes = record.snapshotBytes, let sent = record.snapshotProgress { detail += " (\(sent)/\(bytes) bytes)" }
            work[i].set(executing ? .working : .waiting, detail, at: now)
        }
        work[i].placement = .fleet(remote)
        return true
    }
}
