import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FleetDispatch {
    /// Never turn a W into an ordinary fleet_close. A saved, delivered result is
    /// the retry intent; reread both owners of state on every tick and reconnect.
    /// Automatic retirement stays off unless `automaticWorkerRetirement` is explicitly enabled.
    func retireWorkers(of owner: AgentID? = nil) {
        guard !stopped, automaticWorkerRetirement else { return }
        let state = host.state()
        for record in outbound.values where record.workerResultRevision != nil && record.closeReport == nil {
            guard record.parentHostID == hostID, let key = FleetWorkerClose(record),
                  owner == nil || owner == key.owner, key.target != hostID,
                  let parent = state.agents.first(where: { $0.id == key.owner }),
                  parent.movedTo == nil, parent.dispatchedFrom == nil, liveMove(of: key.owner) == nil,
                  parent.waitingOn == nil, parent.keptQuestion == nil,
                  parent.harnessStopped != true, parent.lastFailure == nil,
                  parent.status == .idle || parent.status == .done,
                  parent.orchestrator?.canRetire(record) == true,
                  speaks(key.target, for: record), retirementRetry[key.dispatch]?.ready(at: now) != false,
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
        guard let ours = outbound[key.dispatch], speaks(key.target, for: ours),
              ours.workerReceiptHash != nil, FleetWorkerClose(ours) == key,
              FleetWorkerClose(ack) == key, workerReceipt(ack, ours) == .accept,
              ours.title == ack.title, ours.titleRevision == ack.titleRevision,
              ack.activity == nil, ack.clone == nil,
              ours.resultBranchFacts == ack.resultBranchFacts, ours.resultText == ack.resultText,
              let report = ack.closeReport, !report.isEmpty else { return false }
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
        guard !stopped, automaticWorkerRetirement,
              let current = outbound[key.dispatch], current == requestingRetirement[key.dispatch],
              current.parentHostID == hostID, current.closeReport == nil,
              FleetWorkerClose(current) == key, speaks(key.target, for: current),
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
        inbound[id]?.retiringWorker = nil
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
              agent.harnessStopped != true, agent.keptQuestion == nil, agent.lastFailure == nil,
              agent.goalState == nil, agent.goalWaitingOn == nil,
              agent.orchestrator == nil, agent.designID == nil, agent.coordinatorFor == nil,
              agent.projectWorkerFor == nil, agent.executionFor == nil, agent.automationOrigin == nil,
              let facts = host.threadFacts(key.agent), facts.worktree == path,
              facts.status == agent.status, facts.stopProblem == nil, facts.failure == nil, !facts.waitingOnHelpers,
              !outbound.values.contains(where: { $0.parentAgentID == agent.id && ($0.state.isLive || $0.cancelPending == true) })
        else { return false }
        let queued = host.queuedMessages(agent.id)
        guard queued.count == 0, !queued.waits, !queued.starting, host.workerRetirementSafe(agent.id) else { return false }
        let state = host.state()
        guard let repo = entry.workerRepo, state.spaces.contains(where: { $0.id == agent.spaceID && $0.path == repo }),
              let tab = state.tabs.first(where: { $0.id == agent.tabID }),
              tab.layout.leaves.allSatisfy({ $0.id == agent.paneID }),
              !state.tabs.contains(where: { $0.inspectorFor == agent.id }),
              !state.agents.contains(where: { $0.sideChatOf == agent.id }),
              !state.automations.contains(where: { $0.agentID == agent.id }),
              !state.designs.contains(where: { $0.agentID == agent.id }) else { return false }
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

    /// Roll back an uncommitted fence if workspace removal failed before commit.
    func clearRetirementFence(_ id: UUID) {
        guard inbound[id]?.retiringWorker != nil, inbound[id]?.record.closeReport == nil else { return }
        inbound[id]?.retiringWorker = nil
        save()
    }

    /// No fetch and no sender-provided path. Never accept a primary checkout, unregistered worktree,
    /// switched branch, in-progress Git op, hidden untracked files, dirty submodules or unpushed HEAD.
    static func checkWorkerCheckout(_ path: String, repo: String, repoKey: String? = nil, branch: String) throws {
        let root = ShepherdPaths.supportDirectory().appendingPathComponent("worktrees").resolvingSymlinksInPath()
        let folder = URL(fileURLWithPath: path)
        let values = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard !branch.isEmpty, folder.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              values.isSymbolicLink == false, values.isDirectory == true,
              try GitWorktree.containsCheckout(repo: repo, checkout: path) else {
            throw unsafeRetirement
        }
        if let repoKey, FleetRepoKeys.key(folder: repo) != repoKey {
            throw unsafeRetirement
        }
        try GitWorktree.verifyIdentity(worktree: path, repo: repo, branch: branch)
        guard let gitDir = FleetDispatchGit.run(["rev-parse", "--path-format=absolute", "--git-dir"], in: path),
              gitDir.status == 0, !gitDir.output.isEmpty else {
            throw unsafeRetirement
        }
        let inProgress = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply"]
        guard !inProgress.contains(where: { FileManager.default.fileExists(atPath: gitDir.output + "/" + $0) }) else {
            throw unsafeRetirement
        }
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
                  !self.isMovingThread(key.owner), engine.liveMove(of: key.owner) == nil,
                  self.rpcThread(forAgent: key.owner)?.running != true,
                  let i = state.agents.firstIndex(where: { $0.id == key.owner }),
                  state.agents[i].movedTo == nil, state.agents[i].dispatchedFrom == nil,
                  state.agents[i].waitingOn == nil, state.agents[i].keptQuestion == nil,
                  state.agents[i].harnessStopped != true, state.agents[i].lastFailure == nil,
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
