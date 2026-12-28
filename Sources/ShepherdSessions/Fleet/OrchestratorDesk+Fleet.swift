import Foundation
import ShepherdCore
import ShepherdProtocol

extension OrchestratorDesk {
    /// False means local and is possible only before claiming a dispatch.
    func startOnFleet(_ item: OrchestratorWork, parent: Agent, lead: OrchestratorLead, space: Space?,
                      model: String?, defaults: ThreadHosting.Defaults) async throws -> Bool {
        if item.after.contains(where: { lead[$0]?.placement?.remote != nil && lead[$0]?.state == .inReview }) {
            throw OrchestratorRefusal("The prerequisite branch is on another Mac. Bring it here before starting dependent work.")
        }
        guard let requested = item.requestedHost, requested != "local", item.placement != .local else { return false }
        let auto = FleetPlacement.isAuto(requested)
        guard let space, !space.hidden, !space.holdsThreads, let key = space.repoKey, let model,
              item.after.isEmpty, item.reviews == nil, auto || UUID(uuidString: requested) != nil else {
            if auto { return false }
            throw OrchestratorRefusal("Remote work needs a project with a known repository and model.")
        }
        let pin = await Task.detached { () -> FleetDispatchGit.Pin? in
            let path = (space.path as NSString).expandingTildeInPath
            guard FleetRepoKeys.key(folder: path) == key else { return nil }
            let base = GitWorktree.resolveBase(repo: path, mode: defaults.worktreeBaseMode,
                fetchFirst: defaults.worktreeFetchBeforeCreate, projectBase: space.worktreeBase).startPoint ?? "HEAD"
            guard !base.hasPrefix("-"), case .success(let pin) = FleetDispatchGit.pin(cwd: path, rev: base), pin.subdir == nil else { return nil }
            return pin
        }.value
        guard let pin else {
            if auto { return false }
            throw OrchestratorRefusal("Cannot verify this project's repository and starting commit.")
        }
        let thinking = item.thinking ?? defaults.thinking
        let task = OrchestratorText.brief(item, in: lead)
        let flight = try await server.queue.runThrowing { [server] () -> OrchestratorFlight? in
            guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
            if auto, (try? engine.checkOrchestrator(parent.id)) == nil { return nil }
            return try engine.planWorker(item, parent: parent, project: space, pin: pin, model: model,
                                         thinking: thinking, task: task, named: UUID(uuidString: requested))
        }
        guard let flight else { return false }
        let claimed = try? await change(parent.id) { lead, now in
            lead.claimRemote(item.id, remote: flight.remote, model: model, thinking: thinking, at: now)
        }
        await server.queue.run { [server] in
            guard let engine = server.fleet?.dispatch else { return }
            if claimed == true { engine.submitWorker(flight) }
            else { engine.orchestratorReservations[flight.record.id] = nil }
        }
        return true
    }

    /// Link health is ephemeral, not a W transition. Annotate only the status copy;
    /// never erase the person's Stop reason or generate lead news on a network change.
    func workerStatus(_ saved: OrchestratorLead, parent: AgentID) async -> OrchestratorLead {
        guard saved.work.contains(where: { $0.placement?.remote != nil }) else { return saved }
        return await server.queue.run { [server] in
            var view = saved
            let engine = server.fleet?.dispatch
            let peers = engine?.peers() ?? []
            for index in view.work.indices {
                let item = view.work[index]
                guard let remote = item.placement?.remote else { continue }
                let record = engine?.record(remote.dispatchID)
                if let record, record.parentAgentID != parent || record.orchestratorWork != item.id || record.targetHostID != remote.hostID { continue }
                let pending = record?.cancelPending == true || item.awaitsRemoteStop
                guard item.followsRemote || pending else { continue }
                var notes: [String] = []
                if pending { notes.append("Cancellation pending confirmation") }
                if engine == nil { notes.append("Fleet unavailable") }
                else if let peer = peers.first(where: { $0.hostID == remote.hostID }) {
                    if !peer.connected { notes.append("Mac offline; waiting for reconnect") }
                } else { notes.append("Fleet link removed; verify on the receiver") }
                if !notes.isEmpty { view.work[index].detail = ([item.detail] + notes).joined(separator: "; ") }
            }
            return view
        }
    }

    func cancelWorker(_ dispatch: UUID, parent: AgentID) async {
        guard let item = lead(parent)?.work.first(where: { $0.placement?.remote?.dispatchID == dispatch }),
              item.awaitsRemoteStop, let remote = item.placement?.remote else { return }
        let confirmed = await server.queue.run { [server] in
            guard let engine = server.fleet?.dispatch, let record = engine.record(dispatch),
                  record.parentAgentID == parent, record.orchestratorWork == item.id,
                  record.targetHostID == remote.hostID, record.repoKey == remote.repoKey,
                  record.commitSHA == remote.commit else { return false }
            engine.cancel(dispatch, workerOwner: parent)
            guard let final = engine.record(dispatch), !final.state.isLive, final.cancelPending != true else { return false }
            return engine.commitLedger(.outbound(dispatch))
        }
        if confirmed {
            try? await change(parent) { lead, _ in lead.confirmRemoteStop(item.id, dispatch: dispatch) }
        }
    }

    /// Both push and restart reconciliation read the current sender ledger. A nil record is
    /// ambiguous: never turn it into a new start. Only acknowledge after the lead save succeeds.
    func workerChanged(_ parent: AgentID, _ dispatch: UUID) async {
        guard let item = lead(parent)?.work.first(where: { $0.placement?.remote?.dispatchID == dispatch }) else { return }
        if item.awaitsRemoteStop { return await cancelWorker(dispatch, parent: parent) }
        let record = await server.queue.run { [server] in server.fleet?.dispatch.record(dispatch) }
        if let record, record.parentAgentID != parent || record.orchestratorWork != item.id { return }
        if item.followsRemote {
            // Status reads and periodic checks are read-only until the projection changes.
            guard var preview = lead(parent), preview.observeRemote(item.id, dispatch: dispatch, record: record, at: item.updatedAt),
                  preview[item.id] != item else { return }
            guard (try? await change(parent) { lead, now in
                lead.observeRemote(item.id, dispatch: dispatch, record: record, at: now)
            }) == true else { return }
        }
        if let record, record.state == .delivering, let remote = lead(parent)?[item.id]?.placement?.remote,
           remote.result != nil, remote.turn == record.workerTurn, remote.revision == record.workerRevision {
            await server.queue.run { [server] in
                guard let engine = server.fleet?.dispatch, engine.record(dispatch) == record,
                      engine.outbound[dispatch] == record else { return }
                engine.outbound[dispatch]?.state = .done
                if !engine.commitLedger() { engine.outbound[dispatch] = record }
            }
        }
        if item.followsRemote, let updated = lead(parent)?[item.id], !updated.followsRemote || updated.state == .needsYou { tell(parent); pump(parent) }
    }
}
