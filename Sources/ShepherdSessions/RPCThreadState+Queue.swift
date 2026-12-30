import Dispatch
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

enum DurableWakeQueueAuthorization {
    case absent
    case restored
    case executable
    case unavailable
}

/// The queue: messages sent while pi works wait here, on the host, until pi settles, so every
/// client sees and edits one queue and nothing reaches pi before its turn. pi 1.0.0's own
/// queues are text-only, cannot be edited or reordered, and `set_follow_up_mode` writes the
/// user's pi settings, so Shepherd keeps its own and hands pi one prompt at a time:
///
/// - **Queued** items go when pi settles (`agent_settled`): the head alone (one per turn), or
///   everything that can go together joined into one message (all at once;
///   `NativeQueueRules.batchCount`). pi then runs exactly one turn for them, and the message
///   records its parts (`NativeMessageOrigin.queue`) so the thread shows each with its own
///   send time.
/// - **Steering** items are handed to pi at once as `prompt` with `streamingBehavior: steer`.
///   pi reads them after the current batch of tool calls; its `queue_update` names the text it
///   queued, and the user message it later starts with that text is the item landing.
/// - A user message joins the thread only when pi starts it (`message_start`), at pi's
///   position, with pi's id. Until then a prompt Shepherd sent shows as a pending row.
extension RPCThreadState {
    /// Images in one prompt, before base64 (RPCSession's stdin queue holds 8 MiB).
    static let imageBytesLimit = NativeImage.maxBytesPerSend
    static let queueItemLimit = 32
    /// Bound buffered input, not individual messages, using the same capacity as pi's stdin queue.
    static let queueEncodedLimit = RPCSession.outputQueueLimit

    private func admitsQueue(_ candidate: [QueueItem]) -> Bool {
        candidate.count <= Self.queueItemLimit
            && Self.bytes(NativeQueue(items: candidate.map(\.presented), mode: effectiveMode))
                + candidate.reduce(0) { $0 + $1.images.reduce(0) { $0 + (($1.data.count + 2) / 3) * 4 } } <= Self.queueEncodedLimit
    }

    private var queueFull: NativeThreadResult {
        .failure(code: "queue_full", message: "The queue is full. Send it or clear some of it first.")
    }
    /// A hold (an editor open on an item) lapses after this unless renewed, so a client that
    /// went away cannot keep the queue from going.
    static let holdLease: TimeInterval = 120
    /// A delete or clear can be undone this long.
    static let deletedLimit = 64

    struct QueueItem: NativeQueueEntry, Codable, Equatable, Sendable {
        var entry: NativeQueuedMessage
        var images: [NativeImage]
        /// The text pi queued for a steering item (its `queue_update`), which is what its user
        /// message will carry: pi expands templates and skills before queueing.
        var piText: String?
        var holdUntil: Date?
        /// Sent by an older remote client, which finds its message in the thread by the text it
        /// sent: it goes to pi on its own, never joined with others.
        var goesAlone = false
        /// The sender's design view record, fenced (`DesignViewRecord.fenced`): pi reads it
        /// ahead of the message, and the thread and the queue show the message alone.
        var context: String?
        /// The design references' copies it carries (`DesignReferencePayload.id`): deleting it
        /// before pi reads it withdraws them once it can no longer be restored (`deletedPayloadWindow`).
        var designPayloads: [UUID] = []
        /// Sent straight to interrupt pi (`NativeThreadDelivery.interrupt`): it never sat in Up
        /// next by choice, so it starts the next turn as an ordinary message, not "From the queue".
        var direct = false
        var fleetResultID: UUID?
        /// True for an unattended automation delivery targeting an existing thread, kept on the
        /// item so identity survives automation deletion, history rotation or recovery load.
        var isAutomationDelivery = false
        var workReportBatch: NativeWorkReportBatch?
        /// Another agent's message, when this item is one the host delivered. Proven against the
        /// prompt it becomes, so an edit or a join that changes the words drops the card.
        var agentMessage: NativeAgentMessage?
        /// Runtime-only authorities needed if this accepted message waits in the host queue.
        /// The ids survive checkpoints; their closures do not survive a host handoff.
        var authorizationIDs: [UUID]? = nil
        /// Editing keeps the queue row ID, not the sender's permission to retain its reply.
        var review: ReviewDispatch?

        /// Keep only one copy in the checkpoint. Expose provenance on outbound snapshots.
        var presented: NativeQueuedMessage {
            var value = entry
            value.workReportBatch = workReportBatch
            value.agentMessage = agentMessage
            return value
        }
        /// Stable identity for a send accepted before its thread was ready. It follows the item
        /// across pane binding and hand-off so a retry cannot become a second prompt.
        var operationFingerprint: Data?
        /// Legacy hand-offs can lack the sender identity needed to authorize delivery. Their
        /// original content stays in Up next until a person retries it on this Mac.
        var reviewFingerprint: Data?
        var sendDelivery: NativeThreadDelivery?
        /// Preserve nil versus an explicitly empty image list in the original send request.
        var sendImagesWereProvided: Bool? = nil
        /// True when accepted over a remote transport before the harness read it. Survives
        /// checkpoints so a cold restart never confers local authority without live transport
        /// permission or explicit local review. Older files decode as nil.
        var remoteHeld: Bool? = nil

        /// What pi is handed for it: the fenced record, then the message.
        var promptText: String { RPCThreadState.prompt(entry.text, context: context) }
    }

    /// A prompt handed to pi that it has not started as a user message yet.
    struct Dispatch {
        /// The send's operation id, or the first queued item's.
        let id: UUID
        /// What pi was handed: a design record's fence, if any, then the message.
        let text: String
        var review: ReviewDispatch?
        // A staged prompt awaiting authorization has not reached the harness.
        var reviewAdmitted = false
        var workerOwner: AgentID?
        var images: [NativeImage] = []
        var sentAt: Double = 0
        /// From the queue: its parts, and the items to put back if pi refuses it.
        let parts: [NativeQueuePart]?
        let items: [QueueItem]
        /// pi answered the prompt (accepted, or no answer in time).
        var responded = false
        /// An extension command runs at once and starts no user message of its own.
        let expectsMessage: Bool
        /// The design references' copies the host kept for it: its user message draws a
        /// references fence as chips only when the fence names these (never ids from its text).
        var designPayloads: [UUID] = []
        var delivery: RPCStreamingBehavior = .followUp
        var fleetResultID: UUID?
        var isAutomationDelivery = false
        var workReportBatch: NativeWorkReportBatch?
        var agentMessage: NativeAgentMessage?
        var authorizationIDs: [UUID] = []
        /// The fence `text` starts with, if any.
        var context: String?
        /// The page elements a direct send carries, for its row if it goes back to the queue.
        var elements: [BrowserElement] = []

        /// The dispatch as the one queued message it goes back to: its id stays the operation pi's history names.
        var queueItem: QueueItem {
            if items.count == 1 { return items[0] }
            var words = text
            if let context, words.hasPrefix(context) { words.removeFirst(context.count) }
            let entry = NativeQueuedMessage(id: id, text: words,
                                            images: images.map { NativeQueuedImage(mimeType: $0.mimeType, name: $0.name) },
                                            sentAt: sentAt, elements: elements)
            // It was a prompt of its own, so it stays one.
            return QueueItem(entry: entry, images: images, goesAlone: true, context: context,
                             designPayloads: designPayloads, fleetResultID: fleetResultID,
                             isAutomationDelivery: isAutomationDelivery, workReportBatch: workReportBatch,
                             agentMessage: agentMessage,
                             authorizationIDs: Array(Set(authorizationIDs + items.flatMap { $0.authorizationIDs ?? [] })),
                             review: review)
        }
    }

    func isAutomation(_ id: UUID) -> Bool {
        if isAutomationDelivery?(id) == true { return true }
        if items.contains(where: { $0.entry.id == id && $0.isAutomationDelivery }) { return true }
        if deleted.contains(where: { $0.item.entry.id == id && $0.item.isAutomationDelivery }) { return true }
        if dispatches.contains(where: { $0.id == id && $0.isAutomationDelivery }) { return true }
        return false
    }

    func isAutomation(_ item: QueueItem) -> Bool {
        item.isAutomationDelivery || isAutomationDelivery?(item.entry.id) == true
    }

    private func automationPermitted(_ id: UUID, isAutomation: Bool) -> Bool {
        guard isAutomation || isAutomationDelivery?(id) == true else { return true }
        return permitsAutomationDelivery?(id) != false
    }

    var effectiveMode: NativeQueueMode { modeOverride ?? defaultQueueMode }

    /// pi is working, or about to be on a prompt it has not answered: a send now waits in the
    /// queue (or steers).
    var piBusy: Bool { running || steersInFlight > 0 || recoveryResumePending || retryDispatch != nil || !dispatches.isEmpty || settleCapture != nil || awaitingSaveRetry || recoveryPreparations.values.contains { $0.operation != nil } }

    /// pi settling does not leave the agent idle: a prompt of ours is on its way, or the
    /// queue goes next.
    var continuesAfterSettle: Bool {
        // A reply that failed because the user stopped the run (an interrupt, whose queue goes on)
        // is not a failed turn: the agent is not done between it and the message that follows.
        !dispatches.isEmpty || awaitingSaveRetry || (!paused && !items.contains(where: { $0.reviewFingerprint != nil })
            && (!runFailed || stopRequested) && dialogs.isEmpty && session.isAlive && !items.isEmpty
            && !items.contains { $0.entry.held })
    }

    /// pi is idle and nothing continues, and a done report is held (`doneHeld`): report it now.
    func idleAfterQueue() {
        guard doneHeld, !piBusy else { return }
        doneHeld = false
        onIdleAfterQueue?()
    }

    var queueValue: NativeQueue {
        let uncertain = items.contains { unknownQueueChildren.contains($0.entry.id) }
        let needsReview = items.contains { $0.reviewFingerprint != nil }
        let notice: String? = needsReview ? Self.localReviewNotice
            : uncertain ? "Subagent startup outcome is unknown. Retry Run in subagent, or check the tray before deleting the message." : queueNotice
        return NativeQueue(items: items.map { item in
            var entry = item.presented
            entry.localReviewToken = item.reviewFingerprint == nil ? nil : localReviewImageToken(for: item)
            return entry
        }, mode: effectiveMode,
                           paused: (paused || uncertain || needsReview) && !items.isEmpty, notice: items.isEmpty ? nil : notice)
    }

    static let localReviewNotice = "A message needs review on this Mac. Check its text and attachments, then Retry it here."

    /// Keeps an unproven send visible in the ordinary queue. It stays paused through startup,
    /// model changes, new input and recovery until the local user explicitly retries it.
    @discardableResult
    func holdForLocalReview(_ source: QueueItem) -> Bool {
        revokeHeldSendAuthorization(source.entry.id)
        func reviewed(_ source: QueueItem) -> QueueItem {
            var item = source
            item.entry.state = .queued
            item.entry.held = false
            item.holdUntil = nil
            item.sendDelivery = item.sendDelivery ?? .followUp
            let fingerprint = RPCThreadState.heldSendFingerprint(item)
            item.operationFingerprint = fingerprint
            item.reviewFingerprint = item.reviewFingerprint ?? fingerprint
            return item
        }
        if let index = items.firstIndex(where: { $0.entry.id == source.entry.id }) {
            guard items[index].reviewFingerprint == nil else { return false }
            let item = reviewed(items[index])
            items[index] = item
            paused = true
            queueNotice = Self.localReviewNotice
            registerHeldOperation(item.entry.id, fingerprint: item.operationFingerprint)
            commit()
            return true
        }
        if let index = openingPrompts.firstIndex(where: { $0.entry.id == source.entry.id }) {
            guard openingPrompts[index].reviewFingerprint == nil else { return false }
            let item = reviewed(openingPrompts[index])
            openingPrompts[index] = item
            registerHeldOperation(item.entry.id, fingerprint: item.operationFingerprint)
            commit()
            return true
        }
        let item = reviewed(source)
        registerHeldOperation(item.entry.id, fingerprint: item.operationFingerprint)
        guard isServable else {
            // Keep it with the unread startup prompts so Stop and a later Retry retain it.
            openingPrompts.append(item)
            commit()
            return true
        }
        items.append(item)
        paused = true
        queueNotice = Self.localReviewNotice
        commit()
        return true
    }

    /// A goal yields to host input, not to an empty queue or a paused one, which cannot go. Keep that intent until
    /// the last queued or pending row lands, including commands that never start a user message.
    func yieldGoalToQueue() {
        guard goal?.isActive == true, !stopRequested, !paused || goalYieldsToMove else { return }
        let generation = generation
        goalYieldGeneration = generation
        session.request(.prompt(message: "/shepherd-goal {\"action\":\"yield\"}", streamingBehavior: .steer),
                        timeout: Self.promptTimeout) { [weak self] result in
            guard let self, self.generation == generation, !self.stopRequested else { return }
            if let failure = Self.dispatchFailure(result), case .failure(_, let message) = failure {
                self.queueNotice = message
                self.commit()
            }
            self.unyieldGoalIfQueueEmpty()
        }
    }

    /// A move to another harness waits for the run to end, which a goal would go on putting off: the goal lets it end, and
    /// goes on after the move (`resumeCarriedGoal`).
    func yieldGoalToMove() {
        goalYieldsToMove = true
        yieldGoalToQueue()
    }

    /// The move was called off: the goal goes on here, once what is queued has gone. A paused queue never goes.
    func endGoalYieldToMove() {
        guard goalYieldsToMove else { return }
        goalYieldsToMove = false
        if paused, goalYieldGeneration == generation, goal?.isActive == true, !stopRequested { unyieldGoal() }
        else { unyieldGoalIfQueueEmpty() }
    }

    private func unyieldGoalIfQueueEmpty() {
        guard goalYieldGeneration == generation, goal?.isActive == true, !goalYieldsToMove, !stopRequested, !paused,
              isServable, session.isAlive, items.isEmpty, dispatches.isEmpty, preparingPrompts.isEmpty,
              steersInFlight == 0, interrupting == nil, !interruptAbortPending, settleCapture == nil else { return }
        unyieldGoal()
    }

    private func unyieldGoal() {
        goalYieldGeneration = nil
        session.send(.prompt(message: "/shepherd-goal {\"action\":\"unyield\"}", streamingBehavior: .steer))
    }

    private func interruptGoal() {
        goalYieldGeneration = nil
        guard goal?.isActive == true else { return }
        // The controller owns a separate checking call that pi's stream abort cannot cancel.
        session.send(.prompt(message: "/shepherd-goal {\"action\":\"interrupt\"}", streamingBehavior: .steer))
    }

    // MARK: - Sending

    static let goalWhileMoving = NativeThreadResult.failure(code: "busy", message: "The thread is moving to another harness. Set the goal when it has moved.")

    /// A new message ends a Stop or a failed turn's pause, on the harness the thread is moving to.
    private func resumeForHandOff() {
        paused = false
        stopRequested = false
        runFailed = false
        queueNotice = nil
    }

    func queueAuthorization(_ queued: [QueueItem]) -> @Sendable () -> Bool {
        let ids = Array(Set(queued.flatMap { $0.authorizationIDs ?? [] }))
        return { [weak self] in
            guard let self else { return false }
            return ids.allSatisfy { self.queuedAuthorizations[$0]?() == true }
                && queued.allSatisfy { item in
                    guard let review = item.review else { return true }
                    return self.collectingReview?(review) == true
                }
        }
    }

    /// A durable Orchestrator wake may recover its runtime authority after a host restart only
    /// while the exact operation is still queued and the current wake authorizes it. Existing
    /// closures are immutable here: a false closure is a same-host revocation, not lost state.
    @discardableResult
    func reauthorizeQueuedWake(operationID: UUID, text: String, batch: NativeWorkReportBatch?,
                               authorization: @escaping @Sendable () -> Bool) -> DurableWakeQueueAuthorization {
        if dispatches.contains(where: { $0.id == operationID }) { return .unavailable }
        guard let item = items.first(where: { $0.entry.id == operationID }) else { return .absent }
        guard item.operationFingerprint == nil, item.entry.text.utf8.elementsEqual(text.utf8), item.workReportBatch == batch,
              item.images.isEmpty, item.context == nil, item.fleetResultID == nil,
              !item.isAutomationDelivery, item.review == nil else { return .unavailable }
        let ids = Array(Set(item.authorizationIDs ?? []))
        guard item.entry.state == .queued, authorization(),
              ids.allSatisfy({ id in queuedAuthorizations[id].map { $0() } ?? true }) else { return .unavailable }
        let missing = ids.filter { queuedAuthorizations[$0] == nil }
        guard !missing.isEmpty else { return queueAuthorization([item])() ? .executable : .unavailable }
        for id in missing { queuedAuthorizations[id] = authorization }
        commit()
        return queueAuthorization([item])() ? .restored : .unavailable
    }

    private func discardStaleAuthorizedItems() -> Bool {
        var authorizationUncertain = false
        let staleItems = items.filter { item in
            // Stop withdraws queued automation below and records it as stopped. Do not report
            // the same row as a stale authorization first, which would turn Stop into failure.
            if stopRequested && isAutomation(item) { return false }
            let ids = item.authorizationIDs ?? []
            guard item.review != nil || !ids.isEmpty else { return false }
            let missing = ids.contains { queuedAuthorizations[$0] == nil }
            let revoked = ids.contains { queuedAuthorizations[$0].map { $0() != true } == true }
            if missing, !revoked, !item.isAutomationDelivery {
                authorizationUncertain = true
                return false
            }
            return !queueAuthorization([item])()
        }
        let stale = Set(staleItems.map(\.entry.id))
        guard !stale.isEmpty || authorizationUncertain else { return false }
        items.removeAll { stale.contains($0.entry.id) }
        deleted.removeAll { stale.contains($0.item.entry.id) }
        if authorizationUncertain {
            paused = true
            queueNotice = "A queued input lost its authorization after restart. Check the conversation before sending it."
        }
        for item in staleItems where isAutomation(item) {
            onAutomationDeliveryFailed?(item.entry.id, "delivery_changed", AutomationDeliveryReview.changed)
        }
        pruneQueuedAuthorizations()
        parentInputWithdrawn()
        return true
    }

    func pruneQueuedAuthorizations() {
        var retainedIDs = items.flatMap { $0.authorizationIDs ?? [] }
        retainedIDs.append(contentsOf: deleted.flatMap { $0.item.authorizationIDs ?? [] })
        retainedIDs.append(contentsOf: dispatches.flatMap(\.authorizationIDs))
        retainedIDs.append(contentsOf: preparingAuthorizations.values.flatMap { $0 })
        let retained = Set(retainedIDs)
        workerInputs = workerInputs.filter { retained.contains($0.key) }
        queuedAuthorizations = queuedAuthorizations.filter { retained.contains($0.key) }
    }

    private func finishPreparingAuthorization(_ operationID: UUID) {
        preparingAuthorizations[operationID] = nil
        pruneQueuedAuthorizations()
    }

    /// A new message: to pi now when it is idle, else into the queue (or steered in). `alone`
    /// keeps a queued message from being joined with others (`QueueItem.goesAlone`). `context`
    /// is a fenced design view record that goes to pi ahead of the message (`QueueItem.context`).
    /// `fromPerson` is false for another agent's message, which never resumes a queue the person has waiting.
    func send(id: UUID, text: String, delivery: NativeThreadDelivery, images: [NativeImage], alone: Bool = false,
              context: String? = nil, designPayloads: [UUID] = [], elements: [BrowserElement] = [],
              fleetResultID: UUID? = nil, workReportBatch: NativeWorkReportBatch? = nil, agentMessage: NativeAgentMessage? = nil,
              fromPerson: Bool = true,
              explicitPeerSteer: Bool = false,
              authorizationID: UUID? = nil, review: ReviewDispatch? = nil,
              authorization: @escaping @Sendable () -> Bool = { true },
              preparedItem: QueueItem? = nil, completion: @escaping (NativeThreadResult) -> Void) {
        // The delivery stamps whether the agent's message steered: a steer into a running turn
        // reads as one, a turn-boundary delivery does not. The kind alone says it.
        let agentMessage = agentMessage.map { var stamped = $0; stamped.isSteer = delivery == .steer; return stamped }
        if preparedItem == nil, let authorizationID {
            queuedAuthorizations[authorizationID] = authorization
            preparingAuthorizations[id, default: []].append(authorizationID)
        }
        let itemAuthorization: (@Sendable () -> Bool)?
        if let authorizationID {
            let authorizationItem = QueueItem(
                entry: NativeQueuedMessage(id: id, text: text, sentAt: 0), images: [], authorizationIDs: [authorizationID])
            itemAuthorization = queueAuthorization([authorizationItem])
        } else {
            itemAuthorization = nil
        }
        let authorized: @Sendable () -> Bool = {
            authorization() && (itemAuthorization?() ?? true)
        }
        guard workAdmission(), authorized() else {
            finishPreparingAuthorization(id)
            completion(.failure(code: "host_updating", message: "Host update in progress."))
            return
        }
        if review == nil, dispatches.contains(where: { $0.id == id && $0.review != nil })
            || items.contains(where: { $0.entry.id == id && $0.review != nil }) {
            finishPreparingAuthorization(id)
            completion(.failure(code: "operation_in_use", message: "A message already owns this operation."))
            return
        }
        // From here the copies are pi's (a prompt) or wait in the queue, which withholds them.
        sendingDesignPayloads.subtract(designPayloads)
        if let failure = goalCommandFailure(text, context: context) {
            finishPreparingAuthorization(id)
            completion(failure)
            return
        }
        let automationSend = preparedItem?.isAutomationDelivery == true || isAutomation(id)
        guard automationPermitted(id, isAutomation: automationSend) else {
            finishPreparingAuthorization(id)
            completion(.failure(code: "delivery_changed", message: AutomationDeliveryReview.changed))
            return
        }
        guard !restoringRecovery || recoveryAtLaunch == nil else {
            finishPreparingAuthorization(id)
            completion(.failure(code: "native_starting", message: "Recovery is waiting for conversation history. Try again once it has loaded."))
            return
        }
        if images.isEmpty, context == nil, text == "/goal" || text.hasPrefix("/goal "),
           commands?.contains(where: { $0.name == "goal" }) == true {
            if handOffBegan {
                finishPreparingAuthorization(id)
                completion(Self.goalWhileMoving)
                return
            }
            guard startup?.permits(id) != false, automationPermitted(id, isAutomation: automationSend) else {
                finishPreparingAuthorization(id)
                completion(.failure(code: "delivery_changed", message: AutomationDeliveryReview.changed))
                return
            }
            let commandDone = beginCommandWindow(for: text)
            let word = text.dropFirst("/goal".count).trimmingCharacters(in: .whitespacesAndNewlines)
            // Every other argument resumes a goal or sets one.
            if word == "pause" { refusedResume = nil }
            let starts = fromPerson && !["", "status", "pause", "clear", "off"].contains(word)
            let endStop: () -> Void = starts ? stopEnder() : {}
            startup?.dispatching(id, prompt: text)
            session.request(.prompt(message: text, streamingBehavior: .steer), timeout: Self.promptTimeout) { [weak self] result in
                commandDone?()
                let failure = Self.dispatchFailure(result)
                self?.finishPreparingAuthorization(id)
                if failure == nil {
                    self?.startup?.accepted(id, disposition: "handled")
                    endStop()
                }
                completion(failure ?? .accepted(operationID: id))
            }
            return
        }
        // Fresh user input supersedes an idle recovery preflight. Do not strand it in a
        // queue whose only future event was the now-cancelled recovery callback.
        if recoveryResumePending, !running {
            restartRequestID = nil
            recoveryResumePending = false
        }
        // A thread changing harness takes its next message along, to run there as it would have here.
        let resumesMoved = handOffBegan && !running && (fromPerson || items.isEmpty)
        // An explicit peer steer may run alone on an idle thread, just as it does after
        // settle capture. It cannot resume the person's queue or bypass a review hold.
        let runsAlone = explicitPeerSteer && !automationSend && !items.contains { $0.reviewFingerprint != nil }
        let queuedBehindPause = !fromPerson && paused && !items.isEmpty && !runsAlone
        guard piBusy || handOffBegan || queuedBehindPause else {
            recoveryAttempts = 0
            restartRequestID = nil
            recoveryDispatchID = nil
            recoveryToken = nil
            recoveryFence = nil
            recoveryResumePending = false
            restoringRecovery = false
            recoveryAtLaunch = nil
            if delivery == .interrupt { interruptGoal() }
            // A person's new message resumes a paused queue: it drains after this turn.
            if fromPerson || items.isEmpty {
                paused = false
                queueNotice = nil
            }
            dispatch(id: id, text: text, context: context, images: images, parts: nil, items: [], designPayloads: designPayloads,
                     elements: elements, fleetResultID: fleetResultID, isAutomationDelivery: automationSend,
                     workReportBatch: workReportBatch, agentMessage: agentMessage, authorizationIDs: authorizationID.map { [$0] } ?? [],
                     review: review, authorization: authorized, completion: completion)
            return
        }
        var item = preparedItem ?? QueueItem(
            entry: NativeQueuedMessage(id: id, text: text, images: images.map { NativeQueuedImage(mimeType: $0.mimeType, name: $0.name) },
                                       sentAt: Date().timeIntervalSince1970 * 1000, elements: elements),
            images: images, goesAlone: alone || automationSend, context: context, designPayloads: designPayloads,
            fleetResultID: fleetResultID, isAutomationDelivery: automationSend, workReportBatch: workReportBatch,
            agentMessage: agentMessage,
            authorizationIDs: authorizationID.map { [$0] }, review: review)
        item.direct = delivery == .interrupt
        if automationSend {
            item.goesAlone = true
            item.isAutomationDelivery = true
        }
        guard admitsQueue(items + [item]) else {
            finishPreparingAuthorization(id)
            completion(queueFull)
            return
        }
        // A pause over an empty queue holds nothing back: after a Stop, what is queued during a Continue or a goal's run
        // goes as usual. Ahead of the checkpoint, so the pause isn't saved.
        if paused, items.isEmpty, !stopRequested {
            paused = false
            queueNotice = nil
        }
        if preparedItem == nil {
            var candidate = checkpointForInput(item, pending: false)
            if resumesMoved { candidate.paused = false }
            if delivery == .steer {
                if canSteerNow { NativeQueueRules.steer([id], in: &candidate.items) }
                else { NativeQueueRules.move(id, toQueuedIndex: waitingHeadIndex, in: &candidate.items) }
            }
            prepareRecovery(candidate, operation: id, authorization: authorized) { [weak self] saved in
                guard let self else { return }
                guard saved else {
                    self.finishPreparingAuthorization(id)
                    completion(Self.recoverySaveFailure)
                    return
                }
                self.send(id: id, text: text, delivery: delivery, images: images, alone: alone, context: context,
                          designPayloads: designPayloads, elements: elements, fleetResultID: fleetResultID, workReportBatch: workReportBatch,
                          agentMessage: agentMessage, fromPerson: fromPerson,
                          explicitPeerSteer: explicitPeerSteer, authorizationID: authorizationID, review: item.review, authorization: authorized,
                          preparedItem: item, completion: completion)
            }
            return
        }
        recoveryAttempts = 0
        restartRequestID = nil
        recoveryDispatchID = nil
        recoveryToken = nil
        recoveryFence = nil
        recoveryResumePending = false
        restoringRecovery = false
        recoveryAtLaunch = nil
        if delivery == .interrupt { interruptGoal() }
        let resumes = fromPerson || items.isEmpty
        items.append(item)
        finishPreparingAuthorization(id)
        if resumesMoved { resumeForHandOff() }
        if delivery == .interrupt {
            // It is first in the queue for as long as pi takes to stop; the plan says how.
            interrupt([id], operationID: id, completion: completion)
            return
        }
        if settleCapture != nil, !running, dispatches.isEmpty, paused, resumes {
            // A fresh send after Stop still resumes the queue, even while its end is captured.
            sendAfterCapture = [id]
            sendAfterCaptureReviewFingerprints.removeAll()
            paused = false
            queueNotice = nil
        }
        if settleCapture != nil, !running, dispatches.isEmpty, paused, !resumes { aloneAfterCapture.append(id) }
        // After the resume above: a goal does not step aside for a paused queue.
        yieldGoalToQueue()
        // Only a running pi can take a steer: one of our prompts still on its way has not
        // started a run, pi refuses a prompt while it compacts, and one being stopped for an
        // interrupt would deliver it into the run it aborts. Such a message goes first after
        // what is ahead of it instead.
        guard delivery == .steer, canSteerNow else {
            if delivery == .steer { NativeQueueRules.move(id, toQueuedIndex: waitingHeadIndex, in: &items) }
            commit()
            completion(.accepted(operationID: id))
            takeQueuedWhileWaiting()
            return
        }
        NativeQueueRules.steer([id], in: &items)
        commit()
        let generation = generation
        steerDispatch(id, authorization: authorized) { [weak self] failure in
            guard self?.generation == generation else { completion(.failure(code: "stale_session", message: "Refresh the thread before acting.")); return }
            // pi refused it: the message was never queued, and the draft stays with the client.
            if failure != nil {
                self?.items.removeAll { $0.entry.id == id }
                self?.commit()
            }
            completion(failure ?? .accepted(operationID: id))
            self?.unyieldGoalIfQueueEmpty()
        }
    }

    func perform(_ action: NativeQueueAction, operationID: UUID, authorization: @escaping () -> Bool = { true },
                 localReviewRetry: Bool = false,
                 reviewedRetrySteer: Bool = false,
                 reviewedRetryFingerprints: [UUID: Data] = [:],
                 prepared: Bool = false, completion: @escaping (NativeThreadResult) -> Void) {
        func stage(_ items: [QueueItem], mode: NativeQueueMode? = nil) -> Bool {
            guard !prepared else { return false }
            var candidate = recoveryCheckpoint(sessionID: piSessionID ?? "")
                ?? .init(sessionID: piSessionID ?? "", active: false, items: [], pending: [], paused: paused, mode: effectiveMode)
            candidate.items = items
            candidate.paused = paused || recoveryWaiting || stopRequested || (runFailed && retry == nil)
                || items.contains(where: { $0.entry.held || $0.reviewFingerprint != nil })
                || startingQueueChild != nil || !unknownQueueChildren.isEmpty
            if let mode { candidate.mode = mode }
            prepareRecovery(candidate, operation: operationID, authorization: authorization) { [weak self] saved in
                guard let self else { return }
                guard saved else { completion(Self.recoverySaveFailure); return }
                self.perform(action, operationID: operationID, authorization: authorization,
                             localReviewRetry: localReviewRetry, reviewedRetrySteer: reviewedRetrySteer,
                             reviewedRetryFingerprints: reviewedRetryFingerprints,
                             prepared: true, completion: completion)
            }
            return true
        }
        guard startingQueueChild == nil else {
            completion(.failure(code: "queue_busy", message: "A queued message is starting in a subagent. Wait for it to finish starting."))
            return
        }
        if items.contains(where: { unknownQueueChildren.contains($0.entry.id) }) {
            switch action {
            case .subagent, .delete, .clear: break
            default:
                completion(.failure(code: "outcome_unknown", message: "Check the subagent tray, then retry Run in subagent or delete the queued message. Its launch outcome is unknown."))
                return
            }
        }
        let reviewIDs: [UUID] = switch action {
        case .sendNow(let ids), .steer(let ids), .interrupt(let ids): ids
        case .retryReviewed(let id, _): [id]
        case .subagent(let id): [id]
        case .delete(let id), .edit(let id, _), .move(let id, _), .hold(let id, _), .unsteer(let id): [id]
        case .clear: items.filter { $0.reviewFingerprint != nil && $0.entry.state == .queued }.map(\.entry.id)
        default: []
        }
        let reviewed = items.filter { reviewIDs.contains($0.entry.id) && $0.reviewFingerprint != nil }
        if !reviewed.isEmpty {
            let localReviewAction: Bool = switch action {
            // This wire action has no review token. A local transport alone cannot approve a
            // held row; only retryReviewed carries the capability bound to the inspected payload.
            case .sendNow: false
            case .retryReviewed: localReviewRetry
            case .steer: localReviewRetry && reviewedRetrySteer
            case .delete, .clear, .edit, .move, .hold: localReviewRetry
            default: false
            }
            guard localReviewAction else {
                completion(.failure(code: "local_review_required",
                                    message: "Review this message on its owning Mac before sending or removing it."))
                return
            }
            let checksExactReview: Bool
            if case .sendNow = action { checksExactReview = true }
            else if case .retryReviewed = action { checksExactReview = true }
            else { checksExactReview = reviewedRetrySteer }
            if checksExactReview {
                if case .retryReviewed(let id, let token) = action {
                    guard reviewed.count == 1, let item = reviewed.first, item.entry.id == id,
                          token == localReviewImageToken(for: item),
                          let index = items.firstIndex(where: { $0.entry.id == id && $0.reviewFingerprint != nil }) else {
                        completion(.failure(code: "review_stale", message: "This message changed after review. Reopen it on the owning Mac before retrying."))
                        return
                    }
                    items[index].reviewFingerprint = RPCThreadState.heldSendFingerprint(items[index])
                } else {
                guard reviewed.allSatisfy({ item in
                    item.reviewFingerprint == RPCThreadState.heldSendFingerprint(item)
                        && (!reviewedRetrySteer || reviewedRetryFingerprints[item.entry.id] == item.reviewFingerprint)
                }) else {
                    completion(.failure(code: "review_stale", message: "This message changed after review. Reopen it on the owning Mac before retrying."))
                    return
                }
                }
            }
        }
        let accepted = NativeThreadResult.accepted(operationID: operationID)
        let missing = NativeThreadResult.failure(code: "queue_item_unavailable", message: "That message is no longer queued.")
        switch action {
        case .subagent(let id):
            guard let item = items.first(where: { $0.entry.id == id && $0.entry.state == .queued && !$0.entry.held }) else { completion(missing); return }
            guard queueAuthorization([item])() else {
                completion(.failure(code: "delivery_changed", message: "This queued input is no longer authorized."))
                return
            }
            guard !isAutomation(item) else {
                completion(.failure(code: "unsupported", message: "Loop runs must stay in this thread."))
                return
            }
            // A helper receives the prompt as a person's assignment, without report provenance.
            guard item.presented.canRunInSubagent else {
                completion(.failure(code: "read_only", message: "A thread's report can't run in a subagent."))
                return
            }
            guard item.designPayloads.isEmpty else {
                completion(.failure(code: "unsupported", message: "Messages with design references must stay in this thread."))
                return
            }
            guard interrupting == nil, !interruptAbortPending, let dispatchQueueChild else {
                completion(.failure(code: "unavailable", message: "The subagent runtime is unavailable or the thread is stopping."))
                return
            }
            let generation = generation
            startingQueueChild = id
            dispatchQueueChild(id, item.promptText, item.images) { [weak self] error in
                guard let self, self.generation == generation else {
                    completion(.failure(code: "stale_session", message: "The thread changed while the subagent was starting. Check the subagent tray."))
                    return
                }
                self.startingQueueChild = nil
                if let error {
                    // An acknowledgement can be lost after launch. Keep the message, but never
                    // automatically deliver it to the parent as well.
                    if error.contains("outcome is unknown") || error.contains("disconnected") { self.unknownQueueChildren.insert(id) }
                    self.paused = true
                    self.queueNotice = error
                    completion(.failure(code: "child_start_failed", message: error))
                } else {
                    self.unknownQueueChildren.remove(id)
                    self.items.removeAll { $0.entry.id == id }
                    if let review = item.review { self.onReviewWithdrawn?(review) }
                    self.parentInputWithdrawn()
                    self.unyieldGoalIfQueueEmpty()
                    completion(accepted)
                    self.drainIfReady()
                }
                self.commit()
            }
        case .edit(let id, let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                completion(.failure(code: "invalid", message: "A queued message needs text."))
                return
            }
            guard let item = items.first(where: { $0.entry.id == id && $0.entry.state == .queued }) else { completion(missing); return }
            guard !isAutomation(item) else {
                completion(.failure(code: "unsupported", message: "Loop runs cannot be edited in the queue."))
                return
            }
            if item.presented.agentMessage != nil {
                completion(.failure(code: "read_only", message: "An agent's message can't be edited. Delete it, or send your own message."))
                return
            }
            // Whatever client asks: a changed report would read as the person's own words.
            guard item.presented.isEditable else {
                completion(.failure(code: "read_only", message: "A thread's report can't be edited. Delete it, or send your own message."))
                return
            }
            if let failure = goalCommandFailure(text, context: item.context) { completion(failure); return }
            var candidate = items
            guard NativeQueueRules.edit(id, text: text, in: &candidate) else { completion(missing); return }
            guard admitsQueue(candidate) else { completion(queueFull); return }
            if let index = candidate.firstIndex(where: { $0.entry.id == id }) {
                candidate[index].holdUntil = nil
                if item.entry.text != text {
                    candidate[index].fleetResultID = nil
                    candidate[index].review = nil
                }
                if candidate[index].reviewFingerprint != nil, localReviewRetry {
                    candidate[index].reviewFingerprint = RPCThreadState.heldSendFingerprint(candidate[index])
                }
            }
            if stage(candidate) { return }
            items = candidate
            if item.entry.text != text, let review = item.review { onReviewWithdrawn?(review) }
            completion(accepted)
            drainIfReady()
        case .delete(let id):
            var candidate = items
            let removed = NativeQueueRules.remove([id], from: &candidate)
            guard !removed.isEmpty else { completion(missing); return }
            if stage(candidate) { return }
            items = candidate
            remember(removed)
            completion(accepted)
            unyieldGoalIfQueueEmpty()
            takeQueuedWhileWaiting()
        case .clear:
            var candidate = items
            let removed = NativeQueueRules.remove(items.filter { $0.entry.state == .queued }.map(\.entry.id), from: &candidate)
            if stage(candidate) { return }
            items = candidate
            remember(removed)
            completion(accepted)
            unyieldGoalIfQueueEmpty()
        case .restore(let ids, let index):
            var seen = Set<UUID>()
            // Older handoffs may have kept a closed automation item in Undo.
            let restoring = ids.filter { seen.insert($0).inserted && !isAutomation($0) }
                .compactMap { id in deleted.first { $0.item.entry.id == id && !isAutomation($0.item) }?.item }
            guard localReviewRetry || !restoring.contains(where: { $0.reviewFingerprint != nil }) else {
                completion(.failure(code: "local_review_required", message: "Restore this message on its owning Mac."))
                return
            }
            guard !restoring.isEmpty else { completion(missing); return }
            var candidate = items
            NativeQueueRules.insert(restoring.map { var item = $0; item.entry.held = false; item.holdUntil = nil; return item },
                                    atQueuedIndex: index, into: &candidate)
            guard admitsQueue(candidate) else { completion(queueFull); return }
            if stage(candidate) { return }
            items = candidate
            deleted.removeAll { entry in ids.contains(entry.item.entry.id) }
            if running { signalParentInput(waiting: true) }
            yieldGoalToQueue()
            completion(accepted)
            drainIfReady()
        case .move(let id, let index):
            var candidate = items
            guard NativeQueueRules.move(id, toQueuedIndex: index, in: &candidate) else { completion(missing); return }
            if stage(candidate) { return }
            items = candidate
            completion(accepted)
        case .hold(let id, let held):
            guard let index = items.firstIndex(where: { $0.entry.id == id }) else { completion(missing); return }
            var candidate = items
            candidate[index].entry.held = held
            candidate[index].holdUntil = held ? Date().addingTimeInterval(Self.holdLease) : nil
            if stage(candidate) { return }
            items = candidate
            if held {
                queue.asyncAfter(deadline: .now() + Self.holdLease + 0.05) { [weak self] in
                    guard let self else { return }
                    self.releaseLapsedHolds()
                    self.drainIfReady()
                    self.commit()
                }
            }
            completion(accepted)
            if !held { drainIfReady() }
        case .setMode(let mode):
            if stage(items, mode: mode) { return }
            modeOverride = mode
            completion(accepted)
        case .steer(let ids):
            guard piBusy || handOffBegan else { sendNow(ids, completion: completion, operationID: operationID); return }
            // Send Now also comes through here when busy. Never inject an
            // automation into another turn, even in a mixed selection.
            guard !ids.contains(where: { isAutomation($0) }) else {
                completion(.failure(code: "automation_turn_busy", message: "This loop needs its own turn. Wait for the current turn to finish."))
                return
            }
            guard canSteerNow else {
                if reviewedRetrySteer && !reviewed.isEmpty {
                    var pending = sendAfterCapture ?? []
                    for id in ids where !pending.contains(id) { pending.append(id) }
                    sendAfterCapture = pending
                    for (id, fingerprint) in reviewedRetryFingerprints {
                        sendAfterCaptureReviewFingerprints[id] = fingerprint
                    }
                    armPushForResume()
                    paused = false
                    queueNotice = nil
                    commit()
                    completion(accepted)
                    return
                }
                // A prompt of ours is on its way and pi has not started it, or pi compacts or is
                // being stopped for an interrupt: these go right after what is ahead of them.
                for (offset, id) in ids.enumerated() { NativeQueueRules.move(id, toQueuedIndex: waitingHeadIndex + offset, in: &items) }
                completion(accepted)
                return
            }
            var candidate = items
            let steered = NativeQueueRules.steer(ids, in: &candidate)
            guard !steered.isEmpty else { completion(missing); return }
            for id in steered {
                if let index = candidate.firstIndex(where: { $0.entry.id == id }) { candidate[index].agentMessage?.isSteer = true }
            }
            if stage(candidate) { return }
            items = candidate
            for id in steered {
                steerDispatch(id, authorization: authorization) { [weak self] failure in
                    // Back to the head of the queue, and say why.
                    guard let self, let failure, case .failure(_, let message) = failure else { return }
                    NativeQueueRules.unsteer(id, in: &self.items)
                    if let index = self.items.firstIndex(where: { $0.entry.id == id }) { self.items[index].agentMessage?.isSteer = false }
                    self.queueNotice = message
                    self.commit()
                }
            }
            completion(accepted)
        case .unsteer(let id):
            guard items.contains(where: { $0.entry.id == id && $0.entry.state == .steering }) else { completion(missing); return }
            unsteer(id) { completion($0 ?? accepted) }
        case .sendNow(let ids):
            let approved = Dictionary<UUID, Data>(uniqueKeysWithValues: reviewed.compactMap { item -> (UUID, Data)? in
                guard let fingerprint = item.reviewFingerprint else { return nil }
                return (item.entry.id, fingerprint)
            })
            sendQueuedNow(ids, operationID: operationID, localReviewRetry: localReviewRetry,
                          reviewedRetryFingerprints: approved, completion: completion)
        case .retryReviewed(let id, let token):
            guard localReviewRetry else {
                completion(.failure(code: "local_review_required", message: "Review this message on its owning Mac before retrying."))
                return
            }
            guard let item = items.first(where: { $0.entry.id == id && $0.entry.state == .queued && $0.reviewFingerprint != nil }),
                  token == localReviewImageToken(for: item) else {
                completion(.failure(code: "review_stale", message: "This message changed after review. Reopen it on the owning Mac before retrying."))
                return
            }
            guard localReviewAttachmentsInspected(item, token: token) else {
                completion(.failure(code: "review_attachments_required", message: "Open every attachment on this Mac before retrying this message."))
                return
            }
            let fingerprint = RPCThreadState.heldSendFingerprint(item)
            let approved = [id: fingerprint]
            sendQueuedNow([id], operationID: operationID, localReviewRetry: true,
                          reviewedRetryFingerprints: approved, completion: completion)
        case .interrupt(let ids):
            guard !ids.contains(where: { isAutomation($0) }) else {
                completion(.failure(code: "automation_turn_busy", message: "This loop needs its own turn. Wait for the current turn to finish."))
                return
            }
            if items.contains(where: { ids.contains($0.entry.id) && $0.entry.state == .queued }) { interruptGoal() }
            interrupt(ids, operationID: operationID, completion: completion)
        }
    }

    /// A person resuming or setting a goal ends a Stop, as Continue does. Taken when the command is sent with nothing
    /// running, and applied once pi accepts it, unless another Stop arrived meanwhile.
    func stopEnder() -> () -> Void {
        guard !running else { return {} }
        let epoch = recoveryEpoch
        return { [weak self] in
            if self?.recoveryEpoch == epoch { self?.stopRequested = false }
        }
    }

    /// Send now: pi is idle, or settled with its turn's end still being recorded (these go the
    /// moment it is), else a steer.
    func sendQueuedNow(_ ids: [UUID], operationID: UUID, localReviewRetry: Bool = false,
                       reviewedRetryFingerprints: [UUID: Data] = [:],
                       completion: @escaping (NativeThreadResult) -> Void) {
        if handOffBegan, !running {
            guard !ids.contains(where: { isAutomation($0) }) else {
                completion(.failure(code: "automation_turn_busy", message: "This loop needs its own turn. Wait for the current turn to finish."))
                return
            }
            guard items.contains(where: { ids.contains($0.entry.id) && $0.entry.state == .queued }) else {
                completion(.failure(code: "queue_item_unavailable", message: "That message is no longer queued."))
                return
            }
            resumeForHandOff()
            return perform(.steer(ids: ids), operationID: operationID, localReviewRetry: localReviewRetry,
                           reviewedRetrySteer: localReviewRetry, reviewedRetryFingerprints: reviewedRetryFingerprints,
                           completion: completion)
        }
        if settleCapture != nil, !running, dispatches.isEmpty {
            let chosen = ids.filter { id in items.contains { $0.entry.id == id && $0.entry.state == .queued } }
            guard !chosen.isEmpty else {
                completion(.failure(code: "queue_item_unavailable", message: "That message is no longer queued."))
                return
            }
            sendAfterCapture = chosen
            sendAfterCaptureReviewFingerprints = Dictionary(uniqueKeysWithValues: reviewedRetryFingerprints.compactMap { entry in
                chosen.contains(entry.key) ? (entry.key, entry.value) : nil
            })
            armPushForResume()
            paused = false
            queueNotice = nil
            commit()
            completion(.accepted(operationID: operationID))
            return
        }
        guard !piBusy else {
            perform(.steer(ids: ids), operationID: operationID, localReviewRetry: localReviewRetry,
                    reviewedRetrySteer: localReviewRetry, reviewedRetryFingerprints: reviewedRetryFingerprints,
                    completion: completion)
            return
        }
        sendNow(ids, completion: completion, operationID: operationID)
    }

    /// A failed turn's push ends its run while the queue waits, so resuming the queue starts another.
    private func armPushForResume() {
        guard paused else { return }
        pushRunArmed = true
        pushAwaitingStart = !running
    }

    /// pi can take a steer now: a run is going, and nothing keeps a prompt from queueing in it.
    var canSteerNow: Bool { running && compactingRun == nil && interrupting == nil }

    /// Where a message that waits instead of steering goes: after the messages an interrupt is
    /// stopping pi for, else first.
    var waitingHeadIndex: Int { interrupting?.count ?? 0 }

    /// Only a withdrawal releases the wait. A batch leaving the editable queue for pi is still input.
    private func parentInputWithdrawn() {
        guard parentInputWaiting == true, items.isEmpty, !dispatches.contains(where: { !$0.items.isEmpty }) else { return }
        signalParentInput(waiting: false)
    }

    /// Keeps deleted items for Undo. One carrying design references keeps them only for `deletedPayloadWindow`
    /// (its `holdUntil`), withheld from pi meanwhile; then it is forgotten and its grants and copies are withdrawn.
    private func remember(_ removed: [(item: QueueItem, index: Int)]) {
        if !removed.isEmpty { parentInputWithdrawn() }
        let due = Date().addingTimeInterval(deletedPayloadWindow)
        for var entry in removed {
            if let review = entry.item.review {
                onReviewWithdrawn?(review)
                entry.item.review = nil
            }
            // Retiring a run is final. Undo is for ordinary queued input only.
            if isAutomation(entry.item) {
                onQueuedMessageRemoved?(entry.item.entry.id)
                continue
            }
            if !entry.item.designPayloads.isEmpty { entry.item.holdUntil = due }
            deleted.append(entry)
        }
        if deleted.count > Self.deletedLimit {
            let over = deleted.count - Self.deletedLimit
            let evicted = deleted.prefix(over).flatMap(\.item.designPayloads)
            deleted.removeFirst(over)
            if !evicted.isEmpty { onDesignPayloadsWithdrawn?(evicted) }
        }
        if removed.contains(where: { !$0.item.designPayloads.isEmpty }) { scheduleDesignPayloadWithdrawal() }
        unknownQueueChildren.formIntersection(items.map(\.entry.id) + deleted.map(\.item.entry.id))
    }

    func scheduleDesignPayloadWithdrawal() {
        queue.asyncAfter(deadline: .now() + deletedPayloadWindow + 0.05) { [weak self] in
            self?.withdrawDeletedDesignPayloads()
        }
    }

    /// Forgets the deleted messages whose references are due, or every one carrying some (`all`, when pi exits).
    func withdrawDeletedDesignPayloads(all: Bool = false) {
        let now = Date()
        let due = deleted.filter { !$0.item.designPayloads.isEmpty && (all || ($0.item.holdUntil ?? .distantPast) <= now) }
        guard !due.isEmpty else { return }
        deleted.removeAll { entry in due.contains { $0.item.entry.id == entry.item.entry.id } }
        onDesignPayloadsWithdrawn?(due.flatMap(\.item.designPayloads))
    }

    private func releaseLapsedHolds() {
        let now = Date()
        for index in items.indices where items[index].entry.held && (items[index].holdUntil ?? .distantPast) <= now {
            items[index].entry.held = false
            items[index].holdUntil = nil
        }
    }

    // MARK: - Delivery

    /// pi is idle and the user asked for these now: they open the next turn (joined when there
    /// are several), and the rest of a paused queue resumes after it.
    func sendNow(_ ids: [UUID], completion: @escaping (NativeThreadResult) -> Void, operationID: UUID) {
        if discardStaleAuthorizedItems() { commit() }
        var seen = Set<UUID>()
        let chosen = ids.filter { seen.insert($0).inserted }.compactMap { id in items.first { $0.entry.id == id && $0.entry.state == .queued } }
        guard !chosen.isEmpty else {
            completion(.failure(code: "queue_item_unavailable", message: "That message is no longer queued."))
            return
        }
        let missingAuthorization = chosen.contains { item in
            (item.authorizationIDs ?? []).contains { queuedAuthorizations[$0] == nil }
        }
        guard !missingAuthorization else {
            paused = true
            queueNotice = "A queued input lost its authorization after restart. Check the conversation before sending it."
            commit()
            completion(.failure(code: "authorization_uncertain", message: queueNotice ?? "Queued input authorization is unavailable."))
            return
        }
        guard chosen.allSatisfy({ queueAuthorization([$0])() }) else {
            completion(.failure(code: "delivery_changed", message: "This queued input is no longer authorized."))
            return
        }
        armPushForResume()
        // The chosen items go first, in the order given.
        let rest = items.filter { item in !chosen.contains { $0.entry.id == item.entry.id } }
        paused = rest.contains(where: { $0.reviewFingerprint != nil })
        queueNotice = paused ? Self.localReviewNotice : nil
        items = chosen + rest
        NativeQueueRules.normalize(&items)
        deliver(count: NativeQueueRules.batchCount(chosen, mode: .all))
        completion(.accepted(operationID: operationID))
    }

    /// Takes back the queued results of dispatches the model has read from a tool since (`fleetResultRead`). One the person is
    /// editing, or has edited, stays, and so does everything while a send or an edit is being saved: the next drain looks again.
    func withdrawReadResults() {
        guard let fleetResultRead, startingQueueChild == nil, !recoveryPreparations.values.contains(where: { $0.operation != nil }) else { return }
        let read = Set(items.filter { $0.entry.state == .queued && !$0.entry.held && $0.fleetResultID.map(fleetResultRead) == true }.map(\.entry.id))
        guard !read.isEmpty else { return }
        items.removeAll { read.contains($0.entry.id) }
        parentInputWithdrawn()
        unyieldGoalIfQueueEmpty()
        commit()
        // A turn that ended with only these left to send is done.
        if items.isEmpty { idleAfterQueue() }
    }

    /// The queue goes when pi is idle, not paused, holds no question, and no editor holds it.
    func drainIfReady() {
        guard workAdmission(), !heldForHandOff else { return }
        if discardStaleAuthorizedItems() { commit() }
        guard startingQueueChild == nil, !items.contains(where: { unknownQueueChildren.contains($0.entry.id) }) else { return }
        if let ids = sendAfterCapture, settleCapture == nil {
            guard session.isAlive, isServable, dialogs.isEmpty else { return }
            sendAfterCapture = nil
            let approvedReviews = sendAfterCaptureReviewFingerprints
            sendAfterCaptureReviewFingerprints.removeAll()
            let remaining = ids.filter { id in items.contains { $0.entry.id == id && $0.entry.state == .queued } }
            let reviewed = items.filter { remaining.contains($0.entry.id) && $0.reviewFingerprint != nil }
            guard reviewed.allSatisfy({ item in
                item.reviewFingerprint == RPCThreadState.heldSendFingerprint(item)
                    && approvedReviews[item.entry.id] == item.reviewFingerprint
            }) else {
                paused = true
                queueNotice = Self.localReviewNotice
                commit()
                return
            }
            if !remaining.isEmpty {
                sendQueuedNow(remaining, operationID: UUID(), localReviewRetry: !reviewed.isEmpty,
                              reviewedRetryFingerprints: approvedReviews) { _ in }
                return
            }
        }
        guard !items.contains(where: { $0.reviewFingerprint != nil }) else { return }
        releaseLapsedHolds()
        // A thread waiting on background work runs, and still takes what is queued.
        guard !piBusy else { return takeQueuedWhileWaiting() }
        withdrawReadResults()
        guard session.isAlive, isServable, dialogs.isEmpty else { return }
        while !aloneAfterCapture.isEmpty {
            let id = aloneAfterCapture.removeFirst()
            guard paused, items.contains(where: { $0.entry.id == id && $0.entry.state == .queued }) else { continue }
            deliver(count: 1, only: id)
            return
        }
        guard !paused else { return }
        // An interrupt's messages are an explicit send: an editor open on another one doesn't hold them.
        if let ids = interrupting {
            guard !interruptAbortPending else { return }
            interrupting = nil
            let remaining = ids.filter { id in items.contains { $0.entry.id == id && $0.entry.state == .queued } }
            if !remaining.isEmpty {
                sendNow(remaining, completion: { _ in }, operationID: UUID())
                return
            }
        }
        guard !items.contains(where: { $0.entry.held }) else { return }
        let queued = items.filter { $0.entry.state == .queued }
        let count = NativeQueueRules.batchCount(queued, mode: effectiveMode)
        guard count > 0 else { unyieldGoalIfQueueEmpty(); return }
        deliver(count: count)
    }

    /// Called while pi awaits its turn-end extension hook, before it dequeues steering.
    /// The host keeps editing ownership until this point; one host-selected batch goes to pi.
    func deliverAtBoundary(expiresAt: Double, commands: Bool = false, completion: @escaping () -> Void) {
        guard workAdmission(), !heldForHandOff, running, !paused, !stopRequested, session.isAlive, isServable,
              dialogs.isEmpty, compactingRun == nil, retry == nil,
              !inputActive, !inputOutcomeUnknown, dispatches.isEmpty, preparingPrompts.isEmpty, recoveryPreparations.isEmpty,
              interrupting == nil, !interruptAbortPending, settleCapture == nil, sendAfterCapture == nil,
              !restoringRecovery, !recoveryWaiting, recoveryPending == nil, !recoveryResumePending, retryDispatch == nil,
              steersInFlight == 0, unboundSteers.isEmpty, piSteering.isEmpty, piFollowUp.isEmpty,
              startingQueueChild == nil, unknownQueueChildren.isEmpty, sendingDesignPayloads.isEmpty,
              !items.contains(where: { $0.reviewFingerprint != nil }),
              expiresAt.isFinite, expiresAt > Date().timeIntervalSince1970 * 1000 else { completion(); return }
        releaseLapsedHolds()
        guard !items.contains(where: { $0.entry.held }) else { completion(); return }
        withdrawReadResults()
        let queued = items.filter { $0.entry.state == .queued }
        // Commands and templates retain their existing settled-run semantics.
        guard let first = queued.first, commands || !first.promptText.hasPrefix("/") else { completion(); return }
        // Pi can consume steering before agent_end, sharing the previous
        // outcome. Automation tasks need their own settled run, not a steer.
        let count = NativeQueueRules.batchCount(queued, mode: effectiveMode)
        guard !queued.prefix(count).contains(where: { isAutomation($0) }) else {
            completion()
            return
        }
        deliver(count: count, delivery: .steer,
                expiresAt: expiresAt, completion: completion)
    }

    /// A thread waiting on background work has finished its reply, so what is queued is its next input.
    func takeQueuedWhileWaiting() {
        guard backgroundWork != nil else { return }
        // No settled run is coming for a command to wait for, and the adapter takes a skill at any time.
        deliverAtBoundary(expiresAt: Date().timeIntervalSince1970 * 1000 + 10_000, commands: true) {}
    }

    /// Hands the first `count` queued items (of the one `only` names, where given) to pi as one prompt.
    private func deliver(count: Int, only: UUID? = nil, delivery: RPCStreamingBehavior = .followUp, expiresAt: Double? = nil,
                         completion: @escaping () -> Void = {}) {
        var batch: [QueueItem] = []
        var bytes = 0
        for item in items.filter({ $0.entry.state == .queued && (only == nil || $0.entry.id == only) }).prefix(count) {
            let size = item.images.reduce(0) { $0 + $1.data.count }
            if !batch.isEmpty, bytes + size > Self.imageBytesLimit { break }
            bytes += size
            batch.append(item)
        }
        guard !batch.isEmpty else { completion(); return }
        // Keep the queued values visible until the pending checkpoint has been renamed.
        // The recovery-preparation lane keeps another drain from selecting this batch.
        // A message sent straight to interrupt is an ordinary one; several joined show apart.
        // A worker batch already has its own parts. Don't repeat the prompt on the wire
        // or label a report as a person's queued message.
        let reports = batch.count == 1 ? batch[0].workReportBatch : nil
        let agent = batch.count == 1 ? batch[0].agentMessage : nil
        let parts = batch.count == 1 && (batch[0].direct || reports != nil || agent != nil) ? nil : NativeQueueRules.parts(batch)
        // The latest record among them is the viewer's screen as the batch leaves.
        let context = batch.last { $0.context != nil }?.context
        let generation = generation
        let batchIsAutomation = batch.contains(where: { isAutomation($0) })
        dispatch(id: batch[0].entry.id, text: NativeQueueRules.joined(batch), context: context, images: batch.flatMap(\.images),
                 parts: parts, items: batch, delivery: delivery, expiresAt: expiresAt,
                 fleetResultID: batch.count == 1 ? batch[0].fleetResultID : nil,
                 isAutomationDelivery: batchIsAutomation, workReportBatch: reports, agentMessage: agent,
                 authorizationIDs: Array(Set(batch.flatMap { $0.authorizationIDs ?? [] })),
                 authorization: queueAuthorization(batch)) { [weak self] result in
            defer { completion() }
            guard let self, self.generation == generation else { return }
            guard case .failure(let code, let message) = result, code != "outcome_unknown" else { self.drainSaveRefusals = 0; return }
            // A refused save took nothing, so the batch is still queued, and nobody is waiting to send it again.
            if code == "persist_failed", !self.paused, !self.stopRequested, self.workAdmission(),
               (!batchIsAutomation || self.automationPermitted(batch[0].entry.id, isAutomation: true)),
               self.retryAfterSaveRefusal(attempt: self.drainSaveRefusals, { $0.drainIfReady() }) {
                self.drainSaveRefusals += 1
                self.commit()
                return
            }
            self.drainSaveRefusals = 0
            // Never put a stopped, cancelled or refused automation delivery back in the queue
            // where a later resume or human message could replay it without consent.
            let human = batch.filter { !self.isAutomation($0) }
            let withdrawn = batch.filter { self.isAutomation($0) }
            for item in withdrawn {
                if self.stopRequested || code == "send_cancelled" {
                    self.onQueuedMessageRemoved?(item.entry.id)
                } else {
                    self.onAutomationDeliveryFailed?(item.entry.id, code, message)
                }
            }
            if !human.isEmpty {
                // pi refused the delivery: the items return to the head, and the queue waits.
                NativeQueueRules.insert(human, atQueuedIndex: 0, into: &self.items)
                self.paused = true
                self.queueNotice = message
            } else if !withdrawn.isEmpty {
                self.items.removeAll { item in withdrawn.contains { $0.entry.id == item.entry.id } }
            }
            self.commit()
            if !self.paused, !self.stopRequested, !self.items.isEmpty { self.drainIfReady() }
            self.idleAfterQueue()
        }
        commit()
    }

    /// Sends one prompt pi is expected to start as a user message, showing it as a pending row
    /// until pi does. `streamingBehavior` is always given, so a pi that started a run on its
    /// own (an extension, a child's report) queues it instead of refusing it; while idle pi
    /// treats it as a plain prompt. A fenced design record (`context`) goes ahead of the text.
    func dispatch(id: UUID, text: String, context: String? = nil, images: [NativeImage], parts: [NativeQueuePart]?, items batch: [QueueItem],
                  designPayloads: [UUID] = [], elements: [BrowserElement] = [], delivery: RPCStreamingBehavior = .followUp, expiresAt: Double? = nil,
                  fleetResultID: UUID? = nil, isAutomationDelivery: Bool = false,
                  workReportBatch: NativeWorkReportBatch? = nil, agentMessage: NativeAgentMessage? = nil,
                  authorizationIDs: [UUID] = [],
                  review: ReviewDispatch? = nil, authorization: @escaping @Sendable () -> Bool = { true },
                  preparedAt: Double? = nil,
                  completion: @escaping (NativeThreadResult) -> Void) {
        // The final delivery kind wins: a steer request overtaken by a settle reads at the boundary.
        let agentMessage = agentMessage.map { var stamped = $0; stamped.isSteer = delivery == .steer; return stamped }
        let boundaryExpired = NativeThreadResult.failure(code: "boundary_expired", message: "Queue delivery timed out before the next turn. Resume the queue to try again.")
        guard expiresAt.map({ $0.isFinite && $0 > Date().timeIntervalSince1970 * 1000 }) ?? true else {
            finishPreparingAuthorization(id)
            completion(boundaryExpired); return
        }
        guard workAdmission(), authorization() else {
            finishPreparingAuthorization(id)
            completion(.failure(code: "host_updating", message: "Host update in progress."))
            return
        }
        let prompt = Self.prompt(text, context: context)
        if let failure = goalCommandFailure(prompt) {
            finishPreparingAuthorization(id)
            completion(failure)
            return
        }
        let automationSend = isAutomationDelivery || batch.contains(where: { isAutomation($0) }) || self.isAutomation(id)
        guard automationPermitted(id, isAutomation: automationSend) else {
            finishPreparingAuthorization(id)
            completion(.failure(code: "delivery_changed", message: AutomationDeliveryReview.changed))
            return
        }
        restartRequestID = nil
        recoveryDispatchID = nil
        recoveryToken = nil
        recoveryFence = nil
        recoveryResumePending = false
        stopRequested = false
        let expectsMessage = !isExtensionCommand(prompt)
        let sentAt = preparedAt ?? Date().timeIntervalSince1970 * 1000
        let dispatched = Dispatch(id: id, text: prompt, review: batch.count == 1 ? batch[0].review : review, images: images, sentAt: sentAt,
                                  parts: parts, items: batch, expectsMessage: expectsMessage,
                                  designPayloads: designPayloads + batch.flatMap(\.designPayloads), delivery: delivery,
                                  fleetResultID: fleetResultID, isAutomationDelivery: automationSend,
                                  workReportBatch: workReportBatch, agentMessage: agentMessage,
                                  authorizationIDs: authorizationIDs, context: context, elements: elements)
        if expectsMessage, preparedAt == nil {
            var candidate = checkpointForInput(dispatched.queueItem, pending: true)
            candidate.items.removeAll { item in batch.contains { $0.entry.id == item.entry.id } }
            prepareRecovery(candidate, operation: id, expiresAt: expiresAt, authorization: authorization) { [weak self] saved in
                guard let self else { return }
                guard saved else {
                    self.finishPreparingAuthorization(id)
                    completion(expiresAt.map { $0 <= Date().timeIntervalSince1970 * 1000 } == true ? boundaryExpired : Self.recoverySaveFailure)
                    return
                }
                self.dispatch(id: id, text: text, context: context, images: images, parts: parts, items: batch,
                              designPayloads: designPayloads, elements: elements, delivery: delivery, expiresAt: expiresAt,
                              fleetResultID: fleetResultID, isAutomationDelivery: automationSend,
                              workReportBatch: workReportBatch, agentMessage: agentMessage, authorizationIDs: authorizationIDs,
                              review: review, authorization: authorization, preparedAt: sentAt, completion: completion)
            }
            return
        }
        items.removeAll { item in batch.contains { $0.entry.id == item.entry.id } }
        dispatches.append(dispatched)
        finishPreparingAuthorization(id)
        if expectsMessage {
            var row = NativeThreadMessage.pendingSend(operationID: id, text: text, images: images.count,
                                                      timestamp: Date().timeIntervalSince1970 * 1000)
            row.origin = parts.map { .queue(parts: $0) }
            row.workReportBatch = workReportBatch
            row.agentMessage = agentMessage
            row.projectInput = projectInputs.first { $0.id == id }?.input
            live.append(LiveItem(kind: .pending(id), value: row, raw: nil, ended: false))
        }
        commit()
        let generation = generation
        var answered = false, started = false, wasAdmitted = false
        preparingPrompts[id] = { [weak self] result in
            guard !answered else { return }
            answered = true
            if self?.generation == generation { self?.preparingPrompts.removeValue(forKey: id) }
            completion(result)
        }
        if let expiresAt {
            queue.asyncAfter(deadline: .now() + max(0, (expiresAt - Date().timeIntervalSince1970 * 1000) / 1000)) { [weak self] in
                guard let self, self.generation == generation, !answered, !wasAdmitted,
                      let finish = self.preparingPrompts[id] else { return }
                self.dropDispatch(id)
                if delivery == .followUp { self.discardPreparedTurn?() }
                finish(boundaryExpired)
                self.commit()
            }
        }
        let send = { [weak self] in
            guard let self, !answered, !started, let completion = self.preparingPrompts[id] else { return }
            started = true
            guard self.generation == generation else {
                completion(.failure(code: "stale_session", message: "The session changed before pi started the send."))
                return
            }
            guard self.session.isAlive, self.dispatches.contains(where: { $0.id == id }), !self.stopRequested else {
                self.dropDispatch(id)
                self.discardPreparedTurn?()
                completion(.failure(code: "send_cancelled", message: "The send was cancelled before pi started it."))
                return
            }
            let remaining = expiresAt.map { ($0 - Date().timeIntervalSince1970 * 1000) / 1000 }
            guard remaining.map({ $0 > 0 }) ?? true else {
                self.dropDispatch(id)
                if delivery == .followUp { self.discardPreparedTurn?() }
                completion(boundaryExpired)
                return
            }
            guard self.startup?.permits(id) != false, self.automationPermitted(id, isAutomation: automationSend) else {
                self.dropDispatch(id)
                self.discardPreparedTurn?()
                completion(.failure(code: "delivery_changed", message: AutomationDeliveryReview.changed))
                return
            }
            let commandDone = self.beginCommandWindow(for: prompt)
            self.startup?.dispatching(id, prompt: prompt)
            self.requestInput(prompt: self.markedPrompt(prompt, id: id), images: images, delivery: delivery, workerReport: workReportBatch != nil,
                              timeout: remaining.map { min(5, $0) } ?? self.dispatchTimeout, expiresAt: expiresAt,
                              canSend: { !answered && authorization() && (expiresAt.map { $0 > Date().timeIntervalSince1970 * 1000 } ?? true) },
                              admitted: { [weak self] in
                wasAdmitted = true
                if let self, let index = self.dispatches.firstIndex(where: { $0.id == id }),
                   dispatched.items.count <= 1 {
                    if self.startup?.openingID == id, let opening = self.startup?.workerOpening,
                       opening.text == prompt {
                        self.dispatches[index].workerOwner = opening.owner
                    } else if authorizationIDs.count == 1, let input = self.workerInputs[authorizationIDs[0]],
                              input.operation == id, input.text == prompt {
                        self.dispatches[index].workerOwner = input.owner
                    }
                }
                if let review = dispatched.review, let self,
                   let index = self.dispatches.firstIndex(where: { $0.id == id && $0.review == review }) {
                    self.dispatches[index].reviewAdmitted = true
                }
                self?.preparingPrompts.removeValue(forKey: id)
            }, accepted: { [weak self] disposition in
                self?.startup?.accepted(id, disposition: disposition)
            }) { [weak self] failure in
                commandDone?()
                guard let self, !answered else { return }
                guard self.generation == generation else {
                    completion(.failure(code: "stale_session", message: "The session changed while the send was pending.")); return
                }
                let failure = !wasAdmitted && (expiresAt.map { $0 <= Date().timeIntervalSince1970 * 1000 } ?? false) ? boundaryExpired : failure
                if let failure, case .failure(let code, _) = failure, code != "outcome_unknown" {
                    self.dropDispatch(id)
                    self.discardPreparedTurn?()
                } else if let index = self.dispatches.firstIndex(where: { $0.id == id }) {
                    self.dispatches[index].responded = true
                    if delivery == .followUp { self.confirmDispatch(id) }
                }
                self.commit()
                completion(failure ?? .accepted(operationID: id))
                self.unyieldGoalIfQueueEmpty()
            }
        }
        // Boundary steering continues this run, like explicit steering; it starts no new Changes turn.
        if delivery == .followUp, expectsMessage, let beforePrompt { beforePrompt(send) } else { send() }
    }

    /// pi answered a prompt that has not started a message yet: if pi is not working, it never
    /// will (an input handler took it, or it ran as a command), so its row goes. A timed-out
    /// preflight can still start later: wait for its matching response before trusting idle.
    func confirmDispatch(_ id: UUID) {
        guard dispatches.contains(where: { $0.id == id }) else { return }
        let generation = generation
        session.request(.getState) { [weak self] result in
            guard let self, self.generation == generation, case .success(let response) = result, response.success,
                  response.data?["isStreaming"]?.boolValue == false, !self.inputOutcomeUnknown,
                  let dispatch = self.dispatches.first(where: { $0.id == id && $0.responded }) else { return }
            if dispatch.delivery == .steer {
                // A late boundary acknowledgement can arrive after settlement. Idle alone
                // cannot discard its host-owned batch: clear/reclaim pi's steering first.
                self.settled()
                return
            }
            self.dropDispatch(id)
            if let review = dispatch.review { self.onReviewWithdrawn?(review) }
            self.discardPreparedTurn?()
            self.onUnconsumedDispatchRetired?(id)
            self.commit()
            self.drainIfReady()
            self.idleAfterQueue()
        }
    }

    private func dropDispatch(_ id: UUID) {
        dispatches.removeAll { $0.id == id }
        live.removeAll { $0.kind == .pending(id) }
    }

    /// The fenced design record ahead of the text, except for a command, which pi reads only at
    /// the start of a message. A design comment, markup or reference is never a command: its fence
    /// always goes first, so words that start with "/" stay words.
    static func prompt(_ text: String, context: String?) -> String {
        guard let context, !text.hasPrefix("/") || DesignCommentFence.opens(context) || DesignMarkupFence.opens(context)
            || DesignReferenceFence.opens(context) || BrowserElementFence.opens(context) || DesignGitFence.opens(context) else { return text }
        return context + text
    }

    /// Validate the effective prompt at admission and delivery; fenced content is never a command.
    /// A command switched off in Settings ▸ Slash commands is refused here too: off disables it,
    /// typed or picked.
    private func goalCommandFailure(_ text: String, context: String? = nil) -> NativeThreadResult? {
        let prompt = Self.prompt(text, context: context)
        guard prompt.hasPrefix("/") else { return nil }
        let name = prompt.dropFirst().prefix { !$0.isWhitespace }
        if name == "shepherd-goal" { return .failure(code: "invalid", message: "This is a host control command. Use /goal.") }
        // With no goal controller (a side chat, or a thread an update adopted) an adapter would send /goal to the model as words.
        if name == "goal", !session.hasGoalController,
           let harness = usesMuseContext ? "Muse Code" : usesCodexContext ? "Codex" : usesAntigravityContext ? "Antigravity" : nil {
            return .failure(code: "unsupported", message: "Goals don’t work in this \(harness) thread. Send your message without /goal.")
        }
        if name == "goal", !goalsEnabled { return .failure(code: "unsupported", message: "Enable Goals in Settings > Experiments.") }
        if hiddenCommands.contains(String(name)) {
            return .failure(code: "unsupported", message: "/\(name) is disabled. Turn it back on in Settings ▸ Slash commands.")
        }
        return nil
    }

    func isExtensionCommand(_ text: String) -> Bool {
        guard text.hasPrefix("/") else { return false }
        let name = text.dropFirst().prefix { !$0.isWhitespace }
        // Looked up in everything pi listed: a disabled command is refused before it gets here.
        return allCommands?.contains { $0.name == name && $0.source == "extension" } == true
    }

    // MARK: - Steering

    /// Hands a steering item to pi. `done` gets nil once pi queued it (or ran it at once as a
    /// command, which leaves nothing to land), else the failure.
    func steerDispatch(_ id: UUID, authorization: @escaping () -> Bool = { true }, prepared: Bool = false, done: @escaping (NativeThreadResult?) -> Void) {
        if !prepared {
            prepareRecovery(recoveryCheckpoint(sessionID: piSessionID ?? ""), operation: id, authorization: authorization) { [weak self] saved in
                guard let self else { return }
                guard saved else { done(Self.recoverySaveFailure); return }
                self.steerDispatch(id, authorization: authorization, prepared: true, done: done)
            }
            return
        }
        guard let item = items.first(where: { $0.entry.id == id }) else { done(nil); return }
        if let failure = goalCommandFailure(item.promptText) { done(failure); return }
        let authorized = { authorization() && self.queueAuthorization([item])() }
        unboundSteers.append(id)
        steersInFlight += 1
        let commandDone = beginCommandWindow(for: item.promptText)
        let generation = generation
        requestInput(prompt: item.promptText, images: item.images, delivery: .steer, workerReport: item.workReportBatch != nil,
                     canSend: authorized) { [weak self] failure in
            commandDone?()
            guard let self else {
                done(.failure(code: "send_cancelled", message: "The session was retired before the send completed.")); return
            }
            defer { self.finishSteering() }
            guard self.generation == generation else {
                done(.failure(code: "stale_session", message: "The session changed while the send was pending.")); return
            }
            self.unboundSteers.removeAll { $0 == id }
            if failure == nil, let index = self.items.firstIndex(where: { $0.entry.id == id && $0.entry.state == .steering }),
               self.items[index].piText == nil {
                // pi answered without queueing anything: it ran the message at once (an
                // extension command), or an input handler took it.
                let item = self.items.remove(at: index)
                if let review = item.review { self.onReviewWithdrawn?(review) }
            }
            self.commit()
            // It may yet be queued when pi did not answer in time; settling sorts out one that
            // never lands.
            done(failure)
            self.unyieldGoalIfQueueEmpty()
        }
    }

    /// A restoration owns one slot across disk staging and every re-admission, in addition
    /// to individual steering prompts. Only the last owner may resume deferred settlement.
    private func finishSteering() {
        steersInFlight -= 1
        unyieldGoalIfQueueEmpty()
        resumeAfterSteering()
    }

    func resumeAfterSteering() {
        guard steersInFlight == 0 else { return }
        guard session.isAlive else { settleAwaitingSteers = false; return }
        guard !running else { return }
        guard !inputOutcomeUnknown else { settleAwaitingSteers = true; return }
        if settleAwaitingSteers {
            settleAwaitingSteers = false
            settled()
            commit()
        } else {
            drainIfReady()
            idleAfterQueue()
        }
    }

    /// pi's `queue_update`: binds steering items to the text pi queued for them.
    func piQueueChanged(steering: [String], followUp: [String]) {
        var previous = piSteering
        var added: [String] = []
        for text in steering {
            if let index = previous.firstIndex(of: text) { previous.remove(at: index) } else { added.append(text) }
        }
        for text in added {
            let exact = unboundSteers.first { id in items.first { $0.entry.id == id }?.promptText == text }
            // pi expands a template or skill before queueing it.
            let expanded = unboundSteers.first { id in items.first { $0.entry.id == id }.map { Self.mayBeRewritten($0.entry.text) } == true }
            guard let id = exact ?? expanded, let index = items.firstIndex(where: { $0.entry.id == id }) else { continue }
            items[index].piText = text
            unboundSteers.removeAll { $0 == id }
        }
        piSteering = steering
        piFollowUp = followUp
    }

    /// Capture before clear_queue: its reply must never adopt a later run's authorization or
    /// replace lost ownership with text-only records after Stop or a session switch.
    struct QueueRestoration {
        let generation: String
        let epoch: UInt64
        let wasRunning: Bool
        var items: [QueueItem]
        var dispatches: [Dispatch]

        // clear_queue returns only text. Match from the tail: pi may already have taken
        // a prefix without announcing message_start yet. Boundary sends precede explicit steers.
        typealias Match = (text: String, owned: UUID?, boundary: Dispatch?)

        func match(_ steering: [String]) -> [Match] {
            var remaining = items.filter { $0.entry.state == .steering }
            var boundary = dispatches.filter { $0.delivery == .steer }
            var matched: [Match] = []
            for text in steering.reversed() {
                if let index = remaining.lastIndex(where: { ($0.piText ?? $0.promptText).utf8.elementsEqual(text.utf8) }) {
                    matched.append((text, remaining.remove(at: index).entry.id, nil))
                } else if let index = boundary.lastIndex(where: { $0.text.utf8.elementsEqual(text.utf8) }) {
                    matched.append((text, nil, boundary.remove(at: index)))
                } else {
                    matched.append((text, nil, nil))
                }
            }
            return matched.reversed()
        }

        init(_ thread: RPCThreadState) {
            generation = thread.generation
            epoch = thread.recoveryEpoch
            wasRunning = thread.running
            items = thread.items
            dispatches = thread.dispatches
        }

        func isCurrent(_ thread: RPCThreadState) -> Bool {
            thread.generation == generation && thread.recoveryEpoch == epoch
                && !thread.stopRequested && (!wasRunning || thread.running)
        }
    }

    /// Takes a steering item back: pi's queue is emptied and everything else in it handed back.
    /// When pi's queue no longer held it, pi read it before the clear arrived: it lands where
    /// pi read it, and the request is refused.
    private func unsteer(_ id: UUID, done: @escaping (NativeThreadResult?) -> Void) {
        let origin = QueueRestoration(self)
        steersInFlight += 1
        clearPiQueue { [weak self] steering, followUp, failure in
            guard let self else { done(Self.recoverySaveFailure); return }
            defer { self.finishSteering() }
            if let failure { done(failure); return }
            var remaining = steering
            var returned = false
            var restoring = origin
            if origin.isCurrent(self) {
                // A message_start while clear_queue was in flight already consumed that owner.
                let live = Set(self.items.filter { $0.entry.state == .steering }.map { $0.entry.id })
                let active = Set(self.dispatches.map(\.id))
                restoring.items.removeAll { !live.contains($0.entry.id) }
                restoring.dispatches.removeAll { !active.contains($0.id) }
                if let index = restoring.match(steering).firstIndex(where: { $0.owned == id }),
                   let at = self.items.firstIndex(where: { $0.entry.id == id }) {
                    remaining.remove(at: index)
                    restoring.items.removeAll { $0.entry.id == id }
                    self.items[at].piText = nil
                    returned = NativeQueueRules.unsteer(id, in: &self.items)
                    if let back = self.items.firstIndex(where: { $0.entry.id == id }) { self.items[back].agentMessage?.isSteer = false }
                }
            }
            self.restorePiQueue(steering: remaining, followUp: followUp, origin: restoring) { saved in
                self.commit()
                if !saved, !origin.isCurrent(self) {
                    done(.failure(code: self.generation == origin.generation ? "send_cancelled" : "stale_session",
                                  message: "The run changed while the queue was being cleared. Nothing was resent."))
                } else {
                    done(!saved ? Self.recoverySaveFailure : returned ? nil : .failure(code: "queue_item_unavailable", message: "The agent has already read that message."))
                }
            }
        }
    }

    /// Everything `clear_queue` returned goes back to pi in order: this host's steering items
    /// are steered again, anything else pi had queued (an extension's) is re-sent as it was.
    func restorePiQueue(steering: [String], followUp: [String], origin: QueueRestoration,
                        completion: @escaping (Bool) -> Void = { _ in }) {
        let generation = origin.generation
        let authorized = { [weak self] in self.map { origin.isCurrent($0) } ?? false }
        steersInFlight += 1
        func finish(_ saved: Bool) {
            completion(saved)
            finishSteering()
        }
        func restoreUnowned(_ text: String, delivery: RPCStreamingBehavior, done: @escaping (NativeThreadResult?) -> Void) {
            let id = UUID()
            requestInput(prompt: text, images: [], delivery: delivery, canSend: authorized) { [weak self] failure in
                defer { done(failure) }
                guard let self, self.generation == generation, case .failure(let code, let message) = failure, code != "outcome_unknown" else { return }
                self.items.append(QueueItem(entry: NativeQueuedMessage(id: id, text: text, sentAt: Date().timeIntervalSince1970 * 1000), images: []))
                self.paused = true
                self.queueNotice = message
                self.commit()
            }
        }
        let restoring = origin.match(steering)
        if authorized() {
            for entry in restoring {
                if let id = entry.owned, let index = items.firstIndex(where: { $0.entry.id == id }) {
                    items[index].piText = nil
                }
            }
        }
        // One durable checkpoint precedes every re-steer, including boundary batches. Keep
        // owned and unowned input in pi's original order; independent saves invalidate peers.
        prepareRecovery(recoveryCheckpoint(sessionID: piSessionID ?? ""), authorization: authorized) { [weak self] saved in
            guard let self else { completion(false); return }
            guard saved else {
                // clear_queue already took these out of pi. A failed/cancelled checkpoint
                // must keep their original ownership and images, not silently lose the batch.
                self.reclaim(matched: restoring, followUp: followUp, origin: origin)
                self.paused = true
                self.queueNotice = "The queued messages could not be restored to the agent. Resume the queue to try again."
                self.commit()
                finish(false)
                return
            }
            var pending = restoring.count + followUp.count
            var restored = true
            guard pending > 0 else { finish(true); return }
            func admitted(_ failure: NativeThreadResult?) {
                restored = restored && failure == nil
                pending -= 1
                if pending == 0 { finish(restored) }
            }
            for entry in restoring {
                if let dispatch = entry.boundary {
                    self.requestInput(prompt: entry.text, images: dispatch.images, delivery: .steer, workerReport: dispatch.workReportBatch != nil,
                                      canSend: { authorized() && self.queueAuthorization(dispatch.items)() }) { [weak self] failure in
                        defer { admitted(failure) }
                        guard let self, self.generation == generation, case .failure(let code, let message) = failure, code != "outcome_unknown" else { return }
                        self.dropDispatch(dispatch.id)
                        NativeQueueRules.insert(dispatch.items, atQueuedIndex: 0, into: &self.items)
                        self.paused = true
                        self.queueNotice = message
                        self.commit()
                    }
                } else if let id = entry.owned {
                    self.steerDispatch(id, authorization: authorized, prepared: true) { [weak self] failure in
                        defer { admitted(failure) }
                        guard let self, self.generation == generation, case .failure(let code, let message) = failure, code != "outcome_unknown" else { return }
                        NativeQueueRules.unsteer(id, in: &self.items)
                        self.paused = true
                        self.queueNotice = message
                        self.commit()
                    }
                } else { restoreUnowned(entry.text, delivery: .steer, done: admitted) }
            }
            for text in followUp { restoreUnowned(text, delivery: .followUp, done: admitted) }
        }
    }

    /// `clear_queue`, answering with what pi had queued.
    func clearPiQueue(_ done: @escaping (_ steering: [String], _ followUp: [String], _ failure: NativeThreadResult?) -> Void) {
        session.request(.clearQueue) { result in
            if let failure = Self.dispatchFailure(result) { done([], [], failure); return }
            guard case .success(let response) = result else { done([], [], nil); return }
            let steering = response.data?["steering"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let followUp = response.data?["followUp"]?.arrayValue?.compactMap(\.stringValue) ?? []
            done(steering, followUp, nil)
        }
    }

    /// Steering items pi still holds go back to the queue's head, in order; anything else pi
    /// had queued joins the queue after them, so nothing is lost. Items pi no longer holds have
    /// landed (or are landing).
    func reclaim(steering: [String], followUp: [String]) {
        let origin = QueueRestoration(self)
        reclaim(matched: origin.match(steering), followUp: followUp, origin: origin)
    }

    // Reuse the same owners as readmission. A fresh search by text could revive a
    // consumed prefix instead of returning the identical remaining steer and its images.
    private func reclaim(matched: [QueueRestoration.Match], followUp: [String], origin: QueueRestoration) {
        let sameGeneration = origin.generation == generation
        var remaining: [String] = []
        var back: [QueueItem] = []
        for entry in matched {
            if let dispatch = entry.boundary {
                back.append(contentsOf: dispatch.items)
                if sameGeneration { dropDispatch(dispatch.id) }
            } else if let id = entry.owned, var item = origin.items.first(where: { $0.entry.id == id }) {
                item.piText = nil
                back.append(item)
            } else {
                remaining.append(entry.text)
            }
        }
        if sameGeneration {
            // Already-queued records may have been edited while clear_queue was pending.
            // Keep them; insert below also leaves a newer generation's reused IDs alone.
            items.removeAll { item in item.entry.state == .steering && back.contains { $0.entry.id == item.entry.id } }
        }
        let now = Date().timeIntervalSince1970 * 1000
        let adopted = (remaining + followUp).map {
            QueueItem(entry: NativeQueuedMessage(id: UUID(), text: $0, sentAt: now), images: [])
        }
        let ownedByDispatch = Set(dispatches.flatMap { [$0.id] + $0.items.map(\.entry.id) })
        let currentIDs = Set(items.map(\.entry.id))
        // Reset preserved old owned records before dropping dispatches. An ID missing in the
        // newer generation was subsequently removed/consumed there; a late reply cannot revive it.
        var restoredBack = back.filter { !ownedByDispatch.contains($0.entry.id)
            && (sameGeneration || currentIDs.contains($0.entry.id)) }
        if stopRequested {
            let automationBack = restoredBack.filter { isAutomation($0) }
            restoredBack.removeAll { isAutomation($0) }
            for item in automationBack { onQueuedMessageRemoved?(item.entry.id) }
        }
        NativeQueueRules.insert(restoredBack + adopted, atQueuedIndex: 0, into: &items)
        if sameGeneration {
            let originalIDs = Set(origin.items.map(\.entry.id))
            unboundSteers.removeAll { originalIDs.contains($0) }
        }
    }

    // MARK: - Stop and settle

    /// Stop reached a prompt the host still held ahead of Kestrel (its hooks were running), so Kestrel never took it: it
    /// goes back to the head of the queue, as steering pi never read does.
    func reclaimHeld(_ prompt: String) {
        var back: [QueueItem] = []
        if let dispatch = dispatches.first(where: { $0.expectsMessage && markedPrompt($0.text, id: $0.id) == prompt }) {
            back = dispatch.items.isEmpty ? [dispatch.queueItem] : dispatch.items
            dropDispatch(dispatch.id)
            discardPreparedTurn?()
        } else if let index = items.firstIndex(where: { $0.entry.state == .steering && ($0.piText ?? $0.promptText) == prompt }) {
            var item = items.remove(at: index)
            item.piText = nil
            unboundSteers.removeAll { $0 == item.entry.id }
            back = [item]
        }
        guard !back.isEmpty else { return }
        NativeQueueRules.insert(back, atQueuedIndex: 0, into: &items)
        commit()
    }

    /// Stop: pi's queue is emptied first (pi's recipe; `abort` alone still delivers it), steering
    /// items return to the queue, and the queue pauses until the user resumes it.
    /// Stop/reset/exit must answer a send even while its filesystem preparation is still held.
    /// Project cancellation must not erase later ordinary sends in this same worker.
    func cancelExecutionPrompt(_ operation: UUID) -> Bool {
        let staging = recoveryPreparations.filter { $0.value.operation == operation }
        for (id, pending) in staging {
            recoveryPreparations.removeValue(forKey: id)
            pending.completion(false)
        }
        if !staging.isEmpty {
            // A boundary batch stays in the host queue until its checkpoint commits. Its
            // failure callback may retain the batch; withdraw this operation afterwards.
            items.removeAll { $0.entry.id == operation }
            commit()
            drainIfReady()
            return true
        }
        if let dispatch = dispatches.first(where: { $0.id == operation || $0.items.contains { $0.entry.id == operation } }),
           let done = preparingPrompts.removeValue(forKey: dispatch.id) {
            let wasPaused = paused, notice = queueNotice
            dropDispatch(dispatch.id)
            discardPreparedTurn?()
            // deliver's failure callback restores its batch and pauses it. Let it restore any
            // unrelated messages first, then withdraw only this operation and preserve queue policy.
            done(.failure(code: "send_cancelled", message: "Project execution was cancelled before delivery."))
            items.removeAll { $0.entry.id == operation }
            paused = wasPaused || paused
            if notice != nil { queueNotice = notice }
            commit()
            drainIfReady()
            return true
        }
        if let index = items.firstIndex(where: { $0.entry.id == operation && $0.entry.state != .steering }) {
            items.remove(at: index)
            commit()
            return true
        }
        return false
    }

    func cancelPreparingPrompts() {
        recoveryEpoch &+= 1
        let staging = recoveryPreparations
        recoveryPreparations.removeAll()
        staging.values.forEach { $0.completion(false) }
        cancelRecovery()
        cancelWaitingInputs()
        let pending = preparingPrompts
        preparingPrompts.removeAll()
        sendAfterCapture = nil
        sendAfterCaptureReviewFingerprints.removeAll()
        aloneAfterCapture = []
        if !pending.isEmpty { discardPreparedTurn?() }
        for (id, completion) in pending {
            dropDispatch(id)
            completion(.failure(code: "send_cancelled", message: "The send was cancelled before pi started it."))
        }
        if !pending.isEmpty { commit() }
    }

    /// Server queue: withdraws one pending automation delivery from every queue and staging
    /// lane without touching unrelated human input.
    func withdrawAutomationDelivery(_ operation: UUID) {
        _ = cancelExecutionPrompt(operation)
        let removed = NativeQueueRules.remove([operation], from: &items)
        if !removed.isEmpty {
            parentInputWithdrawn()
            unyieldGoalIfQueueEmpty()
            commit()
        }
    }

    /// Server queue: withdraws every queued or staged automation delivery (keeping human items
    /// intact) and notifies the run log that each was not sent.
    func withdrawQueuedAutomationDeliveries(asFailure: (code: String, message: String)? = nil) {
        let queued = items.filter { isAutomation($0) && $0.entry.state == .queued }.map(\.entry.id)
        if !queued.isEmpty {
            items.removeAll { queued.contains($0.entry.id) }
            parentInputWithdrawn()
            for id in queued {
                if let failure = asFailure { onAutomationDeliveryFailed?(id, failure.code, failure.message) }
                else { onQueuedMessageRemoved?(id) }
            }
        }
    }

    func stop(afterProjectChildren helpersUnknown: Bool? = nil, explicit: Bool = false, ifCurrent: @escaping () -> Bool = { true },
              _ done: @escaping (Result<RPCResponse, RPCError>) -> Void) {
        guard ifCurrent() else { done(.failure(.inputRejected)); return }
        onStopRequested?(explicit)
        refuseDialogs()
        goalYieldGeneration = nil
        refusedResume = nil
        // pi's abort signal does not reach a nested pre-settlement model call. Cancel the
        // controller first; stdin preserves this command before clear_queue and abort.
        if goal?.isActive == true {
            session.send(.prompt(message: "/shepherd-goal {\"action\":\"pause\"}", streamingBehavior: .steer))
        }
        // Pause before setting stopRequested so synchronous startup/withdrawal callbacks
        // never see an unpaused queue.
        paused = true
        queueNotice = nil
        stopRequested = true
        for id in Array(queuedAuthorizations.keys) { queuedAuthorizations[id] = { false } }
        preparingAuthorizations.removeAll()
        restartRequestID = nil
        recoveryResumePending = false
        recoveryDispatchID = nil
        recoveryToken = nil
        recoveryFence = nil
        // Stop wins over an interrupt under way: its messages stay queued, and the queue waits.
        interrupting = nil
        aloneAfterCapture = []
        // A settle or a released editor can arrive before clear_queue answers.
        paused = true
        queueNotice = nil
        _ = discardStaleAuthorizedItems()
        // A held message waiting for a save slot is not sent behind the user's back.
        if awaitingSaveRetry { queueStagedOpenings(notice: nil) }
        cancelPreparingPrompts()
        withdrawQueuedAutomationDeliveries()
        let stopSaved = onRecoveryChanged?() != false
        commit() // Persist Stop before waiting for children or pi to acknowledge it.
        pruneQueuedAuthorizations()
        let abort: (Bool) -> Void = { [weak self] helpersUnknown in
            guard ifCurrent() else { done(.failure(.inputRejected)); return }
            self?.clearPiQueue { [weak self] steering, followUp, _ in
                guard let self else { return }
                guard ifCurrent() else { done(.failure(.inputRejected)); return }
                self.reclaim(steering: steering, followUp: followUp)
                self.commit()
                self.session.request(.abort) { result in
                    done(!stopSaved ? .failure(.inputRejected) : helpersUnknown ? .failure(.timeout) : result)
                }
            }
        }
        if let helpersUnknown { abort(helpersUnknown) }
        else if let stopProjectChildren {
            // Still stop the root on a helper failure, without claiming the combined stop succeeded.
            stopProjectChildren(explicit) { abort($0 != nil) }
        } else { abort(false) }
    }

    /// Ends pi's run as Stop does, except the queue is not paused: what the user queued during it
    /// runs next, as after any turn. For a run Shepherd started on its own behalf and bounds (a
    /// design's Git merge turn), never for the user's Stop.
    func abortRunKeepingQueue(_ done: @escaping () -> Void) {
        refuseDialogs()
        stopRequested = true
        cancelPreparingPrompts()
        clearPiQueue { [weak self] steering, followUp, _ in
            guard let self else { done(); return }
            self.reclaim(steering: steering, followUp: followUp)
            self.commit()
            self.session.request(.abort) { _ in done() }
        }
    }

    /// `agent_settled`: pi is idle. Prompts it accepted but never started are over; steering it
    /// never read (queued after its last look) is reclaimed; then the queue goes.
    func settled() {
        for dispatch in dispatches where dispatch.responded && !inputOutcomeUnknown && dispatch.delivery == .followUp {
            dropDispatch(dispatch.id)
            if let review = dispatch.review { onReviewWithdrawn?(review) }
            onUnconsumedDispatchRetired?(dispatch.id)
        }
        if runFailed, !stopRequested, !items.isEmpty {
            paused = true
            queueNotice = "The agent's turn ended with an error, so the queue is waiting."
        }
        // A steer pi has not answered may not be in its queue yet: clearing now would miss it.
        guard steersInFlight == 0, !inputOutcomeUnknown else {
            settleAwaitingSteers = true
            return
        }
        guard items.contains(where: { $0.entry.state == .steering }) || !piSteering.isEmpty || !piFollowUp.isEmpty
                || dispatches.contains(where: { $0.delivery == .steer }) else {
            drainIfReady()
            idleAfterQueue()
            return
        }
        clearPiQueue { [weak self] steering, followUp, failure in
            guard let self else { return }
            guard failure == nil else {
                self.paused = true
                self.queueNotice = "Could not reclaim the agent's queued messages. The queue is waiting."
                self.commit()
                return
            }
            self.reclaim(steering: steering, followUp: followUp)
            // A boundary prompt consumed by an input handler left no message or queued text.
            for dispatch in self.dispatches where dispatch.delivery == .steer && dispatch.responded && !self.inputOutcomeUnknown {
                self.dropDispatch(dispatch.id)
                if let review = dispatch.review { self.onReviewWithdrawn?(review) }
                self.onUnconsumedDispatchRetired?(dispatch.id)
            }
            // Steering that landed while the clear was on its way left no text behind.
            for item in self.items where item.entry.state == .steering {
                if let review = item.review { self.onReviewWithdrawn?(review) }
            }
            self.items.removeAll { $0.entry.state == .steering }
            self.commit()
            self.drainIfReady()
            self.idleAfterQueue()
        }
    }

    // MARK: - pi's user messages

    /// pi started a user message: it read it now, at this point in the run. It joins the thread
    /// here, carrying where it came from.
    func userMessageStarted(_ message: RPCMessage) {
        let text = message.texts.joined()
        var origin: NativeMessageOrigin?
        var operationID: UUID?
        var kept: [UUID] = []
        var typed: String?
        var fleetResultID: UUID?
        var workReportBatch: NativeWorkReportBatch?
        var agentMessage: NativeAgentMessage?
        workerReply = nil
        var reviewInput: ReviewDispatch?
        let dispatchIndex = boundDispatch(for: text)
        // Boundary admission requires pi's steering queue to be empty, so this batch precedes
        // any explicit steer subsequently added, even when their text is identical.
        let boundaryFirst = dispatchIndex.map { dispatches[$0].delivery == .steer } ?? false
        if !boundaryFirst, let index = items.firstIndex(where: { $0.entry.state == .steering && ($0.piText ?? $0.promptText) == text }) {
            let item = items.remove(at: index)
            unboundSteers.removeAll { $0 == item.entry.id }
            // Workers' reports too: read mid-run, they stay inside the reply. The batch says whose words they are.
            origin = .steered
            operationID = item.entry.id
            if item.promptText == text { reviewInput = item.review }
            else if let review = item.review { onReviewWithdrawn?(review) }
            kept = item.designPayloads
            fleetResultID = item.fleetResultID
            workReportBatch = item.workReportBatch
            agentMessage = item.agentMessage
        } else if let index = dispatchIndex {
            let dispatch = dispatches[index]
            dropDispatch(dispatch.id)
            origin = dispatch.parts.map { .queue(parts: $0) }
            operationID = dispatch.id
            // Looser template/skill matches are fine for row attribution, not for privacy.
            if let owner = dispatch.workerOwner, dispatch.text == text { workerReply = (owner, turnSequence) }
            if dispatch.reviewAdmitted, dispatch.text == text, dispatch.items.count <= 1 {
                reviewInput = dispatch.review
            } else if let review = dispatch.review { onReviewWithdrawn?(review) }
            kept = dispatch.designPayloads
            typed = Self.typedCommand(dispatch.text, expandedTo: text)
            fleetResultID = dispatch.fleetResultID
            workReportBatch = dispatch.workReportBatch
            agentMessage = dispatch.agentMessage
        }
        let id = liveEntryID(for: message)
        let sentReferences = Self.sentReferences(in: text, kept: kept)
        var value = Self.project(entryID: id, message: message, sentReferences: sentReferences)
        // A design comment or markup keeps the origin its fence gives it (`project`).
        if value.origin?.designComment != nil || value.origin?.designMarkup != nil { origin = nil }
        value.origin = value.origin ?? origin
        value.operationID = operationID
        value.typedCommand = typed
        value.fleetResultID = fleetResultID
        value.workReportBatch = workReportBatch
        if value.workReportBatch == nil, let agentMessage, agentMessage.proves(text) { value.agentMessage = agentMessage }
        if let operationID, let index = projectInputs.firstIndex(where: { $0.id == operationID }) {
            let input = projectInputs.remove(at: index).input
            value.projectInput = input
            // A harness whose session keeps no mark: the thread's origins keep it (`ThreadOriginStore.Record.projectInput`).
            if projectInputMark == nil { keepOriginChange(.origin(id: id) { $0.projectInput = input }) }
        }
        live.append(LiveItem(kind: .user, value: value, raw: message, ended: false))
        if let sentReferences { recordReferences(sentReferences, entryID: id) }
        if let typed { recordCommand(typed, entryID: id) }
        if let fleetResultID { keepOriginChange(.origin(id: id) { $0.fleetResultID = fleetResultID }) }
        if let origin { recordOrigin(origin, entryID: id) }
        if let operationID {
            // Do not retain an unchecked worker ID after its recent origin rotates out.
            operationsByEntry[id] = value.workReportBatch == nil ? operationID : nil
            // Saved with the entry's origin, so the history still names its send after a restart: a Project coordinator's
            // wake-ups stay recognizable (and hidden) instead of turning into raw user bubbles.
            let batch = value.workReportBatch
            let agent = value.agentMessage
            if let batch, let piSessionID {
                originStore?.recordReport(batch, sessionID: piSessionID, entryID: id, operationID: operationID,
                                          steered: value.origin == .steered)
            }
            keepOriginChange(.origin(id: id) {
                $0.operationID = operationID
                $0.workReportBatch = batch
                $0.agentMessage = agent
            })
        }
        bindReview(reviewInput)
        onUserMessageConsumed?(operationID, id)
        unyieldGoalIfQueueEmpty()
    }

    /// Server queue: send `id` is a Project owner's own input to its coordinator, not the person's words. It reaches pi behind a
    /// one-line mark that the coordinator's project extension takes off before anything reads the text and saves on the message
    /// (`shepherdInput`), so pi's session keeps it for good; until pi saves it, the thread names it from here. A thread launched
    /// without a mark secret (anything but a coordinator) sends the text as it is.
    func markProjectInput(_ id: UUID, _ input: NativeProjectInput) {
        guard projectInputMark != nil || keepsProjectInputs else { return }
        projectInputs.removeAll { $0.id == id }
        projectInputs.append((id, input))
        // The owner sends one at a time; a send pi refused leaves its mark, so keep a few.
        if projectInputs.count > 8 { projectInputs.removeFirst(projectInputs.count - 8) }
    }

    /// `prompt` as pi gets it for send `id`: behind its mark when it is one of the owner's own inputs (`markProjectInput`).
    func markedPrompt(_ prompt: String, id: UUID) -> String {
        guard let secret = projectInputMark, let input = projectInputs.first(where: { $0.id == id })?.input,
              let data = try? JSONEncoder().encode(input) else { return prompt }
        return Self.projectInputMarkPrefix + secret + ":" + data.base64EncodedString() + "\n" + prompt
    }

    /// The mark's opening (shepherd-project-context.ts reads the same): an invisible separator no one types, then the secret.
    static let projectInputMarkPrefix = "\u{2063}shepherd-input:"

    /// The prompt template command the user typed, when pi expanded it into `text`; nil for an
    /// ordinary message, a skill (pi's block names itself) or a command too long to keep.
    static func typedCommand(_ typed: String, expandedTo text: String) -> String? {
        guard typed.hasPrefix("/"), !typed.hasPrefix("/skill:"), typed != text, typed.utf8.count <= 4096 else { return nil }
        return typed
    }

    /// The copies a user message's references fence names, when the host kept every one of them
    /// for the send or queued message it is (the user's own, through the composer or the
    /// Implement sheet); nil otherwise, so a fence anything else wrote (a peer agent's prompt, a
    /// client typing one) stays text.
    static func sentReferences(in text: String, kept: [UUID]) -> [String]? {
        guard !kept.isEmpty, let parsed = DesignReferenceFence.parse(text),
              let ids = DesignReferenceFence.payloadIDs(parsed.records) else { return nil }
        let keptSet = Set(kept)
        guard ids.allSatisfy({ UUID(uuidString: $0).map(keptSet.contains) == true }) else { return nil }
        return ids
    }

    /// The prompt this user message is: the same text (pi may append image notes after it),
    /// or, for a command, template or skill pi or an input handler expanded, the oldest such prompt pi has accepted.
    private func boundDispatch(for text: String) -> Int? {
        if let index = dispatches.firstIndex(where: { dispatch in
            guard dispatch.expectsMessage else { return false }
            // Reports carry no images or commands. Never bind one through a prefix or
            // the fallback for a skill expansion, even if its body quotes a skill.
            if dispatch.workReportBatch != nil || dispatch.agentMessage != nil { return text.utf8.elementsEqual(dispatch.text.utf8) }
            return text == dispatch.text || text.hasPrefix(dispatch.text + "\n\n")
        }) { return index }
        return dispatches.firstIndex { $0.expectsMessage && $0.responded && $0.workReportBatch == nil && $0.agentMessage == nil && Self.mayBeRewritten($0.text) }
    }

    /// Text pi doesn't keep as sent: a "/" command or template it expands, and a "$name" skill or a later "/skill:name" that
    /// the status extension's input handler expands (`skillSigils`, `expandExtraSkills` in shepherd-status.ts, same test).
    /// A Project prompt naming "$b-mode" otherwise bound to no send, so its task never settled.
    static func mayBeRewritten(_ text: String) -> Bool {
        text.hasPrefix("/") || text.contains(#/(^|\s)\$\S|\s/skill:/#)
    }

    /// A new pi session: its queue is new, so steering items wait in the queue again.
    func resetQueueForNewSession() {
        if let id = startingQueueChild {
            unknownQueueChildren.insert(id)
            paused = true
            queueNotice = "The session changed during subagent startup. Check the subagent tray before acting on the queued message."
        }
        startingQueueChild = nil
        goalYieldGeneration = nil
        settleAwaitingSteers = false
        let preparing = Set(recoveryPreparations.values.compactMap(\.operation))
        if steersInFlight > 0 {
            // A clear reply may still own these records. Keep uncertain old-session input
            // paused and durable while that reply is pending, never as a new automatic turn.
            NativeQueueRules.insert(dispatches.filter { $0.delivery == .steer }.flatMap(\.items), atQueuedIndex: 0, into: &items)
        }
        if steersInFlight > 0 || items.contains(where: { preparing.contains($0.entry.id) }) {
            // A staged boundary has not taken the batch out of the host queue yet. Preserve
            // it, but never automatically deliver the old conversation's cancelled batch.
            paused = true
            queueNotice = "The session changed while queued input was pending. Check the conversation before resuming."
        }
        cancelPreparingPrompts()
        withdrawQueuedAutomationDeliveries()
        interrupting = nil
        settleCapture = nil
        aloneAfterCapture = []
        discardPreparedTurn?()
        for dispatch in dispatches {
            live.removeAll { $0.kind == .pending(dispatch.id) }
            if dispatch.isAutomationDelivery || isAutomationDelivery?(dispatch.id) == true {
                onQueuedMessageRemoved?(dispatch.id)
            }
        }
        dispatches.removeAll()
        for index in items.indices where items[index].entry.state == .steering {
            items[index].entry.state = .queued
            items[index].piText = nil
        }
        NativeQueueRules.normalize(&items)
        unboundSteers.removeAll()
        piSteering = []
        piFollowUp = []
        origins = [:]
        originOrder = []
    }
}

extension RPCThreadState.QueueItem {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entry = try c.decode(NativeQueuedMessage.self, forKey: .entry)
        images = try c.decode([NativeImage].self, forKey: .images)
        piText = try c.decodeIfPresent(String.self, forKey: .piText)
        holdUntil = try c.decodeIfPresent(Date.self, forKey: .holdUntil)
        goesAlone = try c.decodeIfPresent(Bool.self, forKey: .goesAlone) ?? false
        context = try c.decodeIfPresent(String.self, forKey: .context)
        designPayloads = try c.decodeIfPresent([UUID].self, forKey: .designPayloads) ?? []
        direct = try c.decodeIfPresent(Bool.self, forKey: .direct) ?? false
        fleetResultID = try c.decodeIfPresent(UUID.self, forKey: .fleetResultID)
        isAutomationDelivery = try c.decodeIfPresent(Bool.self, forKey: .isAutomationDelivery) ?? false
        workReportBatch = try? c.decodeIfPresent(NativeWorkReportBatch.self, forKey: .workReportBatch)
        agentMessage = try? c.decodeIfPresent(NativeAgentMessage.self, forKey: .agentMessage)
        authorizationIDs = try c.decodeIfPresent([UUID].self, forKey: .authorizationIDs)
        operationFingerprint = try c.decodeIfPresent(Data.self, forKey: .operationFingerprint)
        reviewFingerprint = try c.decodeIfPresent(Data.self, forKey: .reviewFingerprint)
        sendDelivery = try c.decodeIfPresent(NativeThreadDelivery.self, forKey: .sendDelivery)
        sendImagesWereProvided = try c.decodeIfPresent(Bool.self, forKey: .sendImagesWereProvided)
        remoteHeld = try c.decodeIfPresent(Bool.self, forKey: .remoteHeld)
    }
}
