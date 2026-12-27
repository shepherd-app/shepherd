import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FleetDispatch {
    /// Origin only, on the server queue. A consult_lead tool invocation, never a harness dialog.
    final class PendingConsultation {
        let caller: UUID
        let request: Int
        let worker: AgentID
        let lead: AgentID
        let peer: UUID
        weak var thread: RPCThreadState?
        let notice: WorkerConsultation
        let finish: (Int?) -> Void
        let expires = ContinuousClock.now.advanced(by: .seconds(600))

        init(caller: UUID, request: Int, lead: AgentID, worker: AgentID, peer: UUID, thread: RPCThreadState,
             address: WorkerConsultation.Address, routine: WorkerConsultation.Routine, finish: @escaping (Int?) -> Void) {
            self.caller = caller
            self.request = request
            self.worker = worker
            self.lead = lead
            self.peer = peer
            self.thread = thread
            self.notice = .init(address: address, untrusted: routine.prompt)
            self.finish = finish
        }
    }

    func beginConsultation(_ worker: AgentID, routine: WorkerConsultation.Routine, caller: UUID, request: Int,
                           finish: @escaping (Int?) -> Void) {
        guard !stopped, consultations.count < 128,
              let agent = host.state().agents.first(where: { $0.id == worker }),
              let origin = agent.dispatchedFrom, let work = origin.orchestratorWork, let lead = origin.agentID,
              UUID(uuidString: lead.rawValue) != nil, UUID(uuidString: worker.rawValue) != nil,
              origin.hostID != hostID, agent.movedTo == nil, agent.sideChatOf == nil, agent.orchestrator == nil,
              !isMoving(worker), consultations[origin.dispatchID] == nil,
              capabilities(of: origin.hostID)?.contains(RemoteProtocol.fleetWorkerCapability) == true,
              var entry = inbound[origin.dispatchID], entry.expectsResult, !entry.cancelledBySender, entry.finishingRun == nil,
              entry.record.matches(.init(lead: lead, work: work, dispatchID: origin.dispatchID, worker: worker),
                                   parent: origin.hostID, target: hostID),
              let thread = workerThread(worker), thread.isServable, thread.running, !thread.stopRequested,
              thread.session.isAlive, thread.dialogs.isEmpty else { return finish(nil) }
        let id = origin.dispatchID
        let address = WorkerConsultation.Address(work: work, questionID: UUID(), attempt: thread.fleetAttempt)
        let pending = PendingConsultation(caller: caller, request: request, lead: lead, worker: worker,
            peer: origin.hostID, thread: thread, address: address, routine: routine, finish: finish)
        consultations[id] = pending
        thread.onFleetConsultationEnd = { [weak self, weak pending] in
            guard let self, let pending, self.consultations[id] === pending else { return }
            self.endConsultation(id)
        }
        entry.record.activity = "consulting"
        entry.unsent = true
        inbound[id] = entry
        guard commitLedger() else { return endConsultation(id) }
        pushPending()
        queue.asyncAfter(deadline: .now() + 600) { [weak self, weak pending] in
            guard let self, let pending, self.consultations[id] === pending else { return }
            self.endConsultation(id)
        }
    }

    func endConsultation(_ id: UUID, choice: Int? = nil) {
        guard let pending = consultations.removeValue(forKey: id) else { return }
        pending.thread?.onFleetConsultationEnd = nil
        if !stopped, var entry = inbound[id], entry.record.state == .running, entry.record.activity == "consulting" {
            entry.record.activity = "working"
            entry.unsent = true
            inbound[id] = entry
            save()
            pushPending()
        }
        pending.finish(choice)
    }

    func cancelConsultation(caller: UUID, worker: AgentID, request: Int) {
        for (id, pending) in consultations where pending.caller == caller && pending.worker == worker && pending.request == request {
            endConsultation(id)
        }
    }

    func workerDisconnected(_ client: UUID) {
        workerTickets = workerTickets.filter { $0.value.viewer != client }
        for (id, pending) in consultations where pending.caller == client { endConsultation(id) }
    }

    func retireWorkerPeer(_ peer: UUID) {
        workerTickets = workerTickets.filter { $0.value.peer != peer }
        for (id, pending) in consultations where pending.peer == peer { endConsultation(id) }
    }
}
