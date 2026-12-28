import Foundation
import ShepherdCore
import ShepherdProtocol

extension FleetDispatch {
    static let workerOwnershipRefusal = FleetDispatchRefusal(code: FleetDispatchCode.invalid,
        message: "This dispatch belongs to an Orchestrator. Use its work controls.")

    struct WorkerNotice: Equatable {
        let state: FleetDispatchState
        let revision: UInt64?
        let checking: Bool?
        let cancelPending: Bool?
    }

    /// Time stamps aren't revisions: several changes can happen in the same millisecond.
    /// A replacement create supplying the missing commit continues the same sequence.
    func stampWorkerReceipts() {
        for id in workerReceipts.keys where inbound[id] == nil { workerReceipts[id] = nil }
        for (id, entry) in inbound where entry.record.orchestratorWork != nil {
            var record = entry.record
            record.workerStarted = entry.startedWorking
            let previous = workerReceipts[id]
            if previous == record { continue }
            record.workerRevision = max(previous?.workerRevision ?? 0, record.workerRevision ?? 0) + 1
            if record.state == .delivering, record.workerResultRevision == nil {
                record.workerResultRevision = record.workerRevision
            }
            inbound[id]?.record = record
            workerReceipts[id] = record
        }
    }

    /// Compare the whole receiver payload, not the sender's projection (which may already
    /// have acknowledged delivery, renamed the target or advanced transfer progress).
    static func receiptHash(_ record: FleetDispatchRecord) -> FleetHash? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(record) else { return nil }
        return FleetHash(of: data)
    }

    enum WorkerReceipt {
        case accept, missingBranchFacts, stale, reject

        var canMerge: Bool { self == .accept || self == .missingBranchFacts }
    }

    func workerReceipt(_ theirs: FleetDispatchRecord, _ ours: FleetDispatchRecord, createReply: Bool = false) -> WorkerReceipt {
        guard ours.orchestratorWork != nil else { return theirs.orchestratorWork == nil ? .accept : .reject }
        guard ours.id == theirs.id, ours.kind == theirs.kind, ours.orchestratorWork == theirs.orchestratorWork,
              ours.targetHostID == theirs.targetHostID, ours.targetHostID != nil,
              ours.parentHostID == hostID, theirs.parentHostID == hostID,
              ours.parentAgentID == theirs.parentAgentID, ours.parentAgentID != nil,
              ours.repoKey == theirs.repoKey, ours.commitSHA == theirs.commitSHA, ours.subdir == theirs.subdir,
              ours.comparisonBranch == theirs.comparisonBranch,
              ours.model == theirs.model, ours.thinking == theirs.thinking, theirs.movedOn == nil,
              ours.remoteAgentID == nil || ours.remoteAgentID == theirs.remoteAgentID,
              ours.workerTurn == theirs.workerTurn, theirs.pendingWorkerPrevious == nil,
              theirs.workerReceiptHash == nil, let revision = theirs.workerRevision else { return .reject }

        // Zero is only the stateless capacity refusal, never a receiver ledger revision.
        if theirs.state == .waitingRoom {
            guard createReply, revision == 0, theirs.branch == nil, theirs.remoteAgentID == nil,
                  theirs.workerStarted == nil, theirs.workerResultRevision == nil, theirs.closeReport == nil,
                  theirs.resultText == nil, theirs.resultBranchFacts == nil else { return .reject }
            return ours.workerRevision == nil ? .accept : .stale
        }
        guard revision > 0, theirs.task == ours.task, theirs.parentDepth == ours.parentDepth else { return .reject }
        // The create answer can predate branch assignment. It cannot name a different branch.
        if revision < (ours.workerRevision ?? 0) {
            guard theirs.state != .preparing || theirs.remoteAgentID == nil,
                  ours.branch == nil || theirs.branch == nil || ours.branch == theirs.branch else { return .reject }
            return .stale
        }
        guard ours.branch == nil || ours.branch == theirs.branch else { return .reject }
        if revision == ours.workerRevision {
            // Legacy projections have no proof of equality. Wait for a newer revision.
            guard let hash = ours.workerReceiptHash else { return .reject }
            return hash == Self.receiptHash(theirs) ? .accept : .reject
        }

        let result = theirs.state == .delivering || theirs.state == .done
        if ours.workerTurn != nil {
            guard [.running, .delivering, .done, .heldRestart, .failed, .cancelled].contains(theirs.state),
                  !result || theirs.resultText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return .reject }
        }
        guard result == (theirs.resultText != nil), result || theirs.resultBranchFacts == nil,
              result || (theirs.workerResultRevision == nil && theirs.closeReport == nil),
              theirs.workerResultRevision.map({ $0 > 0 && $0 <= revision }) ?? true,
              ours.workerResultRevision == nil || ours.workerResultRevision == theirs.workerResultRevision,
              theirs.closeReport.map({ theirs.state == .done && !$0.isEmpty && theirs.workerResultRevision != nil && ours.state == .done }) ?? true,
              theirs.resultBranchFacts == nil || theirs.resultBranchFacts?.branch == theirs.branch,
              theirs.state == .failed || (theirs.failure == nil && theirs.failureDetail == nil),
              ours.workerStarted != true || theirs.workerStarted == true,
              theirs.remoteAgentID != nil || theirs.workerStarted != true,
              theirs.remoteAgentID == nil || theirs.branch?.isEmpty == false else { return .reject }
        switch theirs.state {
        case .heldRestart:
            return ours.workerTurn != nil && theirs.remoteAgentID != nil ? .accept : .reject
        case .preparing:
            return ours.state == .preparing && theirs.remoteAgentID == nil ? .accept : .reject
        case .running:
            return theirs.remoteAgentID != nil ? .accept : .reject
        case .delivering, .done:
            guard theirs.remoteAgentID != nil, theirs.workerStarted == true else { return .reject }
            // Research can finish without any commits or push, but still reports its assigned branch.
            return theirs.resultBranchFacts == nil ? .missingBranchFacts : .accept
        case .failed, .cancelled:
            return .accept
        default:
            return .reject
        }
    }

    /// This is the last barrier before createThread, after the asynchronous Git work.
    func readyToLaunch(_ id: UUID, space: Space) -> Bool {
        guard let entry = inbound[id], entry.record.state == .preparing, !entry.cancelledBySender,
              !stopped, entry.record.orchestratorWork == nil || host.state().spaces.contains(where: {
                  $0.id == space.id && $0.path == space.path && !$0.hidden && !$0.holdsThreads && $0.repoKey == entry.record.repoKey
              }), commitLedger(.inbound(id)) else {
            failInbound(id, FleetDispatchCode.hostNotReady, "Cannot commit dispatch launch or checkout changed")
            return false
        }
        return true
    }
}
