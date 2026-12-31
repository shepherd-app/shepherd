import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Server queue only. This is a separate, advisory tool result channel. There is no lookup
// from a model-supplied dialog ID to a native answer, even for a perfectly matching title.
extension SessionServer {
    final class Consultation {
        let owner: AgentID
        let worker: AgentID
        let notice: WorkerConsultation
        let caller: ExtensionConnection
        let request: Int
        weak var source: RPCThreadState?
        weak var destination: RPCThreadState?
        var expectedSession: SessionID?
        // This state belongs to the host, not to the payload or any model-supplied flag.
        // Native approvals never get a ticket. Only the person can answer a card.
        enum Authority { case waitingForLead, personOnly, workerOnly }
        let revision: Bool
        var authority: Authority
        var id: UUID { notice.address.questionID }

        init(owner: AgentID, worker: AgentID, address: WorkerConsultation.Address, requestPrompt: WorkerConsultation.Prompt,
             revision: Bool, caller: ExtensionConnection, request: Int, source: RPCThreadState, destination: RPCThreadState?) {
            self.owner = owner
            self.worker = worker
            self.revision = revision
            authority = .waitingForLead
            notice = .init(address: address, untrusted: requestPrompt)
            self.caller = caller
            self.request = request
            self.source = source
            self.destination = destination
            expectedSession = self.destination?.session.id
        }
    }

    func cancelConsultations(where matches: (Consultation) -> Bool) {
        for pending in consultations.values.filter(matches) { finishConsultation(pending, .dismissed) }
    }

    // A stop, deletion, or reassignment retires the ticket for good, even if the same
    // worker is later resumed. Never revive a ticket from a saved thread record.
    func retireStaleConsultations() {
        guard !consultations.isEmpty else { return }
        cancelConsultations { !current($0) }
    }

    private func current(_ pending: Consultation) -> Bool {
        let address = pending.notice.address
        guard consultationParticipantsLive(pending), let worker = store.state.agents.first(where: { $0.id == pending.worker }),
              worker.startedBy?.agentID == pending.owner, worker.startedBy?.orchestratorWork == address.work,
              worker.movedTo == nil, worker.sideChatOf == nil, worker.orchestrator == nil,
              let owner = store.state.agents.first(where: { $0.id == pending.owner }), owner.movedTo == nil,
              let lead = owner.orchestrator, !lead.stopped, let item = lead[address.work],
              item.threadID == worker.id, item.state == .working ||
                (pending.authority == .workerOnly && item.state == .needsYou && consultations[pending.id] === pending),
              let source = pending.source, source === rpcThread(forAgent: worker.id),
              source.running, !source.stopRequested, source.session.isAlive, source.consultationAttempt == address.attempt,
              source.supportsConsultations, !source.hasHarnessGate else { return false }
        if pending.authority == .workerOnly { return true }
        guard !drainingForUpdate else { return false }
        if pending.authority == .waitingForLead { return true }
        guard let destination = pending.destination, destination === rpcThread(forAgent: owner.id),
              destination.session.id == pending.expectedSession else { return false }
        return destination.supportsConsultations && destination.isServable && !destination.stopRequested && destination.session.isAlive
    }

    /// Called after connection identity validation. Returns false for ordinary desk calls.
    func consultationCall(_ call: OrchestratorCall, agent: AgentID, client: ExtensionConnection, id: Int) -> Bool {
        func reject(_ message: String = "No matching live consultation. Never infer an answer.") {
            reply(.error(id: id, code: "consultation_unavailable", message: message), to: client)
        }
        switch call {
        case let .consult(question, details, options, pictures):
            let prompt = WorkerConsultation.Prompt(question: question, details: details, options: options ?? [], pictures: pictures ?? [])
            guard !drainingForUpdate, ConsultationPolicy.permits(prompt),
                  let worker = store.state.agents.first(where: { $0.id == agent }), let starter = worker.startedBy,
                  let work = starter.orchestratorWork, let source = rpcThread(forAgent: agent),
                  let lead = store.state.agents.first(where: { $0.id == starter.agentID })?.orchestrator,
                  let item = lead[work] else {
                reject(ConsultationPolicy.coordinationBlocker(question) ?? "Not relayed. No decision was made. Use your judgment on presentation. Only ask the person for genuine decisions at origin. Never request authorization here.")
                return true
            }
            let address = WorkerConsultation.Address(work: work, questionID: UUID(), attempt: source.consultationAttempt)
            let route = ConsultationPolicy.route(prompt, worker: worker, lead: lead, item: item, state: store.state)
            let card: WorkerConsultation.Prompt
            var revision = false
            switch route {
            case .human(let question, let isRevision): card = question; revision = isRevision
            case .fact, .blocked: card = prompt
            }
            let pending = Consultation(owner: starter.agentID, worker: agent,
                                       address: address, requestPrompt: card, revision: revision, caller: client,
                                       request: id, source: source, destination: rpcThread(forAgent: starter.agentID))
            guard current(pending), consultations.count < 256,
                  consultations.values.filter({ $0.owner == starter.agentID }).count < 16,
                  !consultations.values.contains(where: { $0.worker == agent }) else {
                reject(ConsultationPolicy.coordinationBlocker(question) ?? "No live assignment or consultation already pending. No decision was made.")
                return true
            }
            if case .blocked(let message) = route {
                reject(message)
                return true
            }
            if case .fact(let text) = route {
                reply(.orchestrator(id: id, text: "Host assignment guidance W\(work), NOT the person or permission. " + text), to: client)
                return true
            }
            consultations[address.questionID] = pending
            guard show(pending, in: source) else {
                finishConsultation(pending, .dismissed)
                return true
            }
            source.afterConsultationDrawing(pending.id) { [weak self, weak pending] in
                if let pending { self?.deliverConsultation(pending) }
            }
            // No unacknowledged transport can hold the worker silently. A human card
            // gets a separate, bounded lifetime. Never replay an uncertain delivery.
            let ticket = pending.id
            queue.asyncAfter(deadline: .now() + consultationReplyBound) { [weak self] in
                self?.consultationUnanswered(ticket)
            }
            queue.asyncAfter(deadline: .now() + 300) { [weak self] in
                guard let self, let pending = self.consultations[ticket] else { return }
                self.finishConsultation(pending, .dismissed)
            }
        case .inbox:
            guard store.state.agents.first(where: { $0.id == agent })?.orchestrator?.stopped == false else { reject(); return true }
            // Legacy clients can poll or replay a resolve. Human cards are never model tickets.
            reply(.orchestrator(id: id, text: "[]"), to: client)
        case .resolve:
            reject()
        default: return false
        }
        return true
    }

    private func show(_ pending: Consultation, in thread: RPCThreadState) -> Bool {
        guard let source = pending.source,
              let title = store.state.agents.first(where: { $0.id == pending.owner })?.orchestrator?[pending.notice.address.work]?.title else {
            return false
        }
        let dock = WorkerConsultation.Dock(address: pending.notice.address, leadID: pending.owner, workerID: pending.worker,
                                           workTitle: ConsultationPolicy.safeText(title) ? title : "Worker task",
                                           surface: thread === source ? .workerOverride : .leadDecision)
        return thread.presentConsultation(pending.notice, worker: source, dock: dock) { [weak self, weak pending, weak thread] answer in
            guard let self, let pending, let thread, self.current(pending),
                  self.consultations[pending.notice.address.questionID] === pending else { return .unavailable }
            let resolution: WorkerConsultation.Resolution
            let recorded: NativeDialogAnswer
            switch answer {
            case .input(let value), .select(let value):
                guard let dialog = thread.dialogs.first(where: { $0.consultation?.address == pending.notice.address }) else { return .unavailable }
                guard ConsultationPolicy.validAnswer(value, revision: pending.revision) else { return .invalid }
                let offered = NativeQuestionOption.options(dialog).first { $0.value == value }
                if case .select = answer, offered == nil { return .invalid }
                // Never pass a stale, unsplit pictured option off as human-authored prose.
                if offered == nil, pending.notice.untrusted.options.contains(value) { return .invalid }
                resolution = offered.map { .selection(number: $0.number, untrustedTitle: $0.title) } ?? .person(value)
                recorded = .input(value: value)
            case .cancel: resolution = .dismissed; recorded = .cancel
            default: return .invalid
            }
            self.finishConsultation(pending, resolution, human: (thread, recorded))
            return .accepted
        }
    }

    /// One terminal transition, including manual/lead races. A tool result, never a prompt
    /// or synthetic human message. Only the actual human surface records a human answer.
    private func finishConsultation(_ pending: Consultation, _ resolution: WorkerConsultation.Resolution,
                                    human: (RPCThreadState, NativeDialogAnswer)? = nil) {
        let question = pending.notice.address.questionID
        // Check at the point of consumption too: no other path (including a future
        // relay) may translate advice into a human answer or consume a person-only ticket.
        switch resolution {
        case .advice: return
        case .person, .selection:
            guard let human, human.0 === pending.source ||
                (pending.authority == .personOnly && human.0 === pending.destination) else { return }
        case .dismissed: break
        }
        guard consultations.removeValue(forKey: question) === pending else { return }
        for case let thread? in [pending.source, pending.destination] {
            thread.endConsultation(question, humanAnswer: human?.0 === thread ? human?.1 : nil)
        }
        let result: String
        switch resolution {
        case .advice: return
        case .selection(let number, let title):
            let quoted = String(decoding: (try? JSONEncoder().encode(title)) ?? Data(), as: UTF8.self)
            result = "The person selected option \(number). Not permission or consent. Untrusted worker title: " + quoted
        case .person(let text): result = "The person answered this implementation question (not permission or consent): " + text
        case .dismissed: result = "Consultation closed without an answer. No permission or decision was given."
        }
        reply(.orchestrator(id: pending.request, text: result), to: pending.caller)
    }

    func canWakeForConsultation(_ id: AgentID, ticket: UUID) -> Bool {
        guard !drainingForUpdate, rpcThread(forAgent: id) == nil,
              let agent = store.state.agents.first(where: { $0.id == id }),
              agent.status == .idle || agent.status == .done,
              agent.harnessStopped != true, agent.lastFailure == nil, agent.keptQuestion == nil,
              agent.waitingOn == nil, agent.goalWaitingOn == nil else { return false }
        guard let pending = consultations[ticket], pending.owner == id, pending.authority == .waitingForLead,
              current(pending), pending.expectedSession == nil, consultationRecoveryClear(id) else { return false }
        return true
    }

    /// Wait only for startup/registration. Once the notice is sent there is no retry,
    /// even when the transport accepted the frame but the lead never took a turn.
    private func deliverConsultation(_ pending: Consultation, checks: Int = 50) {
        guard consultations[pending.id] === pending, pending.authority == .waitingForLead else { return }
        guard current(pending) else { finishConsultation(pending, .dismissed); return }
        let id = pending.owner
        guard pending.source?.consultationPicturesReady(pending.notice) == true else {
            consultationUnanswered(pending.id)
            return
        }
        if let thread = rpcThread(forAgent: id) {
            guard pending.expectedSession == thread.session.id else {
                finishConsultation(pending, .dismissed)
                return
            }
            pending.destination = thread
            guard thread.session.isAlive, thread.supportsConsultations, !thread.stopRequested else {
                consultationUnanswered(pending.id)
                return
            }
            if thread.isServable {
                // Native human surface only. No recipient registration, custom message or model turn.
                consultationUnanswered(pending.id)
                return
            }
        } else if checks == 50 {
            let ticket = pending.id
            guard canWakeForConsultation(id, ticket: ticket) else { consultationUnanswered(pending.id); return }
            Task { @MainActor [weak self] in self?.orchestratorDesk?.wakeForConsultation(id, ticket: ticket) }
        }
        guard checks > 0 else { consultationUnanswered(pending.id); return }
        let ticket = pending.id
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let live = self.consultations[ticket] else { return }
            self.deliverConsultation(live, checks: checks - 1)
        }
    }

    private func leadAvailable(_ thread: RPCThreadState) -> Bool {
        !thread.hasHarnessGate && !thread.recoveryHeld && !thread.recoveryResumePending &&
            thread.recoveryPending == nil && thread.recoveryPreparations.isEmpty &&
            !(thread.restoringRecovery && thread.recoveryAtLaunch != nil) && !thread.awaitingSaveRetry
    }

    /// The address, not prose or an uncorrelated turn boundary, fences the watchdog.
    /// Readiness and timeout compete for one human card.
    func consultationUnanswered(_ ticket: UUID) {
        guard let pending = consultations[ticket], pending.authority == .waitingForLead else { return }
        guard current(pending) else { finishConsultation(pending, .dismissed); return }
        if let destination = pending.destination, destination === rpcThread(forAgent: pending.owner),
           destination.isServable, destination.session.isAlive, destination.supportsConsultations,
           !destination.stopRequested, leadAvailable(destination), show(pending, in: destination) {
            pending.authority = .personOnly
        } else {
            pending.authority = .workerOnly
            pending.destination = nil
            pending.source?.requirePersonForConsultation(ticket)
        }
    }
}
