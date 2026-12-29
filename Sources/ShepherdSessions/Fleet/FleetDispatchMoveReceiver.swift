import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Moving a thread to another Mac, the receiving side (`FleetMoveWire.swift`). The create, the snapshot and the checks are a dispatch's:
/// this Mac finds or makes the checkout, builds the worktree on the thread's branch and holds it (`FleetMoveStage.staged`). No thread
/// exists until the sending Mac says it handed over (`FleetDispatchControl.commit`), and then the thread is made with the sender's own id,
/// its conversation installed where pi will find it, and pi resumes it there. A restart in between keeps what was built; the sender
/// decides what becomes of it (a commit, or a cancel that takes it away). Server queue.
extension FleetDispatch {
    /// The checks a move's create has to pass, or the refusal.
    func moveCreateProblem(_ create: FleetDispatchCreate) -> FleetDispatchRefusal? {
        guard let handoff = create.move, handoff.isValid, create.commitSHA != nil, let header = create.snapshot, header.isValid else {
            return .init(code: FleetDispatchCode.invalid, message: "A move carries the thread, its commit and a snapshot of its worktree.")
        }
        guard handoff.serviceTier == nil || handoff.serviceTier == ServiceTier.standard.rawValue,
              handoff.dispatchedFrom?.orchestratorWork == nil else {
            return .init(code: FleetDispatchCode.invalid, message: "This thread cannot be moved without local authorization.")
        }
        if let reason = Self.harnessMoveProblem(handoff.engine ?? .pi) {
            return .init(code: FleetDispatchCode.moveRefused, message: reason)
        }
        // One live copy: this Mac refuses a thread it already holds.
        if let existing = host.state().agents.first(where: { $0.id == handoff.agentID }), existing.movedTo == nil {
            return .init(code: FleetDispatchCode.alreadyHere, message: "This Mac already runs that thread.")
        }
        return nil
    }

    /// The worktree is built and passed the sender's digest: it waits for the sender (`staged`), and the sender is told.
    func staged(_ id: UUID, space: Space, worktree: String, branch: String, madeRef: Bool) {
        dropSnapshot(id)
        guard var entry = inbound[id], entry.record.state == .preparing, entry.record.kind == .move else {
            // Cancelled while it was being built: what it made goes.
            Task.detached { FleetSnapshotApply.discard(repo: space.path, worktree: worktree, branch: branch, ref: madeRef ? id : nil) }
            return
        }
        entry.worktree = worktree
        entry.spaceID = space.id
        entry.madeRef = madeRef
        entry.record.branch = branch
        entry.record.clone = nil
        entry.record.move?.stage = .staged
        entry.record.updatedAt = now
        entry.unsent = true
        inbound[id] = entry
        save()
        pushPending()
    }

    /// `fleetDispatchControl(.commit)`: the sender wrote its tombstone, so the thread starts here. Answers once it is started (the record,
    /// `done` at `moved`), or refuses and leaves no thread. A repeat answers the same.
    func commitInbound(_ id: UUID, from sender: UUID, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard var entry = inbound[id], entry.record.kind == .move, entry.record.parentHostID == sender, entry.handoff != nil else {
            return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "That Mac has no such move.")))
        }
        // Stage records the last step reached, not whether it succeeded. A repeated commit
        // after a lost refusal must give the sender the same reason to reclaim its thread.
        if entry.record.state == .failed {
            return reply(.failure(.init(code: entry.record.failure ?? FleetDispatchCode.snapshotFailed,
                                        message: entry.record.failureDetail ?? "The move failed.")))
        }
        switch (entry.record.state, entry.record.move?.stage) {
        case (.done, .moved?):
            reply(.success(entry.record))
        case (.preparing, .starting?) where commitWaiters[id]?.isEmpty == false:
            commitWaiters[id, default: []].append(reply)
        case (.preparing, .staged?), (.preparing, .starting?):
            entry.record.move?.stage = .starting
            entry.record.updatedAt = now
            inbound[id] = entry
            guard commitLedger(.inbound(id)) else {
                return reply(pendingCommit(id))
            }
            commitWaiters[id, default: []].append(reply)
            // After restart, the thread may have been saved before its move receipt.
            // Finish the ledger (including any forwarded assignment) without launching again.
            if let agent = entry.handoff?.agentID, host.state().agents.contains(where: {
                $0.id == agent && $0.movedFrom?.moveID == id && $0.movedFrom?.hostID == sender
            }) {
                return movedStarted(id, .success(FleetStartedThread(agentID: agent)))
            }
            startMoved(id)
        default:
            reply(.failure(.init(code: "not_staged", message: "That move hasn't arrived here yet (it is \(entry.record.state.rawValue)).")))
        }
    }

    private func pendingCommit(_ id: UUID) -> Result<FleetDispatchRecord, FleetDispatchRefusal> {
        guard let saved = savedInbound[id] else { return .failure(Self.writeRefusal) }
        return .success(saved.record)
    }

    private func startMoved(_ id: UUID) {
        guard let entry = inbound[id], let handoff = entry.handoff, let spaceID = entry.spaceID, let worktree = entry.worktree,
              let space = host.state().spaces.first(where: { $0.id == spaceID }) else {
            return movedStarted(id, .failure(FleetStartFailure(message: "This Mac no longer holds what the move built.")))
        }
        let thinking: ThinkingLevel?
        do { thinking = try Self.thinkingLevel(handoff.thinking) }
        catch { return movedStarted(id, .failure(FleetStartFailure(message: "Unknown reasoning level.", problem: error))) }
        var request = RemoteCreateAgentRequest(
            // The thread keeps the harness it ran on, named with its model (pi's too), so this Mac resolves that one or refuses: a bare
            // model could be taken by another harness that offers it. One with no model of its own names only another harness.
            spaceID: space.id, cwd: space.path, model: Self.movedModel(handoff), thinking: thinking, initialPrompt: nil,
            worktreeBranch: entry.record.branch, worktreeBase: handoff.worktreeBase)
        request.serviceTier = handoff.serviceTier.flatMap(ServiceTier.init(rawValue:))
        request.agentID = handoff.agentID
        request.piSessionID = handoff.sessionID == handoff.agentID.rawValue ? nil : handoff.sessionID
        request.name = handoff.name
        request.worktreePath = worktree
        request.subdirectory = entry.record.subdir
        request.dispatchedFrom = handoff.dispatchedFrom
        request.startedBy = handoff.startedBy
        let moved = MovedFrom(hostID: entry.record.parentHostID, hostName: entry.record.parentHostName, at: handoff.movedAt, moveID: id,
                              branch: entry.record.branch, uncommittedFiles: handoff.uncommittedFiles)
        request.moved = RemoteCreateAgentRequest.Moved(
            transcript: entry.transcript.map { blobs.url($0.hash) }, from: moved, nameIsFinal: handoff.nameIsFinal, pushMuted: handoff.pushMuted,
            lastActiveAt: handoff.lastActiveAt, unpushedCommits: handoff.unpushedCommits, note: Self.moveNote(moved, to: hostName()),
            reportAttribution: handoff.reportAttribution)
        let create = host.createThread
        Task.detached { [weak self] in
            let outcome = await create(request)
            self?.queue.async { self?.movedStarted(id, outcome) }
        }
    }

    /// The model a moved thread is started on here, with its harness: "pi:anthropic/x", "kestrel:anthropic/x".
    static func movedModel(_ handoff: FleetMoveHandoff) -> String? {
        guard let model = handoff.model?.fleetNonEmpty else { return handoff.engine.map { $0.qualified("") } }
        return (handoff.engine ?? .pi).rawValue + ":" + model
    }

    private func movedStarted(_ id: UUID, _ outcome: Result<FleetStartedThread, FleetStartFailure>) {
        let waiting = commitWaiters.removeValue(forKey: id) ?? []
        guard var entry = inbound[id] else { return waiting.forEach { $0(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "No such move."))) } }
        switch outcome {
        case .success(let started):
            let agent = started.agentID
            entry.record.state = .done
            entry.record.move?.stage = .moved
            entry.record.move?.movedAt = now
            entry.record.remoteAgentID = agent
            entry.record.updatedAt = now
            entry.unsent = false
            inbound[id] = entry
            // Work the thread was sent here for goes on being reported to whoever sent it, from this Mac now.
            if var dispatched = entry.handoff?.dispatch, dispatched.state.isLive, inbound[dispatched.id] == nil {
                dispatched.targetHostID = hostID
                dispatched.targetHostName = hostName()
                dispatched.remoteAgentID = agent
                dispatched.state = .running
                dispatched.movedOn = nil
                dispatched.updatedAt = now
                inbound[dispatched.id] = Inbound(record: dispatched, expectsResult: true, startedWorking: false, unsent: true,
                                                 worktree: entry.worktree, acceptedAt: now)
            }
            guard commitLedger(.inbound(id)) else {
                return waiting.forEach { $0(pendingCommit(id)) }
            }
            waiting.forEach { $0(.success(entry.record)) }
            pushPending()
        case .failure(let error):
            // No thread started here: the sender takes its copy back, and what this Mac built goes. A harness or model that went away
            // between the check and the hand over is said as that.
            let refusal = error.problem.map { Self.launchRefusal($0, model: entry.handoff.flatMap(Self.movedModel)) }
            entry.record.state = .failed
            entry.record.failure = refusal?.code ?? FleetDispatchCode.snapshotFailed
            entry.record.failureDetail = refusal?.detail ?? String(error.message.prefix(300))
            entry.record.updatedAt = now
            entry.unsent = false
            inbound[id] = entry
            discardStaged(entry)
            guard commitLedger(.inbound(id)) else {
                return waiting.forEach { $0(pendingCommit(id)) }
            }
            let (code, message) = (entry.record.failure ?? FleetDispatchCode.snapshotFailed, entry.record.failureDetail ?? error.message)
            waiting.forEach { $0(.failure(.init(code: code, message: message))) }
        }
    }

    /// Takes away what a move built here and never started: the worktree, its branch and the fleet ref.
    func discardStaged(_ entry: Inbound) {
        guard entry.record.kind == .move, let spaceID = entry.spaceID, let space = host.state().spaces.first(where: { $0.id == spaceID }),
              let branch = entry.record.branch else { return }
        let (repo, worktree, ref) = (space.path, entry.worktree, entry.madeRef ? entry.record.id : nil)
        Task.detached { FleetSnapshotApply.discard(repo: repo, worktree: worktree, branch: branch, ref: ref) }
    }

    /// "Moved to Mac mini · 14:02 · branch perf/checkout-ci, 3 uncommitted files": the line the thread draws where it moved, and what the agent
    /// reads of it (pi keeps it as a message).
    static func moveNote(_ from: MovedFrom, to name: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: Date(timeIntervalSince1970: from.at / 1000))
        let files = from.uncommittedFiles == 0 ? "nothing uncommitted"
            : "\(from.uncommittedFiles) uncommitted \(from.uncommittedFiles == 1 ? "file" : "files")"
        let branch = from.branch.map { "branch \($0), " } ?? ""
        return "Moved to \(name) · \(time) · \(branch)\(files)"
    }
}
