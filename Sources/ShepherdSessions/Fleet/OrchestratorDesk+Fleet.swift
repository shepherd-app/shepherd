import Foundation
import ShepherdCore
import ShepherdProtocol

extension OrchestratorDesk {
    enum FleetStart {
        case local(detail: String = "")
        case submitted
    }
    func startOnFleet(_ item: OrchestratorWork, parent: Agent, lead: OrchestratorLead, space: Space?,
                      model: String?, defaults: ThreadHosting.Defaults) async throws -> FleetStart {
        if item.after.contains(where: { lead[$0]?.placement?.remote != nil && lead[$0]?.state == .inReview }) {
            throw OrchestratorRefusal("The prerequisite branch is on another Mac. Bring it here before starting dependent work.")
        }
        guard let requested = item.requestedHost, requested != "local", item.placement != .local else { return .local() }
        guard item.speed == nil else {
            throw OrchestratorRefusal("Service tiers require a local worker. Choose local or omit the speed.")
        }
        let auto = FleetPlacement.isAuto(requested)
        guard let space, !space.hidden, !space.holdsThreads, let key = space.repoKey, let model,
              item.after.isEmpty, item.reviews == nil, auto || UUID(uuidString: requested) != nil else {
            if auto { return .local() }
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
            if auto { return .local() }
            throw OrchestratorRefusal("Cannot verify this project's repository and starting commit.")
        }
        let thinking = item.thinking ?? defaults.thinking
        let task = OrchestratorText.brief(item, in: lead)
        let plan = try await server.queue.runThrowing { [server] () -> OrchestratorFlight.Plan in
            guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
            if auto, (try? engine.checkOrchestrator(parent.id)) == nil { return .local(detail: "") }
            return try engine.planWorker(item, parent: parent, project: space, pin: pin, model: model,
                                         thinking: thinking, task: task, named: UUID(uuidString: requested))
        }
        let flight: OrchestratorFlight
        switch plan {
        case .local(let detail): return .local(detail: detail)
        case .remote(let planned): flight = planned
        }
        let claimed = try? await change(parent.id) { lead, now in
            lead.claimRemote(item.id, remote: flight.remote, model: model, thinking: thinking, at: now)
        }
        try await server.queue.runThrowing { [server] in
            guard let engine = server.fleet?.dispatch else { return }
            if claimed == true { try engine.submitWorker(flight) }
            else { engine.orchestratorReservations[flight.record.id] = nil }
        }
        return .submitted
    }

    func cancelWorker(_ dispatch: UUID, parent: AgentID) async {
        await server.queue.run { [server] in
            guard let engine = server.fleet?.dispatch, let record = engine.record(dispatch),
                  record.parentAgentID == parent, record.orchestratorWork != nil else { return }
            engine.cancel(dispatch, workerOwner: parent)
        }
    }

    /// Both push and restart reconciliation read the current sender ledger. A nil record is
    /// ambiguous: never turn it into a new start. Only acknowledge after the lead save succeeds.
    func workerChanged(_ parent: AgentID, _ dispatch: UUID) async {
        guard let item = lead(parent)?.work.first(where: { $0.placement?.remote?.dispatchID == dispatch }) else { return }
        if item.state == .stopped { return await cancelWorker(dispatch, parent: parent) }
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
        if record?.state == .delivering, lead(parent)?[item.id]?.placement?.remote?.result != nil {
            await server.queue.run { [server] in
                guard let engine = server.fleet?.dispatch, engine.record(dispatch) == record,
                      engine.outbound[dispatch] == record else { return }
                engine.outbound[dispatch]?.state = .done
                engine.save()
            }
        }
        if item.followsRemote, let updated = lead(parent)?[item.id], !updated.followsRemote || updated.state == .needsYou { tell(parent); pump(parent) }
    }
}
