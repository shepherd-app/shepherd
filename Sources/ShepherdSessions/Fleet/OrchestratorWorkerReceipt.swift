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
            inbound[id]?.record = record
            workerReceipts[id] = record
        }
    }

    func matchesWorkerIdentity(_ theirs: FleetDispatchRecord, _ ours: FleetDispatchRecord) -> Bool {
        guard ours.workerDependency == theirs.workerDependency, ours.id == theirs.id, ours.kind == theirs.kind, ours.orchestratorWork == theirs.orchestratorWork,
              ours.targetHostID == theirs.targetHostID, ours.targetHostID != nil,
              ours.parentHostID == hostID, theirs.parentHostID == hostID,
              ours.parentAgentID == theirs.parentAgentID, ours.parentAgentID != nil,
              ours.repoKey == theirs.repoKey, ours.commitSHA == theirs.commitSHA,
              ours.branch == nil || ours.branch == theirs.branch,
              theirs.resultBranchFacts == nil || theirs.resultBranchFacts?.branch == theirs.branch,
              let ourModel = ours.model, !ourModel.isEmpty, ourModel == theirs.model,
              let ourThinking = ours.thinking, !ourThinking.isEmpty, ourThinking == theirs.thinking, theirs.movedOn == nil,
              ours.remoteAgentID == nil || ours.remoteAgentID == theirs.remoteAgentID else { return false }
        return true
    }

    /// A W report always carries the full receiver record, including for results. An old
    /// bare result frame has neither the attempt's identity nor a revision.
    func matchesWorker(_ theirs: FleetDispatchRecord, _ ours: FleetDispatchRecord) -> Bool {
        guard ours.orchestratorWork != nil else { return theirs.orchestratorWork == nil }
        guard matchesWorkerIdentity(theirs, ours), let revision = theirs.workerRevision,
              revision >= (ours.workerRevision ?? 0) else { return false }
        if [.running, .delivering, .done].contains(theirs.state), theirs.remoteAgentID == nil { return false }
        if [.delivering, .done].contains(theirs.state), theirs.resultText == nil { return false }
        if revision == ours.workerRevision {
            // The sender stays preparing during commit recovery, but this revision
            // actually means failed. Only reconciled() can consume its exact echo.
            if pins[ours.id]?.workerCommitRetry?.workerRevision == revision { return false }
            // Only idempotent echoes can repeat a revision.
            let sameReceipt = ours.workerStarted == theirs.workerStarted && ours.remoteAgentID == theirs.remoteAgentID &&
                ours.resultText == theirs.resultText && ours.resultBranchFacts == theirs.resultBranchFacts && ours.loopReport == theirs.loopReport
            return sameReceipt && (ours.state == theirs.state || (ours.state == .done && theirs.state == .delivering))
        }
        return true
    }

    /// This is the last barrier before createThread, after the asynchronous Git work.
    func readyToLaunch(_ id: UUID, space: Space) -> Bool {
        if let record = inbound[id]?.record, let dependency = record.workerDependency,
           !acceptsDependency(dependency, sender: record.parentHostID, owner: record.parentAgentID, key: record.repoKey) {
            failInbound(id, FleetDispatchCode.invalid, "Worker dependency unavailable")
            return false
        }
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
