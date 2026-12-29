import Foundation
import ShepherdCore
import ShepherdProtocol

extension FleetDispatch {
    /// Private to the receiving ledger. Never put a process marker on the wire.
    struct WorkerLaunch: Codable, Hashable, Sendable {
        let agent: AgentID
        var marker: UUID?
        var earliestBirth: UInt64?
    }

    enum WorkerStop: String, Codable { case cancel, interrupted, launchFailed }

    static let workerStopPending = FleetDispatchRefusal(code: "timeout", message: "Worker stop is not yet confirmed.")

    func reserveWorker(_ id: UUID, space: Space) -> AgentID? {
        guard inbound[id]?.workerLaunch == nil, inbound[id]?.workerStop == nil else { return nil }
        // The last barrier before createThread, after the asynchronous Git work: still
        // preparing, nothing cancelled, the checkout unchanged, and that on disk.
        guard readyToLaunch(id, space: space) else { return nil }
        let agent = AgentID()
        inbound[id]?.workerLaunch = WorkerLaunch(agent: agent)
        guard commitLedger(.inbound(id)) else {
            inbound[id]?.workerLaunch = nil
            failInbound(id, FleetDispatchCode.hostNotReady, "Cannot commit worker launch")
            return nil
        }
        launchingWorkers.insert(agent)
        return agent
    }

    /// Called in the actual spawn queue turn, not at the earlier async create boundary.
    /// A marker is a single-use permit: even a second request for this agent cannot reuse it.
    func authorizeWorkerSpawn(_ agent: Agent, origin: DispatchedFrom, marker: UUID) throws {
        let id = origin.dispatchID
        guard !stopped, launchingWorkers.contains(agent.id),
              let entry = inbound[id], entry.workerLaunch?.agent == agent.id,
              entry.workerLaunch?.marker == nil, entry.workerStop == nil,
              entry.record.state == .preparing, !entry.cancelledBySender,
              ownsWorker(entry, agent) else { throw Self.workerOwnershipRefusal }
        inbound[id]?.workerLaunch?.marker = marker
        inbound[id]?.workerLaunch?.earliestBirth = UInt64(Date().timeIntervalSince1970)
        guard commitLedger(.inbound(id)) else {
            // RPCSession has not been constructed. Do not authorize a second attempt.
            inbound[id]?.workerStop = .launchFailed
            scheduleEvaluation()
            throw Self.writeRefusal
        }
    }

    private func ownsWorker(_ entry: Inbound, _ agent: Agent) -> Bool {
        let record = entry.record
        guard let from = agent.dispatchedFrom, agent.movedTo == nil, record.targetHostID == hostID,
              record.parentAgentID != nil, from.agentID == record.parentAgentID,
              from.hostID == record.parentHostID, from.dispatchID == record.id,
              from.orchestratorWork == record.orchestratorWork, record.orchestratorWork != nil,
              agent.id == entry.workerLaunch?.agent else { return false }
        return record.remoteAgentID == nil || record.remoteAgentID == agent.id
    }

    /// Never use a callback's ID as authority to signal a session.
    func workerCreated(_ id: UUID, reserved: AgentID, outcome: Result<FleetStartedThread, FleetStartFailure>) -> Bool {
        guard launchingWorkers.remove(reserved) != nil, let entry = inbound[id],
              entry.workerLaunch?.agent == reserved else { return false }
        if entry.workerStop != nil {
            drainWorkerStop(id)
            return false
        }
        guard case .success(let created) = outcome, created.agentID == reserved, created.refused == nil, entry.record.state == .preparing,
              entry.workerLaunch?.marker != nil,
              host.state().agents.contains(where: { ownsWorker(entry, $0) }) else {
            if case .failure(let error) = outcome {
                inbound[id]?.record.failureDetail = String(error.message.prefix(300))
            }
            requestWorkerStop(id, reason: .launchFailed)
            return false
        }
        return true
    }

    typealias WorkerReply = (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void

    func requestWorkerStop(_ id: UUID, reason: WorkerStop, reply: @escaping WorkerReply = { _ in }) {
        guard let entry = inbound[id], entry.record.orchestratorWork != nil else {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        if entry.workerStop == nil || reason == .cancel { inbound[id]?.workerStop = reason }
        inbound[id]?.finishingRun = nil
        inbound[id]?.expectsResult = false
        inbound[id]?.unsent = false
        dropSnapshot(id)
        // Even a failed intent write must fence this process. A cold restart drains
        // reservations independently of whether the intent made it to disk.
        save()
        scheduleEvaluation()
        drainWorkerStop(id, reply: reply)
    }

    func drainWorkerStops() {
        for (id, entry) in inbound where entry.workerStop != nil { drainWorkerStop(id) }
    }

    func drainWorkerStop(_ id: UUID, reply: @escaping WorkerReply = { _ in }) {
        guard let entry = inbound[id], entry.workerStop != nil, entry.record.orchestratorWork != nil,
              entry.record.parentAgentID != nil, entry.record.targetHostID == hostID,
              !stoppingWorkers.contains(id) else {
            return reply(.failure(Self.workerStopPending))
        }
        guard let launch = entry.workerLaunch else {
            // Nothing has crossed the launch barrier. Never infer ownership from a bare ID.
            guard entry.record.remoteAgentID == nil else { return reply(.failure(Self.workerStopPending)) }
            return finishWorkerStop(id, reply: reply)
        }
        guard canStop(entry, launch) else { return reply(.failure(Self.workerStopPending)) }
        // A create still on main may own a live process already. Signal it now,
        // but don't settle until its callback and the process sweep have both returned.
        let creating = launchingWorkers.contains(launch.agent)
        if creating { reply(.failure(Self.workerStopPending)) }
        guard launch.marker != nil else {
            if !creating { finishWorkerStop(id, reply: reply) }
            return
        }
        let completion: WorkerReply = creating ? { _ in } : reply
        stoppingWorkers.insert(id)
        let task = host.stopWorker(launch)
        Task { [weak self] in
            let quiet = await task.value
            self?.queue.async {
                guard let self else { return completion(.failure(Self.workerStopPending)) }
                self.stoppingWorkers.remove(id)
                guard quiet, !self.launchingWorkers.contains(launch.agent),
                      let current = self.inbound[id], current.workerLaunch == launch,
                      self.canStop(current, launch) else { return completion(.failure(Self.workerStopPending)) }
                self.finishWorkerStop(id, reply: completion)
            }
        }
    }

    private func canStop(_ entry: Inbound, _ launch: WorkerLaunch) -> Bool {
        guard entry.record.targetHostID == hostID, entry.record.movedOn == nil,
              entry.record.remoteAgentID == nil || entry.record.remoteAgentID == launch.agent else { return false }
        // Deletion or a crash can leave no Agent. Only the private marker is then usable.
        return host.state().agents.filter { $0.id == launch.agent }.allSatisfy { ownsWorker(entry, $0) }
    }

    private func finishWorkerStop(_ id: UUID, reply: WorkerReply) {
        guard let pending = inbound[id], let reason = pending.workerStop else {
            return reply(.failure(Self.workerStopPending))
        }
        var entry = pending
        entry.workerStop = nil
        entry.record.updatedAt = now
        entry.record.activity = nil
        entry.record.clone = nil
        entry.expectsResult = false
        entry.cancelledBySender = reason == .cancel
        entry.unsent = reason != .cancel
        entry.record.state = reason == .cancel ? .cancelled : .failed
        if reason != .cancel {
            entry.record.failure = reason == .interrupted ? FleetDispatchCode.restarted : FleetDispatchCode.hostNotReady
            entry.record.failureDetail = entry.record.failureDetail ?? (reason == .interrupted ? "restarted" : "Worker launch could not be confirmed.")
        }
        inbound[id] = entry
        guard commitLedger(.inbound(id)), let saved = savedInbound[id] else {
            inbound[id] = pending
            workerReceipts[id] = pending.record
            scheduleEvaluation()
            return reply(.failure(Self.workerStopPending))
        }
        reply(.success(saved.record))
        pushPending()
    }
}
