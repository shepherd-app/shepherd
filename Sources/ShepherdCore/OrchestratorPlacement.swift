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
    public let hostID: UUID
    public let name: String
    public let repoKey: String
    public let commit: String
    public var agentID: AgentID?
    public var branch: String?
    /// Receiver-observed branch tip, distinct from the immutable dispatch base.
    public var head: String?
    public var result: String?

    public init(dispatchID: UUID, hostID: UUID, name: String, repoKey: String, commit: String) {
        self.dispatchID = dispatchID
        self.hostID = hostID
        self.name = name
        self.repoKey = repoKey
        self.commit = commit
    }
}

extension OrchestratorLead {
    public mutating func claimRemote(_ id: Int, remote: OrchestratorRemote, model: String, thinking: ThinkingLevel, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].state == .waiting,
              blocker(of: work[i]) == nil, work[i].placement == nil else { return false }
        work[i].placement = .fleet(remote)
        work[i].model = model
        work[i].thinking = thinking
        work[i].brief = nil
        work[i].set(.working, "Preparing dispatch", at: now)
        return true
    }

    /// State, receipt and lead news commit together. A replay after a save or restart cannot recreate
    /// an update even when the lead already consumed it. Remote branch names are not local Git refs.
    @discardableResult
    public mutating func observeRemote(_ id: Int, dispatch: UUID, record: FleetDispatchRecord?, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].state == .working,
              var remote = work[i].placement?.remote, remote.dispatchID == dispatch else { return false }
        guard let record else {
            work[i].set(.working, "Delivery unknown; checking Fleet, not resending", at: now)
            return true
        }
        guard record.id == dispatch, record.orchestratorWork == id, record.targetHostID == remote.hostID,
              record.repoKey == remote.repoKey, record.commitSHA == remote.commit else { return false }
        remote.agentID = record.remoteAgentID ?? remote.agentID
        remote.branch = record.branch ?? remote.branch
        switch record.state {
        case .delivering, .done:
            guard let text = record.resultText else { return false }
            if let facts = record.resultBranchFacts, let head = facts.head,
               (head.count == 40 || head.count == 64), head.allSatisfy(\.isHexDigit) {
                remote.branch = facts.branch
                remote.head = head
            }
            remote.result = String(text.suffix(OrchestratorUpdate.textLimit))
            work[i].set(work[i].kind == .change ? .inReview : .done, OrchestratorWork.firstLine(text), at: now)
            tell(id, .finished, text, at: now)
        case .failed, .cancelled:
            let reason = [record.failure ?? record.state.rawValue, record.failureDetail].compactMap { $0 }.joined(separator: ": ")
            work[i].set(.failed, OrchestratorWork.firstLine(reason), at: now)
            tell(id, .failed, reason, at: now)
        case .heldRestart:
            let reason = "Fleet paused this dispatch on restart; verify its status before replacing it."
            work[i].set(.needsYou, reason, at: now)
            tell(id, .needsYou, reason, at: now)
        default:
            var detail = record.checkingDelivery == true ? "Checking" : record.state.rawValue
            if let activity = record.deliveryActivity { detail += ": " + OrchestratorWork.firstLine(activity) }
            if let bytes = record.snapshotBytes, let sent = record.snapshotProgress { detail += " (\(sent)/\(bytes) bytes)" }
            work[i].set(.working, detail, at: now)
        }
        work[i].placement = .fleet(remote)
        return true
    }
}
