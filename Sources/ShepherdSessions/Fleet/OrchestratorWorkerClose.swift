import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FleetDispatch {
    /// Never turn a W into an ordinary fleet_close. A saved, delivered result is
    /// the retry intent; reread both owners of state on every tick and reconnect.
    func retireWorkers(of owner: AgentID? = nil) {
        guard !stopped else { return }
        let state = host.state()
        for record in outbound.values where record.workerResultRevision != nil && record.closeReport == nil {
            guard record.parentHostID == hostID, let key = FleetWorkerClose(record),
                  owner == nil || owner == key.owner, key.target != hostID,
                  let parent = state.agents.first(where: { $0.id == key.owner }),
                  parent.movedTo == nil, parent.status == .idle || parent.status == .done,
                  parent.orchestrator?.canRetire(record) == true,
                  owedCancels[key.dispatch] == nil, retirementRetry[key.dispatch]?.ready(at: now) != false,
                  isConnected(key.target), let link = client(key.target),
                  record.workerReceiptHash != nil, supportsWorkerReceipts(key.target),
                  capabilities(of: key.target)?.contains(RemoteProtocol.fleetWorkerCloseCapability) == true,
                  requestingRetirement[key.dispatch] == nil else { continue }
            requestingRetirement[key.dispatch] = record
            Task { [weak self] in
                let ack = try? await link.fleetDispatchControl(key.dispatch, .closeWorker(key))
                self?.queue.async {
                    guard let self else { return }
                    guard self.requestingRetirement.removeValue(forKey: key.dispatch) == record else { return }
                    if let ack, self.acceptRetirement(ack, for: key) {
                        self.retirementRetry[key.dispatch] = nil
                    } else {
                        self.retirementRetry[key.dispatch, default: WorkerBackoff()].failed(at: self.now)
                    }
                }
            }
        }
    }

    func acceptRetirement(_ ack: FleetDispatchRecord, for key: FleetWorkerClose) -> Bool {
        guard let ours = outbound[key.dispatch], FleetWorkerClose(ours) == key,
              FleetWorkerClose(ack) == key, workerReceipt(ack, ours) == .accept,
              ours.resultBranchFacts == ack.resultBranchFacts, ours.resultText == ack.resultText, let report = ack.closeReport, !report.isEmpty else { return false }
        if let prior = ours.closeReport { return prior == report && ours.workerRevision == ack.workerRevision }
        guard (ack.workerRevision ?? 0) > (ours.workerRevision ?? 0), let hash = Self.receiptHash(ack) else { return false }
        outbound[key.dispatch]?.workerReceiptHash = hash
        outbound[key.dispatch]?.workerRevision = ack.workerRevision
        outbound[key.dispatch]?.closeReport = report
        outbound[key.dispatch]?.updatedAt = now
        guard commitLedger() else {
            outbound[key.dispatch] = ours
            return false
        }
        return true
    }

    /// Called again inside the owner's state transaction, not just when the
    /// request is sent. Never accept an unsolicited or superseded preflight.
    func pendingRetirement(_ key: FleetWorkerClose) -> FleetDispatchRecord? {
        guard !stopped, let current = outbound[key.dispatch], current == requestingRetirement[key.dispatch],
              current.parentHostID == hostID, current.closeReport == nil,
              FleetWorkerClose(current) == key, owedCancels[key.dispatch] == nil,
              current.workerReceiptHash != nil, supportsWorkerReceipts(key.target),
              capabilities(of: key.target)?.contains(RemoteProtocol.fleetWorkerCloseCapability) == true,
              isConnected(key.target) else { return nil }
        return current
    }

    static let unsafeRetirement = FleetDispatchRefusal(code: "not_settled",
        message: "Worker, result or checkout changed, is busy, or has work to keep.")

    /// Local Stop and later activity withdraw permission even if the thread
    /// is idle again by the time Git returns or the sender reconnects.
    func retainWorker(_ agent: AgentID, explicitStop: Bool) {
        guard let (id, _) = inbound.first(where: {
            $0.value.record.orchestratorWork != nil && $0.value.record.remoteAgentID == agent &&
                $0.value.record.closeReport == nil && $0.value.workerRetained != true &&
                (explicitStop || !$0.value.expectsResult)
        }) else { return }
        inbound[id]?.workerRetained = true
        save()
    }

    /// Receiver: check again at the server's deletion fence after Git returned.
    func mayRetire(_ entry: Inbound, agent: Agent) -> Bool {
        let record = entry.record
        guard !stopped, entry.workerRetained != true, !entry.unsent, !entry.cancelledBySender, !entry.expectsResult,
              entry.finishingRun == nil, record.closeReport == nil, record.targetHostID == hostID,
              let key = FleetWorkerClose(record), let path = entry.worktree,
              let completion = entry.workerCompletedAt, completion == agent.completedAt,
              agent.id == key.agent, liveMove(of: agent.id) == nil, agent.movedTo == nil, agent.dispatchedFrom?.dispatchID == key.dispatch,
              agent.dispatchedFrom?.hostID == record.parentHostID, agent.dispatchedFrom?.agentID == key.owner,
              agent.worktreePath == path, agent.worktreeBranch == key.branch, agent.worktreeOriginalBranch == nil,
              agent.status == .done || agent.status == .idle, agent.waitingOn == nil,
              agent.harnessStopped != true, agent.keptQuestion == nil,
              let facts = host.threadFacts(key.agent), facts.worktree == path,
              facts.status == agent.status, facts.stopProblem == nil, facts.failure == nil, !facts.waitingOnHelpers,
              !outbound.values.contains(where: { $0.parentAgentID == agent.id && ($0.state.isLive || $0.cancelPending == true) })
        else { return false }
        let state = host.state()
        guard let repo = entry.workerRepo, state.spaces.contains(where: { $0.id == agent.spaceID && $0.path == repo }) else { return false }
        return !state.agents.contains { $0.id != agent.id && $0.worktreePath == path }
    }

    /// A persisted intent alone never authorizes a fresh deletion. It can only
    /// recover the receipt if the host already committed removal before a crash.
    func fenceRetirement(_ id: UUID, agent: Agent) throws {
        guard let entry = retiring[id], inbound[id] == entry, mayRetire(entry, agent: agent),
              let key = FleetWorkerClose(entry.record) else { throw Self.unsafeRetirement }
        inbound[id]?.retiringWorker = key
        guard commitLedger() else {
            inbound[id] = entry
            throw Self.workerWriteRefusal
        }
    }

    /// No fetch and no sender-provided path. Never accept a primary checkout,
    /// switched branch, hidden untracked files, dirty submodules or unpushed HEAD.
    static func checkWorkerCheckout(_ path: String, repo: String, branch: String) throws {
        let root = ShepherdPaths.supportDirectory().appendingPathComponent("worktrees").resolvingSymlinksInPath()
        let folder = URL(fileURLWithPath: path)
        guard !branch.isEmpty, folder.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw unsafeRetirement
        }
        try GitWorktree.verifyIdentity(worktree: path, repo: repo, branch: branch)
        guard let status = FleetDispatchGit.run(["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], in: path),
              status.status == 0, status.output.isEmpty,
              try GitWorktree.closeBlocker(worktree: path, pushedHead: "") == nil else {
            throw unsafeRetirement
        }
    }
}

extension SessionServer {
    /// Called only for a live thread's matched operation, never for a socket
    /// enqueue, peer receipt, or an item merely sitting in the recovered queue.
    func workerReportConsumed(owner: AgentID, operation: UUID) {
        guard store.state.agents.first(where: { $0.id == owner })?.orchestrator?.work.contains(where: {
            $0.placement?.remote?.report?.operation == operation
        }) == true else { return }
        scheduleStateMutation({ state in
            guard let index = state.agents.firstIndex(where: { $0.id == owner }) else { return }
            state.agents[index].orchestrator?.consumedReport(owner: owner, operation: operation)
        }, completion: { result in
            if case .failure = result { ShepherdLog.warning("Could not save worker report consumption; keeping worker") }
        })
    }

    /// The receiver calls back after Git preflight. State persistence repeats
    /// these guards at publication, serializing with Stop, Finish and new edges.
    func authorizeWorkerRetirement(_ key: FleetWorkerClose) async throws -> FleetDispatchRecord {
        try await commitStateOffQueue { state in
            guard let engine = self.fleet?.dispatch, let record = engine.pendingRetirement(key),
                  let i = state.agents.firstIndex(where: { $0.id == key.owner }),
                  state.agents[i].movedTo == nil, state.agents[i].waitingOn == nil,
                  state.agents[i].status == .done || state.agents[i].status == .idle,
                  var lead = state.agents[i].orchestrator, lead.canRetire(record),
                  let j = lead.work.firstIndex(where: { $0.id == key.work }),
                  var remote = lead.work[j].placement?.remote else { throw FleetDispatch.unsafeRetirement }
            remote.retirementRevision = record.workerRevision
            lead.work[j].placement = .fleet(remote)
            state.agents[i].orchestrator = lead
            return record
        }
    }
}
