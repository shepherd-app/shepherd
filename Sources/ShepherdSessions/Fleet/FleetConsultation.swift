import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FleetDispatch {
    enum ConsultationIntent {
        case preference(WorkerConsultation.Routine)
        case fact(FleetFactRequest.Intent)

        init?(_ prompt: WorkerConsultation.Prompt) {
            guard prompt.details == nil, prompt.options.isEmpty, prompt.pictures.isEmpty else { return nil }
            if let routine = WorkerConsultation.Routine(request: prompt) { self = .preference(routine) }
            else if let intent = FleetFactRequest.Intent(rawValue: prompt.question), intent != .viewer { self = .fact(intent) }
            else { return nil }
        }
    }

    /// Origin only, on the server queue. A consult_lead tool invocation, never a harness dialog.
    final class PendingConsultation {
        let caller: UUID
        let request: Int
        let worker: AgentID
        let lead: AgentID
        let peer: UUID
        weak var thread: RPCThreadState?
        let ticket: UUID
        let notice: WorkerConsultation?
        let finish: (String?) -> Void
        var published = false
        var expires = ContinuousClock.now.advanced(by: .seconds(5))

        init(caller: UUID, request: Int, lead: AgentID, worker: AgentID, peer: UUID, thread: RPCThreadState,
             address: WorkerConsultation.Address, intent: ConsultationIntent, finish: @escaping (String?) -> Void) {
            self.caller = caller
            self.request = request
            self.worker = worker
            self.lead = lead
            self.peer = peer
            self.thread = thread
            ticket = address.questionID
            switch intent {
            case .preference(let routine): notice = .init(address: address, untrusted: routine.prompt)
            case .fact(let fact):
                notice = nil
                if fact == .review { expires = ContinuousClock.now.advanced(by: .seconds(16)) }
            }
            self.finish = finish
        }
    }

    func beginConsultation(_ worker: AgentID, intent: ConsultationIntent, caller: UUID, request: Int,
                           finish: @escaping (String?) -> Void) {
        guard !stopped, consultations.count < 128,
              let agent = host.state().agents.first(where: { $0.id == worker }),
              let origin = agent.dispatchedFrom, let work = origin.orchestratorWork, let lead = origin.agentID,
              UUID(uuidString: lead.rawValue) != nil, UUID(uuidString: worker.rawValue) != nil,
              origin.hostID != hostID, agent.movedTo == nil, agent.sideChatOf == nil, agent.orchestrator == nil,
              !isMoving(worker), consultations[origin.dispatchID] == nil,
              capabilities(of: origin.hostID)?.contains(RemoteProtocol.fleetWorkerCapability) == true,
              let entry = inbound[origin.dispatchID], entry.expectsResult, !entry.cancelledBySender, entry.finishingRun == nil,
              entry.record.matches(.init(lead: lead, work: work, dispatchID: origin.dispatchID, worker: worker),
                                   parent: origin.hostID, target: hostID),
              let thread = workerThread(worker), thread.isServable, thread.running, !thread.stopRequested,
              thread.session.isAlive, thread.dialogs.isEmpty else { return finish(nil) }
        let id = origin.dispatchID
        let address = WorkerConsultation.Address(work: work, questionID: UUID(), attempt: thread.fleetAttempt)
        let pending = PendingConsultation(caller: caller, request: request, lead: lead, worker: worker,
            peer: origin.hostID, thread: thread, address: address, intent: intent, finish: finish)
        consultations[id] = pending
        thread.onFleetConsultationEnd = { [weak self, weak pending] in
            guard let self, let pending, self.consultations[id] === pending else { return }
            self.endConsultation(id)
        }
        let query = WorkerRequest(lead: lead, work: work, dispatchID: id, worker: worker)
        guard let pin = FleetWorkerCall(query, record: entry.record),
              let link = factLink(pin, peer: origin.hostID) else { return endConsultation(id) }
        let key: FleetFactRequest.Intent
        switch intent {
        case .fact(let fact): key = fact
        case .preference:
            guard capabilities(of: origin.hostID)?.contains(RemoteProtocol.workerViewerProbeCapability) == true else {
                return endConsultation(id)
            }
            key = .viewer
        }
        let fact = FleetFactRequest(pin: pin, address: address, intent: key)
        Task {
            let response = try? await link.fleetFact(fact)
            queue.async { [self] in
                guard let pending = consultations[id], pending.ticket == address.questionID else { return }
                guard let response, response.matches(fact), pending.expires > .now,
                      factLink(pin, peer: pending.peer) === link,
                      let active = workerThread(worker), active === pending.thread,
                      active.fleetAttempt == address.attempt, active.isServable, active.running,
                      active.session.isAlive, !active.stopRequested, active.dialogs.isEmpty else {
                    return endConsultation(id)
                }
                if pending.notice != nil {
                    guard response.answer == .viewerReady else { return endConsultation(id) }
                    return publishPreference(id, pending)
                }
                let text = ConsultationPolicy.guidance(response.answer, commit: inbound[id]?.record.commitSHA)
                endConsultation(id, guidance: text)
            }
        }
    }

    private func publishPreference(_ id: UUID, _ pending: PendingConsultation) {
        guard var entry = inbound[id] else { return endConsultation(id) }
        pending.published = true
        pending.expires = .now.advanced(by: .seconds(60))
        entry.record.activity = "consulting"
        entry.unsent = true
        inbound[id] = entry
        guard commitLedger() else { return endConsultation(id) }
        pushPending()
        queue.asyncAfter(deadline: .now() + 60) { [weak self, weak pending] in
            guard let self, let pending, self.consultations[id] === pending else { return }
            self.endConsultation(id)
        }
    }

    /// Recheck both the assignment and the very same link on return. A fact never issues
    /// a viewer ticket, publishes a question, or changes the dispatch revision.
    private func factLink(_ pin: FleetWorkerCall, peer: UUID) -> RemoteHostClient? {
        let query = pin.query
        guard !stopped, pin.fits, !isMoving(query.worker),
              let caps = capabilities(of: peer), caps.contains(RemoteProtocol.fleetWorkerCapability),
              caps.contains(RemoteProtocol.workerFactsCapability),
              peers().contains(where: { $0.hostID == peer && $0.connected }),
              let agent = host.state().agents.first(where: { $0.id == query.worker }),
              agent.movedTo == nil, agent.sideChatOf == nil, agent.orchestrator == nil,
              let origin = agent.dispatchedFrom, origin.hostID == peer, origin.agentID == query.lead,
              origin.dispatchID == query.dispatchID, origin.orchestratorWork == query.work,
              let entry = inbound[query.dispatchID], entry.expectsResult, !entry.cancelledBySender, entry.finishingRun == nil,
              entry.record.matches(query, parent: peer, target: hostID),
              FleetWorkerCall(query, record: entry.record) == pin else { return nil }
        return client(peer)
    }

    func endConsultation(_ id: UUID, choice: Int? = nil, guidance: String? = nil) {
        guard let pending = consultations.removeValue(forKey: id) else { return }
        pending.thread?.onFleetConsultationEnd = nil
        if pending.published, !stopped, var entry = inbound[id], entry.record.state == .running, entry.record.activity == "consulting" {
            entry.record.activity = "working"
            entry.unsent = true
            inbound[id] = entry
            save()
            pushPending()
        }
        if let notice = pending.notice {
            guard let choice, let advice = notice.routine?.advice(String(choice + 1)) else { return pending.finish(nil) }
            pending.finish("Routine advice via original lead \(pending.lead.rawValue): option \(choice + 1). \(advice) Not permission or approval.")
        } else {
            pending.finish(guidance.map { "Host assignment guidance via original lead \(pending.lead.rawValue), NOT the person or permission. " + $0 })
        }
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
