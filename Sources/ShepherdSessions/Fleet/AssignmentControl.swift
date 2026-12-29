import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

private struct AssignmentClientBox: @unchecked Sendable {
    let value: SessionServer.ExtensionConnection
}

extension SessionServer {
    /// Server-queue check carried through async remote handlers so a grant or device revocation
    /// between `authorize` and the final server-queue commit aborts the mutation atomically.
    struct AssignmentContext: Sendable {
        let check: @Sendable () throws -> Void
    }

    // Nightly crashed in swift_task_localValuePushImpl binding an optional function,
    // even inside a Swift task. Bind only concrete remote contexts, never a nil check.
    @TaskLocal static var assignmentContext: AssignmentContext?
    static var remoteAssignmentCheck: (@Sendable () throws -> Void)? { assignmentContext?.check }

    static func withRemoteAssignmentCheck<T>(
        _ check: (@Sendable () throws -> Void)?, operation: () async -> T
    ) async -> T {
        guard let check else { return await operation() }
        return await $assignmentContext.withValue(AssignmentContext(check: check)) { await operation() }
    }

    func hopToMain(assignmentCheck: (@Sendable () throws -> Void)?, _ body: @escaping () -> Void) {
        guard let assignmentCheck else { return hopToMain(body) }
        DispatchQueue.main.async {
            // Start inline to preserve callback order on the main queue.
            Task.immediate { @MainActor in
                Self.$assignmentContext.withValue(AssignmentContext(check: assignmentCheck), operation: body)
            }
        }
    }

    /// Server queue: true when `agent` is an inbound orchestrator worker owned by another Mac's lead.
    func isInboundOrchestratorWorker(_ agent: Agent) -> Bool {
        if let source = agent.dispatchedFrom,
           fleet?.dispatch.inbound[source.dispatchID]?.record.orchestratorWork != nil {
            return true
        }
        return fleet?.dispatch.inbound.values.contains {
            $0.record.remoteAgentID == agent.id && $0.record.orchestratorWork != nil
        } == true
    }

    /// Server queue: true when `leadID` owns live/stop-pending (or, when `includeScheduled`,
    /// waiting/stopped) remote Fleet assignments.
    func hasProtectedRemoteWork(_ leadID: AgentID, includeScheduled: Bool = false) -> Bool {
        if let lead = store.state.agents.first(where: { $0.id == leadID })?.orchestrator {
            if includeScheduled ? lead.hasRemoteAssignments : lead.hasActiveRemoteAssignments {
                return true
            }
        }
        return fleet?.dispatch.outbound.values.contains {
            $0.parentAgentID == leadID && $0.orchestratorWork != nil && ($0.state.isLive || $0.cancelPending == true)
        } == true
    }

    /// Server queue: true when a non-local client may only read this thread (never interrupt/mutate).
    func isReadOnlyAssignmentThread(_ agentID: AgentID, for client: ExtensionConnection) -> Bool {
        guard !client.isLocal, let agent = store.state.agents.first(where: { $0.id == agentID }) else { return false }
        if isInboundOrchestratorWorker(agent) { return true }
        let stoppedRemote = agent.orchestrator?.stopped == true
        return hasProtectedRemoteWork(agentID, includeScheduled: stoppedRemote) && !hasAssignmentGrant(client, agentID)
    }

    /// Server queue: owning agent of any thread, terminal, or inspector session.
    func ownerAgentID(forSession sessionID: SessionID) -> AgentID? {
        if let direct = agentID(forSession: sessionID) { return direct }
        for tab in store.state.tabs where tab.layout.leaves.contains(where: { $0.sessionID == sessionID }) {
            if let inspected = tab.inspectorFor { return inspected }
            if let agent = store.state.agents.first(where: { $0.tabID == tab.id }) { return agent.id }
        }
        return nil
    }

    static func isReadOnlyNativeRequest(_ request: NativeThreadRequest) -> Bool {
        switch request {
        case .snapshot, .questionPreview, .transcriptSnapshot, .image, .subagentTranscript, .backgroundOutput:
            return true
        case .send, .abort, .answer, .setModel, .setThinking, .subagentCommand,
             .queue, .compact, .retry, .setServiceTier, .goal, .stopBackgroundTask:
            return false
        }
    }

    static func isReadOnlyAgentAction(_ action: RemoteAgentAction) -> Bool {
        switch action {
        case .readCheckout:
            return true
        case .markSeen, .mutePushes, .rename, .move, .deleteKeepingWorktree, .reorder,
             .renameTerminal, .killTerminalProcess, .startTerminal, .openTerminal,
             .restartPi, .moveToMac, .startSideChat, .setGroup, .autoRename:
            return false
        }
    }

    static func isReadOnlyAgentQuery(_ query: RemoteAgentQuery) -> Bool {
        switch query {
        case .worktreeInfo, .worktreeStatus, .review, .reviewPane, .children, .search,
             .terminals, .commitInfo, .commitMessage, .changesOverview, .changesList,
             .changesFile, .changesBranches, .changesPatch, .devServers, .files,
             .fileRead, .pullRequest, .branchStatus:
            return true
        case .deleteKeepingWorktree, .deleteWorktree, .setWorktree, .moveToCheckout,
             .finishReview, .inspectorPane, .commit, .changesUndoTurn, .changesRedoTurn,
             .changesRevertFile, .changesWriteBegan, .changesWriteEnded,
             .fileWrite, .fileCreate, .branchUpdate, .branchAbort:
            return false
        }
    }

    /// Server queue: returns a refusal reason when a non-local client is not authorized to affect
    /// an inbound orchestrator worker or a lead's remote Fleet assignments; nil when permitted.
    func assignmentRefusal(for request: RemoteRequest, client: ExtensionConnection) -> String? {
        guard !client.isLocal else { return nil }
        guard isCurrentClient(client), client.authenticated else {
            return "Assignment control not granted."
        }
        let affected: [AgentID]
        let includeScheduled: Bool
        switch request {
        case .orchestrators(_, .clearPastWork(let lead)), .orchestrators(_, .stop(let lead)), .orchestrators(_, .resume(let lead)):
            affected = [lead]
            includeScheduled = true
        case .nativeThread(_, let agentID, let inner) where !Self.isReadOnlyNativeRequest(inner):
            affected = [agentID]
            if case .send = inner {
                includeScheduled = store.state.agents.first(where: { $0.id == agentID })?.orchestrator?.stopped == true
            } else {
                includeScheduled = false
            }
        case .agentAction(_, let agentID, let action) where !Self.isReadOnlyAgentAction(action):
            affected = [agentID]
            includeScheduled = false
        case .agentQuery(_, let agentID, let query) where !Self.isReadOnlyAgentQuery(query):
            affected = [agentID]
            includeScheduled = false
        case .openPane(_, let agentID, _, _), .closePane(_, let agentID, _), .browserClaim(_, let agentID):
            affected = [agentID]
            includeScheduled = false
        case .paste(_, let sessionID, _, _), .input(let sessionID, _), .upload(_, .begin(let sessionID, _, _)):
            affected = ownerAgentID(forSession: sessionID).map { [$0] } ?? []
            includeScheduled = false
        case .spaceLifecycle(_, let space, .remove):
            var ids = Set(store.state.agents.filter { $0.spaceID == space }.map(\.id))
            for agent in store.state.agents where agent.orchestrator != nil {
                if agent.orchestrator?.work.contains(where: {
                    $0.spaceID == space && ($0.followsRemote || ($0.state == .stopped && $0.placement?.remote != nil))
                }) == true {
                    ids.insert(agent.id)
                }
            }
            if let outbound = fleet?.dispatch.outbound.values {
                for record in outbound
                where record.spaceID == space && record.orchestratorWork != nil && (record.state.isLive || record.cancelPending == true) {
                    if let parent = record.parentAgentID { ids.insert(parent) }
                }
            }
            affected = Array(ids)
            includeScheduled = false
        default:
            return nil
        }
        for id in affected {
            if let agent = store.state.agents.first(where: { $0.id == id }), isInboundOrchestratorWorker(agent) {
                return "Stop this assignment on the lead's Mac."
            }
            if hasProtectedRemoteWork(id, includeScheduled: includeScheduled), !hasAssignmentGrant(client, id) {
                return "Assignment control not granted."
            }
        }
        return nil
    }

    /// Server queue: builds a re-check closure for async handlers; must be called on `self.queue`.
    func makeRemoteAssignmentCheck(for request: RemoteRequest, client: ExtensionConnection) -> (@Sendable () throws -> Void)? {
        guard !client.isLocal else { return nil }
        let connection = AssignmentClientBox(value: client)
        return { [weak self] in
            guard let self else { throw ProjectFileError("forbidden", "Host is shutting down.") }
            if let reason = self.assignmentRefusal(for: request, client: connection.value) {
                throw ProjectFileError("forbidden", reason)
            }
        }
    }

    /// Re-verifies any active remote assignment check on the server queue before an async mutation.
    func verifyRemoteAssignmentCheck() async throws {
        guard let check = Self.remoteAssignmentCheck else { return }
        try await enqueue { try check() }
    }

    /// Host process only. Neither pairing, sync nor a client's hello can grant access.
    /// Grants expire with this server, or earlier on revocation.
    func applyAssignmentGrant(_ grant: AssignmentGrant) throws {
        if !grant.allowed {
            assignmentGrants[grant.device]?.remove(grant.lead)
            if assignmentGrants[grant.device]?.isEmpty == true { assignmentGrants[grant.device] = nil }
            dropRevokedBrowserClaims(device: grant.device, lead: grant.lead)
            notifyAssignmentGrantChanged(device: grant.device, lead: grant.lead)
            return
        }
        guard orchestratorsAvailable, fleet?.activeMobile(grant.device) == true,
              store.state.agents.contains(where: { $0.id == grant.lead && $0.orchestrator != nil }) else {
            throw OrchestratorRefusal("Expected a paired mobile device and an Orchestrator.")
        }
        assignmentGrants[grant.device, default: []].insert(grant.lead)
        notifyAssignmentGrantChanged(device: grant.device, lead: grant.lead)
    }

    /// Same queue turn as authorization. Compare both durable owners, never a client snapshot.
    func controlAssignment(_ request: AssignmentControl) throws {
        let invalid = OrchestratorRefusal("Assignment unavailable.")
        let id = request.dispatch
        guard let engine = fleet?.dispatch, !engine.stopped,
              let index = store.state.agents.firstIndex(where: { $0.id == request.lead }),
              var lead = store.state.agents[index].orchestrator, let item = lead[request.work],
              let remote = item.placement?.remote, remote.dispatchID == id,
              let record = engine.outbound[id], record.id == id, record.kind == .agentDispatch,
              record.parentHostID == engine.hostID, record.parentAgentID == request.lead,
              record.orchestratorWork == request.work, record.targetHostID == remote.hostID,
              record.spaceID == item.spaceID, record.repoKey == remote.repoKey, record.commitSHA == remote.commit,
              remote.agentID == nil || remote.agentID == record.remoteAgentID,
              let attempt = remote.assignmentAttempt, attempt == record.assignmentAttempt else { throw invalid }

        if request.attempt != attempt {
            guard remote.previousAttempt == request.attempt else { throw invalid }
            switch request.action {
            case .send where remote.previousWasSend == true: return
            case .retarget(let target) where remote.previousWasSend == false && target == remote.hostID: return
            default: throw invalid
            }
        }
        if request.action == .cancel {
            // The sender ledger owns pending cancellation and exit proof. A replay cannot settle either.
            if item.state == .stopped && record.state == .cancelled { return }
            if item.state == .stopped && record.state.isLive {
                engine.cancel(id, workerOwner: request.lead)
                return
            }
            guard item.followsRemote, record.state.isLive else { throw invalid }
            try lead.settle(request.work, .stopped, note: "Stopped by you", at: Date())
            try mutateState { $0.agents[index].orchestrator = lead }
            engine.cancel(id, workerOwner: request.lead)
            return
        }

        guard item.followsRemote, remote.agentID == nil,
              record.workerUnsent == true, record.checkingDelivery != true, record.remoteAgentID == nil,
              record.workerRevision == nil, record.workerStarted != true, record.cancelPending != true,
              [.heldRestart, .waitingWake, .waitingRoom, .heldLimit].contains(record.state),
              !engine.sending.contains(id), !engine.creating.contains(id), !engine.placing.contains(id),
              !engine.transferring.contains(id), record.pendingAssignment == nil,
              store.state.spaces.contains(where: { $0.id == item.spaceID && !$0.hidden && !$0.holdsThreads && $0.repoKey == remote.repoKey })
        else { throw invalid }
        if record.workerDependency != nil {
            // The unpushed revision belongs to the producer's Mac. Never retarget it or
            // consume the attempt before checking the current lead and producer receipts.
            guard request.action == .send, record.state == .heldRestart, engine.pins[id] == nil,
                  engine.acceptsWorker(record, resumingHeld: true) else { throw invalid }
        } else {
            guard engine.pins[id]?.sha == remote.commit else { throw invalid }
        }
        try engine.checkOrchestrator(request.lead)
        let target: UUID
        switch request.action {
        case .send:
            guard record.state == .heldRestart else { throw invalid }
            target = remote.hostID
        case .retarget(let destination):
            guard destination != remote.hostID else { throw invalid }
            target = destination
        case .cancel: throw invalid
        }
        let macs = engine.readyMacs(record)
        let provider = FleetDispatch.launchProvider(record.model)
        guard target != engine.hostID, let mac = macs.first(where: { $0.hostID == target }),
              provider.flatMap(engine.pressure.limitRemaining) == nil,
              case .place(let selected, let reasons) = FleetPlacement.place(host: target.uuidString, macs: macs,
                  needsXcode: engine.needsXcode(record), provider: provider, model: record.model),
              selected == target else { throw invalid }

        var next = record
        next.pendingAssignment = .init(attempt: attempt, host: remote.hostID, send: request.action == .send)
        next.assignmentAttempt = UUID()
        next.targetHostID = target
        next.targetHostName = mac.name
        next.requestedHost = target.uuidString
        next.without = mac.withoutCommands
        next.reasonCodes = reasons
        next.state = .heldRestart
        next.updatedAt = engine.now
        var receipt = OrchestratorRemote(dispatchID: id, hostID: target, name: mac.name, repoKey: remote.repoKey, commit: remote.commit)
        receipt.assignmentAttempt = next.assignmentAttempt
        receipt.previousAttempt = attempt
        receipt.previousWasSend = request.action == .send
        if request.action != .send {
            receipt.heldUnsent = true
            receipt.uncertain = true
        }
        lead.replaceHeldAssignment(item.id, remote: receipt, at: Date())
        // The prepared operation is durable and not runnable until both receipts agree.
        engine.outbound[id] = next
        do {
            guard engine.commitLedger(.outbound(id)) else { throw invalid }
            try mutateState { $0.agents[index].orchestrator = lead }
        } catch {
            engine.outbound[id] = record
            engine.save()
            throw error
        }
        engine.outbound[id]?.pendingAssignment = nil
        if request.action == .send {
            engine.send(id, completion: nil)
            if engine.outbound[id]?.state == .cancelled { throw invalid }
        } else {
            engine.save()
        }
    }

    /// Complete only the bookkeeping of an interrupted placement. Even a staged Send is
    /// consumed as a held attempt: neither startup nor a retransmission dispatches it.
    func recoverAssignmentPlacements() {
        guard let engine = fleet?.dispatch else { return }
        for record in engine.outbound.values {
            guard let pending = record.pendingAssignment, let attempt = record.assignmentAttempt,
                  attempt != pending.attempt, let target = record.targetHostID, let name = record.targetHostName,
                  pending.send == (target == pending.host), target != engine.hostID,
                  record.state == .heldRestart, record.workerUnsent == true, record.checkingDelivery != true,
                  record.workerRevision == nil, record.workerStarted != true, record.remoteAgentID == nil,
                  record.cancelPending != true, record.kind == .agentDispatch, record.parentHostID == engine.hostID,
                  let parent = record.parentAgentID, let work = record.orchestratorWork,
                  let index = store.state.agents.firstIndex(where: { $0.id == parent }),
                  var lead = store.state.agents[index].orchestrator, let item = lead[work],
                  let old = item.placement?.remote, old.dispatchID == record.id, old.agentID == nil,
                  item.spaceID == record.spaceID, old.repoKey == record.repoKey, old.commit == record.commitSHA,
                  (old.assignmentAttempt == pending.attempt && old.hostID == pending.host) ||
                  (old.assignmentAttempt == attempt && old.hostID == target)
            else { continue }
            if item.state == .stopped {
                // No network write was possible. Keep the stopped lead's identity for confirmation.
                engine.outbound[record.id]?.targetHostID = old.hostID
                engine.outbound[record.id]?.assignmentAttempt = old.assignmentAttempt
                engine.outbound[record.id]?.pendingAssignment = nil
                engine.cancel(record.id, workerOwner: parent)
                continue
            }
            guard item.followsRemote else { continue }
            var held = OrchestratorRemote(dispatchID: record.id, hostID: target, name: name, repoKey: old.repoKey, commit: old.commit)
            held.assignmentAttempt = attempt
            held.previousAttempt = pending.attempt
            held.previousWasSend = pending.send
            held.heldUnsent = true
            held.uncertain = true
            lead.replaceHeldAssignment(work, remote: held, at: Date())
            do {
                try mutateState { $0.agents[index].orchestrator = lead }
                engine.outbound[record.id]?.pendingAssignment = nil
                engine.save()
            } catch {
                ShepherdLog.warning("Fleet held an interrupted assignment for recovery.")
            }
        }
    }
}
