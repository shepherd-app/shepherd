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
        if item.requestedHost == "local" || item.requestedHost == nil || item.placement == .local {
            let sources = item.after + [item.reviews].compactMap { $0 }
            guard !sources.contains(where: { lead[$0]?.placement?.remote != nil && lead[$0]?.state.isOpen == true }) else {
                throw OrchestratorRefusal("Remote dependencies must run on their original Mac.")
            }
            return .local()
        }
        let revision = try OrchestratorRevision.required(for: item, in: lead)
        let dependency: FleetWorkerDependency?
        if let revision, let remote = revision.remote {
            guard item.requestedHost == remote.hostID.uuidString, item.placement == nil,
                  remote.repoKey == space?.repoKey,
                  let verified = FleetWorkerDependency(work: revision.source, remote: remote) else {
                throw OrchestratorRefusal("Remote dependencies must run on their original Mac.")
            }
            dependency = verified
        } else { dependency = nil }
        let reviewPin: FleetDispatchGit.Pin?
        if let revision, item.reviews != nil {
            reviewPin = try await revision.verifyReview(in: space, links: server.pullRequestLinks)
        } else { reviewPin = nil }
        guard let requested = item.requestedHost else { return .local() }
        guard item.speed == nil else {
            throw OrchestratorRefusal("Service tiers require a local worker. Choose local or omit the speed.")
        }
        let auto = FleetPlacement.isAuto(requested)
        guard let space, !space.hidden, !space.holdsThreads, let key = space.repoKey, let model,
              auto || UUID(uuidString: requested) != nil else {
            if auto { return .local() }
            throw OrchestratorRefusal("Remote work needs a project with a known repository and model.")
        }
        let pin = try await Task.detached { () throws -> FleetDispatchGit.Pin? in
            let path = (space.path as NSString).expandingTildeInPath
            if let reviewPin { return reviewPin }
            if let revision, dependency == nil { return try revision.pin(in: path, repoKey: key) }
            guard FleetRepoKeys.key(folder: path) == key else {
                if dependency != nil { throw OrchestratorRefusal("Project repository changed.") }
                return nil
            }
            if dependency != nil {
                guard revision?.repository == OrchestratorRepository(key: key, path: path) else {
                    throw OrchestratorRefusal("The producer's project binding changed.")
                }
                return nil
            }
            let base = item.baseBranch ?? GitWorktree.resolveBase(repo: path, mode: defaults.worktreeBaseMode,
                fetchFirst: defaults.worktreeFetchBeforeCreate, projectBase: space.worktreeBase).startPoint ?? "HEAD"
            guard !base.hasPrefix("-"), case .success(let pin) = FleetDispatchGit.pin(cwd: path, rev: base), pin.subdir == nil else { return nil }
            return pin
        }.value
        guard pin != nil || dependency != nil else {
            if auto { return .local() }
            throw OrchestratorRefusal("Cannot verify this project's repository and starting commit.")
        }
        let thinking = item.thinking ?? defaults.thinking
        let task = OrchestratorText.brief(item, in: lead, fleet: true)
        let plan = try await server.queue.runThrowing { [server] () -> OrchestratorFlight.Plan in
            guard let engine = server.fleet?.dispatch else { throw OrchestratorRefusal("Fleet unavailable.") }
            if auto, (try? engine.checkOrchestrator(parent.id)) == nil { return .local(detail: "") }
            return try engine.planWorker(item, parent: parent, project: space, pin: pin, dependency: dependency, model: model,
                                         thinking: thinking, task: task, named: UUID(uuidString: requested))
        }
        let flight: OrchestratorFlight
        switch plan {
        case .local(let detail):
            if dependency != nil { throw OrchestratorRefusal("The original Mac is unavailable.") }
            return .local(detail: detail)
        case .remote(let planned): flight = planned
        }
        let repository = OrchestratorRepository(key: key, path: (space.path as NSString).expandingTildeInPath)
        let claimed = try? await change(parent.id, checking: [space]) { lead, now in
            guard try OrchestratorRevision.required(for: item, in: lead) == revision else { return false }
            return lead.claimRemote(item.id, remote: flight.remote, model: model, thinking: thinking, repository: repository, at: now)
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
        let record = await server.queue.run { [server] () -> FleetDispatchRecord? in
            guard let engine = server.fleet?.dispatch, let record = engine.outbound[dispatch] ?? engine.record(dispatch) else { return nil }
            guard record.parentHostID == engine.hostID else { return nil }
            guard record.parentAgentID == parent, record.orchestratorWork == item.id else { return record }
            guard item.followsRemote || item.needsOutcomeValidation, let remote = item.placement?.remote,
                  record.state == .delivering || record.state == .done,
                  record.targetHostID == remote.hostID, record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
                  let saved = engine.host.state().agents.first(where: { $0.id == parent })?.orchestrator?[item.id],
                  saved.placement == item.placement, saved.model == item.model, saved.thinking == item.thinking else { return record }
            let checked: FleetDispatchRecord
            if item.needsOutcomeValidation {
                checked = remote.matchesOutcome(record, work: item) ? record : remote.refusedOutcome(record)
            } else if item.state == .working, let revision = remote.revision, revision > 0,
                      record.workerRevision == revision, record.kind == .agentDispatch, record.movedOn == nil {
                // A restored delivering/done ledger blocks all later pushes. Put back
                // the last accepted running identity so a real newer result can arrive.
                var running = record
                running.model = item.model
                running.thinking = item.thinking?.rawValue
                running.remoteAgentID = remote.agentID
                running.branch = remote.branch
                running.resultText = nil
                running.resultBranchFacts = nil
                running.state = .running
                running.workerStarted = true
                running.failure = nil
                running.failureDetail = nil
                engine.outbound[dispatch] = running
                engine.save()
                return record
            } else {
                checked = remote.checkedOutcome(record, work: item)
            }
            if checked.state == .failed {
                // Persist the refusal first. A restart can replay it even if the
                // lead save fails; no invalid delivery is left live forever.
                engine.outbound[dispatch] = checked
                engine.save()
            }
            return checked
        }
        if let record, record.parentAgentID != parent || record.orchestratorWork != item.id { return }
        if item.needsOutcomeValidation {
            // Missing transport state cannot substantiate a success. Keep it
            // quarantined until the sender ledger is available.
            guard let record else { return }
            let before = lead(parent)?[item.id]
            do { try await change(parent) { lead, now in lead.validateOutcome(item, record: record, at: now) } }
            catch { return }
            // Validation just unblocked dependents or failed the row: report and
            // start now instead of waiting for the next tick.
            if lead(parent)?[item.id] != before { tell(parent); pump(parent) }
        } else if item.followsRemote {
            // Status reads and periodic checks are read-only until the projection changes.
            guard var preview = lead(parent), preview.observeRemote(item.id, dispatch: dispatch, record: record, at: item.updatedAt),
                  preview[item.id] != item else { return }
            guard (try? await change(parent) { lead, now in
                lead.observeRemote(item.id, dispatch: dispatch, record: record, at: now)
            }) == true else { return }
        }
        if let record, record.state == .delivering {
            await server.queue.run { [server] in
                guard let engine = server.fleet?.dispatch, engine.record(dispatch) == record,
                      let saved = engine.host.state().agents.first(where: { $0.id == parent })?.orchestrator?[item.id],
                      let remote = saved.placement?.remote, remote.verifiedLaunch != nil, !saved.needsOutcomeValidation,
                      remote.matchesOutcome(record, work: saved) else { return }
                engine.outbound[dispatch]?.state = .done
                engine.save()
            }
        }
        if item.followsRemote, let updated = lead(parent)?[item.id], !updated.followsRemote || updated.state == .needsYou { tell(parent); pump(parent) }
    }
}
