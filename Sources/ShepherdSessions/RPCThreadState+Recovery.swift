import Foundation
import ShepherdProtocol

extension RPCThreadState {
    /// What a Claude Code thread says when Shepherd can't go on with what was cut off, or is continuing it.
    static let turnCutOff = "This turn was cut off when Shepherd or Claude Code stopped. Nothing was resent. Send a message to continue."
    static let turnContinuing = "This turn was cut off by a restart or crash, so Shepherd is continuing it."
    static let questionCutOff = "A question waiting for your answer was cut off when Shepherd or Claude Code stopped. Nothing was resent. Send a message to continue."

    static var recoverySaveFailure: NativeThreadResult {
        .failure(code: "persist_failed", message: "The queue changed or could not be saved for recovery. Your input was not accepted; try again.")
    }

    func prepareRecovery(_ candidate: AgentRecoveryStore.Checkpoint?, operation: UUID? = nil, expiresAt: Double? = nil,
                         authorization: @escaping () -> Bool = { true }, completion: @escaping (Bool) -> Void) {
        let current = { authorization() && (expiresAt.map { $0.isFinite && $0 > Date().timeIntervalSince1970 * 1000 } ?? true) }
        guard current() else { completion(false); return }
        guard let onPrepareRecovery else { completion(current()); return }
        let generation = generation, epoch = recoveryEpoch, id = UUID()
        let progress = Progress(totalUnitCount: 1)
        recoveryPreparations[id] = (operation, { saved in
            if !saved { progress.cancel() }
            completion(saved)
        })
        if let expiresAt {
            queue.asyncAfter(deadline: .now() + max(0, (expiresAt - Date().timeIntervalSince1970 * 1000) / 1000)) { [weak self] in
                // The preparation ID, not the reusable operation ID, owns this deadline.
                guard let pending = self?.recoveryPreparations.removeValue(forKey: id) else { return }
                pending.completion(false)
            }
        }
        onPrepareRecovery(candidate, progress, { [weak self] in
            guard let self else { return false }
            return self.recoveryPreparations[id] != nil && self.generation == generation
                && self.recoveryEpoch == epoch && self.session.isAlive && self.workAdmission() && current()
        }, { [weak self] saved in
            guard let self, let pending = self.recoveryPreparations.removeValue(forKey: id) else { return }
            pending.completion(saved)
            // A turn can settle while an edit/admission is staged. Its earlier drain yielded
            // to this preparation, so resume only after the durable candidate has been applied.
            if saved { self.drainIfReady() }
        })
    }

    /// Runs `retry` once a recovery save slot may have freed; false when the attempts are used up (the disk is failing).
    func retryAfterSaveRefusal(attempt: Int, _ retry: @escaping (RPCThreadState) -> Void) -> Bool {
        let delays = [0.25, 0.5, 1, 2, 4]
        guard attempt < delays.count else { return false }
        awaitingSaveRetry = true
        scheduleSaveRetry(after: delays[attempt], generation: generation, retry)
        return true
    }

    private func scheduleSaveRetry(after delay: Double, generation: String, _ retry: @escaping (RPCThreadState) -> Void) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == generation, self.session.isAlive else { return }
            // A send or edit still being saved is refused if what waits changes under it.
            guard !self.recoveryPreparations.values.contains(where: { $0.operation != nil }) else {
                self.scheduleSaveRetry(after: delay, generation: generation, retry)
                return
            }
            self.awaitingSaveRetry = false
            retry(self)
            // The message may be gone, stopped or held by an editor by now: nothing else would report a held done.
            self.idleAfterQueue()
        }
    }

    /// Immutable write-ahead intent: the live queue/pending rows do not change until rename.
    func checkpointForInput(_ item: QueueItem, pending: Bool) -> AgentRecoveryStore.Checkpoint {
        var candidate = recoveryCheckpoint(sessionID: piSessionID ?? "")
            ?? .init(sessionID: piSessionID ?? "", active: false, items: items.filter { !isAutomation($0) }, pending: [], paused: paused, mode: effectiveMode)
        // The candidate commits before stdin: from here a crash cannot prove non-delivery
        // for `item`, while any later staged openings remain preserved in `unreadOpenings`.
        if candidate.unreadOpenings != nil {
            candidate.unreadOpenings?.removeAll { $0 == item.entry.id }
            if candidate.unreadOpenings?.isEmpty == true { candidate.unreadOpenings = nil }
            candidate.paused = paused || recoveryWaiting || (stopRequested && interrupting == nil) || (runFailed && retry == nil)
                || candidate.items.contains(where: { $0.entry.held }) || startingQueueChild != nil || !unknownQueueChildren.isEmpty
        }
        if !isAutomation(item) {
            if let index = candidate.pending.firstIndex(where: { $0.entry.id == item.entry.id }) {
                if pending { candidate.pending[index] = item }
                else { candidate.pending.remove(at: index); candidate.items.append(item) }
            } else if pending { candidate.pending.append(item) }
            else { candidate.items.append(item) }
        }
        candidate.attempts = 0
        candidate.operationID = nil
        candidate.token = nil
        candidate.fence = nil
        candidate.active = (running && !runFailed || retry != nil) && !stopRequested && !recoveryWaiting
        return candidate
    }

    func recoveryCheckpoint(sessionID: String) -> AgentRecoveryStore.Checkpoint? {
        let waiting = recoveryWaiting
        // Unattended automation deliveries never auto-replay across a process exit or restart.
        let humanItems = items.filter { !isAutomation($0) }
        var pending = stopRequested ? [] : dispatches.filter { $0.expectsMessage && !$0.isAutomationDelivery && isAutomationDelivery?($0.id) != true }.map(\.queueItem)
        let inFlight = Set(pending.map(\.entry.id))
        var seenUnread = Set<UUID>()
        let stagedUnread = (unreadOpeningPrompts + openingsAwaitingSave).filter {
            !isAutomation($0) && !inFlight.contains($0.entry.id) && seenUnread.insert($0.entry.id).inserted
        }
        pending.append(contentsOf: stagedUnread)
        let active = (running && !runFailed || retry != nil || recoveryResumePending) && !stopRequested && !waiting
        // Claude Code can't go on with a turn, so an open question is kept only to say it was cut off.
        let question = usesClaudeContext && waiting && !stopRequested ? true : nil
        guard active || !humanItems.isEmpty || !pending.isEmpty || recoveryDispatchID != nil || question != nil else { return nil }
        // A start's staged openings stay staged while nothing else is in flight: the checkpoint
        // keeps their index and stays paused, so a send held meanwhile appends to them and a
        // crash revives them for Retry (`stageHeldOpening`, `restoreUnreadOpenings`). Followers
        // still staged while an earlier opening is in flight also keep their ids in `unreadOpenings`
        // so a crash between openings preserves every accepted message without auto-replaying.
        let pureStagedOpenings = !stagedUnread.isEmpty && humanItems.isEmpty && recoveryDispatchID == nil
            && inFlight.isEmpty && !active && pending == stagedUnread
        // An interrupt stops the turn too, but its messages are meant to go next (`beginInterrupt` unpauses the queue): only
        // Stop's stop pauses it. Otherwise a restart before pi heard the abort brought them back paused, with no notice.
        return .init(sessionID: acceptsStartupSettings ? (piSessionID ?? sessionID) : sessionID, active: active, items: humanItems, pending: pending,
                     paused: !unreadOpeningPrompts.isEmpty || paused || waiting || (stopRequested && interrupting == nil) || (runFailed && retry == nil)
                        || humanItems.contains(where: { $0.entry.held }) || startingQueueChild != nil || !unknownQueueChildren.isEmpty
                        || pureStagedOpenings,
                     mode: effectiveMode, attempts: recoveryAttempts, operationID: recoveryDispatchID, token: recoveryToken, fence: recoveryFence,
                     background: active ? backgroundWork : nil, question: question,
                     unreadOpenings: stagedUnread.isEmpty ? nil : stagedUnread.map(\.entry.id))
    }

    func restoreRecovery(_ checkpoint: AgentRecoveryStore.Checkpoint) {
        recoveryAttempts = checkpoint.attempts
        recoveryDispatchID = checkpoint.operationID
        recoveryToken = checkpoint.token
        recoveryFence = checkpoint.fence
        modeOverride = checkpoint.mode
        paused = checkpoint.paused
        var interrupted = checkpoint.active
        var uncertain = false
        // Its reply was over and only background work was left, unless a message has since been taken into a new turn.
        let onlyWaiting = checkpoint.background != nil && checkpoint.operationID == nil
        if onlyWaiting { interrupted = false }
        for var item in checkpoint.pending + checkpoint.items where !items.contains(where: { $0.entry.id == item.entry.id }) {
            // Legacy checkpoints written before automation exclusion must never replay an
            // already-interrupted or failed automation delivery after restart.
            if isAutomation(item) { continue }
            let neverDispatched = checkpoint.unreadOpenings?.contains(item.entry.id) == true
            let pending = !neverDispatched && (checkpoint.pending.contains { $0.entry.id == item.entry.id } || item.entry.state == .steering)
            // An operation id is authoritative. Text alone cannot distinguish repeated user
            // requests, expanded skills or image-only sends after a lost transport response.
            let consumed = pending && history.contains { $0.role == "user" && $0.operationID == item.entry.id }
            if consumed {
                if !checkpoint.paused { interrupted = true }
                continue
            }
            if pending { uncertain = true }
            if item.remoteHeld == true, item.authorizationIDs?.isEmpty != false {
                let fp = Self.heldSendFingerprint(item)
                item.operationFingerprint = fp
                item.reviewFingerprint = item.reviewFingerprint ?? fp
            }
            item.entry.state = .queued
            item.entry.held = false
            item.holdUntil = nil
            item.piText = nil
            items.append(item)
        }
        if onlyWaiting, let work = checkpoint.background {
            recordHostNotice("The restart ended background work that hadn't finished: \(work)", level: .info, kept: true)
        }
        // A Claude Code question cut off by a restart cannot be continued without the person's answer.
        let cutOff = usesClaudeContext && checkpoint.question == true ? Self.questionCutOff : nil
        if let cutOff { recordHostNotice(cutOff, level: .info, kept: true) }
        if checkpoint.attempts > AgentRecoveryStore.attemptLimit {
            pauseRecovery("Automatic recovery stopped after repeated interruptions. Send a message to continue.")
        } else if checkpoint.unreadOpenings?.isEmpty == false {
            pauseRecovery(uncertain
                ? "An earlier input's delivery is uncertain. Later unsent messages are saved. Check the conversation before sending."
                : "Unsent messages were saved before restart. Check the queue before sending.")
        } else if uncertain {
            pauseRecovery("An input's delivery before restart is uncertain. Check the conversation before sending the queued input.")
        } else if cutOff != nil {
            recoveryDispatchID = nil
            paused = !items.isEmpty
            if paused { queueNotice = "A restart cut the last turn off, so the queue is waiting." }
            commit()
        } else if checkpoint.operationID != nil {
            reconcileRestartOperation()
        } else if interrupted {
            beginRestartRecovery()
        } else {
            if checkpoint.heldAfterExit == true, !items.isEmpty {
                queueNotice = "The agent stopped unexpectedly, so the queue is waiting."
            }
            commit()
            if !paused { drainIfReady() }
        }
    }

    private func pauseRecovery(_ notice: String) {
        recoveryResumePending = false
        paused = true
        queueNotice = notice
        // A queue notice shows only above queued messages.
        if items.isEmpty { recordHostNotice(notice) } else { commit() }
    }

    private func reconcileRestartOperation() {
        guard let id = recoveryDispatchID else { return }
        recoveryResumePending = true
        commit()
        let generation = generation
        let requestID = UUID()
        restartRequestID = requestID
        session.request(.getRecoveryOperation(operationID: id)) { [weak self] result in
            guard let self, self.generation == generation, self.restartRequestID == requestID, !self.stopRequested else { return }
            guard case .success(let response) = result, response.success else {
                self.pauseRecovery("Recovery delivery could not be checked. Nothing was resent.")
                return
            }
            if let receipt = response.data?["receipt"], receipt["operationID"]?.stringValue?.lowercased() == id.uuidString.lowercased(),
               receipt["sessionID"]?.stringValue == self.piSessionID, receipt["token"]?.stringValue == self.recoveryToken {
                if receipt["state"]?.stringValue == "settled" {
                    self.recoveryResumePending = false
                    self.recoveryDispatchID = nil
                    self.recoveryToken = nil
                    self.recoveryFence = nil
                    if self.usesClaudeContext, response.data?["state"]?.stringValue == "accepted" {
                        self.recordHostNotice(Self.turnContinuing, level: .info, kept: true)
                    } else {
                        self.commit()
                    }
                    if !self.paused { self.drainIfReady() }
                } else {
                    self.pauseRecovery("Recovery delivery was interrupted or is uncertain. Nothing was resent.")
                }
            } else if response.data?["receipt"] == .null {
                // No accepted engine operation: reusing the same fenced identity is safe.
                self.beginRestartRecovery(reacquiring: true)
            } else {
                self.pauseRecovery("Recovery's recorded outcome does not match this session. Nothing was resent.")
            }
        }
    }

    private func beginRestartRecovery(reacquiring: Bool = false) {
        recoveryResumePending = true
        commit()
        let generation = generation
        let requestID = UUID()
        restartRequestID = requestID
        session.request(.getRestartRecovery) { [weak self] result in
            guard let self, self.generation == generation, self.restartRequestID == requestID, !self.stopRequested else { return }
            guard case .success(let response) = result, response.success else {
                self.pauseRecovery("This engine cannot safely continue the interrupted turn. Nothing was resent.")
                return
            }
            if response.data?["refusal"]?.stringValue == "recovery_completed", self.recoveryDispatchID == nil {
                // The final assistant message reached disk before Shepherd observed settlement.
                self.recoveryResumePending = false
                self.commit()
                if !self.paused { self.drainIfReady() }
                return
            }
            guard let token = response.data?["checkpoint"]?["token"]?.stringValue,
                  let fence = response.data?["checkpoint"]?["fence"]?.stringValue else {
                self.pauseRecovery("This interrupted turn has no safe engine continuation. Check the conversation before continuing.")
                return
            }
            if reacquiring {
                // Only an authoritative null receipt permits a new runtime seal, and only
                // when the saved branch and declarative authority are exactly unchanged.
                guard let previous = self.recoveryFence, previous == fence else {
                    self.pauseRecovery("The saved recovery context changed or has no durable fence. Nothing was resent.")
                    return
                }
            } else if let previous = self.recoveryToken, previous != token {
                self.pauseRecovery("The recovery checkpoint changed. Nothing was resent.")
                return
            }
            let id = self.recoveryDispatchID ?? UUID()
            self.recoveryDispatchID = id
            self.recoveryToken = token
            self.recoveryFence = fence
            // Reserve both operation identity and checkpoint before the engine can call a model.
            let send = { [weak self] in
                guard let self else { return }
                guard self.generation == generation, self.restartRequestID == requestID, !self.stopRequested else {
                    // A newer send may already own the prepared snapshot. Only Stop may
                    // discard it here; a superseded callback must leave the newer turn alone.
                    if self.stopRequested { self.discardPreparedTurn?() }
                    return
                }
                self.session.request(.resumeSession(token: token, operationID: id)) { [weak self] result in
                    guard let self, self.generation == generation, self.restartRequestID == requestID, !self.stopRequested else { return }
                    guard case .success(let response) = result, response.success,
                          response.data?["operationID"]?.stringValue?.lowercased() == id.uuidString.lowercased(),
                          response.data?["token"]?.stringValue == token,
                          response.data?["sessionID"]?.stringValue == self.piSessionID,
                          ["accepted", "settled"].contains(response.data?["state"]?.stringValue ?? "") else {
                        self.discardPreparedTurn?()
                        self.pauseRecovery("The engine could not confirm continuation. Nothing will be resent automatically.")
                        return
                    }
                    if self.usesClaudeContext, response.data?["state"]?.stringValue == "accepted" {
                        self.recordHostNotice(Self.turnContinuing, level: .info, kept: true)
                    } else {
                        self.commit()
                    }
                }
            }
            self.prepareRecovery(self.recoveryCheckpoint(sessionID: self.piSessionID ?? ""), operation: id) { [weak self] saved in
                guard let self else { return }
                guard saved else { self.pauseRecovery("Recovery could not be saved. Nothing was continued."); return }
                if let beforePrompt = self.beforePrompt { beforePrompt(send) } else { send() }
            }
        }
    }
}
