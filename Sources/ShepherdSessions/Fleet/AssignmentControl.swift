import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension SessionServer {
    /// Host process only. Neither pairing, sync nor a client's hello can grant access.
    /// Grants expire with this server, or earlier on revocation.
    func applyAssignmentGrant(_ grant: AssignmentGrant) throws {
        if !grant.allowed {
            assignmentGrants[grant.device]?.remove(grant.lead)
            return
        }
        guard orchestratorsAvailable, fleet?.activeMobile(grant.device) == true,
              store.state.agents.contains(where: { $0.id == grant.lead && $0.orchestrator != nil }) else {
            throw OrchestratorRefusal("Expected a paired mobile device and an Orchestrator.")
        }
        assignmentGrants[grant.device, default: []].insert(grant.lead)
    }

    /// Same queue turn as authorization. Compare both durable owners, never a client snapshot.
    func controlAssignment(_ request: AssignmentControl) throws {
        let invalid = OrchestratorRefusal("Assignment unavailable.")
        let id = request.dispatch
        guard let engine = fleet?.dispatch, !engine.stopped,
              let index = store.state.agents.firstIndex(where: { $0.id == request.lead }),
              var lead = store.state.agents[index].orchestrator, let item = lead[request.work],
              let remote = item.placement?.remote, remote.dispatchID == id,
              let record = engine.outbound[id], record.id == id, record.kind == .agentDispatch,
              record.parentHostID == engine.hostID, record.parentAgentID == request.lead,
              record.orchestratorWork == request.work, record.targetHostID == remote.hostID,
              record.spaceID == item.spaceID, record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
              remote.agentID == nil || remote.agentID == record.remoteAgentID,
              let attempt = remote.assignmentAttempt, attempt == record.assignmentAttempt else { throw invalid }

        if request.attempt != attempt {
            guard remote.previousAttempt == request.attempt else { throw invalid }
            switch request.action {
            case .send where remote.previousWasSend == true: return
            case .retarget(let target) where remote.previousWasSend == false && target == remote.hostID: return
            default: throw invalid
            }
        }
        if request.action == .cancel {
            // W33 clears stopRequested once the receiver confirms. Both phases are replay-safe.
            if item.state == .stopped && record.state == .cancelled { return }
            guard item.followsRemote, record.state.isLive else { throw invalid }
            try lead.settle(request.work, .stopped, note: "Stopped by you", at: Date())
            try mutateState { $0.agents[index].orchestrator = lead }
            engine.cancel(id, workerOwner: request.lead)
            return
        }

        guard item.followsRemote, remote.stopRequested != true, remote.agentID == nil,
              record.workerUnsent == true, record.checkingDelivery != true, record.remoteAgentID == nil,
              record.workerRevision == nil, record.workerReceiptHash == nil, record.cancelPending != true,
              [.heldRestart, .waitingWake, .waitingRoom, .heldLimit].contains(record.state),
              !engine.sending.contains(id), !engine.creating.contains(id), !engine.placing.contains(id),
              !engine.transferring.contains(id), engine.pins[id]?.sha == remote.commit,
              store.state.spaces.contains(where: { $0.id == item.spaceID && !$0.hidden && !$0.holdsThreads && $0.repoKey == remote.repoKey })
        else { throw invalid }
        try engine.checkOrchestrator(request.lead)
        let target: UUID
        switch request.action {
        case .send:
            guard record.state == .heldRestart else { throw invalid }
            target = remote.hostID
        case .retarget(let destination):
            guard destination != remote.hostID else { throw invalid }
            target = destination
        case .cancel: throw invalid
        }
        let macs = engine.readyMacs(record)
        let provider = FleetDispatch.launchProvider(record.model)
        guard target != engine.hostID, let mac = macs.first(where: { $0.hostID == target }),
              provider.flatMap(engine.pressure.limitRemaining) == nil,
              case .place(let selected, let reasons) = FleetPlacement.place(host: target.uuidString, macs: macs,
                  needsXcode: engine.needsXcode(record), provider: provider, model: record.model),
              selected == target else { throw invalid }

        var next = record
        next.pendingAssignment = .init(attempt: attempt, host: remote.hostID, send: request.action == .send)
        next.assignmentAttempt = UUID()
        next.targetHostID = target
        next.targetHostName = mac.name
        next.requestedHost = target.uuidString
        next.without = mac.withoutCommands
        next.reasonCodes = reasons
        next.state = .heldRestart
        next.updatedAt = engine.now
        var receipt = OrchestratorRemote(dispatchID: id, hostID: target, name: mac.name, repoKey: remote.repoKey, commit: remote.commit)
        receipt.assignmentAttempt = next.assignmentAttempt
        receipt.previousAttempt = attempt
        receipt.previousWasSend = request.action == .send
        if request.action != .send {
            receipt.heldUnsent = true
            receipt.uncertain = true
        }
        lead.replaceHeldAssignment(item.id, remote: receipt, at: Date())
        // The prepared operation is durable and not runnable until both receipts agree.
        engine.outbound[id] = next
        do {
            guard engine.commitLedger() else { throw invalid }
            try mutateState { $0.agents[index].orchestrator = lead }
        } catch {
            engine.outbound[id] = record
            engine.save()
            throw error
        }
        engine.outbound[id]?.pendingAssignment = nil
        if request.action == .send {
            engine.send(id, completion: nil)
            if engine.outbound[id]?.state == .cancelled { throw invalid }
        }
    }

    /// Complete only the bookkeeping of an interrupted placement. Even a staged Send is
    /// consumed as a held attempt: neither startup nor a retransmission dispatches it.
    func recoverAssignmentPlacements() {
        guard let engine = fleet?.dispatch else { return }
        for record in engine.outbound.values {
            guard let pending = record.pendingAssignment, let attempt = record.assignmentAttempt,
                  attempt != pending.attempt, let target = record.targetHostID, let name = record.targetHostName,
                  pending.send == (target == pending.host), target != engine.hostID,
                  record.state == .heldRestart, record.workerUnsent == true, record.checkingDelivery != true,
                  record.workerRevision == nil, record.workerReceiptHash == nil, record.remoteAgentID == nil,
                  record.cancelPending != true, record.kind == .agentDispatch, record.parentHostID == engine.hostID,
                  let parent = record.parentAgentID, let work = record.orchestratorWork,
                  let index = store.state.agents.firstIndex(where: { $0.id == parent }),
                  var lead = store.state.agents[index].orchestrator, let item = lead[work],
                  let old = item.placement?.remote, old.dispatchID == record.id, old.agentID == nil,
                  item.spaceID == record.spaceID, old.repoKey == record.repoKey, old.commit == record.commitSHA,
                  (old.assignmentAttempt == pending.attempt && old.hostID == pending.host) ||
                  (old.assignmentAttempt == attempt && old.hostID == target)
            else { continue }
            if item.awaitsRemoteStop {
                // No network write was possible. Keep the stopped lead's identity for confirmation.
                engine.outbound[record.id]?.targetHostID = old.hostID
                engine.outbound[record.id]?.assignmentAttempt = old.assignmentAttempt
                engine.outbound[record.id]?.pendingAssignment = nil
                engine.cancel(record.id, workerOwner: parent)
                continue
            }
            guard item.followsRemote else { continue }
            var held = OrchestratorRemote(dispatchID: record.id, hostID: target, name: name, repoKey: old.repoKey, commit: old.commit)
            held.assignmentAttempt = attempt
            held.previousAttempt = pending.attempt
            held.previousWasSend = pending.send
            held.heldUnsent = true
            held.uncertain = true
            lead.replaceHeldAssignment(work, remote: held, at: Date())
            do {
                try mutateState { $0.agents[index].orchestrator = lead }
                engine.outbound[record.id]?.pendingAssignment = nil
                engine.save()
            } catch {
                ShepherdLog.warning("Fleet held an interrupted assignment for recovery.")
            }
        }
    }
}
