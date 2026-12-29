import Foundation
import ShepherdCore
import ShepherdProtocol

/// What the person does about dispatches from this Mac's app (`FleetAction.sendThread`, `retryDispatch`,
/// `cancelDispatch`; server queue): start a thread on the Mac Auto picks, and decide what becomes of a dispatch that
/// waits, is held or wasn't sent. A thread the person starts is a `userThread` dispatch: no parent thread, its result
/// is the thread.
extension FleetDispatch {
    /// The code a first placement answers with when the work stays on this Mac: not a failure, the app starts the thread.
    static let keptHere = "kept_here"

    /// Sends a thread from New thread. Answers once the target took it (or was found unable to), at once when it waits, or
    /// with `nil` when the work stays on this Mac (named or chosen by Auto), which the app starts itself as it always did.
    /// `loopStep`: a Goal loop's step (of the loop `loopName`) this Mac places the same way (`FleetDispatchLoop.swift`); its loop
    /// starts it here on `nil`.
    func dispatchUserThread(_ thread: FleetUserThread, loopStep: FleetLoopStep? = nil, loopName: String = "",
                            reply: @escaping (Result<FleetDispatchRecord?, FleetDispatchRefusal>) -> Void) {
        let id = thread.dispatchID
        // A retry of a send that already went answers what it made.
        if let existing = outbound[id] {
            guard commitLedger(.outbound(id)) else { return reply(.failure(Self.writeRefusal)) }
            return reply(.success(stopStatus(existing).summary))
        }
        if let problem = Self.thinkingProblem(thread.thinking) { return reply(.failure(problem)) }
        let task = thread.task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, task.utf8.count <= FleetDispatchProtocol.maxTaskBytes else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "The task is empty or longer than \(FleetDispatchProtocol.maxTaskBytes / 1024) KiB.")))
        }
        // Design pieces travel by name: the Mac that runs the thread sends them from its own copy of the design, as it is there then.
        let references = thread.designReferences.compactMap(DesignReference.init(string:)).map(\.unpinned)
        guard references.count == thread.designReferences.count, references.count <= DesignReferenceRecord.maxPerMessage,
              references.allSatisfy({ $0.host == .local }) else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "A thread another Mac runs starts with at most \(DesignReferenceRecord.maxPerMessage) pieces of this Mac's own designs.")))
        }
        let requested = FleetPlacement.isAuto(thread.host) ? nil : thread.host?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Named for this very Mac: nothing to send, unless the provider of its model is limited and the thread has to wait for that: a
        // dispatch to this Mac holds it as it would hold one to any other.
        let limited = Self.launchProvider(thread.model?.fleetNonEmpty ?? host.defaultModel()).flatMap { pressure.limitRemaining($0) } != nil
        if let requested, requested.lowercased() == hostName().lowercased() || requested.lowercased() == hostID.uuidString.lowercased(), !limited {
            return reply(.success(nil))
        }
        // A space that isn't one of this Mac's, or whose folder is no repository another Mac could find, stays here when Auto chose it and is
        // refused when a Mac was named.
        func unsendable(_ message: String) {
            if requested == nil { reply(.success(nil)) } else { reply(.failure(.init(code: FleetDispatchCode.repoMissing, message: message))) }
        }
        guard let space = host.state().spaces.first(where: { $0.id == thread.spaceID }) else {
            return unsendable("This space is gone.")
        }
        // Where it begins is what the same form would have done here: a new worktree from a base (the project's, when the form says nothing), a
        // new worktree on a branch that exists, or the space's own checkout.
        let start = thread.start ?? FleetThreadStart(place: .newWorktree, base: space.worktreeBase?.fleetNonEmpty)
        var record = FleetDispatchRecord(
            id: id, kind: loopStep == nil ? .userThread : .loopStep, parentHostID: hostID, parentHostName: hostName(), requestedHost: requested, state: .placing,
            title: Self.title(thread.title, task: task), titleGiven: Self.titleGiven(thread.title), task: task, repoKey: space.repoKey ?? "", model: thread.model?.fleetNonEmpty,
            thinking: thread.thinking?.fleetNonEmpty, spaceID: space.id, start: start, fixes: thread.fixes,
            designReferences: references.map(\.string), createdAt: now)
        record.updatedAt = record.createdAt
        record.loopStep = loopStep
        record.parentTitle = loopName
        record.neverSent = true
        outbound[id] = record
        firstPlacements.insert(id)
        save()
        // The commit it starts at is pinned: the base's, the branch's, or the checkout's HEAD; only the last carries the checkout's edits,
        // unpushed commits and ignored files as a snapshot (a local thread there would see them; one on a base or a branch would not). The pin,
        // the origin and the key are read off the queue (git runs).
        let folder = (space.path as NSString).expandingTildeInPath
        let known = space.repoKey
        let prefetching = start.place == .checkout && indexService != nil && (host.settings()?.fleetUncommitted ?? .sendThem) == .sendThem
        Task.detached { [weak self] in
            var rev = "HEAD"
            switch start.place {
            case .checkout: break
            case .newWorktree: rev = start.base?.fleetNonEmpty ?? "HEAD"
            case .existingBranch:
                let name = start.branch?.fleetNonEmpty ?? ""
                let remote = name.hasPrefix("origin/")
                let candidates = remote ? ["refs/remotes/" + name] : ["refs/heads/" + name, "refs/remotes/origin/" + name]
                rev = candidates.first { FleetDispatchGit.run(["show-ref", "--verify", "--quiet", $0], in: folder)?.status == 0 } ?? name
            }
            let pinned = FleetDispatchGit.pin(cwd: folder, rev: rev, prefetchingTree: prefetching)
            let origin = FleetDispatchGit.origin(cwd: folder)
            // A repository with no origin is named by its first commit: another Mac can't clone it, so it is sent the repository itself.
            let key = known ?? FleetRepoKeys.localKey(folder: folder)
            self?.queue.async {
                guard let self, self.outbound[id] != nil else { return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "No such dispatch."))) }
                guard let key, case .success(let pin) = pinned else {
                    self.outbound[id] = nil
                    self.firstPlacements.remove(id)
                    self.save()
                    if case .failure(.unknownRevision) = pinned {
                        return unsendable("\(start.place == .existingBranch ? start.branch ?? "That branch" : start.base ?? "That base") isn't in this Mac's checkout.")
                    }
                    return unsendable("This space's folder isn't a git repository with commits, so no other Mac can find it.")
                }
                self.pins[id] = pin
                self.outbound[id]?.repoKey = key
                self.outbound[id]?.commitSHA = pin.sha
                if start.place == .checkout { self.outbound[id]?.subdir = pin.subdir }
                self.outbound[id]?.origin = origin
                guard self.commitLedger(.outbound(id)) else {
                    self.firstPlacements.remove(id)
                    self.outbound[id] = nil
                    self.pins[id] = nil
                    self.save()
                    return reply(.failure(Self.writeRefusal))
                }
                self.place(id) { [weak self] result in
                    self?.firstPlacements.remove(id)
                    switch result {
                    case .success(let record): reply(.success(record.summary))
                    case .failure(let refusal) where refusal.code == Self.keptHere: reply(.success(nil))
                    case .failure(let refusal): reply(.failure(refusal))
                    }
                }
            }
        }
    }

    /// Sends a dispatch that waits, is held or wasn't sent, to `target` (a Mac's id, this one included) or as it was
    /// asked. A record that failed starts again under a new id: the Mac that refused it may hold its copy of the first
    /// try, which would answer for the second.
    func retry(_ id: UUID, host target: UUID?, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard let record = outbound[id] else {
            return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "This Mac has no such thread.")))
        }
        guard record.checkingDelivery != true else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "Checking delivery on the original Mac. Wait for confirmation or cancel this dispatch.")))
        }
        // A failed pre-create write can still leave a previous worker on
        // that Mac. A failed retry gets a new ID, so wait for the old stop;
        // a proven never-sent failure has no debt and remains retryable offline.
        if record.state == .failed, record.failure == Self.writeRefusal.code,
           record.cancelPending == true || owedCancels[id]?.isEmpty == false {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "Waiting for the previous Mac to confirm cancellation.")))
        }
        guard record.orchestratorWork == nil else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "This work belongs to an Orchestrator.")))
        }
        if let problem = Self.thinkingProblem(record.thinking) { return reply(.failure(problem)) }
        // It is waiting for room, and a try is under way: this is done as soon as that try is over. The last one asked for counts.
        if (record.state == .waitingRoom && placing.contains(id)) || (record.state == .preparing && roomWaits[id] != nil) {
            let earlier = roomPresses.updateValue((target, reply), forKey: id)
            earlier?.reply(.success(shown(record).summary))
            return
        }
        guard [.waitingRoom, .waitingWake, .heldLimit, .heldRestart, .failed].contains(record.state), !placing.contains(id), !sending.contains(id) else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "That thread isn't waiting for anything (it is \(record.state.rawValue)).")))
        }
        // Resolve a missing (or oversized checkout's stale) pin before retiring
        // the old ID. Other saves while Git runs still see the original attempt.
        let refresh = record.state == .failed && record.failure == FleetDispatchCode.snapshotTooLarge && record.kind != .move
        guard (refresh || pins[id] == nil), wantsSnapshot(record), let folder = checkout(of: record) else {
            return stageRetry(record, target: target, pin: pins[id], reply: reply)
        }
        placing.insert(id)
        Task.detached { [weak self] in
            let pinned = FleetDispatchGit.pin(cwd: folder)
            self?.queue.async {
                guard let self else { return }
                self.placing.remove(id)
                guard self.outbound[id] == record, case .success(let pin) = pinned else {
                    return reply(.failure(Self.refusal(FleetDispatchCode.snapshotFailed, "Could not pin the checkout for this retry.")))
                }
                self.stageRetry(record, target: target, pin: pin, reply: reply)
            }
        }
    }

    private func stageRetry(_ original: FleetDispatchRecord, target: UUID?, pin: FleetDispatchGit.Pin?,
                            reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        let id = original.id
        let oldPin = pins[id], oldLeft = leftBehind[id], oldDebt = owedCancels[id]
        var record = original
        if record.state == .failed {
            // The record goes under a new id, so what is still owed to that Mac is kept apart from it.
            if original.cancelPending == true, let owed = original.targetHostID { owe(id, to: owed) }
            if let oldLeft { owe(id, to: oldLeft) }
            // What the first try sent is not what this one has sent.
            forgetSnapshot(of: &record)
            pins[id] = nil
            outbound[id] = nil
            record.id = UUID()
            record.fileMillis = nil
            record.cancelPending = nil
            record.neverSent = true
        } else if record.kind != .move {
            // The Mac it was on may hold part of it, or already run it. Sent to another, that one is told to drop it, now when a Mac
            // is named, else once one is chosen (`decide`). The id stays, as a thread's tool key names it.
            let old = (record.neverSent == true ? nil : record.targetHostID) ?? leftBehind[id]
            leftBehind[id] = nil
            if let old, let target, target != old {
                // The snapshot leaves out what the first Mac holds, which this one may lack: it gets one of its own.
                forgetSnapshot(of: &record)
                owe(id, to: old)
                record.neverSent = nil
            } else if let old, old != hostID {
                // Even a named retry has no target in its .placing receipt.
                leftBehind[id] = old
                record.neverSent = nil
            }
        }
        record.state = .placing
        record.failure = nil
        record.failureDetail = nil
        record.targetHostID = nil
        record.targetHostName = nil
        record.remoteAgentID = nil
        record.reasonCodes = []
        record.activity = nil
        // The last try's name, which its Mac may still have: this one asks for the name the person gave, or the title's. A move names its own.
        if record.kind != .move { record.branch = nil }
        if let target { record.requestedHost = target.uuidString }
        record.updatedAt = now
        let next = record.id
        if pin != oldPin, let pin {
            record.commitSHA = pin.sha
            record.subdir = pin.subdir
        }
        pins[next] = pin
        outbound[next] = record
        guard commitLedger(.outbound(next), replacing: next == id ? nil : id) else {
            outbound[next] = nil
            pins[next] = nil
            outbound[id] = original
            pins[id] = oldPin
            leftBehind[id] = oldLeft
            owedCancels[id] = oldDebt
            return reply(.failure(Self.writeRefusal))
        }
        sendCancel(id)
        placeRetry(next, reply: reply)
    }

    private func placeRetry(_ id: UUID, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard let record = outbound[id] else {
            return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "This Mac has no such thread.")))
        }
        // Stopped while its checkout was being read.
        guard record.state == .placing else { return reply(.success(record.summary)) }
        place(id) { result in reply(result.map(\.summary)) }
    }

    /// The folder `record` was sent from: its thread's, or its space's.
    private func checkout(of record: FleetDispatchRecord) -> String? {
        let state = host.state()
        if record.kind == .agentDispatch {
            guard let agent = state.agents.first(where: { $0.id == record.parentAgentID }),
                  let cwd = state.tabs.first(where: { $0.id == agent.tabID })?.layout.firstLeaf.cwd else { return nil }
            return (cwd as NSString).expandingTildeInPath
        }
        return state.spaces.first { $0.id == record.spaceID }.map { ($0.path as NSString).expandingTildeInPath }
    }
}
