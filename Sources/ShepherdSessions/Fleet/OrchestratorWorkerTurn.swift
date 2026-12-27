import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension OrchestratorDesk {
    func followUp(_ parent: AgentID, work: Int, remote: OrchestratorRemote, text: String, callID: String?) async throws -> String {
        guard let callID, let thread = remote.agentID, let revision = remote.revision,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= FleetDispatchProtocol.maxTaskBytes else {
            throw OrchestratorRefusal("A remote follow-up needs a tool call ID, a settled worker and a nonempty message up to 64 KiB.")
        }
        let turn = FleetWorkerTurn(operation: UUID(), previous: remote.turn, revision: revision,
                                   parent: parent, work: work, thread: thread, text: text)
        try await server.queue.runThrowing { [server] in
            guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
            _ = try engine.followUpRecord(turn, remote: remote)
        }
        try await change(parent) { lead, now in
            try lead.claimFollowUp(work, after: remote, callID: callID, operation: turn.operation, at: now)
        }
        // A crash between these commits leaves the W checking an unmatched turn, never
        // eligible to start or resend. No prompt text is stored for replay.
        try await server.queue.runThrowing { [server] in
            guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
            try engine.submitFollowUp(turn, remote: remote)
        }
        return "Submitted follow-up to W\(work). Delivery is being checked; do not resend."
    }
}

extension FleetDispatch {
    func followUpRecord(_ turn: FleetWorkerTurn, remote: OrchestratorRemote) throws -> FleetDispatchRecord {
        try checkOrchestrator(turn.parent)
        guard let record = outbound[remote.dispatchID], record.kind == .agentDispatch,
              record.parentHostID == hostID, record.parentAgentID == turn.parent,
              record.orchestratorWork == turn.work, record.remoteAgentID == turn.thread,
              record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
              record.targetHostID == remote.hostID, remote.hostID != hostID,
              turn.thread == remote.agentID, turn.previous == remote.turn, turn.revision == remote.revision,
              record.workerTurn == turn.previous, record.workerRevision == turn.revision, record.workerReceiptHash != nil,
              [.done, .delivering].contains(record.state), record.resultText != nil,
              record.cancelPending != true, record.checkingDelivery != true, record.closeReport == nil,
              record.movedOn == nil, speaks(remote.hostID, for: record),
              host.state().spaces.contains(where: { $0.id == record.spaceID && !$0.hidden && !$0.holdsThreads && $0.repoKey == remote.repoKey })
        else { throw OrchestratorRefusal("No matching settled Fleet worker for W\(turn.work).") }
        guard supportsTurns(remote.hostID) else {
            throw OrchestratorRefusal("The worker Mac must be connected and support coordinated follow-ups.")
        }
        return record
    }

    private func supportsTurns(_ peer: UUID) -> Bool {
        isConnected(peer) && supportsWorkerReceipts(peer) && capabilities(of: peer)?.contains(RemoteProtocol.fleetWorkerTurnCapability) == true
    }

    func submitFollowUp(_ turn: FleetWorkerTurn, remote: OrchestratorRemote) throws {
        var record = try followUpRecord(turn, remote: remote)
        let id = record.id
        guard let item = host.state().agents.first(where: { $0.id == turn.parent })?.orchestrator?[turn.work],
              item.followsRemote, let claim = item.placement?.remote, claim.dispatchID == id,
              claim.turn == turn.operation, claim.stopRequested != true else { throw Self.workerOwnershipRefusal }
        record.beginWorkerTurn(turn.operation, at: now)
        outbound[id] = record
        guard commitLedger() else { throw Self.workerWriteRefusal }
        scheduleEvaluation()
        guard askThread(on: remote.hostID, id, .workerTurn(turn), then: { [weak self] answer in
            self?.queue.async {
                guard let self, !self.stopped, let current = self.outbound[id],
                      current.workerTurn == turn.operation, current.state == .running else { return }
                switch answer {
                case .success(let receipt):
                    guard receipt.id == id else { return }
                    _ = self.changed(receipt, from: remote.hostID)
                case .failure(RemoteHostClientError.rejected(let code, let reason)) where !Self.transportCodes.contains(code):
                    guard current.checkingDelivery == true, current.workerRevision == turn.revision else { return }
                    self.outbound[id]?.state = .failed
                    self.outbound[id]?.checkingDelivery = nil
                    self.outbound[id]?.failure = code
                    self.outbound[id]?.failureDetail = String(reason.prefix(300))
                    self.save()
                case .failure: break // Lost answer: status probes only.
                }
            }
        }) else { throw OrchestratorRefusal("Worker disconnected. Check delivery; do not resend.") }
    }

    func receiveWorkerTurn(_ turn: FleetWorkerTurn, entry: Inbound,
                           reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        let record = entry.record, id = record.id
        guard !stopped, record.kind == .agentDispatch, record.targetHostID == hostID,
              record.parentAgentID == turn.parent, record.orchestratorWork == turn.work,
              record.remoteAgentID == turn.thread, !entry.cancelledBySender,
              supportsTurns(record.parentHostID), record.closeReport == nil, record.movedOn == nil,
              !closingThreads.contains(id), turn.text.utf8.count <= FleetDispatchProtocol.maxTaskBytes,
              !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        if record.workerTurn == turn.operation { return reply(.success(record)) }
        // The receiver can already have acknowledged delivery (and advanced its
        // revision). The predecessor operation, not the peer's clock, names the result.
        guard record.workerTurn == turn.previous, entry.workerOperations?.contains(turn.operation) != true,
              let revision = record.workerRevision, turn.revision > 0, turn.revision <= revision,
              [.done, .delivering].contains(record.state), record.resultText != nil,
              let agent = host.state().agents.first(where: { $0.id == turn.thread }),
              let origin = agent.dispatchedFrom, origin.dispatchID == id, origin.hostID == record.parentHostID,
              origin.agentID == turn.parent, agent.movedTo == nil, [.idle, .done].contains(agent.status),
              let facts = host.threadFacts(turn.thread), facts.served, facts.stopProblem == nil, !facts.waitingOnHelpers else {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        var next = entry
        if next.workerOperations == nil { next.workerOperations = [] }
        next.workerOperations?.insert(turn.operation)
        next.record.beginWorkerTurn(turn.operation, at: now)
        next.startedWorking = false
        next.expectsResult = true
        next.finishingRun = nil
        next.acceptedAt = now
        next.unsent = true
        inbound[id] = next
        guard commitLedger() else {
            inbound[id] = entry
            return reply(.failure(Self.workerWriteRefusal))
        }
        let text = AgentMessageFraming.framed(from: record.parentTitle, turn.text)
        host.sendWorkerTurn(turn, text, { [weak self] in
            guard let self, !self.stopped, let current = self.inbound[id] else { return false }
            return current.record.workerTurn == turn.operation && current.record.state == .running &&
                !current.cancelledBySender && self.supportsTurns(record.parentHostID)
        }) { [weak self] accepted in
            guard let self, !self.stopped, let current = self.inbound[id],
                  current.record.workerTurn == turn.operation else { return reply(.failure(Self.workerOwnershipRefusal)) }
            if !accepted, current.record.state == .running, !current.startedWorking {
                self.holdWorkerTurn(id)
            }
            reply(.success(self.inbound[id]?.record ?? current.record))
        }
    }

    private func holdWorkerTurn(_ id: UUID) {
        inbound[id]?.record.state = .heldRestart
        inbound[id]?.record.updatedAt = now
        inbound[id]?.expectsResult = false
        inbound[id]?.unsent = true
        save()
        pushPending()
    }

    /// Neither a prompt acknowledgement nor a status change identifies a run. Bind the
    /// native user entry to this operation and hold if a different input intervenes.
    func workerConsumed(_ agent: AgentID, operation: UUID?) {
        guard let (id, entry) = activeWorkerTurn(agent) else { return }
        guard operation == entry.record.workerTurn else { return holdWorkerTurn(id) }
        inbound[id]?.startedWorking = true
        inbound[id]?.record.checkingDelivery = nil
        inbound[id]?.unsent = true
        save()
        pushPending()
    }

    private func activeWorkerTurn(_ agent: AgentID) -> (UUID, Inbound)? {
        inbound.first { _, entry in
            entry.record.remoteAgentID == agent && entry.record.workerTurn != nil &&
                entry.record.state == .running && entry.expectsResult
        }
    }

    func workerSettled(_ agent: AgentID, assistant: NativeThreadMessage?) {
        guard let (id, entry) = activeWorkerTurn(agent), entry.startedWorking else { return }
        let text = assistant?.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n") ?? ""
        finishRun(id, entry, facts: host.threadFacts(agent), turnText: text)
    }
}

private extension FleetDispatchRecord {
    mutating func beginWorkerTurn(_ operation: UUID, at now: Double) {
        workerTurn = operation
        workerReceiptHash = nil
        workerStarted = false
        state = .running
        checkingDelivery = true
        activity = nil
        resultText = nil
        resultBranchFacts = nil
        updatedAt = now
    }
}
