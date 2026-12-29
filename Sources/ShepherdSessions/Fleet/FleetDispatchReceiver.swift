import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The Mac that runs a dispatch (server queue): it resolves the repo against its own spaces, fetches
/// origin, makes a fresh worktree at the pinned commit on its own `fleet/<title>` branch and starts a
/// thread there with the task as its first message. Its copy of the record is the idempotency index:
/// a create that arrives again returns the thread it already made. What happens next goes back to the
/// sending Mac as pushes; the host only reads and reports the branch, the thread commits and pushes
/// itself with this Mac's own git sign-in.
extension FleetDispatch {
    static func thinkingLevel(_ raw: String?) throws(LaunchInventory.Problem) -> ThinkingLevel? {
        guard let raw else { return nil }
        guard let level = ThinkingLevel(rawValue: raw) else { throw .unsupportedThinking }
        return level
    }

    static func thinkingProblem(_ raw: String?) -> FleetDispatchRefusal? {
        do { _ = try thinkingLevel(raw); return nil }
        catch { return .init(code: FleetDispatchCode.invalid, message: "Unknown reasoning level.") }
    }

    static func earlyAdmissionModel(_ create: FleetDispatchCreate) -> String? {
        if create.kind == .move {
            guard let model = create.move?.model?.fleetNonEmpty else { return nil }
            return (create.move?.engine ?? .pi).rawValue + ":" + model
        }
        return create.model?.fleetNonEmpty
    }

    // MARK: Create

    /// `fleetDispatchCreate` from `sender` (a Mac in the fleet, or this one). Answers at once with the
    /// record: `preparing` while the fetch, worktree and thread come, `waitingRoom` when this Mac can't
    /// take it yet and kept nothing, or a refusal with a code.
    func receiveCreate(_ create: FleetDispatchCreate, from sender: UUID, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard create.from.hostID == sender else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "A dispatch can only come from the Mac that sends it.")))
        }
        if let problem = Self.thinkingProblem(create.thinking) ?? Self.thinkingProblem(create.move?.thinking) {
            return reply(.failure(problem))
        }
        guard inboundReadable else { return reply(.failure(Self.writeRefusal)) }
        var create = create
        if let dependency = create.workerDependency {
            guard create.orchestratorWork != nil, create.kind == .agentDispatch, create.commitSHA == nil,
                  create.snapshot == nil, create.loopStep == nil, create.dispatchID != dependency.dispatchID,
                  acceptsDependency(dependency, sender: sender, owner: create.from.agentID, key: create.repoKey) else {
                return reply(.failure(Self.refusal(FleetDispatchCode.invalid, "Worker dependency unavailable.")))
            }
            create.commitSHA = dependency.head
        }
        if pendingCreates[create.dispatchID] != nil {
            pendingCreates[create.dispatchID]?.queuedCreates.append((create, sender, reply))
            return
        }
        let previous = inbound[create.dispatchID]
        if let known = previous {
            guard known.record.parentHostID == sender else {
                return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "That dispatch belongs to another Mac.")))
            }
            if known.record.orchestratorWork != nil || create.orchestratorWork != nil {
                guard known.record.workerDependency == create.workerDependency,
                      known.record.orchestratorWork == create.orchestratorWork, known.record.parentAgentID == create.from.agentID,
                      known.record.repoKey == create.repoKey, known.record.commitSHA == create.commitSHA,
                      known.record.model == create.model, known.record.thinking == create.thinking,
                      known.record.task == create.task else {
                    return reply(.failure(Self.refusal(FleetDispatchCode.invalid, "Worker identity changed.")))
                }
            }
            // A worker with a stop still draining refuses a repeated create before any
            // write: committing here could publish its aborted launch or admit a new snapshot.
            if known.record.orchestratorWork != nil, known.workerStop != nil {
                return reply(.failure(Self.workerStopPending))
            }
            guard commitLedger(.inbound(create.dispatchID)), let receipt = savedInbound[create.dispatchID]?.record else {
                return reply(.failure(Self.writeRefusal))
            }
            // Ordinary Fleet retries may reuse a cancelled ID. A worker's Stop or in-flight retirement is final.
            if known.record.orchestratorWork != nil, known.cancelledBySender || retiringWorkerIDs.contains(create.dispatchID) {
                return reply(.success(receipt))
            }
            // The sender let that try go and sends the work here again: it starts over. Git work still going for the old one would
            // act on the new one, so this waits for it to end.
            if known.cancelledBySender {
                guard retiredIndexReadable else { return reply(.failure(Self.writeRefusal)) }
                guard working[create.dispatchID] == nil else { return reply(.success(fullAnswer(create, from: sender))) }
                inbound[create.dispatchID] = nil
                return admitCreate(create, from: sender, previous: nil, reply: reply)
            } else if known.record.state == .failed, [FleetDispatchCode.cloneFailed, FleetDispatchCode.commitUnreachable].contains(known.record.failure ?? ""),
               create.snapshot.map({ $0.repoBundle || $0.repoOnly || (known.record.failure == FleetDispatchCode.commitUnreachable && $0.bundle != nil) }) == true {
                guard retiredIndexReadable else { return reply(.failure(Self.writeRefusal)) }
                // A clone that failed asked for the repository itself, and a commit origin didn't serve asked for that commit: this
                // create carries it. Keep a worker receipt until the replacement passes validation.
                if known.record.orchestratorWork == nil { inbound[create.dispatchID] = nil }
                return admitCreate(create, from: sender, previous: known.record.orchestratorWork == nil ? nil : known, reply: reply)
            } else {
                return reply(.success(receipt))
            }
        }
        guard retiredIndexReadable else { return reply(.failure(Self.writeRefusal)) }
        let id = create.dispatchID
        if let witness = retiredWitness {
            pendingCreates[id] = PendingCreate(create: create, sender: sender, reply: reply)
            let directory = directory
            let hook = beforeHistoryStep
            historyQueue.async { [weak self] in
                hook?("lookup")
                let fence: Result<Bool, Error> = Result {
                    let index = try DispatchHistory(in: directory, create: false)
                    guard try index.lookup(witness.uuidString) != nil else { throw DispatchHistory.unavailable }
                    return try index.lookup(id.uuidString) != nil
                }
                self?.queue.async { [weak self] in
                    self?.finishPendingCreate(id, fence: fence)
                }
            }
            return
        }
        admitCreate(create, from: sender, previous: nil, reply: reply)
    }

    private func finishPendingCreate(_ id: UUID, fence: Result<Bool, Error>, admitted: Bool = false, refusal: FleetDispatchRefusal? = nil) {
        guard let pending = pendingCreates.removeValue(forKey: id) else { return }
        let drain: () -> Void = {
            for queued in pending.queuedCreates {
                self.receiveCreate(queued.create, from: queued.sender, reply: queued.reply)
            }
            for queued in pending.queuedControls {
                self.control(id, queued.control, from: queued.sender, reply: queued.reply)
            }
        }
        guard !stopped else {
            pending.reply(.failure(Self.workerWriteRefusal))
            for cancelReply in pending.cancelReplies { cancelReply(.failure(Self.workerWriteRefusal)) }
            drain()
            return
        }
        switch fence {
        case .failure:
            retiredIndexReadable = false
            pending.reply(.failure(Self.workerWriteRefusal))
            for cancelReply in pending.cancelReplies { cancelReply(.failure(Self.workerWriteRefusal)) }
            drain()
        case .success(true):
            pending.reply(.failure(Self.workerOwnershipRefusal))
            for cancelReply in pending.cancelReplies {
                cancelReply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "That Mac has no such dispatch.")))
            }
            drain()
        case .success(false):
            if pending.cancelled {
                let create = pending.create
                var record = FleetDispatchRecord(
                    id: create.dispatchID, kind: create.kind, parentAgentID: create.from.agentID, parentHostID: pending.sender,
                    parentHostName: create.from.hostName, parentTitle: create.from.agentTitle, targetHostID: hostID,
                    targetHostName: hostName(), state: .cancelled, title: Self.title(create.title, task: create.task),
                    task: create.task, repoKey: create.repoKey, commitSHA: create.commitSHA, subdir: create.subdir,
                    branch: nil, model: create.model, thinking: create.thinking, start: create.start,
                    move: create.move.map { FleetMoveInfo(agentID: $0.agentID, stage: .conversation, sessionID: $0.sessionID,
                                                          messages: $0.messages, uncommittedFiles: $0.uncommittedFiles,
                                                          unpushedCommits: $0.unpushedCommits) }, createdAt: now)
                record.updatedAt = record.createdAt
                record.parentDepth = create.from.depth
                record.comparisonBranch = create.comparisonBranch
                record.designReferences = create.designReferences
                record.loopStep = create.loopStep
                record.orchestratorWork = create.orchestratorWork
                var entry = Inbound(record: record, expectsResult: false, acceptedAt: now)
                entry.cancelledBySender = true
                inbound[id] = entry
                guard commitLedger(.inbound(id)), let cancelled = savedInbound[id]?.record else {
                    inbound[id] = nil
                    if record.orchestratorWork != nil { workerReceipts[id] = nil }
                    pending.reply(.failure(Self.writeRefusal))
                    for cancelReply in pending.cancelReplies { cancelReply(.failure(Self.writeRefusal)) }
                    drain()
                    return
                }
                pending.reply(.success(cancelled))
                for cancelReply in pending.cancelReplies { cancelReply(.success(cancelled)) }
                drain()
                return
            }
            if let refusal {
                pending.reply(.failure(refusal))
            } else {
                admitCreate(pending.create, from: pending.sender, previous: inbound[id], admitted: admitted, reply: pending.reply)
            }
            drain()
        }
    }

    private func admitCreate(_ create: FleetDispatchCreate, from sender: UUID, previous: Inbound?, admitted: Bool = false,
                             reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard create.kind == .move || (!create.task.isEmpty && create.task.utf8.count <= FleetDispatchProtocol.maxTaskBytes) else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "The task is empty or too long.")))
        }
        if create.kind == .move, let refusal = moveCreateProblem(create) { return reply(.failure(refusal)) }
        if let sha = create.commitSHA, !FleetDispatchGit.isCommit(sha) {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "That isn't a commit id.")))
        }
        if create.kind == .loopStep, create.loopStep == nil {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "A loop step names its loop, cycle and step.")))
        }
        if create.kind == .agentDispatch, create.commitSHA == nil {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "A dispatch from a thread names the commit it starts from.")))
        }
        if let limit = olderAdmissionLimit, inbound.values.count(where: { [.preparing, .running].contains($0.record.state) }) >= limit {
            return reply(.success(fullAnswer(create, from: sender)))
        }
        if let subdir = create.subdir, !FleetDispatchGit.isSafeSubdirectory(subdir) {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "That folder isn't inside the repository.")))
        }
        // Every dispatch worktree (including a move) lives on the local support volume. Admit
        // only before beginning transfer, clone or creation; named placement can't bypass this.
        let available = freeWorktreeBytes(directory.deletingLastPathComponent().path)
        if let free = available, free < Self.worktreeDiskFloor {
            return reply(.failure(Self.refusal(FleetDispatchCode.diskLow, nil)))
        }
        // An unverified model cannot authorize a checkout. Only a new explicit effort
        // is required here. Moves carry the old level and fit it at launch.
        if !admitted, let asked = Self.earlyAdmissionModel(create) {
            let id = create.dispatchID
            pendingCreates[id] = PendingCreate(create: create, sender: sender, reply: reply)
            let admit = host.admit
            Task.detached { [weak self] in
                let explicit = create.kind != .move && (create.from.agentID != nil || create.kind == .loopStep)
                let problem = await admit(asked, explicit ? create.thinking : nil)
                self?.queue.async { [weak self] in
                    let refusal = problem.map { problem -> FleetDispatchRefusal in
                        let reason = Self.launchRefusal(problem, model: asked)
                        return .init(code: reason.code, message: reason.detail)
                    }
                    self?.finishPendingCreate(id, fence: .success(false), admitted: true, refusal: refusal)
                }
            }
            return
        }
        // The repo: the spaces here that are this repository, by their origin.
        let matches = host.state().spaces.filter { space in
            !space.hidden && space.repoKey == create.repoKey && SessionServer.folderExists(space.path)
        }
        let checkouts = Dictionary(grouping: matches) { PiHome.canonical($0.path) }
        guard checkouts.count <= 1 else {
            return reply(.failure(Self.refusal(FleetDispatchCode.repoAmbiguous, matches.map(\.name).sorted().joined(separator: ", "))))
        }
        if let number = create.orchestratorWork {
            guard number > 0, create.kind == .agentDispatch, create.from.agentID != nil,
                  create.start == nil, create.move == nil, create.branch == nil, create.designReferences.isEmpty,
                  create.snapshot?.repoOnly != false, matches.count == 1, matches.first?.holdsThreads == false,
                  available != nil, create.subdir == nil else {
                return reply(.failure(Self.refusal(FleetDispatchCode.hostNotReady, "Worker needs one available project checkout.")))
            }
        }
        var space = matches.first
        // No space here is that repository: a checkout this Mac already has binds to it (slice 4f), else it is cloned.
        let found = space == nil ? finder.locate(create.repoKey) : nil
        // A sender that names no origin (an older build) can't be cloned from: refused as before, with the Mac's name.
        if space == nil, found == nil, create.repo == nil {
            return reply(.failure(Self.refusal(FleetDispatchCode.repoMissing, hostName())))
        }
        var record = FleetDispatchRecord(
            id: create.dispatchID, kind: create.kind, parentAgentID: create.from.agentID, parentHostID: sender, parentHostName: create.from.hostName,
            parentTitle: create.from.agentTitle, targetHostID: hostID, targetHostName: hostName(), state: .preparing,
            title: Self.title(create.title, task: create.task), task: create.task, repoKey: create.repoKey, commitSHA: create.commitSHA,
            subdir: create.subdir, branch: nil, model: create.model, thinking: create.thinking, start: create.start,
            move: create.move.map { FleetMoveInfo(agentID: $0.agentID, stage: .conversation, sessionID: $0.sessionID, messages: $0.messages,
                                                  uncommittedFiles: $0.uncommittedFiles, unpushedCommits: $0.unpushedCommits) }, createdAt: now)
        record.updatedAt = record.createdAt
        record.parentDepth = create.from.depth
        record.comparisonBranch = create.comparisonBranch
        record.designReferences = create.designReferences
        record.loopStep = create.loopStep
        record.orchestratorWork = create.orchestratorWork
        record.workerDependency = create.workerDependency
        record.workerRevision = previous?.record.workerRevision
        // A name the person gave the branch, or the branch they chose, is the name here; a thread's own dispatch gets `fleet/<title>`.
        let exact = create.start?.branch != nil || create.kind == .move
        // No checkout yet: the Mac gets one first, and says where that stands (the card "Cloning acme-web on Mac mini").
        if space == nil {
            record.clone = FleetCloneProgress(name: FleetRepoClone.folderName(repoKey: create.repoKey, name: create.repo?.name), source: create.snapshot?.repoBundle == true ? create.from.hostName : create.repoKey,
                                              viaBundle: create.snapshot?.repoBundle == true)
        }
        if let header = create.snapshot {
            guard header.isValid, header.commit == create.commitSHA else {
                return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "That snapshot doesn't belong to that commit.")))
            }
            record.snapshotBytes = header.bytes
            record.snapshotProgress = 0
            record.snapshotFiles = header.files + header.directories
            // The pieces come over the link next (`fleetSnapshotPart`, `fleetBlobPush`); the worktree is built when they are all here.
            let snap = SnapshotIn(header: header, space: space, requestedBranch: create.branch)
            snap.repo = create.repo
            snapshotsIn[record.id] = snap
            inbound[record.id] = Inbound(record: record, acceptedAt: now, handoff: create.move, transcript: header.transcript)
        } else {
            inbound[record.id] = Inbound(record: record, acceptedAt: now)
        }
        if record.orchestratorWork != nil {
            inbound[record.id]?.spaceID = space?.id
            inbound[record.id]?.workerProjectPath = space?.path
        }
        guard commitLedger(.inbound(record.id)) else {
            dropSnapshot(record.id)
            inbound[record.id] = previous
            if record.orchestratorWork != nil { workerReceipts[record.id] = previous?.record }
            return reply(.failure(Self.writeRefusal))
        }
        if let found {
            space = bindCheckout(found.path, create)
            if space != nil {
                snapshotsIn[record.id]?.space = space
                inbound[record.id]?.record.clone = nil
                save()
            } else if create.repo == nil {
                failInbound(record.id, FleetDispatchCode.repoMissing, hostName())
                return reply(.failure(Self.refusal(FleetDispatchCode.repoMissing, hostName())))
            }
        }
        if let snap = snapshotsIn[record.id], let space {
            let (id, title, repo, requested, claims) = (record.id, record.title, space.path, create.branch, claimedBranches)
            snap.branch = Task.detached { claims.claim { FleetDispatchGit.branchName(title: title, requested: requested, dispatchID: id, repo: repo, claimed: $0, exact: exact) } }
        }
        guard let receipt = savedInbound[record.id] else { return reply(.failure(Self.writeRefusal)) }
        reply(.success(receipt.record))
        if let space {
            if create.snapshot == nil { prepare(record.id, space: space, requestedBranch: create.branch) }
        } else { acquireRepo(record.id, create) }
    }

    /// Full: nothing is kept; the sender decides again when anything changes. Preparing dispatches take admission slots, but only
    /// running ones are included in the report.
    private func fullAnswer(_ create: FleetDispatchCreate, from sender: UUID) -> FleetDispatchRecord {
        var full = FleetDispatchRecord(id: create.dispatchID, kind: create.kind, parentAgentID: create.from.agentID, parentHostID: sender,
                                       parentHostName: create.from.hostName, targetHostID: hostID, targetHostName: hostName(),
                                       state: .waitingRoom, title: create.title, task: "", repoKey: create.repoKey, createdAt: now)
        if let work = create.orchestratorWork {
            full.orchestratorWork = work
            full.workerDependency = create.workerDependency
            full.workerRevision = 0
            full.commitSHA = create.commitSHA
            full.model = create.model
            full.thinking = create.thinking
        }
        full.hostRunningDispatches = inbound.values.count { $0.record.state == .running }
        return full
    }

    func beginWork(_ id: UUID) { working[id, default: 0] += 1 }

    func endWork(_ id: UUID) {
        if let count = working[id], count > 1 { working[id] = count - 1 } else { working[id] = nil }
    }

    /// Fetch, the branch, the worktree and the thread: off the server queue, with each step's outcome
    /// written to the record and pushed to the sender.
    func prepare(_ id: UUID, space: Space, requestedBranch: String?) {
        guard let entry = inbound[id] else { return }
        let record = entry.record
        let thinking: ThinkingLevel?
        do { thinking = try Self.thinkingLevel(record.thinking) }
        catch { return failInbound(id, FleetDispatchCode.invalid, "Unknown reasoning level.") }
        let repo = space.path
        let snapshot = snapshotsIn[id]
        // A transfer that was only the repository carries no edits: the worktree is made as for a dispatch with none.
        let carried = snapshot?.header.repoOnly == true ? nil : snapshot
        let bundleFile = snapshot?.header.repoOnly == true ? snapshot?.header.bundle.map { blobs.url($0.hash).path } : nil
        let exact = record.start?.branch != nil || record.kind == .move
        // A move's thread already runs on a harness and a model: whether this Mac can start that one is asked before anything is built,
        // so a Mac that can't refuses while the thread is still its sender's.
        let moving = record.kind == .move ? entry.handoff : nil
        let admit = host.admit
        beginWork(id)
        Task.detached { [weak self] in
            defer { self?.queue.async { [weak self] in self?.endWork(id) } }
            if record.orchestratorWork != nil {
                guard let listing = self?.host.workerModels(), Self.supportsWorker(record, listing: listing),
                      FleetRepoKeys.key(folder: repo) == record.repoKey,
                      case .success(let pin) = FleetDispatchGit.pin(cwd: repo), pin.subdir == nil else {
                    self?.queue.async { self?.failInbound(id, FleetDispatchCode.hostNotReady, "Repository, harness, model or effort unavailable") }
                    return
                }
            }
            if let moving, let model = moving.model?.fleetNonEmpty {
                let asked = (moving.engine ?? .pi).rawValue + ":" + model
                // Its level is what it was left at, which the taking Mac fits to the model: only the model is asked for.
                if let problem = await admit(asked, nil) {
                    let refusal = Self.launchRefusal(problem, model: asked)
                    self?.queue.async { self?.failInbound(id, refusal.code, refusal.detail) }
                    return
                }
            }
            // A thread started on `origin/<base>` starts at that ref as this Mac has it once it has asked origin for it (a thread started from a
            // local branch, or whose base this Mac can't see, starts at the commit the sender had).
            var startPoint = record.commitSHA
            var baseResolved = false
            if record.kind == .userThread, record.start?.place == .newWorktree, let base = record.start?.base, base.hasPrefix("origin/") {
                GitWorktree.fetchPicked(repo: repo, base: base, fetchFirst: true)
                if FleetDispatchGit.run(["rev-parse", "--verify", "--quiet", "\(base)^{commit}"], in: repo)?.status == 0 { startPoint = base; baseResolved = true }
            }
            // The commit has to be here: origin's, already in the repo, or in the bundle that came for it. (A snapshot's own steps make it
            // present, from its bundle too.)
            var madeRefs = false
            if carried == nil, !baseResolved, let sha = record.commitSHA {
                var has = FleetDispatchGit.hasCommit(sha, in: repo, fetching: record.workerDependency == nil)
                if !has, let bundleFile {
                    madeRefs = true
                    FleetRepoClone.fetchBundle(bundleFile, into: repo, id: id)
                    has = FleetDispatchGit.hasCommit(sha, in: repo, fetching: false)
                }
                if !has {
                    if madeRefs { FleetRepoClone.dropBundleRefs(from: repo, id: id) }
                    self?.queue.async { self?.failInbound(id, FleetDispatchCode.commitUnreachable, nil) }
                    return
                }
            }
            defer { if madeRefs { FleetRepoClone.dropBundleRefs(from: repo, id: id) } }
            guard let self else { return }
            let branch: String
            if let early = snapshot?.branch {
                branch = await early.value
            } else {
                branch = self.claimedBranches.claim {
                    FleetDispatchGit.branchName(title: record.title, requested: requestedBranch, dispatchID: id, repo: repo, claimed: $0, exact: exact)
                }
            }
            defer { self.claimedBranches.release(branch) }
            // Written before the worktree exists, so a retry agrees on the name.
            guard await self.queue.run({ self.named(id, branch: branch) }) else { return }
            // The snapshot's worktree is built and checked against the sender's digest here; nothing starts in it before that.
            var built: FleetSnapshotApply.Applied?
            if let snapshot = carried, let manifest = snapshot.manifest {
                let indexes = await self.queue.run { self.indexService?.indexes() ?? [] }
                var apply = FleetSnapshotApply(.init(id: id, repo: repo, base: space.worktreeBase, branch: branch, header: snapshot.header, manifest: manifest,
                                                     blobs: self.blobs, spares: self.spares, indexes: indexes, began: snapshot.began, prelude: snapshot.events))
                switch apply.run() {
                case .failure(let failure):
                    self.queue.async { self.failInbound(id, failure.code, failure.detail) }
                    return
                case .success(let applied):
                    built = applied
                    await self.queue.run { self.applied(id, applied) }
                }
            }
            // A move starts no thread: the worktree waits for the sender to hand the thread over.
            if record.kind == .move {
                guard let built else {
                    self.queue.async { self.failInbound(id, FleetDispatchCode.snapshotFailed, "a move carries a worktree") }
                    return
                }
                self.queue.async { self.staged(id, space: space, worktree: built.path, branch: branch, madeRef: built.madeRef) }
                return
            }
            let path = built?.path ?? GitWorktree.destination(repo: repo, branch: branch)
            let candidates = FleetDispatchGit.buildOutputNames.filter {
                !FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent($0).path)
            }
            var request = await self.queue.run {
                self.inbound[id]?.cleanupCandidates = candidates
                return self.threadRequest(for: record, thinking: thinking, branch: branch, space: space, worktree: built?.path, startPoint: startPoint)
            }
            // Stopped while the worktree was being built: no thread starts, and the worktree goes.
            guard await self.queue.run({ self.readyToLaunch(id, space: space) }) else {
                if let built { FleetSnapshotApply.discard(repo: repo, worktree: built.path, branch: branch, ref: built.madeRef ? id : nil) }
                return
            }
            if let dependency = record.workerDependency, !dependency.verified(in: repo) {
                self.queue.async { self.failInbound(id, FleetDispatchCode.invalid, "Worker branch changed or result unavailable") }
                return
            }
            if record.orchestratorWork != nil {
                guard let reserved = await self.queue.run({ self.reserveWorker(id, space: space) }) else { return }
                request.agentID = reserved
            }
            let reserved = request.agentID
            var outcome = await self.host.createThread(request)
            // Design pieces go with the task as its first message, from this Mac's copy of the fleet's designs, once pi serves.
            if case .success(let agent) = outcome, agent.refused == nil, !record.designReferences.isEmpty {
                do {
                    try await self.host.sendDesignReferences(agent.agentID, Self.prompt(for: record, branch: branch), record.designReferences)
                } catch {
                    await self.queue.run {
                        if record.orchestratorWork == nil {
                            let before = self.inbound[id]
                            if !self.noteCreatedThread(id, agent.agentID), let before { self.inbound[id] = before }
                        }
                        self.host.terminateThread(agent.agentID)
                    }
                    let reason = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                    outcome = .failure(FleetStartFailure(message: "The thread started, but its design pieces didn't go: \(reason)"))
                }
            }
            if let built, case .failure = outcome {
                FleetSnapshotApply.discard(repo: repo, worktree: built.path, branch: branch, ref: built.madeRef ? id : nil)
            }
            self.queue.async {
                if let reserved, !self.workerCreated(id, reserved: reserved, outcome: outcome) { return }
                self.prepared(id, outcome)
            }
        }
    }

    /// The worktree passed its digest: how long the file part took, and what it did.
    private func applied(_ id: UUID, _ applied: FleetSnapshotApply.Applied) {
        guard inbound[id]?.record.state == .preparing else { return }
        inbound[id]?.record.fileMillis = applied.fileMillis
        applyStats[id] = applied.stats
        save()
    }

    private func named(_ id: UUID, branch: String) -> Bool {
        guard inbound[id]?.record.state == .preparing else { return false }
        inbound[id]?.record.branch = branch
        guard commitLedger(.inbound(id)) else {
            failInbound(id, Self.writeRefusal.code, Self.writeRefusal.message)
            return false
        }
        return true
    }

    private func threadRequest(for record: FleetDispatchRecord, thinking: ThinkingLevel?, branch: String, space: Space, worktree: String? = nil, startPoint: String? = nil) -> RemoteCreateAgentRequest {
        var request = RemoteCreateAgentRequest(
            spaceID: space.id, cwd: space.path, model: record.model, thinking: thinking,
            // With design pieces, the task goes with them once pi serves (`FleetDispatchHost.sendDesignReferences`).
            initialPrompt: record.designReferences.isEmpty ? Self.prompt(for: record, branch: branch) : nil, worktreeBranch: branch, worktreeBase: startPoint ?? record.commitSHA,
            // It starts at its pinned commit, or at the base ref the person chose (already fetched); one from an older sender, with no
            // commit, starts where this Mac's Settings ▸ Worktrees say.
            worktreeFetchFirst: (startPoint ?? record.commitSHA) == nil ? nil : false)
        // A snapshot's worktree is already made: the thread works in it.
        if record.orchestratorWork != nil { request.requiredReviewHead = record.commitSHA }
        request.worktreePath = worktree
        request.name = record.title
        request.subdirectory = record.subdir
        request.dispatchedFrom = DispatchedFrom(hostID: record.parentHostID, hostName: record.parentHostName, agentID: record.parentAgentID,
                                                agentTitle: record.parentTitle, dispatchID: record.id, at: record.createdAt,
                                                depth: record.parentAgentID == nil ? 0 : (record.parentDepth ?? 0) + 1)
        request.dispatchedFrom?.orchestratorWork = record.orchestratorWork
        // A loop's step runs as that loop's automation agent: its step's tool, and nothing that starts other loops or sends work on.
        if record.kind == .loopStep, let step = record.loopStep {
            request.automationOrigin = AutomationOrigin(automationID: step.automationID, trigger: record.title, loopStep: step.ref)
        }
        return request
    }

    /// What the thread is asked and where it starts.
    static func prompt(for record: FleetDispatchRecord, branch: String) -> String {
        if record.orchestratorWork != nil { return record.task }
        if record.kind == .loopStep {
            return record.task + FleetDispatchProtocol.promptSeparator + "the loop \(record.parentTitle) on \(record.parentHostName) to do the step above. "
                + "You start on \(branch). Report with your step's tool: the report goes back to \(record.parentHostName)."
        }
        let sender = record.kind == .userThread || record.parentTitle.isEmpty ? "the person" : record.parentTitle
        let tail = record.kind == .userThread ? "" : " Your last message goes back to whoever sent you."
        return record.task + FleetDispatchProtocol.promptSeparator + "\(sender) on \(record.parentHostName) to do the task above. "
            + "You start on \(branch); commit and push (git push -u origin \(branch)) unless the task names another branch." + tail
    }

    /// The thread is made, or wasn't. Made, the dispatch goes on preparing until that start of its engine says it took the work
    /// (`startupChanged`): a thread that exists is not yet one that runs.
    func prepared(_ id: UUID, _ outcome: Result<FleetStartedThread, FleetStartFailure>) {
        snapshotsIn[id] = nil
        guard var entry = inbound[id], entry.record.state == .preparing else {
            // Cancelled while it was being made: the thread that came out of it is stopped. Name it on the
            // receipt with its launch markers, so a local Stop proves its exit instead of assuming the signal
            // landed, or stalling for markers that never come.
            if case .success(let started) = outcome {
                let agent = started.agentID
                // Already adopted (named and signalled) by the stop: do not signal it again.
                if inbound[id]?.record.remoteAgentID != agent { host.terminateThread(agent) }
                if inbound[id]?.record.orchestratorWork == nil { _ = noteCreatedThread(id, agent) }
            }
            return
        }
        switch outcome {
        case .success(let started):
            entry.record.remoteAgentID = started.agentID
            entry.record.clone = nil
            entry.worktree = host.threadFacts(started.agentID)?.worktree
            entry.record.updatedAt = now
            // The sender hears there is a thread now, still preparing: what it sends it from here on is that thread's to answer.
            entry.unsent = true
            inbound[id] = entry
            save()
            pushPending()
            guard let updates = started.startup else {
                // No engine started for it: the thread keeps its place here and says why.
                if let refused = started.refused, host.threadFacts(started.agentID)?.stopProblem == nil {
                    return failRun(id, entry, message: refused.split(whereSeparator: \.isNewline).joined(separator: " "))
                }
                return threadStarted(id)
            }
            let (agent, session) = (started.agentID, started.sessionID)
            Task { [weak self] in
                for await status in updates {
                    guard let self else { return }
                    await self.queue.run { self.startupChanged(id, agent: agent, session: session, status) }
                }
            }
        case .failure(let error):
            // No thread was made. A model this Mac can't start is said as that, never as a worktree that failed.
            let refusal = error.problem.map { Self.launchRefusal($0, model: entry.record.model) }
            entry.record.state = .failed
            entry.record.failure = refusal?.code ?? FleetDispatchCode.snapshotFailed
            entry.record.failureDetail = refusal?.detail ?? String(error.message.prefix(300))
            entry.record.updatedAt = now
            entry.unsent = true
            inbound[id] = entry
            save()
            pushPending()
        }
    }

    /// One start of a dispatched thread's engine said where it stands (`AgentStartupReceipt.Status`, in order). The dispatch runs once
    /// the engine took its first message; a start that failed, timed out or exited is a failed dispatch whose
    /// thread stays for Retry; one a person stopped is a stopped dispatch. Nothing here starts the engine again.
    func startupChanged(_ id: UUID, agent: AgentID, session: SessionID? = nil, _ status: AgentStartupReceipt.Status) {
        guard let entry = inbound[id], entry.workerStop == nil, entry.record.remoteAgentID == agent, entry.record.kind != .move else { return }
        let preparing = entry.record.state == .preparing
        switch status {
        case .pending, .needsInput:
            // Input can still be cancelled. It isn't proof the opening was taken.
            return
        case .ready, .working:
            if preparing { threadStarted(id, confirmedWorking: status == .working) }
        case .handled:
            // No model turn followed this command. Any assistant text in history
            // belongs to an earlier turn, not to the sender's task.
            guard preparing else { return }
            let facts = host.threadFacts(agent)
            if let problem = facts?.stopProblem { return failStoppedRun(id, entry, problem: problem) }
            var started = entry
            started.record.state = .running
            finishRun(id, started, facts: facts, handledCommand: true)
        case .failed(let reason):
            guard preparing || (entry.record.state == .running && entry.expectsResult) else { return }
            let facts = host.threadFacts(agent)
            if let problem = facts?.stopProblem { return failStoppedRun(id, entry, problem: problem) }
            // A start that couldn't confirm its opening isn't a dead engine: one seen working took the task, and its turn says the
            // rest. Nothing here stops the engine or sends the task again.
            if preparing, facts?.alive == true, facts?.status == .working { return threadStarted(id) }
            failRun(id, entry, message: reason)
        case .cancelled:
            guard preparing else { return }
            let facts = host.threadFacts(agent)
            if let problem = facts?.stopProblem { return failStoppedRun(id, entry, problem: problem) }
            // Another start took this one's place (Retry on this Mac): the thread goes on, and its turns say the rest. This start
            // stopped by a person, with or without its process, is a stopped dispatch: nothing will take the task.
            if facts?.alive == true, let current = facts?.sessionID, current != session { return threadStarted(id) }
            var stopped = entry
            stopped.record.state = .cancelled
            stopped.record.updatedAt = now
            stopped.expectsResult = false
            stopped.unsent = true
            inbound[id] = stopped
            save()
            pushPending()
        }
    }

    /// The dispatched thread's engine runs: the sender hears `running`, and what the thread has already done is taken up.
    private func threadStarted(_ id: UUID, confirmedWorking: Bool = false) {
        guard var entry = inbound[id], entry.record.state == .preparing, let agent = entry.record.remoteAgentID else { return }
        var settledAgent: AgentID?
        entry.record.state = .running
        if let facts = host.threadFacts(agent) {
            entry.worktree = facts.worktree
            // Its exit can precede this callback.
            if let problem = facts.stopProblem { return failStoppedRun(id, entry, problem: problem) }
            entry.record.activity = Self.activity(facts, worker: entry.record.orchestratorWork != nil)
            // Opening pi can report a turn before its start is heard here.
            entry.startedWorking = confirmedWorking || facts.status == .working || facts.status == .done
            if facts.status == .done { settledAgent = agent }
        }
        entry.acceptedAt = now
        entry.record.updatedAt = now
        entry.unsent = true
        inbound[id] = entry
        // Only the inbound receipt gates a worker launch: an unrelated outbound write
        // failure must not cause the running receipt to be abandoned.
        if !commitLedger(.inbound(id)), entry.workerLaunch != nil {
            return requestWorkerStop(id, reason: .launchFailed)
        }
        pushPending()
        if let settledAgent { agentStatusChanged(settledAgent, .done) }
    }

    /// What the sender is told when this Mac's own check refuses the model a thread was to start on (`LaunchInventory.Problem`): the
    /// model isn't here, or the Mac isn't ready for it and why, in a few words. Never prose from a probe, which can hold account data.
    static func launchRefusal(_ problem: LaunchInventory.Problem, model: String?) -> (code: String, detail: String) {
        let harness = model.flatMap { AgentEngine.parseLaunch($0).engine?.rawValue } ?? "its harness"
        switch problem {
        case .unavailable, .noModels:
            // pi's own model is named as every Mac lists it, bare.
            let named = model.map { asked in AgentEngine.parseLaunch(asked).engine == .pi ? AgentEngine.parseLaunch(asked).model : asked }
            return (FleetDispatchCode.modelMissing, named ?? "for it")
        case .disabled: return (FleetDispatchCode.hostNotReady, "\(harness) is switched off there")
        case .notInstalled, .unknownHarness: return (FleetDispatchCode.hostNotReady, "\(harness) isn't installed there")
        case .incompatible: return (FleetDispatchCode.hostNotReady, "\(harness) can't run this kind of thread")
        case .checking: return (FleetDispatchCode.hostNotReady, "its sign-in couldn't be verified")
        case .ambiguous: return (FleetDispatchCode.hostNotReady, "several harnesses offer the model")
        case .unknownThinking, .unsupportedThinking: return (FleetDispatchCode.hostNotReady, "the model's reasoning level")
        case .invalidModel, .conflictingHarness: return (FleetDispatchCode.hostNotReady, "the model needs provider/model")
        }
    }

    func failInbound(_ id: UUID, _ code: String, _ detail: String?) {
        dropSnapshot(id)
        guard var entry = inbound[id], entry.workerStop == nil, entry.record.state == .preparing else { return }
        entry.record.clone = nil
        entry.record.state = .failed
        entry.record.failure = code
        entry.record.failureDetail = detail
        entry.record.updatedAt = now
        entry.unsent = true
        inbound[id] = entry
        save()
        pushPending()
    }

    static func folderExists(_ path: String) -> Bool {
        SessionServer.folderExists(path)
    }

    // MARK: Control

    /// `fleetDispatchControl` from `sender`, which must be the Mac that sent the dispatch.
    func control(_ id: UUID, _ control: FleetDispatchControl, from sender: UUID,
                 reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        if let pending = pendingCreates[id] {
            guard pending.sender == sender else {
                return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "That Mac has no such dispatch.")))
            }
            if control == .cancel {
                pendingCreates[id]?.cancelled = true
                pendingCreates[id]?.cancelReplies.append(reply)
            } else {
                pendingCreates[id]?.queuedControls.append((control, sender, reply))
            }
            return
        }
        // Polls never force a write. They see only the last published state,
        // even while a newer worker revision is waiting for disk recovery.
        guard var entry = savedInbound[id], entry.record.parentHostID == sender else {
            if savedInbound[id] == nil, !inboundReadable || !retiredIndexReadable {
                return reply(.failure(Self.writeRefusal))
            }
            return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "That Mac has no such dispatch.")))
        }
        if control != .status {
            guard let current = inbound[id], current.record.parentHostID == sender else {
                return reply(.failure(Self.writeRefusal))
            }
            if control != .cancel, current.record != entry.record {
                guard control == .commit, entry.record.kind == .move, current.record.kind == .move else {
                    return reply(.failure(Self.writeRefusal))
                }
                // A repeated handover retries the receipt, never the adoption. While disk
                // is unavailable, even an older sender must see a move still in progress.
                guard commitLedger(.inbound(id)) else { return reply(.success(entry.record)) }
            }
            entry = current
        }
        if entry.record.orchestratorWork != nil, control != .status, control != .cancel {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        // A worker that crossed the durable launch barrier needs a verified stop before
        // cancellation can settle. A worker with no reservation still follows ordinary Stop.
        if entry.record.orchestratorWork != nil, entry.workerLaunch != nil || entry.workerStop != nil ||
            control != .cancel || !entry.record.state.isLive {
            guard entry.record.targetHostID == hostID, entry.record.parentAgentID != nil else {
                return reply(.failure(Self.workerOwnershipRefusal))
            }
            if control == .cancel, entry.workerStop != nil || entry.record.state.isLive ||
                (entry.record.state != .cancelled && entry.workerLaunch?.marker != nil) {
                return requestWorkerStop(id, reason: .cancel, reply: reply)
            }
            // A stop waiting for disk or process exit must never be reported as live.
            guard entry.workerStop == nil, inbound[id]?.workerStop == nil else {
                return reply(.failure(Self.workerStopPending))
            }
            if control == .cancel {
                inbound[id]?.cancelledBySender = true
                inbound[id]?.unsent = false
                return replyAfterCommit(id, reply: reply)
            }
        }
        switch control {
        case .worker, .workerFact:
            return reply(.failure(.init(code: "forbidden", message: "Requires a live worker link.")))
        case .status:
            // Polling must not write the inbound log or mask the next status push.
            if entry.record.state == .running, let agent = entry.record.remoteAgentID, let facts = host.threadFacts(agent) {
                entry.record.activity = consultations[id]?.published == true ? "consulting" : Self.activity(facts, worker: entry.record.orchestratorWork != nil)
                entry.record.lastThreadEventAt = facts.lastThreadEventAt
            }
            reply(.success(entry.record))
        case .commit:
            commitInbound(id, from: sender, reply: reply)
        case .close:
            closeInbound(id, entry, reply: reply)
        case .rename(let name):
            if entry.record.state == .preparing { return reply(.failure(.init(code: "starting", message: "The dispatch is still being prepared."))) }
            guard entry.record.kind == .agentDispatch, entry.record.closeReport == nil,
                  !closingThreads.contains(id), let agent = entry.record.remoteAgentID else {
                return reply(.failure(.init(code: "not_running", message: "That dispatch has no thread to rename.")))
            }
            if entry.record.movedOn != nil || host.state().agents.contains(where: { $0.id == agent && $0.movedTo != nil }) {
                return reply(.failure(.init(code: "not_running", message: "That dispatch's thread has moved to another Mac.")))
            }
            host.renameThread(agent, name) { [weak self] result in
                switch result {
                case .failure(let refusal): reply(.failure(refusal))
                case .success(let name):
                    guard let self, var current = self.inbound[id] else {
                        return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "That Mac has no such dispatch.")))
                    }
                    current.record.title = name
                    current.record.titleRevision = (current.record.titleRevision ?? 0) &+ 1
                    current.record.updatedAt = self.now
                    current.unsent = true
                    self.inbound[id] = current
                    self.replyAfterCommit(id, reply: reply)
                    self.pushPending()
                }
            }
        case .cancel:
            // The answer carries the record, so it isn't pushed too: a sender that has moved the work on would refuse the push for good.
            guard entry.record.state.isLive else {
                entry.cancelledBySender = true
                entry.unsent = false
                inbound[id] = entry
                return replyAfterCommit(id, reply: reply)
            }
            // A move whose thread is starting is the sender's to finish: it handed over, so a cancel can only be a stale one.
            if entry.record.kind == .move, entry.record.move?.stage == .starting { return replyAfterCommit(id, reply: reply) }
            let previous = entry
            entry.record.state = .cancelled
            entry.record.updatedAt = now
            entry.expectsResult = false
            entry.unsent = false
            entry.cancelledBySender = true
            entry.record.clone = nil
            inbound[id] = entry
            guard commitLedger(.inbound(id)), let receipt = savedInbound[id] else {
                inbound[id] = previous
                if previous.record.orchestratorWork != nil { workerReceipts[id] = previous.record }
                return reply(.failure(Self.writeRefusal))
            }
            if previous.record.kind == .move { discardStaged(previous) }
            dropSnapshot(id)
            // A clone that is running ends and takes its folder with it (`cloneEnded`).
            clones[id]?.cancel()
            if let agent = entry.record.remoteAgentID { host.terminateThread(agent) }
            reply(.success(receipt.record))
        case .message(let text, let delivery):
            // A thread that is made and whose engine hasn't taken its task answers for itself: starting, or stopped.
            if entry.record.state == .preparing, entry.record.remoteAgentID == nil {
                return reply(.failure(.init(code: "starting", message: "The dispatch is still being prepared.")))
            }
            guard !closingThreads.contains(id), entry.record.closeReport == nil,
                  let agent = entry.record.remoteAgentID, [.preparing, .running, .delivering, .done].contains(entry.record.state),
                  let before = host.threadFacts(agent) else {
                return reply(.failure(.init(code: "not_running", message: "That dispatch has no thread to message (it is \(entry.record.state.rawValue)).")))
            }
            let message = host.messageThread
            Task.detached { [weak self] in
                let sent = await message(agent, text, delivery == .steer ? .steer : .followUp)
                self?.queue.async {
                    guard let self, var entry = self.inbound[id] else { return }
                    guard !self.closingThreads.contains(id), entry.record.state != .cancelled, sent != .refused else {
                        return reply(.failure(.init(code: "not_running", message: "The thread didn't take the message.")))
                    }
                    if sent == .starting {
                        return reply(.failure(.init(code: "starting", message: "The thread is still starting. Send it again in a moment.")))
                    }
                    // A finished dispatch starts a new run on the same thread, and that run's end is a new result.
                    entry.record.state = .running
                    entry.expectsResult = true
                    entry.finishingRun = nil
                    let current = self.host.threadFacts(agent)
                    entry.record.activity = current.map { Self.activity($0, worker: entry.record.orchestratorWork != nil) }
                    entry.startedWorking = current?.status == .working || current?.status == .blocked
                    entry.acceptedAt = self.now
                    entry.record.resultText = nil
                    entry.record.resultBranchFacts = nil
                    entry.record.updatedAt = self.now
                    entry.unsent = true
                    let settled = current?.completedAt != nil && current?.completedAt != before.completedAt
                    self.inbound[id] = entry
                    // Publish the running acknowledgement before a very short
                    // follow-up can replace it with its terminal receipt.
                    self.replyAfterCommit(id, reply: reply)
                    if let problem = current?.stopProblem, !settled {
                        return self.failStoppedRun(id, entry, problem: problem)
                    }
                    self.pushPending()
                    if let current, settled && (current.status == .done || current.stopProblem != nil) {
                        self.finishRun(id, entry, facts: current)
                    }
                }
            }
        }
    }

    private func replyAfterCommit(_ id: UUID, reply: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard commitLedger(.inbound(id)), let receipt = savedInbound[id] else { return reply(.failure(Self.writeRefusal)) }
        reply(.success(receipt.record))
    }

    private func closeInbound(_ id: UUID, _ entry: Inbound, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        if entry.record.closeReport != nil { return reply(.success(entry.record)) }
        guard entry.record.kind == .agentDispatch, !entry.record.state.isLive, entry.record.movedOn == nil,
              let agent = entry.record.remoteAgentID, host.threadFacts(agent) != nil else {
            return reply(.failure(.init(code: "not_settled", message: "No settled dispatch thread to close on this Mac.")))
        }
        guard closingThreads.insert(id).inserted else {
            return reply(.failure(.init(code: "closing", message: "Close is already in progress. Try again to check.")))
        }
        let path = entry.worktree
        let branch = entry.record.branch
        // Older records cannot prove which build folders arrived in a snapshot; close the thread but keep those files.
        let candidates = entry.cleanupCandidates ?? []
        let close = host.closeThread
        Task.detached { [weak self] in
            let result: Result<String, FleetDispatchRefusal>
            do {
                let stopped = try await close(agent, id)
                let cleaned = stopped.allowsBuildCleanup ? path.flatMap { path in branch.map { FleetDispatchGit.cleanBuildOutput(worktree: path, branch: $0, names: candidates) } } : nil
                let processes = stopped.summary + (stopped.allowsBuildCleanup ? "" : " Build output kept.")
                let bytes = cleaned?.bytes ?? 0
                let detail = cleaned.flatMap { $0.removed.isEmpty ? nil : " Removed \($0.removed.joined(separator: ", "))." } ?? ""
                let count = path.flatMap { FleetDispatchGit.uncommittedFiles(worktree: $0) }.map { $0.modified + $0.untracked }
                result = .success("Thread removed. \(processes) \(bytes) allocated bytes freed from build output.\(detail) \(Self.closeCheckoutReport(count))")
            } catch let refusal as FleetDispatchRefusal {
                result = .failure(refusal)
            } catch {
                result = .failure(.init(code: "close_failed", message: error.localizedDescription))
            }
            self?.queue.async {
                guard let self else { return }
                self.closingThreads.remove(id)
                switch result {
                case .failure(let refusal): reply(.failure(refusal))
                case .success(let report):
                    guard var current = self.inbound[id] else {
                        return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "That Mac has no such dispatch.")))
                    }
                    current.record.closeReport = report
                    current.record.remoteAgentID = nil
                    self.inbound[id] = current
                    self.replyAfterCommit(id, reply: reply)
                }
            }
        }
    }

    static func closeCheckoutReport(_ count: Int?) -> String {
        let kept = "Kept the checkout, branches, and saved conversation"
        let output = "unverified output was left alone."
        guard let count else { return "\(kept); \(output) Could not check the checkout for uncommitted work." }
        guard count > 0 else { return "\(kept); \(output)" }
        return "\(kept), including \(count) uncommitted \(count == 1 ? "file" : "files") in the checkout; \(output) Counts include any edits sent with the dispatch."
    }

    static func activity(_ facts: FleetThreadFacts, worker: Bool = false) -> String {
        // Never archive a worker's dialog text or feed it into the lead's instructions.
        if worker && facts.status == .blocked { return "waiting on you" }
        return switch facts.status {
        case .working: "working"
        case .blocked: facts.waitingOn.map { "waiting on you: \($0)" } ?? "waiting on you"
        case .idle, .done: "idle"
        }
    }

    // MARK: The thread

    /// A thread's status changed. A dispatched thread that finishes its first run (or the run a message started)
    /// with nothing queued has a result to send back.
    func agentStatusChanged(_ agentID: AgentID, _ status: AgentStatus) {
        moveAgentStatusChanged(agentID, status)
        guard let (id, found) = inbound.first(where: { $0.value.workerStop == nil && $0.value.record.remoteAgentID == agentID && $0.value.record.state == .running }) else { return }
        var entry = found
        if status == .done, entry.expectsResult, entry.startedWorking {
            return finishRun(id, entry, facts: host.threadFacts(agentID))
        }
        if status == .working || status == .blocked { entry.startedWorking = true }
        if consultations[id]?.published == true { entry.record.activity = "consulting" }
        else if let facts = host.threadFacts(agentID) { entry.record.activity = Self.activity(facts, worker: entry.record.orchestratorWork != nil) }
        guard entry != found else { return }
        entry.record.updatedAt = now
        entry.unsent = entry.unsent || entry.record.activity != found.record.activity
        inbound[id] = entry
        save()
        pushPending()
    }

    /// A turn can end while nothing is listening (a build that takes over reads its agents' output before the fleet starts), and the process
    /// can be replaced while a result is being read: what a running dispatch's thread has already done is taken up once the records are in,
    /// and again for a thread (`only`) that serves after that, since its last message can't be read before.
    func takeUpEndedRuns(of only: AgentID? = nil) {
        guard !stopped else { return }
        for (id, found) in inbound where found.workerStop == nil && found.record.state == .running && found.record.kind != .move && found.record.movedOn == nil
            && (only == nil || found.record.remoteAgentID == only) {
            guard let agent = found.record.remoteAgentID, liveMove(of: agent) == nil, let facts = host.threadFacts(agent) else { continue }
            var entry = found
            // Only a result or a move that was cut off leaves a running dispatch expecting nothing.
            entry.expectsResult = true
            if let completed = facts.completedAt, completed > entry.acceptedAt { entry.startedWorking = true }
            inbound[id] = entry
            if let problem = facts.stopProblem {
                failStoppedRun(id, entry, problem: problem)
            } else if facts.status == .done, entry.startedWorking, facts.served {
                finishRun(id, entry, facts: facts)
            }
        }
    }

    /// The thread settled: read its last message and its branch, keep them on the record, and push them.
    private func finishRun(_ id: UUID, _ found: Inbound, facts: FleetThreadFacts?, handledCommand: Bool = false) {
        // A loop step waiting on its helpers may still report: `endHelperHold` comes back to it. One that has reported is over,
        // whatever its helpers do.
        if found.record.kind == .loopStep, facts?.waitingOnHelpers == true, found.record.loopReport?.answersStep != true { return }
        if let failure = facts?.failure { return failRun(id, found, message: failure.message) }
        var entry = found
        entry.expectsResult = false
        let token = UUID()
        entry.finishingRun = token
        inbound[id] = entry
        let text = handledCommand ? "" : entry.record.remoteAgentID.flatMap(host.threadResult) ?? ""
        let worktree = facts?.worktree ?? entry.worktree
        let branch = entry.record.branch
        let start = entry.record.commitSHA
        let comparison = entry.record.comparisonBranch ?? entry.record.start?.base.flatMap { base in
            base.hasPrefix("origin/") ? String(base.dropFirst("origin/".count)) : nil
        }
        let worker = entry.record.orchestratorWork != nil
        Task.detached { [weak self] in
            let summary = worker
                ? FleetDispatchGit.workerBranchFacts(worktree: worktree, branch: branch, start: start)
                : branch.map { FleetDispatchGit.branchFacts(worktree: worktree, branch: $0, start: start, comparison: comparison) }
            self?.queue.async {
                guard let self, var entry = self.inbound[id], entry.record.state == .running, entry.finishingRun == token else { return }
                entry.finishingRun = nil
                if worker, summary == nil || summary?.branch != entry.record.branch {
                    entry.record.resultText = nil
                    entry.record.resultBranchFacts = nil
                    return self.failRun(id, entry, message: "Cannot verify the worker's assigned branch and committed head.")
                }
                entry.record.resultText = String(text.prefix(FleetDispatchProtocol.maxResultBytes))
                entry.acknowledgedWorkerRevision = nil
                entry.record.resultBranchFacts = summary
                entry.record.state = .delivering
                entry.record.activity = nil
                entry.record.updatedAt = self.now
                entry.unsent = true
                self.inbound[id] = entry
                self.save()
                self.pushPending()
            }
        }
    }

    /// Unexpected exit is not idle work: the retained thread needs attention on its receiving Mac.
    func agentStopped(_ agent: AgentID, problem: NativeStartProblem, title: String) {
        guard let (id, found) = inbound.first(where: { $0.value.workerStop == nil && $0.value.record.remoteAgentID == agent && $0.value.record.state == .running && $0.value.expectsResult }) else { return }
        failStoppedRun(id, found, problem: problem, title: title)
    }

    private func failStoppedRun(_ id: UUID, _ entry: Inbound, problem: NativeStartProblem, title: String? = nil) {
        let message: String
        if let model = entry.record.model, problem.kind == .notSignedIn {
            message = "The model \(model) is not available on \(hostName())."
        } else if problem.lines.contains(where: { $0.contains("ENOSPC:") || $0.localizedCaseInsensitiveContains("no space left on device") }) {
            message = "No space left on device (ENOSPC)."
        } else {
            message = title ?? problem.title
        }
        failRun(id, entry, message: message.split(whereSeparator: \.isNewline).joined(separator: " "))
    }

    private func failRun(_ id: UUID, _ found: Inbound, message: String?) {
        var entry = found
        entry.expectsResult = false
        entry.record.state = .failed
        entry.record.failure = FleetDispatchCode.turnFailed
        entry.record.failureDetail = message.map { String($0.prefix(300)) }
        entry.record.activity = nil
        entry.record.updatedAt = now
        entry.unsent = true
        inbound[id] = entry
        save()
        pushPending()
    }

    /// A dispatched thread was deleted here: its dispatch ends.
    func agentRemoved(_ agentID: AgentID) {
        moveAgentRemoved(agentID)
        guard let (id, found) = inbound.first(where: { $0.value.record.remoteAgentID == agentID && $0.value.record.state.isLive }) else { return }
        if found.workerLaunch != nil {
            if found.workerStop == nil { requestWorkerStop(id, reason: .interrupted) }
            return
        }
        var entry = found
        entry.record.state = .cancelled
        entry.record.updatedAt = now
        entry.expectsResult = false
        entry.unsent = true
        inbound[id] = entry
        save()
        pushPending()
    }

    // MARK: Telling the sender

    /// Pushes what each Mac hasn't heard: a change of state, and a result it has to acknowledge. What can't go
    /// now goes when the link is back (`linkChanged`).
    func pushPending() {
        guard !stopped else { return }
        // Retry dirty receipts once per pass, not one full write per dispatch.
        if inbound.contains(where: { id, entry in
            entry.workerStop == nil && (entry.unsent || entry.record.state == .delivering) && savedInbound[id] != entry
        }) { save() }
        for (id, entry) in inbound where entry.workerStop == nil && (entry.unsent || entry.record.state == .delivering) {
            guard !pushing.contains(id), savedInbound[id] == entry else { continue }
            let sender = entry.record.parentHostID
            let record = entry.record
            let finish: @Sendable (Bool) -> Void = { [weak self] delivered in
                self?.queue.async {
                    guard let self else { return }
                    self.pushing.remove(id)
                    guard delivered, var current = self.inbound[id] else { return self.scheduleEvaluation() }
                    // An acknowledgment covers the record we sent, not a later update with the same timestamp.
                    if current.workerStop == nil, current.record == record {
                        // The result frame carries no title. Follow it with the renamed record.
                        current.unsent = record.state == .delivering && record.titleRevision != nil
                        if record.state == .delivering {
                            if record.orchestratorWork != nil { current.acknowledgedWorkerRevision = record.workerRevision }
                            current.record.state = .done
                        }
                    }
                    // A thread that moved on is reported to its sender once, and this Mac has nothing more to follow.
                    if record.movedOn != nil, current.record.movedOn != nil { current.record.state = .done }
                    self.inbound[id] = current
                    self.save()
                    // A consultation can open or close while the previous W receipt is in flight.
                    if current.record.orchestratorWork != nil, current.unsent, current.record != record { self.pushPending() }
                }
            }
            if sender == hostID {
                pushing.insert(id)
                queue.async { [weak self] in
                    guard let self else { return }
                    let accepted = self.receivePush(record, from: self.hostID)
                    finish(accepted)
                }
            } else if let link = client(sender) {
                pushing.insert(id)
                Task {
                    do {
                        if record.orchestratorWork == nil, record.state == .delivering, let text = record.resultText {
                            try await link.fleetDispatchResult(id, text: text, branchFacts: record.resultBranchFacts, loopReport: record.loopReport)
                        } else {
                            try await link.fleetDispatchChanged(record)
                        }
                        finish(true)
                    } catch {
                        finish(false)
                    }
                }
            }
        }
        scheduleEvaluation()
    }

    /// A push to this very Mac (a dispatch that stayed here): the sender side takes it as a peer's.
    private func receivePush(_ record: FleetDispatchRecord, from peer: UUID) -> Bool {
        if record.orchestratorWork == nil, record.state == .delivering, let text = record.resultText {
            return result(record.id, text: text, facts: record.resultBranchFacts, loopReport: record.loopReport, from: peer)
        }
        return changed(record, from: peer)
    }
}
