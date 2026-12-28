import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

struct OrchestratorFollowUpKey: Hashable, Sendable {
    let parent: AgentID
    let work: Int
}

extension OrchestratorDesk {
    func followUp(_ parent: AgentID, work: Int, remote: OrchestratorRemote, text: String, callID: String?) async throws -> String {
        guard let callID, !callID.isEmpty,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= FleetDispatchProtocol.maxTaskBytes else {
            throw OrchestratorRefusal("A remote follow-up needs a tool call ID, a settled worker and a nonempty message up to 64 KiB.")
        }
        try beginFollowUp(parent: parent, work: work)
        defer { endFollowUp(parent: parent, work: work) }
        var prior = remote
        // A crash between the desk claim and the ledger submit leaves an unmatched
        // turn. The operation never reached the ledger, so a retried send rescues
        // the desk to the ledger's settled receipt and chains from what ran.
        if prior.result == nil, prior.turn != nil {
            let stuck = prior
            let settled = await server.queue.run { [server] in server.fleet?.dispatch.record(stuck.dispatchID) }
            if let settled, settled.id == stuck.dispatchID, settled.workerTurn != stuck.turn,
               settled.parentAgentID == parent, settled.orchestratorWork == work,
               settled.targetHostID == stuck.hostID, settled.repoKey == stuck.repoKey,
               settled.commitSHA == stuck.commit, settled.remoteAgentID == stuck.agentID,
               settled.cancelPending != true, settled.workerReceiptHash != nil,
               [.done, .delivering].contains(settled.state), settled.resultText != nil {
                let rescued = try await change(parent) { lead, now in
                    lead.rescueUnsubmittedFollowUp(work, stuck: stuck, settledTurn: settled.workerTurn,
                                                   settledRevision: settled.workerRevision, settledResult: settled.resultText,
                                                   settledAgent: settled.remoteAgentID, settledBranch: settled.branch, at: now)
                }
                guard let rescued else {
                    throw OrchestratorRefusal("W\(work) has no settled result for this follow-up or the call was already submitted.")
                }
                prior = rescued
            }
        }
        guard let thread = prior.agentID, let revision = prior.revision else {
            throw OrchestratorRefusal("A remote follow-up needs a tool call ID, a settled worker and a nonempty message up to 64 KiB.")
        }
        let settledPrior = prior
        let turn = FleetWorkerTurn(operation: UUID(), previous: settledPrior.turn, revision: revision,
                                   parent: parent, work: work, thread: thread, text: text)
        try await server.queue.runThrowing { [server] in
            guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
            _ = try engine.followUpRecord(turn, remote: settledPrior)
        }
        try await change(parent) { lead, now in
            try lead.claimFollowUp(work, after: settledPrior, callID: callID, operation: turn.operation, at: now)
        }
        do {
            try await server.queue.runThrowing { [server] in
                guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
                try engine.submitFollowUp(turn, remote: settledPrior)
            }
        } catch {
            // Roll back only when the ledger provably never advanced. Once the turn
            // is committed, delivery probes own it and the desk must stay claimed so
            // their fence (or the receiver's receipt) settles this operation. When
            // Fleet itself is gone, its answer is unknown: fail closed and keep the
            // claim rather than orphaning a turn that may have committed.
            let advanced: Bool? = await server.queue.run { [server] in
                guard let engine = server.fleet?.dispatch else { return nil }
                return engine.record(settledPrior.dispatchID)?.workerTurn == turn.operation
            }
            if advanced == false {
                try? await change(parent) { lead, now in
                    lead.abandonFollowUp(work, operation: turn.operation, restoring: settledPrior, at: now)
                }
            }
            throw error
        }
        return "Submitted follow-up to W\(work). Delivery is being checked; do not resend."
    }
}

extension FleetDispatch {
    func followUpRecord(_ turn: FleetWorkerTurn, remote: OrchestratorRemote) throws -> FleetDispatchRecord {
        try checkOrchestrator(turn.parent)
        guard let record = record(remote.dispatchID), record == outbound[remote.dispatchID], record.kind == .agentDispatch,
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
        let settled = try followUpRecord(turn, remote: remote)
        let id = settled.id
        guard let item = host.state().agents.first(where: { $0.id == turn.parent })?.orchestrator?[turn.work],
              item.followsRemote, let claim = item.placement?.remote, claim.dispatchID == id,
              claim.turn == turn.operation, claim.stopRequested != true else { throw Self.workerOwnershipRefusal }
        var record = settled
        record.pendingWorkerPrevious = turn.previous
        record.beginWorkerTurn(turn.operation, at: now)
        outbound[id] = record
        guard commitLedger(.outbound(id)) else {
            outbound[id] = settled
            throw Self.writeRefusal
        }
        scheduleEvaluation()
        sending.insert(id)
        let sent = askThread(on: remote.hostID, id, .workerTurn(turn)) { [weak self] answer in
            self?.queue.async {
                guard let self else { return }
                self.sending.remove(id)
                guard !self.stopped, let current = self.outbound[id],
                      current.workerTurn == turn.operation, current.state == .running else { return }
                // A refusal can follow native acceptance. Only a durable receipt (or a
                // text-free fence at the receiver) settles an uncertain operation.
                if case .success(let receipt) = answer, receipt.id == id {
                    _ = self.changed(receipt, from: remote.hostID)
                }
            }
        }
        if !sent {
            sending.remove(id)
            throw OrchestratorRefusal("Worker disconnected. Check delivery; do not resend.")
        }
    }

    func receiveWorkerTurn(_ turn: FleetWorkerTurn, entry: Inbound,
                           reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        let record = entry.record, id = record.id
        guard !stopped, record.kind == .agentDispatch, record.targetHostID == hostID,
              record.parentAgentID == turn.parent, record.orchestratorWork == turn.work,
              record.remoteAgentID == turn.thread, supportsTurns(record.parentHostID),
              record.closeReport == nil, record.movedOn == nil, !closingThreads.contains(id),
              turn.text.utf8.count <= FleetDispatchProtocol.maxTaskBytes,
              turn.resolution == nil ? !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : turn.text.isEmpty else {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        if record.workerTurn == turn.operation {
            if turn.resolution == .stop {
                return control(id, .cancel, from: record.parentHostID, reply: reply)
            }
            return replyWorkerTurn(id, operation: turn.operation, reply: reply)
        }
        guard !entry.cancelledBySender else { return reply(.failure(Self.workerOwnershipRefusal)) }
        // The receiver can already have acknowledged delivery (and advanced its
        // revision). The predecessor operation, not the peer's clock, names the result.
        guard record.workerTurn == turn.previous, entry.workerOperations?.contains(turn.operation) != true,
              let revision = record.workerRevision, turn.revision > 0, turn.revision <= revision,
              [.done, .delivering].contains(record.state), record.resultText != nil else {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        if turn.resolution == nil {
            guard let agent = host.state().agents.first(where: { $0.id == turn.thread }),
                  let origin = agent.dispatchedFrom, origin.dispatchID == id, origin.hostID == record.parentHostID,
                  origin.agentID == turn.parent, agent.movedTo == nil, [.idle, .done].contains(agent.status),
                  let facts = host.threadFacts(turn.thread), facts.served, facts.stopProblem == nil, !facts.waitingOnHelpers else {
                return reply(.failure(Self.workerOwnershipRefusal))
            }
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
        if let resolution = turn.resolution {
            // Serialized with acceptance. Persist a tombstone before replying so even
            // a delayed original command cannot start after this negative receipt.
            next.record.checkingDelivery = nil
            next.expectsResult = false
            if resolution == .stop {
                next.cancelledBySender = true
                next.record.state = .cancelled
            } else {
                next.record.state = .failed
                next.record.failure = FleetDispatchCode.refused
                next.record.failureDetail = "The worker did not receive this follow-up."
            }
        }
        inbound[id] = next
        guard commitLedger(.inbound(id)) else {
            inbound[id] = entry
            workerReceipts[id] = entry.record
            return reply(.failure(Self.writeRefusal))
        }
        if turn.resolution != nil {
            return replyWorkerTurn(id, operation: turn.operation, reply: reply)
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
            self.replyWorkerTurn(id, operation: turn.operation, reply: reply)
        }
    }

    private func replyWorkerTurn(_ id: UUID, operation: UUID,
                                 reply: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard let receipt = savedInbound[id]?.record, receipt.workerTurn == operation else {
            return reply(.failure(Self.writeRefusal))
        }
        reply(.success(receipt))
    }

    func workerTurnStopped(_ agent: AgentID) {
        guard let (id, _) = activeWorkerTurn(agent) else { return }
        inbound[id]?.record.state = .cancelled
        inbound[id]?.record.checkingDelivery = nil
        inbound[id]?.record.updatedAt = now
        inbound[id]?.expectsResult = false
        inbound[id]?.unsent = true
        save()
        pushPending()
    }

    func workerRetired(_ agent: AgentID, operation: UUID) {
        guard let (id, entry) = activeWorkerTurn(agent), !entry.startedWorking,
              entry.record.workerTurn == operation else { return }
        holdWorkerTurn(id)
    }

    private func holdWorkerTurn(_ id: UUID) {
        inbound[id]?.record.state = .heldRestart
        inbound[id]?.record.checkingDelivery = nil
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
        let facts = host.threadFacts(agent)
        // A turn that ends waiting on helpers has no final answer yet. Its helpers
        // resume it; reporting now would send a partial result as the follow-up.
        guard facts?.waitingOnHelpers != true else { return }
        // An unexpected stop leaves no trustworthy answer. Hold for a person to
        // verify rather than reporting whatever text happens to be last.
        guard facts?.stopProblem == nil else { return holdWorkerTurn(id) }
        guard facts?.served == true else { return holdWorkerTurn(id) }
        let text = assistant?.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n") ?? ""
        // A failed turn carries its reason in facts, not in text. Route it to the
        // failed outcome before the empty-text hold so it reports instead of parking.
        if facts?.failure != nil {
            finishRun(id, entry, facts: facts, turnText: text)
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return holdWorkerTurn(id) }
        finishRun(id, entry, facts: facts, turnText: text)
    }
}

extension FleetDispatchRecord {
    func resolveWorkerTurn(_ resolution: FleetWorkerTurn.Resolution) -> FleetDispatchControl? {
        guard let operation = workerTurn, workerReceiptHash == nil, let revision = workerRevision,
              let parent = parentAgentID, let work = orchestratorWork, let thread = remoteAgentID else { return nil }
        var fence = FleetWorkerTurn(operation: operation, previous: pendingWorkerPrevious, revision: revision,
                                    parent: parent, work: work, thread: thread, text: "")
        fence.resolution = resolution
        return .workerTurn(fence)
    }
}

private extension FleetDispatchRecord {
    mutating func beginWorkerTurn(_ operation: UUID, at now: Double) {
        workerTurn = operation
        workerReceiptHash = nil
        workerResultRevision = nil
        workerStarted = false
        state = .running
        checkingDelivery = true
        activity = nil
        resultText = nil
        resultBranchFacts = nil
        updatedAt = now
    }
}
