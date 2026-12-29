import Foundation
import ShepherdCore
import ShepherdProtocol

/// No transport of its own. Select against Fleet's live view on the server queue, reserve the
/// winner across the desk's durable save, then submit exactly that pin to the Fleet ledger.
struct OrchestratorFlight: Sendable {
    enum Plan: Sendable {
        case local(detail: String)
        case remote(OrchestratorFlight)
    }

    struct Deferred: Error { let reason: String }
    var record: FleetDispatchRecord
    var pin: FleetDispatchGit.Pin?
    var remote: OrchestratorRemote
}

extension FleetDispatch {
    func checkOrchestrator(_ id: AgentID) throws {
        guard !stopped, host.settings()?.fleetThreadsCanSend == true else {
            throw OrchestratorRefusal("Fleet sending is off. Enable Threads can send work or choose local.")
        }
        let state = host.state()
        if let refusal = Self.scopeProblem(for: id, in: state, unattended: host.unattended()) {
            throw OrchestratorRefusal(refusal.message)
        }
        guard let agent = state.agents.first(where: { $0.id == id }), agent.orchestrator?.stopped == false,
              agent.dispatchedFrom == nil, !host.asksBeforeDispatch(agent, state) else {
            throw OrchestratorRefusal("This thread cannot send work to another Mac.")
        }
    }

    /// Resolve names before filtering (an offline namesake is still ambiguous). The UUID is
    /// authoritative from here on, even if a Mac is renamed or a link is replaced.
    static func destination(_ name: String, macs: [FleetPlacement.Mac]) throws -> UUID {
        let matches = macs.filter { FleetPlacement.named(name, in: [$0]) != nil }
        guard matches.count == 1 else { throw OrchestratorRefusal("Unknown or ambiguous Fleet Mac: \(name). Use its ID.") }
        return matches[0].hostID
    }

    func readyMacs(_ record: FleetDispatchRecord) -> [FleetPlacement.Mac] {
        placementMacs(for: record).compactMap { mac in
            var mac = mac
            mac.inFlight += orchestratorReservations.values.filter { $0 == mac.hostID }.count
            if mac.isLocal { return mac }
            guard let model = record.model, mac.models?.contains(model) == true,
                  mac.connected, mac.hasRepo == true, let sample = mac.sample, let age = mac.sampleAge,
                  FleetRoom.skip(sample, age: age) == nil,
                  capabilities(of: mac.hostID)?.contains(RemoteProtocol.fleetDispatchOrchestratorCapability) == true else { return nil }
            return mac
        }
    }

    func planWorker(_ item: OrchestratorWork, parent: Agent, project: Space, pin: FleetDispatchGit.Pin?, dependency: FleetWorkerDependency?,
                    model: String, thinking: ThinkingLevel, task: String, named: UUID?) throws -> OrchestratorFlight.Plan {
        try checkOrchestrator(parent.id)
        guard let key = project.repoKey, !key.isEmpty, task.utf8.count <= FleetDispatchProtocol.maxTaskBytes else {
            throw OrchestratorRefusal("The project has no Fleet identity or the brief is too long.")
        }
        guard let sha = dependency?.head ?? pin?.sha else { throw OrchestratorRefusal("Missing worker revision.") }
        if let dependency {
            guard let named, pin == nil, authorizedSource(dependency, owner: parent.id, target: named, project: project) else {
                throw OrchestratorRefusal("Cannot verify this result on the original Mac. Check pairing and update both Macs.")
            }
        }
        var record = FleetDispatchRecord(parentAgentID: parent.id, parentHostID: hostID, parentHostName: hostName(),
            parentTitle: parent.name, requestedHost: named?.uuidString, state: .preparing, title: "W\(item.id) \(item.title)",
            titleGiven: true, task: task, repoKey: key, commitSHA: sha, subdir: pin?.subdir, model: model,
            thinking: thinking.rawValue, spaceID: project.id, createdAt: now)
        record.parentDepth = parent.threadDepth
        record.orchestratorWork = item.id
        record.workerDependency = dependency
        record.assignmentAttempt = UUID()
        record.workerUnsent = true
        let macs = readyMacs(record)
        let provider = Self.launchProvider(model)
        if let provider, pressure.limitRemaining(provider) != nil { throw OrchestratorFlight.Deferred(reason: "Waiting for the \(provider) provider limit to lift") }
        let outcome = FleetPlacement.place(host: named?.uuidString, macs: macs, needsXcode: needsXcode(record),
            provider: provider, model: model, batteryCountsHalf: host.settings()?.fleetBatteryCountsHalf ?? true,
            observed: named == nil ? (workerHistory(), clock()) : nil)
        if outcome == .waitForRoom { throw OrchestratorFlight.Deferred(reason: "Waiting for capacity on an eligible Mac") }
        guard case .place(let target, let reasons) = outcome, let mac = macs.first(where: { $0.hostID == target }),
              named == nil || named == target else {
            throw OrchestratorRefusal("No ready Mac for \(model) with this repository and fresh capacity information.")
        }
        if target == hostID {
            let tipped = reasons.contains { $0.code == .observedAvailability }
            return .local(detail: tipped ? "Auto: Observed availability tipped the choice toward this Mac" : "")
        }
        record.requestedHost = target.uuidString
        record.targetHostID = target
        record.targetHostName = mac.name
        record.reasonCodes = reasons
        record.without = mac.withoutCommands
        orchestratorReservations[record.id] = target
        var remote = OrchestratorRemote(dispatchID: record.id, hostID: target, name: mac.name, repoKey: key, commit: sha)
        remote.assignmentAttempt = record.assignmentAttempt
        return .remote(OrchestratorFlight(record: record, pin: pin, remote: remote))
    }

    /// Whether the live PR lookup still verifies the pinned review identity: same PR, same head,
    /// still open on both sides. Lookups are validated against the work's branch, so a matching number
    /// and head also verifies the branch still points at the pinned change. Checks alone may move (a new
    /// run on the same head keeps guidance); a changed number, URL, head, a merge, or an explicit close
    /// never does.
    static func reviewIdentityHolds(current: OrchestratorPullRequest, pinned: OrchestratorPullRequest) -> Bool {
        current.number == pinned.number && current.url == pinned.url && current.head == pinned.head
            && !pinned.merged && !current.merged && pinned.availability != .closed && current.availability != .closed
    }

    func acceptsWorker(_ record: FleetDispatchRecord, resumingHeld: Bool = false) -> Bool {
        guard let parent = record.parentAgentID, let number = record.orchestratorWork, let target = record.targetHostID,
              let model = record.model, target != hostID, (try? checkOrchestrator(parent)) != nil else { return false }
        let state = host.state()
        guard let lead = state.agents.first(where: { $0.id == parent })?.orchestrator, let item = lead[number],
              item.followsRemote, item.speed == nil, let receipt = item.placement?.remote, receipt.dispatchID == record.id,
              receipt.assignmentAttempt == record.assignmentAttempt, resumingHeld || receipt.heldUnsent != true,
              receipt.hostID == target, receipt.commit == record.commitSHA, receipt.repoKey == record.repoKey,
              state.spaces.contains(where: { !$0.hidden && $0.id == item.spaceID && $0.repoKey == record.repoKey }),
              let mac = readyMacs(record).first(where: { $0.hostID == target }) else { return false }
        if let dependency = record.workerDependency {
            guard let revision = try? OrchestratorRevision.required(for: item, in: lead),
                  let remote = revision.remote, remote.hostID == target,
                  FleetWorkerDependency(work: revision.source, remote: remote) == dependency,
                  let project = state.spaces.first(where: { $0.id == item.spaceID }),
                  revision.repository == item.repository,
                  revision.repository == OrchestratorRepository(key: record.repoKey, path: (project.path as NSString).expandingTildeInPath),
                  record.commitSHA == dependency.head,
                  authorizedSource(dependency, owner: parent, target: target, project: project) else { return false }
        }
        if let source = item.reviews {
            guard let producer = lead[source], producer.state == .inReview,
                  let pinned = producer.placement?.remote == nil ? item.reviewingPullRequest : (item.reviewingPullRequest ?? item.remoteReview),
                  let current = producer.placement?.remote == nil ? producer.pullRequest : item.remoteReview,
                  Self.reviewIdentityHolds(current: current, pinned: pinned), pinned.number > 0, !pinned.url.isEmpty,
                  pinned.head == record.commitSHA,
                  item.reviewingHead == record.commitSHA, producer.repository?.key == record.repoKey else { return false }
        }
        let provider = Self.launchProvider(model)
        return mac.problems(needsXcode: needsXcode(record), provider: provider).isEmpty && provider.flatMap(pressure.limitRemaining) == nil
    }

    func submitWorker(_ flight: OrchestratorFlight) throws {
        let record = flight.record, id = record.id
        guard record.parentAgentID != nil, orchestratorReservations.removeValue(forKey: id) == record.targetHostID, outbound[id] == nil else { return }
        outbound[id] = record
        pins[id] = flight.pin
        let reason = "Could not save the Fleet dispatch. Nothing was sent."
        guard commitLedger(.outbound(id)) else {
            outbound[id]?.state = .failed
            outbound[id]?.failure = FleetDispatchCode.snapshotFailed
            outbound[id]?.failureDetail = reason
            pins[id] = nil
            // Only a published failure can be read by onWorker. Otherwise
            // return the definitive pre-send refusal to the claiming desk.
            guard commitLedger(.outbound(id)) else { throw OrchestratorRefusal(reason) }
            return
        }
        send(id, completion: nil)
        // The initial worker create has no snapshot. Its write barrier runs
        // inline on this queue; transport answers always return asynchronously.
        // A synchronous failure with only the preparing receipt published is
        // therefore a definite non-send, not a lost acknowledgement.
        if outbound[id]?.state == .failed, self.record(id)?.state == .preparing {
            throw OrchestratorRefusal(reason)
        }
    }

    /// Project state changes immediately; byte progress is read on demand and at each desk tick.
    func notifyWorkers(in outbound: [UUID: FleetDispatchRecord]) {
        guard let onWorker else { return }
        for id in workerNotifications.keys where outbound[id] == nil { workerNotifications[id] = nil }
        for record in outbound.values where record.orchestratorWork != nil {
            let notice = WorkerNotice(state: record.state, revision: record.workerRevision, checking: record.checkingDelivery)
            guard let parent = record.parentAgentID, record.state != .done, workerNotifications[record.id] != notice else { continue }
            workerNotifications[record.id] = notice
            onWorker(parent, record.id)
        }
    }

    static func supportsWorker(_ record: FleetDispatchRecord, listing: ModelListing) -> Bool {
        guard let model = record.model, let effort = record.thinking.flatMap(ThinkingLevel.init(rawValue:)),
              (listing.newThreadModels ?? listing.models).contains(model),
              listing.failedHarnesses?.contains(AgentEngine.parse(model).engine.rawValue) != true else { return false }
        if !listing.takesThinking(model) { return effort == .off }
        return listing.offeredThinkingLevels(model).contains(effort)
    }
}

extension SessionServer {
    @MainActor
    func verifyReviewOpen(_ revision: OrchestratorRevision, in space: Space) async -> Bool {
        await revision.verifyReviewOpen(in: space, links: pullRequestLinks)
    }

    func workerDestination(_ host: String?, parent: AgentID) async throws -> String {
        if host?.lowercased() == "local" { return "local" }
        return try await queue.runThrowing {
            let auto = FleetPlacement.isAuto(host)
            guard let engine = self.fleet?.dispatch else {
                if auto { return "local" }
                throw OrchestratorRefusal("Fleet is unavailable. Choose local.")
            }
            if auto {
                guard (try? engine.checkOrchestrator(parent)) != nil, !engine.peers().isEmpty else { return "local" }
                return "auto"
            }
            let probe = FleetDispatchRecord(parentHostID: engine.hostID, parentHostName: "", title: "", task: "", repoKey: "", createdAt: 0)
            let target = try FleetDispatch.destination(host ?? "", macs: engine.placementMacs(for: probe))
            if target == engine.hostID { return "local" }
            try engine.checkOrchestrator(parent)
            return target.uuidString
        }
    }
}
