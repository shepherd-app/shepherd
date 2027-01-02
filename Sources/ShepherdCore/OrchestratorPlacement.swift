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
    /// Receiver-observed branch tip, distinct from the immutable dispatch base.
    public var head: String?
    public var result: String?
    /// A legacy verification flag didn't check launch identity. Only a receipt
    /// validated against the claimed model and effort can supply this proof.
    /// Absent or empty identity is never proof: agreement on nothing proves nothing.
    public struct Launch: Codable, Hashable, Sendable {
        enum CodingKeys: String, CodingKey { case model, thinking }

        let model: String
        let thinking: String

        init?(_ work: OrchestratorWork) {
            guard let model = work.model, !model.isEmpty,
                  let thinking = work.thinking?.rawValue, !thinking.isEmpty else { return nil }
            self.model = model
            self.thinking = thinking
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let model = try c.decode(String.self, forKey: .model)
            let thinking = try c.decode(String.self, forKey: .thinking)
            guard !model.isEmpty, !thinking.isEmpty else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Empty launch identity."))
            }
            self.model = model
            self.thinking = thinking
        }
    }
    public var verifiedLaunch: Launch?
    public var revision: UInt64?
    /// Distinguishes interrupted delivery from a user-set needsYou outcome.
    public var uncertain: Bool?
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
    /// A launch proof that is missing, null, or empty fails closed into quarantine.
    /// Legacy rows predate the proof; corrupt ones must never crash the decode.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dispatchID = try c.decode(UUID.self, forKey: .dispatchID)
        assignmentAttempt = try c.decodeIfPresent(UUID.self, forKey: .assignmentAttempt)
        previousAttempt = try c.decodeIfPresent(UUID.self, forKey: .previousAttempt)
        previousWasSend = try c.decodeIfPresent(Bool.self, forKey: .previousWasSend)
        heldUnsent = try c.decodeIfPresent(Bool.self, forKey: .heldUnsent)
        hostID = try c.decode(UUID.self, forKey: .hostID)
        name = try c.decode(String.self, forKey: .name)
        repoKey = try c.decode(String.self, forKey: .repoKey)
        commit = try c.decode(String.self, forKey: .commit)
        agentID = try c.decodeIfPresent(AgentID.self, forKey: .agentID)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        head = try c.decodeIfPresent(String.self, forKey: .head)
        result = try c.decodeIfPresent(String.self, forKey: .result)
        verifiedLaunch = (try? c.decodeIfPresent(Launch.self, forKey: .verifiedLaunch)).flatMap { $0 }
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision)
        uncertain = try c.decodeIfPresent(Bool.self, forKey: .uncertain)
    }

    /// Restart reads the sender ledger directly, without the live wire validator.
    /// Only downgrade a terminal result for this exact assignment. Keep earlier
    /// verified identity, never the purported result or a replacement branch.
    public func checkedOutcome(_ record: FleetDispatchRecord, work: OrchestratorWork) -> FleetDispatchRecord {
        guard record.state == .delivering || record.state == .done,
              record.id == dispatchID, record.assignmentAttempt == assignmentAttempt, record.orchestratorWork == work.id,
              record.targetHostID == hostID, record.repoKey == repoKey, record.commitSHA == commit else { return record }
        if let sequence = record.workerRevision, sequence > 0, sequence <= (revision ?? 0) { return record } // stale
        return complete(record, work: work) ? record : refusedOutcome(record)
    }

    private func complete(_ record: FleetDispatchRecord, work: OrchestratorWork) -> Bool {
        guard let launch = OrchestratorRemote.Launch(work) else { return false }
        if record.model == launch.model, record.thinking == launch.thinking,
           record.kind == .agentDispatch, record.movedOn == nil,
           record.failure == nil, record.failureDetail == nil,
           record.workerStarted == true, (record.workerRevision ?? 0) > 0,
           let agent = record.remoteAgentID, agentID == nil || agentID == agent,
           let assigned = record.branch, !assigned.isEmpty, branch == nil || branch == assigned,
           let facts = record.resultBranchFacts, facts.branch == assigned, record.resultText != nil,
           facts.head.map({ ($0.count == 40 || $0.count == 64) && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }) ?? true {
            return true
        }
        return false
    }

    /// Already projected work needs an exact replay, not a new completion.
    public func matchesOutcome(_ record: FleetDispatchRecord, work: OrchestratorWork) -> Bool {
        guard record.state == .delivering || record.state == .done, complete(record, work: work),
              record.id == dispatchID, record.assignmentAttempt == assignmentAttempt, record.orchestratorWork == work.id, record.targetHostID == hostID,
              record.repoKey == repoKey, record.commitSHA == commit, let text = record.resultText else { return false }
        return revision == record.workerRevision && agentID == record.remoteAgentID && branch == record.branch &&
            head == record.resultBranchFacts?.head && result == String(text.suffix(OrchestratorUpdate.textLimit))
    }

    public func refusedOutcome(_ record: FleetDispatchRecord) -> FleetDispatchRecord {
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
    public var needsOutcomeValidation: Bool {
        guard let remote = placement?.remote else { return false }
        if let launch = OrchestratorRemote.Launch(self), remote.verifiedLaunch == launch { return false }
        // A merge settled before launch validation, or after the launch changed, is still
        // an unverified outcome: it authorizes neither dependents nor PR reporting.
        return state == .inReview || ((state == .done || state == .merged) && remote.result != nil)
    }

    /// A lost receipt can leave a worker executing even while its row asks for help.
    var canStop: Bool {
        state == .waiting || state == .working || (state == .needsYou && placement?.remote?.uncertain == true)
    }

    public var followsRemote: Bool { placement?.remote != nil && canStop }
}

extension OrchestratorLead {
    /// Live assignments on another Mac. The host also checks pending stops in the sender ledger.
    public var hasActiveRemoteAssignments: Bool {
        work.contains { $0.followsRemote }
    }

    /// True when whole-lead Stop or Resume would affect remote Fleet work.
    public var hasRemoteAssignments: Bool {
        hasActiveRemoteAssignments || work.contains {
            ($0.state == .waiting || $0.state == .stopped)
                && ($0.placement?.remote != nil || ($0.requestedHost != nil && $0.requestedHost != "local"))
        }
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

    /// Migrate the projection and any pending report together. Never regenerate consumed news.
    public mutating func validateOutcome(_ item: OrchestratorWork, record: FleetDispatchRecord?, at now: Date) {
        guard let i = work.firstIndex(where: { $0.id == item.id }), work[i].needsOutcomeValidation,
              work[i].placement == item.placement, work[i].model == item.model, work[i].thinking == item.thinking,
              var remote = item.placement?.remote else { return }
        let pending = updates.firstIndex { $0.work == item.id && $0.kind == .finished }
        if let record, remote.matchesOutcome(record, work: item) {
            remote.verifiedLaunch = .init(work[i])
            if let pending, let text = remote.result { updates[pending].text = text }
            work[i].placement = .fleet(remote)
            if work[i].isVerifiedMergedChange {
                let prNumber = work[i].pullRequest?.number ?? 0
                recordObjectiveWorkEvent(workID: item.id, step: "W\(item.id) verified merged on Fleet (PR #\(prNumber))",
                                         merged: true, rearmReminder: true, at: now)
            } else if work[i].isCompletedNonChange {
                recordObjectiveWorkEvent(workID: item.id, step: "W\(item.id) (\(work[i].kind.rawValue)) verified finished on Fleet",
                                         completedNonChange: true, rearmReminder: true, at: now)
            } else {
                recordObjectiveWorkEvent(workID: item.id, step: "W\(item.id) (\(work[i].kind.rawValue)) verified on Fleet",
                                         rearmReminder: true, at: now)
            }
        } else {
            remote.result = nil
            remote.head = nil
            work[i].pullRequest = nil
            let reason = "Fleet could not verify the stored worker outcome."
            work[i].set(.failed, reason, at: now)
            work[i].reminded = pending == nil
            if pending != nil { tell(item.id, .failed, reason, at: now) }
            work[i].placement = .fleet(remote)
            recordObjectiveWorkEvent(workID: item.id, step: "W\(item.id) failed Fleet verification: \(reason)",
                                     revokeDeliveryCredit: true, rearmReminder: true, at: now)
        }
    }

    /// State, receipt and lead news commit together. A replay after a save or restart cannot recreate
    /// an update even when the lead already consumed it. Remote branch names are not local Git refs.
    @discardableResult
    public mutating func observeRemote(_ id: Int, dispatch: UUID, record: FleetDispatchRecord?, at now: Date) -> Bool {
        guard !stopped, let i = work.firstIndex(where: { $0.id == id }), work[i].followsRemote,
              var remote = work[i].placement?.remote, remote.dispatchID == dispatch else { return false }
        guard let record = record.map({ remote.checkedOutcome($0, work: work[i]) }) else {
            if remote.uncertain == true { return false }
            work[i].set(.waiting, "Checking delivery; no receipt, not resending", at: now)
            rearmVerificationWaiters(of: work[i].id, at: now)
            return true
        }
        guard record.id == dispatch, record.assignmentAttempt == remote.assignmentAttempt, record.orchestratorWork == id, record.targetHostID == remote.hostID,
              record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
              remote.agentID == nil || remote.agentID == record.remoteAgentID,
              remote.branch == nil || remote.branch == record.branch,
              record.resultBranchFacts == nil || record.resultBranchFacts?.branch == record.branch,
              (record.workerRevision ?? 0) >= (remote.revision ?? 0) else { return false }
        if [.delivering, .done].contains(record.state), record.workerRevision == remote.revision { return false }
        if remote.uncertain == true {
            guard [.running, .delivering, .done, .failed, .cancelled].contains(record.state) else { return false }
            updates.removeAll { $0.work == id && $0.kind == .needsYou }
            remote.uncertain = nil
        }
        remote.waitingForAnswer = nil
        remote.revision = record.workerRevision
        remote.agentID = record.remoteAgentID ?? remote.agentID
        remote.branch = record.branch ?? remote.branch
        switch record.state {
        case .delivering, .done:
            guard let text = record.resultText else { return false }
            remote.head = record.resultBranchFacts?.head
            remote.verifiedLaunch = .init(work[i])
            remote.result = String(text.suffix(OrchestratorUpdate.textLimit))
            work[i].placement = .fleet(remote)
            work[i].set(work[i].kind == .change ? .inReview : .done, OrchestratorWork.firstLine(text), at: now)
            recordObjectiveWorkEvent(workID: id,
                                     step: "W\(id) (\(work[i].kind.rawValue)) finished on Fleet: \(OrchestratorWork.firstLine(text))",
                                     completedNonChange: work[i].isCompletedNonChange, rearmReminder: true, at: now)
            tell(id, .finished, text, at: now)
        case .failed, .cancelled:
            let reason = [record.failure ?? record.state.rawValue, record.failureDetail].compactMap { $0 }.joined(separator: ": ")
            work[i].placement = .fleet(remote)
            work[i].set(.failed, OrchestratorWork.firstLine(reason), at: now)
            let verb = record.state == .cancelled ? "cancelled" : "failed"
            recordObjectiveWorkEvent(workID: id,
                                     step: "W\(id) \(verb) on Fleet: \(OrchestratorWork.firstLine(reason))",
                                     rearmReminder: true, at: now)
            tell(id, .failed, reason, at: now)
        case .heldRestart:
            remote.uncertain = true
            remote.heldUnsent = record.workerUnsent
            let reason = record.workerUnsent == true ? "Not sent. Choose Send it to dispatch." : "Fleet paused this dispatch on restart; verify its status before replacing it."
            work[i].set(.needsYou, reason, at: now)
            tell(id, .needsYou, reason, at: now)
        default:
            let executing = record.state == .running && record.workerStarted == true && remote.agentID != nil
            if executing, record.deliveryActivity == "consulting" { remote.waitingForAnswer = true }
            var detail = record.checkingDelivery == true ? "Checking" : record.state == .running && !executing ? "Preparing thread" : record.state.rawValue
            if let activity = record.deliveryActivity { detail += ": " + OrchestratorWork.firstLine(activity) }
            if let bytes = record.snapshotBytes, let sent = record.snapshotProgress { detail += " (\(sent)/\(bytes) bytes)" }
            work[i].set(executing ? .working : .waiting, detail, at: now)
        }
        work[i].placement = .fleet(remote)
        rearmVerificationWaiters(of: work[i].id, at: now)
        return true
    }
}
