import CryptoKit
import Dispatch
import Foundation
import OSLog
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The native-thread view of one `RPCSession`, fed by pi's event stream: projection rules,
/// limits, error codes, and operation idempotency behind `SessionServer.nativeThread`, served
/// alike to the desktop, remote, and iOS clients. Confined to the session queue (which targets
/// the server queue). The queue of messages sent while pi works lives here too
/// (`RPCThreadState+Queue.swift`).
final class RPCThreadState {
    /// Tool excerpts and auxiliary records only, never conversation text.
    static let textLimit = 16 * 1024
    static let snapshotLimit = 240 * 1024
    static let activeLimit = 120 * 1024
    /// What the snapshot's other lists may weigh (`fitting`), so a long thread's cards and recorded
    /// turns never squeeze its history out, and the room history and the live run always keep
    /// whatever the rest weighs (`budget`).
    static let subagentsLimit = 64 * 1024
    static let turnChangesLimit = 48 * 1024
    static let widgetsLimit = 64 * 1024
    static let historyReserve = 96 * 1024
    static let activeReserve = 48 * 1024
    static let pageSize = 50
    static let dialogLimit = 8
    static let dialogBytes = 48 * 1024
    /// UI_LIMITS in the extension.
    static let widgetItems = 16
    static let widgetTextBytes = 4096
    static let widgetTitleBytes = 256
    static let widgetAggregateBytes = 32 * 1024
    static let operationTableSize = 256
    static let supportedActions = ["send", "abort", "answer", "setModel", "setThinking", "sendImages", "subagents", "queue", "compact", "designContext",
                                   "designReferences", "browserElements", "retry", "interrupt", "setServiceTier", "images", "replyImages", "questionPreview", "queueSubagent"]
    /// pi answers `compact` only once the summary is written, which takes as long as a reply.
    static let compactTimeout: TimeInterval = 600
    /// Bytes of a child session file the transcript reader will scan (tail); older is unreachable.
    static let transcriptReadLimit = 8 * 1024 * 1024
    /// Beside a native child's session: one `{"text","at"}` line per message the user sent it
    /// (the children extension's `messageChild`), so its transcript tells them from the parent's.
    static let userMessagesFile = "user-messages.jsonl"
    static let userMessagesReadLimit = 1024 * 1024
    /// pi answers a prompt only once its preflight is done: input handlers, a compaction after
    /// an aborted run, image processing, or an extension command running to its end. Allow the
    /// same bounded time for a preflight compaction as for Compact now.
    static let promptTimeout: TimeInterval = compactTimeout
    var dispatchTimeout = RPCThreadState.promptTimeout

    /// One row of the run pi is streaming, in the order pi produced it: its assistant messages,
    /// tool calls, the user messages it read, and prompts it has not read yet (pending).
    struct LiveItem {
        enum Kind: Equatable, Codable {
            case assistant(Int)
            case tool(String)
            case user
            case pending(UUID)
            /// A compaction pi is running, or one that stopped or failed (`NativeCompaction`).
            case compaction(String)
            /// A question pi asked, once it ended (`NativeQuestionRecord`), by its dialog id.
            case question(String)
            /// What an extension command the user ran said back (`CommandNotice`).
            case notice(UUID)
        }
        var kind: Kind
        /// Assigning it forgets its hash and size, so a commit rehashes only the rows that changed.
        var value: NativeThreadMessage {
            didSet {
                guard value != oldValue else { return }
                hash = nil
                bytes = nil
            }
        }
        var raw: RPCMessage?
        var ended: Bool
        /// `value`'s hash, taken by the first commit after it was assigned.
        var hash: Int? = nil
        /// `value`'s encoded size, taken by the first snapshot that shows it.
        var bytes: Int? = nil
    }

    private final class Operation {
        let fingerprint: Data
        var result: NativeThreadResult?
        var waiters: [(NativeThreadResult) -> Void] = []
        init(fingerprint: Data) { self.fingerprint = fingerprint }
    }

    let session: RPCSession
    let queue: DispatchQueue
    private(set) var piSessionID: String?
    /// A readiness failure, independent of whether any client is watching this thread.
    private(set) var bootstrapFailure: String?
    private var bootstrapTimeout: TimeInterval?
    private var bootstrapWaitingForHuman: Bool?
    private var bootstrapDeadline = UUID()
    /// The bootstrap's `get_messages` has not answered. pi answers it after `get_state`, and a
    /// long history takes a moment to arrive: served meanwhile, a resumed thread would show
    /// as a new, empty one.
    private var historyPending = true
    // Only a successfully installed history supersedes an older request still hydrating images.
    private var historyRequestSequence: UInt64 = 0
    private var appliedHistorySequence: UInt64 = 0
    // Folds. What pi saves is appended to `history` from its own message events (`foldTail`), in O(the turn); the whole
    // history is read only where events cannot say what pi saved (`HistoryRefetchReason`).
    /// pi's transcript as far as `history` holds it: what the next fold appends to.
    private var projector = HistoryProjector()
    /// What pi saved since the last fold or read answer, in pi's order, and roughly how many bytes it holds.
    private var tail: [RPCMessage] = []
    private var tailBytes = 0
    /// Past this the tail folds at once, mid-run: screenshots and long tool output are not held until the turn ends.
    var tailByteLimit = 4 << 20
    /// The fold projecting off the queue: its messages (a read that answers meanwhile merges them) and its token (nil: none).
    private var foldingMessages: [RPCMessage] = []
    private var foldToken: UUID?
    private var foldDue = false, foldAfterRead = false, foldAfterFold = false
    /// Reads asked of pi whose callback has not run, by request sequence, and the superseding read a fold asked for.
    private var historyReadsPending: Set<UInt64> = []
    private var supersedingRead: UInt64?
    /// An older answer can still install over what a fold would append.
    private var readCouldInstall: Bool { historyReadsPending.contains { $0 > appliedHistorySequence } }
    /// Why the next fold reads the whole history instead, and the last reason a read was made for (tests and the log).
    private var refetchReason: HistoryRefetchReason?
    private(set) var lastRefetchReason: HistoryRefetchReason?
    /// What the last read or fold left in `history`: the latest start of one of pi's rows, and the record rows placed.
    private var historyMaxStart = -Double.infinity
    private var historyRecordIDs: Set<String> = []
    /// Each nested tool execution's parent call (bounded by `timingLimit`): their live rows leave with the parent's result.
    private var toolParents: [String: String] = [:]
    private var toolParentOrder: [String] = []
    /// The message events this host saw of the roles pi saves as message entries, and pi's count beside them at the last
    /// check that agreed.
    private var savedMessageEvents = SavedMessageCounts()
    private var countCheckpoint: (pi: SavedMessageCounts, host: SavedMessageCounts)?
    /// After a mismatch: the request sequence a read must pass before the baseline is taken again.
    private var rebaselineAfter: UInt64?
    private var verifyingStats = 0
    private(set) var historyFoldCount = 0, historyFoldedMessageCount = 0, historyReadMessageCount = 0
    /// Tests: a fold or read is due or in flight, or a verifying stats answer is outstanding.
    var historyWorkPending: Bool { foldDue || foldToken != nil || foldAfterFold || verifyingStats > 0 || readCouldInstall }
    static let signposter = OSSignposter(subsystem: "com.shepherd.sessions", category: "Thread work")
    private static let historySlots = DispatchSemaphore(value: 4)
    private var activeHistoryJobs = 0
    private var pendingHistoryJob: (sequence: UInt64, start: () -> Void, superseded: () -> Void)?
    private(set) var historyProjectionCount = 0
    private(set) var historyReconciliationCount = 0
    private let transcriptReader: ChildTranscriptReader
    private let readCache: ThreadReadCache
    private let readCacheOwner = UUID()
    private var transcriptRequests = 0
    var beforeTranscriptRead: (() -> Void)?
    private(set) var transcriptBuildCount = 0
    var startup: Startup?
    /// Installed by SessionServer: this start's outcome, and first, that it ran out of time. Called on the session queue.
    var onStartupEnded: ((AgentStartupReceipt.Status) -> Void)?
    var onStartupMismatch: ((PiStartRecord.Stop) -> Void)?
    var onStartupExpired: (() -> Void)?
    /// Installed by SessionServer: called once, on the session queue, when the thread first
    /// serves (pi has answered `get_state` and `get_messages`).
    var onServable: (() -> Void)?
    /// Stop was pressed (or sent): the host cancels what the thread dispatched to other Macs.
    var onStopRequested: ((Bool) -> Void)?
    var onDiagnosticDuration: ((String, Double) -> Void)?
    var onDiagnosticActivity: ((String) -> Void)?
    var onDiagnosticActivityDetails: ((String, DiagnosticFailureDetails) -> Void)?
    private var diagnosticTimings: [String: (String, ContinuousClock.Instant)] = [:]
    private var announcedServable = false
    /// The messages held until the thread serves (`hold`): a new agent's opening prompt (`sendOpeningPrompt`), and what a
    /// client sent while pi was starting (`holdSend`), with whatever it carries (images, design references' copies, a design
    /// view, page elements), in the order they go to pi once the thread serves.
    var openingPrompts: [QueueItem] = []
    /// Per-item live authorization checks for remote sends held while pi starts (`holdSend` / `hold`).
    /// Re-checked right before releasing to pi so a grant or device revocation drops the held send.
    private var heldAuthorizations: [UUID: () -> Bool] = [:]
    /// A remote grant survives pi exiting before serving, but only for the payload it authorized.
    struct HeldTransportAuthorization {
        let fingerprint: Data
        let check: () -> Bool
    }
    private var heldTransportAuthorizations: [UUID: HeldTransportAuthorization] = [:]
    private struct LocalReviewImageCoverage {
        var totalBytes: Int
        var ranges: [Range<Int>] = []

        mutating func record(offset: Int, count: Int, totalBytes: Int) {
            guard totalBytes > 0, offset >= 0, count > 0, offset <= totalBytes, count <= totalBytes - offset else { return }
            if self.totalBytes != totalBytes {
                self.totalBytes = totalBytes
                ranges.removeAll(keepingCapacity: true)
            }
            var lower = offset
            var upper = offset + count
            var remaining: [Range<Int>] = []
            for range in ranges {
                if range.upperBound < lower {
                    remaining.append(range)
                } else if upper < range.lowerBound {
                    remaining.append(range)
                } else {
                    lower = min(lower, range.lowerBound)
                    upper = max(upper, range.upperBound)
                }
            }
            remaining.append(lower..<upper)
            ranges = remaining.sorted { $0.lowerBound < $1.lowerBound }
        }

        func coversWholePayload(_ expectedBytes: Int) -> Bool {
            totalBytes == expectedBytes && ranges.count == 1
                && ranges[0].lowerBound == 0 && ranges[0].upperBound == expectedBytes
        }
    }
    /// A held attachment counts as inspected only after its complete payload was read locally.
    /// The token keys this to the exact review payload and naturally expires when it changes.
    private var inspectedLocalReviewAttachments: [String: [Int: LocalReviewImageCoverage]] = [:]
    /// Capabilities for queued attachments are local to this exact thread instance.
    let localReviewImageNamespace = UUID()

    /// A stable, opaque capability for one payload in this thread instance. Recomputed for every
    /// queue snapshot and every image chunk, so replacing text or image bytes invalidates old IDs.
    func localReviewImageToken(for item: QueueItem) -> String {
        var data = Data("\(localReviewImageNamespace.uuidString)|\(piSessionID)|\(item.entry.id.uuidString)|".utf8)
        data.append(Self.heldSendFingerprint(item))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func localReviewAttachmentsInspected(_ item: QueueItem, token: String) -> Bool {
        token == localReviewImageToken(for: item)
            && item.entry.images.count == item.images.count
            && item.images.indices.allSatisfy {
                inspectedLocalReviewAttachments[token]?[$0]?.coversWholePayload(item.images[$0].data.count) == true
            }
    }

    /// Keep replay protection for any operation whose send is still held in this thread. Ordinary
    /// completed operations remain bounded by `operationTableSize`.
    func trimOperations(protecting protected: Set<String> = []) {
        func isHeld(_ key: String) -> Bool {
            guard let id = UUID(uuidString: key) else { return false }
            return openingPrompts.contains { $0.entry.id == id }
                || stagingOpenings.contains { $0.entry.id == id }
                || items.contains { $0.entry.id == id }
        }
        while operations.count > Self.operationTableSize,
              let index = operations.firstIndex(where: { !protected.contains($0.id) && !isHeld($0.id) }) {
            operations.remove(at: index)
        }
    }
    /// The held messages pi never read (it stopped before the thread served).
    var unreadOpeningPrompts: [QueueItem] { openingPrompts }
    /// The surviving checks for the unread held sends from remote clients, for the server to keep
    /// when pi exits (`keptStarts`) and re-check before the next pi reads them.
    func unreadTransportAuthorizations() -> [UUID: HeldTransportAuthorization] {
        let ids = Set(openingPrompts.map(\.entry.id))
        return heldTransportAuthorizations.filter { ids.contains($0.key) }
    }
    /// The held messages while their recovery checkpoints stage, before `dispatch` or the queue adds their rows: the first
    /// snapshot still shows them (#449).
    private var stagingOpenings: [QueueItem] = []
    private var sendingOpenings = Set<UUID>()
    var isAutomationDelivery: ((UUID) -> Bool)?
    /// Server queue: checked at admission and immediately before stdin dispatch for automation deliveries.
    var permitsAutomationDelivery: ((UUID) -> Bool)?
    var onQueuedMessageRemoved: ((UUID) -> Void)?
    /// Server queue: an automation delivery failed before or during dispatch (`code`, `message`).
    var onAutomationDeliveryFailed: ((UUID, String, String) -> Void)?
    /// Keep every staged opening follower durable while its predecessors are admitted, even
    /// before a save retry. Ownership moves at the write-ahead commit.
    var openingsAwaitingSave: [QueueItem] { stagingOpenings }
    /// A message the host already took was refused its recovery save and is tried again shortly (`retryAfterSaveRefusal`).
    /// Nothing else goes to pi meanwhile (`piBusy`).
    var awaitingSaveRetry = false
    /// How often in a row the queue's own delivery was refused its recovery save.
    var drainSaveRefusals = 0
    /// Requests get a snapshot rather than `native_starting`.
    private var startupTerminated = false
    // A rejected child can still answer level discovery while it exits.
    var acceptsStartupSettings: Bool { !startupTerminated && (startup?.retry == nil || announcedServable) }
    private var bootComplete: Bool { !startupTerminated && !awaitingStartupBinding && hasBooted }
    var isServable: Bool {
        bootComplete && (announcedServable || startup?.retry?.matches(model: model, thinking: thinking, session: piSessionID) != false)
    }
    private var hasBooted: Bool { piSessionID != nil && !historyPending && !originsPending }
    var awaitingStartupBinding = false
    /// Everything but its pane's binding is there (for tests).
    var waitsOnlyForBinding: Bool { awaitingStartupBinding && hasBooted }

    /// Binding is the commit point for a new launch. Before it, neither a
    /// failed save nor cancellation may leave an already-sent opening.
    func startupBound() {
        guard awaitingStartupBinding, session.isAlive, startup != nil else { return }
        awaitingStartupBinding = false
        // As after every other step that makes it servable: saved work is taken up before the opening goes.
        commit()
        announceIfServable()
    }
    private(set) var generation = UUID().uuidString {
        didSet { resetFleetConsultation() }
    }
    private(set) var revision: UInt64 = 0
    /// Called on the session queue each time `revision` moves.
    var onRevision: (() -> Void)?
    /// Recovery observes intent even when a change does not alter the rendered snapshot.
    var onRecoveryChanged: (() -> Bool)?
    var onPrepareRecovery: ((AgentRecoveryStore.Checkpoint?, Progress, @escaping () -> Bool, @escaping (Bool) -> Void) -> Void)?
    /// Outcome of durably staging a held send before acceptance.
    enum StageOpeningOutcome: Sendable { case staged, conflict, failed }

    /// Server queue: durably stage a send held while starting, before `holdSend` accepts it, so an
    /// accepted send survives a crash. Nil accepts in memory (threads without recovery). The server
    /// checks fingerprints on duplicate operation ids, rejecting mismatched payloads.
    var onStageOpening: ((QueueItem, @escaping (StageOpeningOutcome) -> Void) -> Void)?
    var recoveryWritePending = false
    var recoveryWriteAttempts = 0
    var recoveryEpoch: UInt64 = 0
    /// Server queue: the checkpoint is held for Retry or this RPC lost ownership
    /// during replacement. No later write from this thread may replace it.
    var recoveryHeld = false
    var recoveryPreparations: [UUID: (operation: UUID?, completion: (Bool) -> Void)] = [:]
    var recoveryAttempts = 0
    var restoringRecovery = true
    var recoveryAtLaunch: AgentRecoveryStore.Checkpoint?
    var recoveryDispatchID: UUID?
    var recoveryToken: String?
    var recoveryFence: String?
    var recoveryResumePending = false
    var restartRequestID: UUID?
    // A mirrored decision is not an interruption in the lead's own conversation.
    var recoveryWaiting: Bool { dialogs.contains { $0.consultation?.surface != .leadDecision } || !askingCalls.isEmpty }
    /// Called on the session queue when pi finishes a tool call, with the tool's name.
    var onToolFinished: ((String) -> Void)?
    /// Called on the session queue with what `fleet_wait` or `fleet_read` gave the model.
    var onFleetToolAnswer: ((String) -> Void)?
    /// Whether the model has read this dispatch's result (`FleetDispatch.readResults`), so its message needn't go.
    var fleetResultRead: ((UUID) -> Bool)?
    /// Called on the session queue when the thread starts running a shell command (`true`) and when its last one ends (`false`): what
    /// the fleet weighs a thread by (`FleetRoom.commandWeight`). A pi that ends the run without ending its calls ends them here too.
    var onCommandActivity: ((Bool) -> Void)?
    /// The shell commands running now, by call id (a codemode script's nested ones count).
    private var runningCommands: Set<String> = []
    private var signature = 0
    /// From `agent_start` until `agent_settled`: pi's own `isStreaming`. A run's `agent_end` is not
    /// its end: pi may retry, compact, or continue before it settles, and until then a prompt
    /// needs a streaming behavior.
    /// A process handed over by a pre-consultation host lacks the notice receiver and tools.
    private(set) var supportsConsultations = true
    private(set) var consultationAttempt = UUID()
    var onConsultationEnd: (_ sessionEnded: Bool) -> Void = { _ in }
    private(set) var running = false {
        didSet {
            if running != oldValue {
                runDisagreement.reset()
                consultationAttempt = UUID()
                resetFleetConsultation()
                if !running { onConsultationEnd(false) }
            }
        }
    }
    /// What a running hook says (`setStatus` key `shepherd.hook`), until it clears or the turn settles.
    private(set) var hookStatus: String?
    /// The host holds this turn before its next model request for an update (`SessionServer.parkForUpdate`): the thread says
    /// it waits for the update rather than the model, and the stall watch lets it wait.
    private(set) var parkedForUpdate = false
    /// When the last park ended: the stall watch counts silence from here, not from before the park.
    var parkEndedAt: SuspendingClock.Instant?

    func setParkedForUpdate(_ parked: Bool) {
        guard parked != parkedForUpdate else { return }
        parkedForUpdate = parked
        if !parked { parkEndedAt = awakeNow() }
        commit()
    }
    private(set) var model: String? {
        didSet {
            if model != oldValue { thinkingLevels = nil }
        }
    }
    private(set) var thinking: String?
    /// The levels pi offers `model` (`get_available_thinking_levels`); nil until pi answers, or
    /// from a pi without the command.
    private(set) var thinkingLevels: [String]?
    // Pending Muse discovery hides the control but cannot invalidate a saved choice.
    private var thinkingLevelsPending = false
    /// The agent's service tier as the host keeps it (`Agent.serviceTier`): the server sets it
    /// whenever its state changes, and the snapshot shows it beside `serviceTiers`.
    var serviceTier: ServiceTier = .standard {
        didSet { if serviceTier != oldValue { commit() } }
    }
    /// The tiers `model` offers (`ServiceTierSupport`), Standard first, none when it takes no tier:
    /// worked out from what pi's `get_state` says the model is, so it follows every model change.
    private(set) var serviceTiers: [ServiceTier] = []
    /// Installed by SessionServer: changes the agent's tier (persisted, its file written, every
    /// client told), answering nil or why it couldn't.
    var applyServiceTier: ((ServiceTier, @escaping (String?) -> Void) -> Void)?
    /// The engine keeps the speed itself (Kestrel), so a change goes to it first, then to the agent record.
    var enginesKeepServiceTier = false
    /// History rows land at completion (`AgentEngine.savesCallsAtTheirEnd`), so live running calls read last; what is
    /// said meanwhile is saved above each result.
    var savesCallsAtTheirEnd = false
    /// A Kestrel thread's Shepherd tools, which the host runs itself (`ShepherdHostTools`); nil for pi's.
    var hostTools: ShepherdHostTools?
    /// What pi's Shepherd extensions do, done by the host for a Kestrel thread (`KestrelFeatures`); nil for pi's.
    var kestrelFeatures: KestrelFeatures?
    private(set) var stats: NativeThreadStats?
    /// pi's `autoCompactionEnabled` (get_state).
    private(set) var autoCompaction: Bool?
    /// The host's estimate of pi's context, from its messages; refreshed with history.
    var estimate: ContextEstimate?
    /// A compaction pi is running (`compaction_start` until `compaction_end`).
    var compactingRun: NativeCompactionRun?
    /// Compactions this host saw finish, by the summary pi wrote: why, and pi's estimate after.
    var compactionNotes: [CompactionNote] = []
    /// Installed by SessionServer: pi's compaction settings for a model ("provider/id"), read
    /// from pi's settings files (never written).
    var usesMuseContext = false
    var usesCodexContext = false
    var usesClaudeContext = false
    /// Claude Code's own breakdown of its context after the latest turn (`get_context_usage`).
    var claudeContext: ClaudeContextBreakdown?
    var usesAntigravityContext = false
    /// Non-Pi harnesses have no provider HTTP hooks (`shepherd-status.ts`), so timing starts at each step boundary.
    var usesHarnessTiming = false
    /// The harness keeps and compacts its own context: none of pi's compaction settings or estimates apply.
    var nativeContextPolicy: Bool { usesMuseContext || usesCodexContext || compactsItself }
    /// It compacts on its own and takes no request to.
    var compactsItself: Bool { usesClaudeContext || usesAntigravityContext }
    private(set) var contextPressure: String?
    var compactionSettings: (String?) -> PiCompactionSettings = { _ in PiCompactionSettings() }
    /// The settings for `settingsModel`, read once per model.
    var settingsFor: (model: String?, value: PiCompactionSettings)?
    /// What the snapshot's `context` shows, rebuilt whenever a part of it changes.
    var context: NativeThreadContext?
    // A commit combines hashes taken when each part was assigned (the lists here, each
    // provisional and tool entry), so a streamed delta rehashes only the message it grew.
    /// What the snapshot lists for the `/` menu: `allCommands` less the names the user turned off in
    /// Settings ▸ Pi ▸ Slash commands (`hiddenCommands`). Every client reads this one list.
    private(set) var commands: [NativeCommand]? { didSet { commandsHash = commands.hashValue } }
    /// Everything pi's `get_commands` listed, after the projection (`projectCommands`) and before
    /// the user's switches. The Settings page lists from it so a disabled command can come back.
    private(set) var allCommands: [NativeCommand]? { didSet { rebuildCommands() } }
    /// Prompt templates from the last get_commands, by name, with the file pi read each from.
    private(set) var promptTemplatePaths: [String: String] = [:]
    /// Names left out of `commands` and refused when sent: this host's own switches, set by the
    /// server and applied live.
    var hiddenCommands: Set<String> = [] {
        didSet {
            guard hiddenCommands != oldValue else { return }
            rebuildCommands()
            commit()
        }
    }
    /// Told each time pi lists its commands, so the server can keep the host's catalog.
    var onCommandsListed: (([NativeCommand]) -> Void)?
    /// Native child runs as last published by the children extension over the socket.
    private(set) var subagents: [NativeSubagent] = [] {
        didSet {
            guard subagents != oldValue else { return }
            subagentsHash = subagents.hashValue
            snapshotSubagents = Self.fitting(subagents, limit: Self.subagentsLimit)
        }
    }
    /// A helper still works, asks or is paused.
    var hasUnfinishedSubagents: Bool {
        subagents.contains { !$0.isTerminal || $0.state == "paused" || $0.needsAttention }
    }
    /// What a snapshot carries of `subagents`: the runs within their budget (`fitting`).
    private(set) var snapshotSubagents: [NativeSubagent] = []
    private var commandsHash = Optional<[NativeCommand]>.none.hashValue
    private var subagentsHash = [NativeSubagent]().hashValue
    private var dialogsHash = [NativeThreadDialog]().hashValue
    private var widgetsHash = [NativeThreadWidget]().hashValue
    /// The queue as the last commit hashed it, and that hash. The queue is derived state (items,
    /// mode, pause), so a commit compares it, which is cheap while its texts are the ones it
    /// hashed, and rehashes it only when it changed.
    private var hashedQueue: NativeQueue?
    private var queueHashValue = 0
    /// The queue as the last snapshot sized it, and its encoded size: a snapshot re-encodes the
    /// queue only when it changed.
    private var sizedQueue: NativeQueue?
    private var queueBytesValue = 0
    #if DEBUG
    /// Tests: text bytes of the entries rehashed since the last commit, and by the last commit.
    private var bytesHashedSinceCommit = 0
    private(set) var bytesHashedByLastCommit = 0
    /// Tests: JSON encodes the last snapshot made, and its size by arithmetic.
    private var encodesSinceSnapshot = 0
    private(set) var encodesByLastSnapshot = 0
    /// Tests: JSON bytes those encodes produced.
    private var bytesEncodedSinceSnapshot = 0
    private(set) var bytesEncodedByLastSnapshot = 0
    private(set) var bytesOfLastSnapshot = 0
    #endif
    /// Queue admission is serialized with edits and draining; uncertain launches require reconciliation.
    var startingQueueChild: UUID?
    var unknownQueueChildren: Set<UUID> = []
    var dispatchQueueChild: ((UUID, String, [NativeImage], @escaping (String?) -> Void) -> Void)?
    /// Installed by SessionServer: writes a childCommand to the children extension and answers
    /// with its error text (nil on success). Runs on the server queue.
    var dispatchSubagentCommand: ((String, NativeSubagentAction, String?, NativeThreadDelivery?, @escaping (String?) -> Void) -> Void)?
    var stopProjectChildren: ((Bool, @escaping (String?) -> Void) -> Void)?
    private(set) var history: [NativeThreadMessage] = []
    /// Each history row's encoded size, taken by the first snapshot that shows it (-1 until then).
    private var historyBytes: [Int] = []
    /// Bumped whenever a refresh changes history, so a same-length change (a compaction) is a
    /// new revision.
    private var historyVersion = 0
    var live: [LiveItem] = []
    private typealias VerifiedImage = ThreadReadCache.Image
    static let verifiedImageCacheBytes = 10 * 1024 * 1024
    private var verifiedImageOrder: [String] = []
    var verifiedImageBytes: Int { readCache.imageBytes(owner: readCacheOwner) }
    private var imageReads: [String: [(VerifiedImage?) -> Void]] = [:]
    var beforeImageVerification: (() -> Void)?
    private(set) var imageVerificationCount = 0
    /// Tests only: runs off the queue before a history's images are read (`refreshMessages`).
    var beforeHistoryImages: (() -> Void)?
    var beforeHistoryReconciliation: (() -> Void)?
    private var sequence = 0
    private var currentAssistant: Int? {
        didSet { if currentAssistant != oldValue { streamingThinking.removeAll(keepingCapacity: true) } }
    }
    private var streamingThinking: [Int: StreamingThinking] = [:]
    /// When each tool call was first seen (ms): named by the model, else running. Its clock, for
    /// live calls and for the duration history keeps.
    private var toolStarts: [String: Double] = [:]
    /// The calls the model is writing now, by call id: their arguments as far as they streamed.
    private var streamingCalls: [String: StreamingToolArguments] = [:]
    /// Live thinking spans per provisional assistant message (ms), and the finished ones keyed
    /// by the message's pi timestamp so history projected later keeps "Thought for Ns".
    private var thinkingSpans: [Int: (start: Double, end: Double?)] = [:]
    private var thinkingByTimestamp: [Double: Double] = [:]
    /// The model request in flight (ResponseTiming): what pi's provider hooks reported of it
    /// (`recordResponseMark`) and what its stream showed. `requestSeq` is the hooks' number for it,
    /// `requestKey` the live assistant message it became once pi started that. nil between requests.
    private var request: NativeResponseTiming?
    private var requestSeq: Int?
    private var requestKey: Int?
    private struct ResponseMarks {
        var timing = NativeResponseTiming()
        var timestamp: Double?
    }
    /// Bounded correlation records for the independently delivered hook and RPC channels.
    private var responseMarks: [Int: ResponseMarks] = [:]
    /// Finished requests' timing, by the assistant message's pi timestamp, so history projected
    /// later keeps it. In memory only, and bounded (`timingLimit`): a thread reopened after a
    /// restart has none, and says so by offering none.
    private var timingByTimestamp: [Double: NativeResponseTiming] = [:]
    static let timingLimit = 512
    // Live only. A harness question invalidates the advisory channel, never enters it.
    private(set) var fleetAttempt = UUID()
    var onFleetConsultationEnd: (() -> Void)?
    private func resetFleetConsultation() {
        fleetAttempt = UUID()
        onFleetConsultationEnd?()
    }
    private(set) var dialogs: [NativeThreadDialog] = [] {
        didSet {
            if !dialogs.isEmpty { resetFleetConsultation() }
            dialogsHash = dialogs.hashValue
            dialogBytes = nil
            if !questionPictureData.isEmpty || !questionPictureDrawings.isEmpty {
                let open = Set(dialogs.map(\.id))
                questionPictureData = questionPictureData.filter { open.contains($0.key) }
                questionPictureDrawings = questionPictureDrawings.filter { open.contains($0.key) }
            }
            if !previewSources.isEmpty {
                let tokens = Set(dialogs.flatMap { $0.pictures?.compactMap(\.previewToken) ?? [] })
                for token in previewSources.keys where !tokens.contains(token) {
                    previewSources[token] = nil
                    Self.previewCache.remove(owner: readCacheOwner, name: token.uuidString)
                }
            }
            if dialogReasons.count > dialogs.count {
                let open = Set(dialogs.map(\.id))
                dialogReasons = dialogReasons.filter { open.contains($0.key) }
            }
            // An inspection/override in a worker isn't a request for the person's attention.
            let question = Self.question(in: dialogs.filter { !consultationOverrides.contains($0.id) }, reasons: dialogReasons)
            if question != askedQuestion {
                askedQuestion = question
                onQuestionChanged?(question)
            }
            startup?.dialogsChanged(dialogs)
            updateBootstrapDeadline()
        }
    }
    /// The drawn pictures of open questions' options (AskPics), by dialog id, then image id: served like
    /// the thread's images while their question is open, and gone with it.
    private var questionPictureData: [String: [String: Data]] = [:]
    /// Each open question's drawing, by dialog id: a finished drawing lands only on the question it was started
    /// for, never on one that replaced it under the same id, nor after pi exited.
    private var questionPictureDrawings: [String: UUID] = [:]
    typealias PreviewRenderer = (QuestionPreviewSource, @escaping @Sendable (QuestionPictureDrawn?) -> Void) -> Void
    // Keep each validated recipe bound to its originating renderer, even on a lead dock.
    private var previewSources: [UUID: (source: QuestionPreviewSource, render: PreviewRenderer)] = [:]
    var drawQuestionPreview: PreviewRenderer?
    // One active raster job and four transfers across threads; never evict history reads.
    private static let previewCache = ThreadReadCache(byteLimit: 4 * NativeQuestionPreview.maxBytes,
                                                      inFlightLimit: 1, entryLimit: 4)
    /// Draws an `ask_user` question's pictures (the server's renderer), off this queue: each option
    /// number's picture, none for one that couldn't be drawn. Nil leaves every option without one.
    var drawQuestionPictures: (([QuestionPictureSpec?], @escaping @Sendable ([Int: QuestionPictureDrawn]) -> Void) -> Void)?
    /// Called on the session queue when the question the thread asks first changes (nil once
    /// none is open): the sidebar's Needs you says why without reading the thread.
    var onQuestionChanged: ((AgentQuestion?) -> Void)?
    var onQuestionsRestored: (() -> Void)?
    private(set) var askedQuestion: AgentQuestion?
    /// The short reason of each open dialog an asking tool opened, by dialog id.
    private var dialogReasons: [String: String] = [:]
    /// Asking tools running now and the short reason each gave (nil for none), oldest first.
    private var askingCalls: [(id: String, reason: String?)] = []

    /// What the thread asks first: a question's title, and the agent's word or two for it
    /// ("retention?") when its asking tool gave one. Its dialog's id tells it from the next question in the same words.
    struct AgentQuestion: Equatable {
        var id: String
        var title: String
        var reason: String?
    }

    /// The first open question with a title, trimmed; nil when none has one.
    static func question(in dialogs: [NativeThreadDialog], reasons: [String: String] = [:]) -> AgentQuestion? {
        for dialog in dialogs {
            if let dock = dialog.consultation {
                let prefix = dialog.title.hasPrefix("Lead unavailable · ") ? "Lead unavailable · " : ""
                return AgentQuestion(id: dialog.id, title: prefix + "Worker question W\(dock.address.work)", reason: nil)
            }
            let title = dialog.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return AgentQuestion(id: dialog.id, title: title, reason: reasons[dialog.id]) }
        }
        return nil
    }

    /// Whether a tool waits on the user, by name: the status extension's rule (`ask_user`,
    /// `question`), which also gives such tools the `short` parameter. A server's `ask_question` asks its server.
    static func asksUser(_ toolName: String) -> Bool {
        !toolName.hasPrefix("mcp__") && toolName.contains(#/(?i)(?:^|[^a-z0-9])(?:ask|question)(?:[^a-z0-9]|$)/#)
    }

    /// Longest short reason kept; the sidebar shows far less.
    static let shortReasonLimit = 120

    /// The tools that write a file at a path they are given (pi's `edit` and `write`).
    private static func writesFiles(_ name: String) -> Bool { name == "edit" || name == "write" }

    /// An asking call's `short` argument as one trimmed line, or nil when it gave none.
    static func shortReason(in args: JSONValue?) -> String? {
        guard case .object(let fields) = args, case .string(let text) = fields["short"] else { return nil }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : String(line.prefix(shortReasonLimit))
    }
    private var dialogBytes: [Int]?
    private var widgets: [(id: String, value: NativeThreadWidget)] = [] {
        didSet {
            widgetsHash = widgets.map(\.value).hashValue
            snapshotWidgets = Self.fitting(widgets.map(\.value), limit: Self.widgetsLimit)
        }
    }
    /// What a snapshot carries of `widgets`, within their budget.
    private var snapshotWidgets: [NativeThreadWidget] = []
    private(set) var goal: NativeGoal?
    private var goalsAvailable = false
    /// SessionServer supplies the host experiment policy before the thread starts.
    private(set) var goalsEnabled = true
    private var pendingGoalPolicy: Bool?
    /// Off must reach pi even if On supersedes it before stdin has room.
    private var pendingGoalDisable = false
    var goalYieldGeneration: String?
    /// A carried goal's resume pi refused, until its turn settles. Stop and Pause drop it.
    var refusedResume: (id: String, command: String)?
    /// The goal steps aside for a move to another harness (`yieldGoalToMove`), not for the queue.
    var goalYieldsToMove = false
    private var goalCommand: UUID?
    private var goalCommandFailure: String?
    var onGoalChanged: ((NativeGoal?) -> Void)?
    /// The session's first word on its goal is that it has none: a mark kept from before the launch goes.
    var onGoalAbsent: (() -> Void)?
    private var goalReported = false

    /// Server queue: resumes the goal a move to this engine carried over paused, in the window it had. False to ask
    /// again: the engine hasn't shown the goal, or the turn it takes over hasn't started (its kickoff waits behind it).
    func resumeCarriedGoal(id: String, deadline: Double?) -> Bool {
        guard let goal else { return false }
        guard goal.id == id, Self.stoppedByMove(goal) else { return true }
        guard !restoringRecovery, !recoveryResumePending || running else { return false }
        var object: [String: Any] = ["action": "resume", "expectedGoalID": id, "expectedGoalState": goal.state.rawValue]
        if let deadline { object["deadline"] = deadline }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return true }
        sendCarriedResume(id: id, command: "/shepherd-goal " + String(decoding: data, as: UTF8.self))
        return true
    }

    /// A move stops an engine mid-run, which leaves its goal paused, or on the person when the run's abort lands first.
    private static func stoppedByMove(_ goal: NativeGoal) -> Bool {
        goal.state == .paused || goal.state == .needsYou && goal.reason == KestrelGoal.cutShortReason
    }

    private func sendCarriedResume(id: String, command: String) {
        session.request(.prompt(message: command, streamingBehavior: .steer), timeout: Self.promptTimeout) { [weak self] result in
            // pi takes no command while it carries on a turn the move interrupted.
            guard case .success(let response) = result, !response.success, response.error?.contains("recovery_busy") == true else { return }
            self?.refusedResume = (id, command)
        }
    }

    /// The turn pi was carrying on has settled: the resume it refused goes again, if the goal still waits for it.
    private func retryCarriedResume() {
        guard let pending = refusedResume else { return }
        refusedResume = nil
        guard !handOffBegan, let goal, goal.id == pending.id, Self.stoppedByMove(goal) else { return }
        sendCarriedResume(id: pending.id, command: pending.command)
    }

    func setGoalsEnabled(_ enabled: Bool, notifyController: Bool = true) {
        let changed = goalsEnabled != enabled
        goalsEnabled = enabled
        if !enabled {
            goalYieldGeneration = nil
            goalsAvailable = false
            if goal != nil { goal = nil; onGoalChanged?(nil) }
        }
        if changed { rebuildCommands(); commit() }
        if notifyController, session.hasGoalController {
            pendingGoalPolicy = enabled
            pendingGoalDisable = pendingGoalDisable || !enabled
            flushGoalPolicy()
        }
    }

    private func flushGoalPolicy() {
        // At most two tiny records: a disable barrier, then the latest policy.
        while let enabled = pendingGoalPolicy {
            let next = pendingGoalDisable ? false : enabled
            guard session.send(.prompt(message: "/shepherd-goal {\"action\":\"configure\",\"enabled\":\(next)}", streamingBehavior: .steer)) else {
                if session.pendingInputBytes > 0, session.onInputDrained == nil {
                    session.onInputDrained = { [weak self] in self?.flushGoalPolicy() }
                }
                return
            }
            pendingGoalDisable = false
            if next == enabled { pendingGoalPolicy = nil }
        }
        session.onInputDrained = nil
    }

    private var operations: [(id: String, operation: Operation)] = []
    /// The host could not read pi's history the last time it asked (`refreshMessages`), so the thread
    /// may be missing messages: the snapshot says so (`clips.history`) until a read lands whole.
    var historyUnread = false
    /// Rows of the running turn's output `trimLive` dropped since history was last read or folded: the snapshot
    /// says so (`clips.live`), and the fold that holds them brings them back.
    private(set) var liveLeftOut = 0
    /// The last assistant message of the current run ended in a provider error.
    var runFailed = false
    private var turnDiskFailure: String?
    /// That error's message, when pi gave one.
    private var runError: String?
    // Ephemeral push eligibility: restored history/recovery never replays notifications.
    var pushRunArmed = false
    var pushAwaitingStart = false
    /// The dialog id of the question last pushed.
    var pushQuestion: String?
    /// The user stopped this run: pi ends a run stopped mid-tool-call with an error reply,
    /// which is not a turn that failed.
    var stopRequested = false {
        didSet { if stopRequested { startup?.finish(.cancelled) } }
    }
    /// What a Stop ended, which projects as `aborted` rather than as a failure: tool calls that
    /// failed as it aborted them, and the error replies pi ended those runs with (by pi's
    /// timestamp).
    private var stoppedCalls: Set<String> = []
    /// The `edit` and `write` calls the Changes engine was told began, until they end.
    private var fileCalls: Set<String> = []
    private var stoppedReplies: Set<Double> = []
    /// The stall watch (`RPCThreadState+Stall.swift`): when pi last said anything, the tool calls
    /// running now, whether a check is scheduled, and the failure a stalled run ends with.
    var lastEventAt = ContinuousClock.now
    /// The same moment for the stall watch, on a clock that stops while the Mac sleeps: time asleep is not silence.
    var lastEventAwake = SuspendingClock.now
    /// Set before anything runs, so a turn adopted from an earlier process is silent from then on, not from its first check.
    var awakeNow: @Sendable () -> SuspendingClock.Instant = { .now } { didSet { lastEventAwake = awakeNow() } }
    /// How this pi's start is going, from when the thread was made (with its pi): `startStalled`.
    private var startProgress = StartProgress(began: .now)

    /// pi has not served and is stuck rather than slow (`StartProgress`), read from `pid`'s CPU time. Never while
    /// pi failed (the problem says so) or waits on a person's answer to a startup question.
    func startStalled(pid: pid_t, limits: StartProgress.Limits) -> Bool {
        guard !isServable, bootstrapFailure == nil, dialogs.isEmpty else { return false }
        return startProgress.stalled(now: .now, cpu: StartProgress.cpuTime(of: pid), limits: limits)
    }
    /// Project the stall watchdog's monotonic reading to wall time on demand. Before the first
    /// turn there is no event time to report to the sender of a Fleet dispatch.
    var lastTurnEventAt: Double? {
        guard turnSequence > 0 else { return nil }
        let age = lastEventAt.duration(to: .now).components
        return (Date().timeIntervalSince1970 * 1000 - (Double(age.seconds) * 1000 + Double(age.attoseconds) / 1e15)).rounded()
    }
    var runningTools: Set<String> = []
    var stallWatching = false
    var stallMessage: String?
    var stallBound = RPCThreadState.defaultStallBound
    /// Replies Shepherd stopped because the run stalled, by pi's timestamp: failed, with this message.
    var stalledReplies: [Double: String] = [:]

    // Suggested prompts (RPCThreadState+Suggestion.swift).
    /// Settings ▸ Models ▸ Suggested prompts, for a thread a person types in.
    var suggests = false {
        didSet {
            guard suggests != oldValue else { return }
            if !suggests { dropSuggestion() }
            commit()
        }
    }
    /// A person types in this thread (`SessionServer.suggestsPrompts`).
    var takesSuggestions = false
    var suggestedPrompt: String?
    /// The turn a suggestion was last asked for.
    var suggestedTurn = 0
    var suggestionAsk: UUID?
    /// Installed by SessionServer: one reply from the text generation model, outside the conversation.
    var onSuggest: ((String, @escaping (String?) -> Void) -> Void)?

    // Queue state (RPCThreadState+Queue.swift).
    /// Server-queue admission fence while an explicitly authorized host update is installing.
    var workAdmission: () -> Bool = { true }
    var items: [QueueItem] = []
    var dispatches: [Dispatch] = []
    /// Runtime-only authorization for queued host deliveries. IDs travel with queue items,
    /// while the closures do not cross a host handoff; a missing closure therefore rejects them.
    // Host-only provenance. Never recover authority from client operation IDs or transcript prose.
    var workerInputs: [UUID: (owner: AgentID, operation: UUID, text: String)] = [:]
    var workerReply: (owner: AgentID, turn: Int)?
    var queuedAuthorizations: [UUID: @Sendable () -> Bool] = [:]
    /// Keeps closures alive while a direct send's recovery checkpoint is being staged, before its token has a QueueItem or Dispatch owner.
    var preparingAuthorizations: [UUID: [UUID]] = [:]
    /// A Retry on its way (`RPCThreadState+Retry.swift`): its dispatch, until the run it starts
    /// does (or pi says it started none).
    /// Starting or clearing one moves the thread's served running state, so it restarts the run-versus-status count like `running` does.
    var retryDispatch: UUID? { didSet { if (retryDispatch != nil) != (oldValue != nil) { runDisagreement.reset() } } }
    var recoveryPending: (id: UUID, completion: (NativeThreadResult) -> Void)?
    var checkpointRecovery: NativeCheckpointRecovery?
    var paused = false
    var queueNotice: String?
    var modeOverride: NativeQueueMode?
    /// The host's default for agents with no choice of their own (Settings).
    var defaultQueueMode: NativeQueueMode = .all {
        didSet { if defaultQueueMode != oldValue { commit() } }
    }
    /// Steering items sent to pi whose queued text pi has not reported yet (`queue_update`).
    var unboundSteers: [UUID] = []
    /// Steering prompts pi has not answered; a settle waits for them (`settled()`).
    var steersInFlight = 0
    var settleAwaitingSteers = false
    /// pi's own queue as its last `queue_update` had it.
    var piSteering: [String] = []
    var piFollowUp: [String] = []
    /// What a delete or a clear removed, for an undo.
    var deleted: [(item: QueueItem, index: Int)] = []
    /// How long a deleted message carrying design references can still be restored. The Undo row lasts 5 s, longer
    /// while hovered. Tests shorten it.
    var deletedPayloadWindow: TimeInterval = 30
    /// Copies a send is granting that have not reached this thread yet: the server marks them in
    /// the queue turn that grants them, and `send` clears them once the message is pi's or waits
    /// in the queue (`withheldDesignPayloads`).
    var sendingDesignPayloads: Set<UUID> = []

    /// Copies the thread was granted but pi has not read: a send still on its way here, a message waiting in the queue
    /// (steering ones included) that the user may still take back, or a deleted one that can still be restored.
    /// design_get and design_note answer from none of them.
    var withheldDesignPayloads: Set<UUID> {
        sendingDesignPayloads.union(items.flatMap(\.designPayloads)).union((openingPrompts + stagingOpenings).flatMap(\.designPayloads))
            .union(deleted.flatMap(\.item.designPayloads))
    }

    /// Installed by SessionServer: the queue was expected to go when pi settled, and did not.
    var onIdleAfterQueue: (() -> Void)?
    /// pi is idle and a responded dispatch never produced a user message. Its delivery remains unconfirmed.
    var onUnconsumedDispatchRetired: ((UUID) -> Void)?
    /// Installed by SessionServer: queued messages carrying design references were deleted
    /// before pi read them and can no longer be restored, and these copies go with them. Called on the session queue.
    var onDesignPayloadsWithdrawn: (([UUID]) -> Void)?
    /// Installed by SessionServer: where a turn starts and ends, for the Changes engine's
    /// snapshots of the working tree (`ChangesService`). Called on the session queue.
    var onTurnEvent: ((TurnEvent) -> Void)?
    private(set) var lastTurnAssistant: NativeThreadMessage?
    /// The just-settled turn's own last assistant words, read only on the session queue. Callers should capture a
    /// classification with the corresponding done event instead of retaining this text for a later lookup.
    var settledAssistantText: String? {
        lastTurnAssistant?.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
    }
    /// Only the final successful assistant reply supplied by this run's agent_end, never history.
    private(set) var pushFinalText: String?
    var projectResultDeliveryID: UUID?
    private(set) var lastTurnResult: ProjectVisibleResult?
    private(set) var lastTurnResultDeliveryID: UUID?
    private func captureResult(_ message: RPCMessage, final: Bool = false) {
        let user = live.last(where: { $0.value.role == "user" })?.value.entryID ?? history.last(where: { $0.role == "user" })?.entryID
        guard let expected = projectResultDeliveryID, user.flatMap({ operationsByEntry[$0] }) == expected else { return }
        var captured = Self.visibleProjectResult(message)
        // A dropped agent_end cannot promote an earlier message_end slice to the complete final reply.
        captured.complete = captured.complete && final
        lastTurnResult = captured
        lastTurnResultDeliveryID = expected
    }

    func discardProjectResult(deliveryID: UUID) {
        guard lastTurnResultDeliveryID == deliveryID else { return }
        lastTurnResult = nil; lastTurnResultDeliveryID = nil
    }
    static func visibleProjectResult(_ message: RPCMessage) -> ProjectVisibleResult {
        let text = message.texts.joined(separator: "\n")
        let supported = message.content.allSatisfy { block in
            switch block { case .text, .thinking: true; default: false }
        }
        var bytes = Data(text.utf8.prefix(ProjectVisibleResult.maximumBytes))
        for _ in 0..<3 where String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        return .init(text: String(decoding: bytes, as: UTF8.self), complete: supported && text.utf8.count <= ProjectVisibleResult.maximumBytes && message.stopReason == "stop", stopReason: message.stopReason)
    }
    /// A native human question is a safe pause point only when no other tool/assistant runs.
    var waitingOnlyForDialog: Bool {
        dialogs.contains(where: { $0.unavailable == nil }) && currentAssistant == nil && liveRows.filter { $0.role == "toolResult" && $0.status == "running" }
            .allSatisfy { Self.asksUser($0.toolName ?? "") }
    }
    /// Asynchronous filesystem boundaries; completions return to this thread's queue.
    var beforePrompt: ((@escaping () -> Void) -> Void)?
    var captureSettledTurn: ((@escaping () -> Void) -> Void)?
    var onUserMessageConsumed: ((UUID?, String) -> Void)?
    // Some adapters send an empty agent_end; pi can omit an oversized one. Hold only
    // the reviewer's last visible reply until the boundary, never the transcript.
    var collectingReview: ((ReviewDispatch) -> Bool)?
    var onReviewWithdrawn: ((ReviewDispatch) -> Void)?
    var onFinalReply: ((ReviewDispatch, RPCMessage?, Bool) -> Void)?
    private var reviewPass = ReviewPass()
    var onActualTurnSettled: (() -> Void)?
    /// The engine started a run (true) or settled (false). pi's status extension reports the same over the socket;
    /// an engine with no extensions (Kestrel) has only this.
    var onRunState: ((Bool) -> Void)?
    /// Only deliveries consumed since the last agent_settled own its outcome.
    var automationTurnIDs = Set<UUID>()
    /// A missing legacy update preserves the preference. An authoritative nil clears it.
    enum ThinkingUpdate: Equatable {
        case unchanged
        case replace(ThinkingLevel?)

        static func reported(_ value: String?, levels: [String]?) -> Self {
            guard let levels else {
                // Older engines may omit both the level and the list.
                guard let value, let level = ThinkingLevel(rawValue: value) else { return .unchanged }
                return .replace(level)
            }
            guard let value, levels.contains(value) else { return .replace(nil) }
            return .replace(ThinkingLevel(rawValue: value))
        }
    }
    /// The engine took a new model or a new thinking level: the one it now runs with. Not for a replayed operation,
    /// which changes nothing.
    var onSettingChanged: ((_ model: String?, _ thinking: ThinkingUpdate) -> Void)?
    /// A late list can invalidate a saved level, but never select a model or a default.
    var onLevelsChanged: ((_ model: String, _ levels: [String]) -> Void)?
    /// Unlike startup idle or agent_end, pi has actually settled this turn.
    private(set) var actualTurnSettled = false
    private(set) var turnSequence = 0
    var discardPreparedTurn: (() -> Void)?
    var settleCapture: UUID?
    var preparingPrompts: [UUID: (NativeThreadResult) -> Void] = [:]
    var sendAfterCapture: [UUID]?
    /// Another agent's messages that arrived while a stopped turn's end was being recorded. Each runs on its own once it
    /// is, as one arriving a moment later does, and the queue stays paused.
    var aloneAfterCapture: [UUID] = []
    /// The local review payloads the user explicitly approved for a send held behind turn capture.
    var sendAfterCaptureReviewFingerprints: [UUID: Data] = [:]
    /// Messages an interrupt (`NativeThreadDelivery.interrupt`) is stopping pi for, first in the
    /// queue and sent the moment pi is idle (`RPCThreadState+Interrupt.swift`).
    var interrupting: [UUID]?
    /// The interrupt's `abort` is on its way to pi: pi answers it only once the run has settled,
    /// and the messages wait for that answer (a prompt written before pi finished aborting could
    /// be queued behind the run it ends and never run).
    var interruptAbortPending = false
    /// The agent's recorded turns, as the server last set them (`setTurnChanges`).
    private(set) var turnChanges: [ChangesTurn]? {
        didSet {
            turnChangesHash = turnChanges.hashValue
            snapshotTurnChanges = turnChanges.map { Self.fitting($0, limit: Self.turnChangesLimit) }
        }
    }
    /// What a snapshot carries of `turnChanges`, within its budget.
    private var snapshotTurnChanges: [ChangesTurn]?
    private var turnChangesHash = Optional<[ChangesTurn]>.none.hashValue
    /// Whether the server has set them since the thread started.
    private(set) var turnChangesSet = false
    /// A done report the server has not applied: the queue was about to go, or pi's stdout had not
    /// shown the run settle yet (the extension's socket can be a whole run ahead while a long
    /// record decodes). `idleAfterQueue` applies it once pi is idle and nothing continues.
    var doneHeld = false
    /// Whether the thread has served `running` against its agent's status for a while (`SessionServer.logRunDisagreement`).
    var runDisagreement = RunDisagreement()
    /// How long ago pi last said anything, in whole seconds.
    var secondsSinceLastEvent: Int { Int(lastEventAt.duration(to: .now).components.seconds) }
    /// pi is retrying a failed request (`auto_retry_start` until `auto_retry_end`).
    private(set) var retry: NativeThreadRetry?

    /// Where messages Shepherd delivered came from, by entry id (persisted per pi session).
    let originStore: ThreadOriginStore?
    private var originsGeneration: UInt64?
    private var originsProblem: String?
    private var pendingOriginChanges: [(id: UUID, change: ThreadOriginStore.Change)] = []
    private var originsPending = false
    private var afterOpeningOriginReads: [() -> Void] = []
    var origins: [String: ThreadOriginStore.Record] = [:]
    /// Entry ids in `origins`, oldest first.
    var originOrder: [String] = []
    /// The send behind each user message this host delivered, by entry id (this run only).
    var operationsByEntry: [String: UUID] = [:]
    /// A Project coordinator's launch: the secret its project extension takes a mark under (`SHEPHERD_PROJECT_INPUT_MARK`). nil for
    /// every other thread, which never marks a send.
    var projectInputMark: String?
    /// A coordinator on a harness other than pi: its owner's inputs reach it unmarked and are kept with the thread's origins.
    var keepsProjectInputs = false
    /// The owner's own sends to a coordinator that wait to reach pi (`markProjectInput`), newest last.
    var projectInputs: [(id: UUID, input: NativeProjectInput)] = []
    /// When each open dialog arrived (ms), by its id.
    var askedAt: [String: Double] = [:]
    /// The questions pi asked in this session and how they ended, oldest first (persisted with
    /// the origins, `RPCThreadState+Questions.swift`).
    var questions: [ThreadOriginStore.Question] = []
    /// Where the conversation moved between harnesses, kept with its origins: a quiet line in the thread at each.
    var harnessSwitches: [ThreadOriginStore.HarnessSwitch] = []
    /// The host is handing this thread to another harness (`SessionServer+HarnessSwitch`): its queue waits for the new one.
    var heldForHandOff = false {
        didSet {
            guard !heldForHandOff else { return }
            handOffBegan = false
            movesTo = nil
        }
    }
    /// The harness that move goes to, by name, while it waits for the run to end: clients say so above the composer.
    var movesTo: String? { didSet { if movesTo != oldValue { commit() } } }
    /// That move is under way: even an idle thread starts nothing more, and what is sent waits in the queue it takes along.
    var handOffBegan = false
    /// pi's children extension holds a helper's result it hasn't given the thread yet (`setAgentChildren`).
    var childResultPending = false
    /// The background work the engine waits for, its reply over (`RPCEvent.backgroundWait`): the run goes on, silent,
    /// and what is queued goes to it now.
    var backgroundWork: String?
    /// When the wait on it began (ms).
    var backgroundSince: Double?
    /// The background work itself, from an adapter that lists it (`RPCEvent.backgroundTasks`).
    var backgroundTasks: [RPCBackgroundTask] = []
    /// The engine holds the run at a boundary the host asked for (`RPCCommand.holdAtBoundary`).
    var onBoundaryHeld: (() -> Void)?
    /// What extension commands the user ran said back, newest last, and the commands in flight
    /// (`RPCThreadState+CommandNotices.swift`). Not persisted: they answer a command, and a
    /// command leaves nothing in pi's session.
    var commandNotices: [CommandNotice] = []
    var commandWindows: Set<UUID> = []
    var inputActive = false
    var inputLaneID: UUID?
    var inputPreparationVersion: UInt64 = 0
    var inputOutcomeUnknown = false
    var waitingInputs: [(Bool) -> Void] = []
    /// How long a command's toasts count as its own after pi answers it.
    var commandNoticeGrace: TimeInterval = 1.5

    /// File invalidations coalesce while busy; no timers, model calls or persistent work.
    private var skillsNeedRefresh = false
    private(set) var skillRefreshFailures = 0
    private var skillCommandsPending = false
    private var skillRefreshInFlight = false

    private static let encoder = JSONEncoder()
    private static let queueFieldBytes = #","queue":"#.utf8.count
    private static let ansi = try! NSRegularExpression(
        pattern: "\u{1B}(?:\\[[0-?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|[@-Z\\\\-_])"
    )

    init(session: RPCSession, queue: DispatchQueue, originStore: ThreadOriginStore? = nil, readCache: ThreadReadCache = .shared) {
        self.session = session
        self.queue = queue
        self.originStore = originStore
        self.readCache = readCache
        self.transcriptReader = ChildTranscriptReader(cache: readCache, owner: readCacheOwner)
        session.onRecordDropped = { [weak self] in self?.recordDropped() }
    }

    deinit {
        readCache.remove(owner: readCacheOwner)
        Self.previewCache.remove(owner: readCacheOwner)
    }

    /// pi may not read stdin until startup finishes. Bound readiness, not its lifetime: keep
    /// late answers so a slow pi can still serve and take its opening prompt, without retries.
    /// `adopted`: an engine a previous build started, which already has its goal policy.
    func bootstrap(timeout: TimeInterval = 60, adopted: Bool = false) {
        if !adopted, session.hasGoalController { setGoalsEnabled(goalsEnabled) }
        refreshState(timeout: timeout, acceptLateResponse: true)
        refreshMessages(timeout: timeout, bootstrap: true)
        refreshStats(timeout: timeout, acceptLateResponse: true, verifiesHistory: true)
        refreshCommands(timeout: timeout, acceptLateResponse: true)
        bootstrapTimeout = timeout
        bootstrapWaitingForHuman = nil
        updateBootstrapDeadline()
    }

    /// Startup that is still making progress (another history page landed) is bounded afresh from now.
    private func bootstrapProgressed() {
        guard bootstrapTimeout != nil, !isServable else { return }
        startup?.progressed()
        let failed = bootstrapFailure != nil
        bootstrapWaitingForHuman = nil
        updateBootstrapDeadline()
        if failed { onRevision?() }
    }

    /// Human response time is not startup work. Bound the machine's wait again after an answer.
    private func updateBootstrapDeadline() {
        guard let timeout = bootstrapTimeout, !isServable else { return }
        let waitingForHuman = dialogs.contains(where: { $0.unavailable == nil })
        guard bootstrapWaitingForHuman != waitingForHuman else { return }
        bootstrapWaitingForHuman = waitingForHuman
        bootstrapDeadline = UUID()
        bootstrapFailure = nil
        guard !waitingForHuman else { return }
        let deadline = bootstrapDeadline
        let generation = generation
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.bootstrapDeadline == deadline, self.generation == generation,
                  !self.isServable, self.session.isAlive else { return }
            let waiting = [self.piSessionID == nil ? "get_state" : nil, self.historyPending ? "get_messages" : nil,
                           self.originsPending ? "thread metadata" : nil].compactMap { $0 }.joined(separator: ", ")
            self.bootstrapFailure = "The agent is running but was not ready within \(timeout.formatted()) seconds (waiting for \(waiting)). Your first message is kept. Check Settings > Pi; Reconnect checks readiness again."
            ShepherdLog.warning("rpc session \(self.session.id) readiness deadline: waiting for \(waiting)")
            self.onRevision?()
        }
    }

    /// Do not expose an engine checkpoint before the host could actually dispatch it.
    /// Keep the engine's original for revalidation and reconciliation of an existing operation.
    private var publishedRecovery: NativeCheckpointRecovery? {
        guard var recovery = checkpointRecovery, recovery.checkpoint != nil else { return checkpointRecovery }
        guard recovery.usableCheckpoint != nil else {
            recovery.checkpoint = nil
            return recovery
        }
        return canRecoverCheckpoint() ? recovery : NativeCheckpointRecovery(refusal: "recovery_busy")
    }

    func canRecoverCheckpoint(operationID: UUID? = nil) -> Bool {
        isServable && !running && retry == nil && !inputActive && compactingRun == nil && openingPrompts.isEmpty && !awaitingSaveRetry
            && (!restoringRecovery || recoveryAtLaunch == nil) && !recoveryResumePending
            && (recoveryPending == nil || recoveryPending?.id == operationID)
            && dialogs.isEmpty && items.isEmpty && dispatches.isEmpty
            && (retryDispatch == nil || retryDispatch == operationID)
            && preparingPrompts.isEmpty && recoveryPreparations.isEmpty && settleCapture == nil && sendAfterCapture == nil
            && interrupting == nil && !interruptAbortPending && unboundSteers.isEmpty
            && steersInFlight == 0 && !settleAwaitingSteers && piSteering.isEmpty && piFollowUp.isEmpty
            && sendingDesignPayloads.isEmpty
    }

    /// Only an ordinary running turn and the native queue have durable restart records.
    /// In-flight delivery, helper runs and engine-owned queues cannot be replayed safely.
    var canCheckpointForHostUpdate: Bool {
        isServable && !historyUnread && !restoringRecovery && !inputActive && compactingRun == nil && openingPrompts.isEmpty && !awaitingSaveRetry
            && !recoveryWaiting && dispatches.isEmpty && retryDispatch == nil && recoveryPending == nil
            && !recoveryResumePending && preparingPrompts.isEmpty && recoveryPreparations.isEmpty && settleCapture == nil
            && sendAfterCapture == nil && interrupting == nil && !interruptAbortPending
            && unboundSteers.isEmpty && steersInFlight == 0 && !settleAwaitingSteers
            && piSteering.isEmpty && piFollowUp.isEmpty && sendingDesignPayloads.isEmpty
            && startingQueueChild == nil && unknownQueueChildren.isEmpty && goalCommand == nil
            && pendingGoalPolicy == nil && !pendingGoalDisable
            && subagents.allSatisfy { $0.isTerminal && $0.state != "paused" && !$0.needsAttention }
    }

    /// Moving changes the working directory and reloads instructions, so no pending work may survive it.
    var canMoveSpace: Bool {
        isServable && !running && !inputActive && compactingRun == nil && openingPrompts.isEmpty && !awaitingSaveRetry
            && dialogs.isEmpty && items.isEmpty && dispatches.isEmpty && retryDispatch == nil
            && preparingPrompts.isEmpty && recoveryPreparations.isEmpty && settleCapture == nil
            && sendAfterCapture == nil && interrupting == nil && !interruptAbortPending
            && unboundSteers.isEmpty && steersInFlight == 0 && !settleAwaitingSteers
            && piSteering.isEmpty && piFollowUp.isEmpty && sendingDesignPayloads.isEmpty
            && subagents.allSatisfy { $0.isTerminal && $0.state != "paused" && !$0.needsAttention }
            && (goal == nil || goal?.state == .paused || goal?.state == .met || goal?.state == .ready) && goalCommand == nil
    }

    /// The engine can stop and start again on this conversation with nothing lost: no run, delivery, question or active
    /// goal is open (a stop would pause the goal for good). Queued messages may wait: they move with the restart's
    /// checkpoint. Helpers are their runtime's to answer for (`HostChildren.canEndWithParent`).
    var canRestartEngine: Bool {
        isServable && !running && !inputActive && compactingRun == nil && openingPrompts.isEmpty && !awaitingSaveRetry
            && (!restoringRecovery || recoveryAtLaunch == nil) && !recoveryResumePending
            && dialogs.isEmpty && dispatches.isEmpty && retryDispatch == nil
            && preparingPrompts.isEmpty && recoveryPreparations.isEmpty && settleCapture == nil
            && sendAfterCapture == nil && interrupting == nil && !interruptAbortPending
            && unboundSteers.isEmpty && steersInFlight == 0 && !settleAwaitingSteers
            && piSteering.isEmpty && piFollowUp.isEmpty && sendingDesignPayloads.isEmpty
            && goal?.isActive != true && goalCommand == nil && pendingGoalPolicy == nil && !pendingGoalDisable
    }

    func refreshSkillsIfIdle() {
        guard skillsNeedRefresh, session.isAlive, skillRefreshFailures < 3, !skillRefreshInFlight,
              piSessionID != nil, !running, !inputActive, compactingRun == nil else { return }
        skillsNeedRefresh = false
        skillRefreshInFlight = true
        session.request(.refreshSkills) { [weak self] result in
            guard let self else { return }
            self.skillRefreshInFlight = false
            if case .success(let response) = result, response.success {
                self.skillRefreshFailures = 0
                self.skillCommandsPending = self.skillCommandsPending || response.data?["changed"]?.boolValue == true
                if self.skillCommandsPending { self.refreshCommands() }
            } else if case .success(let response) = result, response.error == "skills_busy" {
                // Engine-side fence also covers prompt preflight and queued continuations.
                self.skillsNeedRefresh = true
                return
            } else {
                // A timeout can lose the reply after pi already replaced its catalog. The next
                // successful refresh may say unchanged; still reconcile the host's command list.
                self.skillCommandsPending = true
                self.skillsNeedRefresh = true
                self.skillRefreshFailures += 1
                if self.skillRefreshFailures == 3 {
                    ShepherdLog.warning("Skill refresh stopped after three failures for session \(self.session.id)")
                }
            }
            self.refreshSkillsIfIdle()
        }
    }

    private func refreshCommands(timeout: TimeInterval = 10, attempt: Int = 0, acceptLateResponse: Bool = false) {
        let generation = generation
        let receive: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            guard let self, !acceptLateResponse || self.generation == generation else { return }
            guard case .success(let response) = result, response.success else {
                if self.skillCommandsPending, self.session.isAlive, attempt < 2 {
                    self.refreshCommands(timeout: timeout, attempt: attempt + 1, acceptLateResponse: acceptLateResponse)
                }
                return
            }
            let listed = response.data?["commands"]
            self.skillCommandsPending = false
            let commands = Self.projectCommands(listed)
            self.promptTemplatePaths = Dictionary((listed?.arrayValue ?? []).prefix(512).compactMap { item in
                guard item["source"]?.stringValue == "prompt", let name = item["name"]?.stringValue,
                      let path = item["sourceInfo"]?["path"]?.stringValue else { return nil }
                return (name, path)
            }, uniquingKeysWith: { first, _ in first })
            guard self.allCommands != commands else { return }
            self.allCommands = commands
            self.commit()
            self.onCommandsListed?(commands)
            self.readArgumentHints(Self.promptTemplateFiles(listed))
        }
        session.request(.getCommands, timeout: timeout,
                        onLateResponse: acceptLateResponse ? { receive(.success($0)) } : nil, completion: receive)
    }

    // MARK: - Events (session queue)

    func reviewPassContinued() {
        guard reviewPass.candidate?.stopReason == "stop" else { return }
        finishReviewPass(final: false)
    }

    func bindReview(_ dispatch: ReviewDispatch?) {
        if let previous = reviewPass.dispatch, previous != dispatch { onReviewWithdrawn?(previous) }
        reviewPass = ReviewPass(dispatch: dispatch.flatMap { collectingReview?($0) == true ? $0 : nil })
    }

    private func finishReviewPass(final: Bool = true) {
        guard let dispatch = reviewPass.dispatch else { return }
        let reply = reviewPass.candidate
        reviewPass = ReviewPass(dispatch: final ? nil : dispatch)
        onFinalReply?(dispatch, reply, final)
    }

    func handle(_ event: RPCEvent) {
        lastEventAt = .now
        lastEventAwake = awakeNow()
        if case .messageEnd(let message) = event { readSaved(message) }
        switch event {
        case .sessionStatsChanged:
            if nativeContextPolicy { refreshStats() }
        case .skillsChanged:
            skillsNeedRefresh = true
            skillRefreshFailures = 0
            refreshSkillsIfIdle()
        case .skillsWatchError(let error):
            ShepherdLog.warning("Skill file observation failed for session \(session.id): \(error)")
        case .boundaryHeld:
            onBoundaryHeld?()
        case .questionsRestored:
            onQuestionsRestored?()
        case .backgroundWait(let work):
            backgroundSince = work == nil ? nil : backgroundWork == nil ? Date().timeIntervalSince1970 * 1000 : backgroundSince
            backgroundWork = work.map { String($0.prefix(Self.backgroundWorkLimit)) }
            // The adapter has finished a pass even when only the host has queued input.
            if backgroundWork != nil, reviewPass.candidate?.stopReason == "stop" { finishReviewPass() }
            takeQueuedWhileWaiting()
        case .backgroundTasks(let tasks):
            // The newest matter most: one still running is never the one left out for one that ended.
            let running = tasks.filter { $0.task.state == .running }.suffix(Self.backgroundTaskLimit)
            let ended = tasks.filter { $0.task.state != .running }.suffix(Self.backgroundTaskLimit - running.count)
            let kept = Set((running + ended).map(\.task.id))
            backgroundTasks = tasks.filter { kept.contains($0.task.id) }
        case .responseTiming(let seq, let mark, let at):
            if let seq {
                recordResponseMark(mark, seq: seq, at: at)
            } else {
                recordUnsequencedResponseMark(mark, at: at)
            }
        case .agentStart:
            turnSequence += 1
            dropSuggestion()
            actualTurnSettled = false
            diagnosticTimings.removeAll(keepingCapacity: true)
            beginDiagnostic("agent.turn", operation: "agent.turn")
            lastTurnAssistant = nil
            reviewPass.candidate = nil
            pushFinalText = nil
            lastTurnResult = nil
            lastTurnResultDeliveryID = nil
            // A compaction that stopped or failed says so until the next run.
            live.removeAll { if case .compaction = $0.kind { $0.value.compaction?.phase != .running } else { false } }
            // A retry's second start is the same turn; the engine tells them apart.
            onTurnEvent?(.started)
            running = true
            backgroundWork = nil
            backgroundTasks = []
            runFailed = false
            runError = nil
            turnDiskFailure = nil
            watchForStall()
            beginHarnessStep()
            // A buffered start can arrive after Stop. Only newly authorized input clears it.
            settleAwaitingSteers = false
            onRunState?(true)
            parentInputWaiting = nil
            if !items.isEmpty {
                yieldGoalToQueue()
                signalParentInput(waiting: true)
            } else if goalYieldsToMove {
                yieldGoalToQueue()
            }
        case .agentEnd(let messages, let willRetry):
            // The run-wide messages may belong to earlier (including private) turns.
            if !willRetry { finishReviewPass() }
            reviewPass.candidate = nil
            pushFinalText = nil
            if let final = messages.last(where: { $0.role == "assistant" }),
               final.stopReason == "stop", final.content.allSatisfy({
                   switch $0 { case .text, .thinking: true; default: false }
               }) {
                pushFinalText = final.texts.joined(separator: "\n")
            }
            if let message = messages.last(where: { $0.role == "assistant" }) {
                if lastTurnAssistant == nil { lastTurnAssistant = Self.project(entryID: liveEntryID(for: message), message: message) }
                captureResult(message, final: true)
            }
            dropStreamingCalls()
            if usesHarnessTiming, requestKey == nil { request = nil }
            requestFold()
            refreshState()
            refreshStats(verifiesHistory: true)
        case .agentSettled:
            finishReviewPass()
            // A stalled run pi ended without a failed reply still failed.
            if let stallMessage, !runFailed { runFailed = true; runError = stallMessage }
            stallMessage = nil
            backgroundWork = nil
            backgroundTasks = []
            endUnfinishedWork()
            runningTools.removeAll()
            commandsEnded()
            recoveryResumePending = false
            if !runFailed, !stopRequested {
                recoveryAttempts = 0
                recoveryDispatchID = nil
                recoveryToken = nil
                recoveryFence = nil
            }
            endDiagnostic("agent.turn")
            diagnosticTimings.removeAll(keepingCapacity: true)
            running = false
            retryCarriedResume()
            hookStatus = nil
            request = nil
            requestKey = nil
            requestSeq = nil
            // Socket marks can arrive after stdout settles or starts the next run. Keep the
            // bounded correlation records until session reset (a new process owns a new state).
            retry = nil
            // A new settlement invalidates the previous reply's seal until get_state answers.
            if checkpointRecovery?.usableCheckpoint != nil { checkpointRecovery = .init(refusal: "recovery_busy") }
            // Late is better than never: a failed turn has no Continue without this answer.
            refreshState(acceptLateResponse: true)
            dropStreamingCalls()
            askingCalls.removeAll()
            let token = UUID()
            let settledSequence = turnSequence
            settleCapture = token
            if let captureSettledTurn {
                captureSettledTurn { [weak self] in
                    guard let self, self.settleCapture == token else { return }
                    self.settleCapture = nil
                    self.actualTurnSettled = self.turnSequence == settledSequence
                    self.onActualTurnSettled?()
                    self.drainIfReady()
                    self.idleAfterQueue()
                    self.commit()
                }
            } else {
                onTurnEvent?(.settled)
                settleCapture = nil
                actualTurnSettled = true
                onActualTurnSettled?()
            }
            settled()
            requestFold()
            refreshSkillsIfIdle()
            onRunState?(false)
        case .messageStart(let message) where message.role == "user":
            onTurnEvent?(.message(timestamp: message.timestamp, text: DesignViewRecord.strippingFence(from: message.texts.joined())))
            userMessageStarted(message)
        case .messageEnd(let message) where message.role == "user":
            userMessageEnded(message)
        case .messageStart(let message):
            guard message.role == "assistant" else { break }
            beginDiagnostic("model.response", operation: "model.response")
            sequence += 1
            currentAssistant = sequence
            requestStarted(key: sequence, timestamp: message.timestamp)
            upsertAssistant(message, ended: false)
        case .messageUpdate(let delta):
            guard let key = currentAssistant, let index = live.firstIndex(where: { $0.kind == .assistant(key) }), live[index].raw != nil else {
                // message_start was missed (spawned mid-turn); start accumulating now.
                sequence += 1
                currentAssistant = sequence
                requestStarted(key: sequence)
                var raw = RPCMessage(role: "assistant", content: [])
                updateThinking(delta, in: raw)
                Self.apply(delta, to: &raw)
                upsertAssistant(raw, ended: false, thinking: streamingThinking.mapValues(\.normalized))
                observeStream(delta)
                streamToolCall(delta, in: raw)
                break
            }
            observeStream(delta)
            // A call's argument fragments change nothing the reply shows, only the call's row.
            if delta.type == "toolcall_delta" {
                streamToolCall(delta, in: live[index].raw!)
                break
            }
            // The row's copy is dropped before the delta is applied, so the text buffer is uniquely
            // owned and the append grows it in place.
            var raw = live[index].raw!
            live[index].raw = nil
            updateThinking(delta, in: raw)
            Self.apply(delta, to: &raw)
            upsertAssistant(raw, ended: false, thinking: streamingThinking.mapValues(\.normalized))
            streamToolCall(delta, in: raw)
        case .messageEnd(let message) where message.role == "custom" && message.display == true && message.customType != "shepherd-child":
            // A message an extension displays (a command's report) is in pi's history already, with a time its event does
            // not carry (`readSaved` asked for the whole history), and an idle pi has no turn whose end would read it.
            // A hook's row says what just happened to the step the agent is on, so it shows while pi works too.
            if !running || message.customType == "shepherd.hook" || message.customType == ToolHookRewrite.customType { requestFold() }
        // A harness's record of a call that never reported back (`ClaudeAdapter`).
        case .messageEnd(let message) where message.role == "toolResult" && message.stopReason == "aborted":
            if let id = message.toolCallId { endUnfinishedCall(id) }
        case .messageEnd(let reply):
            guard reply.role == "assistant" else { break }
            var message = reply
            if let stallMessage, message.stopReason == "aborted" || message.stopReason == "error" {
                // Shepherd stopped it, not the user: the turn failed, and Retry continues it.
                message.stopReason = "error"
                message.errorMessage = stallMessage
                if let time = message.timestamp { stalledReplies[time] = stallMessage }
            }
            endDiagnostic("model.response")
            if currentAssistant == nil {
                sequence += 1
                currentAssistant = sequence
                requestStarted(key: sequence, timestamp: message.timestamp)
                upsertAssistant(message, ended: false)
            }
            requestEnded(message)
            runFailed = message.stopReason == "error"
            runError = runFailed ? message.errorMessage : nil
            if runFailed, !stopRequested {
                diagnosticActivity("model.failed", details: failureDetails(message.errorMessage))
                if let errorMessage = message.errorMessage, [.timeout, .network].contains(providerErrorKind(errorMessage)) {
                    // The bare SDK words are in the thread; the host log keeps the cause the engine named
                    // (the connection code, the endpoint host, how long it took) beside them.
                    ShepherdLog.warning("rpc session \(session.id) model request failed: \(NativeRedaction.projectData(errorMessage))")
                }
            }
            var ended = message
            if runFailed, stopRequested {
                ended.stopReason = "aborted"
                if let time = message.timestamp { stoppedReplies.insert(time) }
            }
            upsertAssistant(ended, ended: true)
            requestDone(ended)
            lastTurnAssistant = live.last(where: { $0.value.role == "assistant" })?.value
            reviewPass.observe(ended)
            captureResult(ended)
            currentAssistant = nil
            // A reply pi stopped, or that failed, runs none of its calls: those still being
            // written leave the thread. Any other hands them to pi, and each execution continues
            // its row.
            let runs = ended.stopReason != "error" && ended.stopReason != "aborted"
            dropStreamingCalls(keeping: runs ? Set(ended.content.compactMap { block -> String? in
                if case .toolCall(let id, _, _) = block { return id }
                return nil
            }) : [])
            // The ring moves once per reply, never per token.
            refreshStats()
        case .toolExecutionStart(let id, let name, let args, let parent):
            if let parent { rememberParent(parent, of: id) }
            runningTools.insert(id)
            if usesHarnessTiming, currentAssistant == nil {
                request = nil
                requestKey = nil
            }
            if Self.runsCommands(name) { commandStarted(id) }
            let operation = "tool." + DiagnosticFailureDetails.ToolKind(name: name).rawValue
            beginDiagnostic("tool:" + id, operation: operation)
            if Self.asksUser(name) {
                askingCalls.removeAll { $0.id == id }
                askingCalls.append((id, Self.shortReason(in: args)))
            }
            streamingCalls[id] = nil
            if Self.writesFiles(name), case .object(let fields)? = args, case .string(let path)? = fields["path"], !path.isEmpty {
                if fileCalls.count >= Self.timingLimit, let any = fileCalls.first { fileCalls.remove(any) }
                fileCalls.insert(id)
                onTurnEvent?(.callStarted(id: id, path: path))
            }
            upsertTool(id: id, name: name, args: args, content: [], isError: nil, status: "running")
        case .toolExecutionUpdate(let id, let name, let args, let partial, _):
            upsertTool(id: id, name: name, args: args, content: partial?.content ?? [], isError: nil, status: "running")
        case .toolExecutionEnd(let id, let name, let result, let isError, let parent):
            runningTools.remove(id)
            commandEnded(id)
            endDiagnostic("tool:" + id)
            let stopped = isError && stopRequested
            if isError, !stopRequested {
                diagnosticActivity("tool.failed", details: .init(category: .other, toolKind: .init(name: name)))
            }
            askingCalls.removeAll { $0.id == id }
            if fileCalls.remove(id) != nil { onTurnEvent?(.callEnded(id: id, ok: !isError)) }
            if stopped {
                if stoppedCalls.count >= Self.timingLimit, let any = stoppedCalls.first { stoppedCalls.remove(any) }
                stoppedCalls.insert(id)
            }
            upsertTool(id: id, name: name, args: nil, content: result?.content ?? [], isError: isError, status: stopped ? "aborted" : "complete", projectAction: result?.projectAction,
                       designBoard: result?.designBoard, details: result?.details)
            if !stopped { beginHarnessStep() }
            onToolFinished?(name)
            // A call a script made answers the script, not the model.
            if !isError, parent == nil, toolParents[id] == nil, name == "fleet_wait" || name == "fleet_read", let onFleetToolAnswer {
                onFleetToolAnswer((result?.content ?? []).compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n"))
                withdrawReadResults()
            }
        case .queueUpdate(let steering, let followUp):
            piQueueChanged(steering: steering, followUp: followUp)
            takeQueuedWhileWaiting()
        case .extensionUIRequest(let request):
            handleUIRequest(request)
        // An adapter's harness took its question back: the call that asked was stopped or settled without an answer.
        case .dialogWithdrawn(let id):
            withdrawDialog(id: id)
        case .extensionError(let path, let event, let error):
            // The engine can report a failed session write separately from the assistant stop
            // reason. Never classify assistant text (or arbitrary tool output) as a host failure.
            if running, error.contains("ENOSPC:") { turnDiskFailure = "No space left on device (ENOSPC)." }
            diagnosticActivity("extension.failed")
            ShepherdLog.warning("rpc session \(session.id) extension error in \(path ?? "?") (\(event ?? "?")): \(error)")
            recordCommandFailure(path: path, event: event, error: error)
            if goalCommand != nil, event == "command", path == "command:shepherd-goal" { goalCommandFailure = error }
        case .compactionStart(let reason):
            beginDiagnostic("context.compact", operation: "context.compact")
            if usesHarnessTiming {
                request = nil
                requestKey = nil
            }
            compactionStarted(reason: NativeCompactionReason(pi: reason))
        case .compactionEnd(let reason, let result, let aborted, let willRetry, let error):
            endDiagnostic("context.compact")
            if error != nil, !aborted { diagnosticActivity("context.compact_failed", details: failureDetails(error)) }
            compactionEnded(reason: NativeCompactionReason(pi: reason), result: result, aborted: aborted, willRetry: willRetry, error: error)
            if !aborted, error == nil, request == nil { beginHarnessStep() }
        case .autoRetryStart(let attempt, let maxAttempts, let delayMs, let errorMessage):
            diagnosticActivity("model.retry")
            if usesHarnessTiming {
                request = nil
                requestKey = nil
            }
            retry = NativeThreadRetry(attempt: attempt, maxAttempts: maxAttempts,
                                      retryAt: (Date().timeIntervalSince1970 * 1000 + max(0, delayMs)).rounded())
            // A reply with nothing in it is the model's answer to this context far more often than a
            // transient fault: the same request gives the same empty reply. One automatic retry;
            // a second one is cancelled so the turn fails visibly instead of spending pi's whole
            // retry budget (and a failed-checkpoint record per attempt) on identical requests.
            if attempt > 1, errorMessage == Self.emptyCompletionError {
                ShepherdLog.info("rpc session \(session.id) cancels retry \(attempt)/\(maxAttempts): the provider returned an empty reply again")
                session.request(.abortRetry) { _ in }
            }
        case .autoRetryEnd(let success):
            retry = nil
            if success, request == nil { beginHarnessStep() }
        case .queuedTurnCompleted:
            finishReviewPass()
        case .turnStart:
            beginDiagnostic("model.response", operation: "model.response")
            if request == nil { beginHarnessStep() }
        case .entryAppended(let entry):
            entryAppended(entry)
        // A host tool's call is the server's to run (`ShepherdHostTools`); the thread shows it from the tool events.
        case .turnEnd, .sessionInfoChanged, .toolRequest, .toolCancel, .harnessRequest, .unknown:
            break
        }
        if savesCallsAtTheirEnd { keepRunningCallsLast() }
        runDueFold()
        commit()
    }

    /// The order the calls will be saved in, so no row moves once history has it.
    private func keepRunningCallsLast() {
        func isRunning(_ item: LiveItem) -> Bool {
            if case .tool(let id) = item.kind { runningTools.contains(id) } else { false }
        }
        guard !runningTools.isEmpty, live.firstIndex(where: isRunning).map({ live[$0...].allSatisfy(isRunning) }) == false else { return }
        live = live.filter { !isRunning($0) } + live.filter(isRunning)
    }

    /// A turn that is over has nothing running, whichever harness ran it: a call that never reported back was stopped,
    /// never finished, and a reply still being written ends with it.
    private func endUnfinishedWork() {
        dropStreamingCalls()
        for case .tool(let id) in live.map(\.kind) { endUnfinishedCall(id) }
        if let key = currentAssistant, var raw = live.first(where: { $0.kind == .assistant(key) })?.raw {
            raw.stopReason = "aborted"
            upsertAssistant(raw, ended: true)
            currentAssistant = nil
        }
    }

    private func endUnfinishedCall(_ id: String) {
        guard let index = live.firstIndex(where: { $0.kind == .tool(id) }), live[index].value.status == "running" else { return }
        if stoppedCalls.count >= Self.timingLimit, let any = stoppedCalls.first { stoppedCalls.remove(any) }
        stoppedCalls.insert(id)
        runningTools.remove(id)
        commandEnded(id)
        diagnosticTimings["tool:" + id] = nil // It never reported back, so it has no duration.
        askingCalls.removeAll { $0.id == id }
        if fileCalls.remove(id) != nil { onTurnEvent?(.callEnded(id: id, ok: false)) }
        live[index].value.status = "aborted"
    }

    /// The tools that run a shell command.
    static func runsCommands(_ tool: String) -> Bool { tool == "bash" || tool == "powershell" }

    private func commandStarted(_ id: String) {
        let first = runningCommands.isEmpty
        runningCommands.insert(id)
        if first { onCommandActivity?(true) }
    }

    private func commandEnded(_ id: String) {
        guard runningCommands.remove(id) != nil, runningCommands.isEmpty else { return }
        onCommandActivity?(false)
    }

    private func commandsEnded() {
        guard !runningCommands.isEmpty else { return }
        runningCommands.removeAll()
        onCommandActivity?(false)
    }

    private func diagnosticActivity(_ name: String, details: DiagnosticFailureDetails = .init()) {
        onDiagnosticActivity?(name)
        onDiagnosticActivityDetails?(name, details)
    }

    private func failureDetails(_ error: String?) -> DiagnosticFailureDetails {
        guard onDiagnosticActivityDetails != nil else { return .init() }
        return .init(category: DiagnosticFailureDetails.Category(rawValue: providerErrorKind(error).rawValue) ?? .other)
    }

    /// The thread's provider-error classifier over pi's error words; only its fixed kind leaves this queue.
    private func providerErrorKind(_ error: String?) -> NativeTurnError.Kind {
        NativeTurnError(text: String((error ?? "").prefix(Self.textLimit))).kind
    }

    private func beginDiagnostic(_ key: String, operation: String) {
        guard onDiagnosticDuration != nil, diagnosticTimings[key] == nil, diagnosticTimings.count < 128 else { return }
        diagnosticTimings[key] = (operation, .now)
    }

    private func endDiagnostic(_ key: String) {
        guard let (operation, started) = diagnosticTimings.removeValue(forKey: key) else { return }
        let elapsed = started.duration(to: .now).components
        onDiagnosticDuration?(operation, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }

    /// The run ended in a provider error the user did not cause by stopping it.
    var turnFailure: TurnFailure? {
        guard !stopRequested else { return nil }
        if let turnDiskFailure { return TurnFailure(message: turnDiskFailure) }
        return runFailed ? TurnFailure(message: runError) : nil
    }

    /// Server queue: full replacement from a setAgentChildren publish.
    func setSubagents(_ rows: [ChildRun]) {
        subagents = rows
        commit()
    }

    /// Server queue: the agent's turns as the Changes engine recorded them.
    func setTurnChanges(_ turns: [ChangesTurn]?) {
        turnChangesSet = true
        let turns = turns?.isEmpty == true ? nil : turns
        guard turns != turnChanges else { return }
        turnChanges = turns
        commit()
    }

    // MARK: - Requests (server queue)

    /// `olderClient`: the request came from a remote client that does not read the host's queue
    /// (its `hello` listed no `native.queue.v1`); its queued sends go to pi alone.
    /// `isolateSend`: host-managed operation identity must survive even an all-at-once queue.
    /// `holdsSendsWhileStarting`: a person's send from a client while pi starts is held and answered at once (`holdSend`).
    /// `transportAuthorization`/`remoteHeld`: the grant-level check for a remote client's held send, kept across a
    /// restart (`heldTransportAuthorizations`) while the thread-bound `inputAuthorization` cannot survive one.
    func handle(_ request: NativeThreadRequest, olderClient: Bool = false, isolateSend: Bool = false, startupDialogs: Bool = true,
                holdsSendsWhileStarting: Bool = false,
                recoveryBinding: CheckpointRecoveryBinding? = nil, recoveryAuthorization: @escaping () -> Bool = { true },
                inputAuthorization: @escaping () -> Bool = { true },
                transportAuthorization: @escaping () -> Bool = { true }, remoteHeld: Bool = false,
                localReviewRetry: Bool = false,
                completion: @escaping (NativeThreadResult) -> Void) {
        if !isServable {
            if !startupDialogs, dialogs.contains(where: { $0.unavailable == nil }) {
                completion(.failure(code: NativeThreadCode.unavailable,
                                    message: "Update Shepherd on this device to answer the agent's startup question."))
                return
            }
            switch request {
            case .snapshot(_, nil, _) where startupDialogs && bootstrapFailure == nil && (!dialogs.isEmpty || !questions.isEmpty), .answer:
                break
            case .send where !startupTerminated && holdsSendsWhileStarting && inputAuthorization()
                && holdSend(request, alone: olderClient || isolateSend, authorization: inputAuthorization,
                             transportAuthorization: transportAuthorization, remoteHeld: remoteHeld, completion: completion):
                return
            default:
                completion(.failure(code: bootstrapFailure == nil ? NativeThreadCode.starting : NativeThreadCode.unavailable,
                                    message: bootstrapFailure ?? "The agent is starting."))
                return
            }
        }
        let piSessionID = isServable ? (self.piSessionID ?? "") : ""
        if case .snapshot = request, !recoveryAllowsPublishing() {
            // A poll must not expose a new active/settled recovery state before its checkpoint.
            // Immutable send candidates are not in live state yet, so their old snapshot remains
            // available while admission is gated on disk.
            prepareRecovery(recoveryCheckpoint(sessionID: piSessionID)) { [weak self] saved in
                guard let self else { completion(.failure(code: "native_unavailable", message: "The thread closed.")); return }
                guard saved else {
                    completion(.failure(code: NativeThreadCode.starting, message: "The thread is saving its recovery state. Try again shortly."))
                    return
                }
                self.handle(request, olderClient: olderClient, isolateSend: isolateSend, startupDialogs: startupDialogs,
                            recoveryBinding: recoveryBinding, recoveryAuthorization: recoveryAuthorization,
                            inputAuthorization: inputAuthorization, transportAuthorization: transportAuthorization,
                            remoteHeld: remoteHeld, localReviewRetry: localReviewRetry, completion: completion)
            }
            return
        }
        commit()
        switch request {
        case .snapshot(let expectedSessionID, let beforeEntryID, let afterRevision):
            if let expectedSessionID, expectedSessionID != piSessionID {
                completion(.failure(code: "stale_session", message: "Refresh the thread before acting."))
                return
            }
            if beforeEntryID == nil, afterRevision == revision {
                completion(.unchanged(piSessionID: piSessionID, generation: generation, revision: revision))
                return
            }
            if beforeEntryID == nil, afterRevision == nil {
                let requestedIn = generation
                recheckOrigins { [weak self] in
                    guard let self, self.generation == requestedIn else {
                        completion(.failure(code: "stale_session", message: "Refresh the thread before acting."))
                        return
                    }
                    completion(self.snapshot(beforeEntryID: nil))
                }
            } else { completion(snapshot(beforeEntryID: beforeEntryID)) }
        case .transcriptSnapshot:
            completion(.failure(code: "invalid", message: "A transcript copy requires the host's saved session."))
        case .questionPreview(let preview):
            serveQuestionPreview(preview, authorized: inputAuthorization, completion: completion)
        case .image(let expectedSessionID, let imageID, let offset):
            guard expectedSessionID == piSessionID else {
                completion(.failure(code: "stale_session", message: "Refresh the thread before acting."))
                return
            }
            serveImage(imageID, offset: offset, localReviewRetry: localReviewRetry, completion: completion)
        case .subagentTranscript(let expectedSessionID, let runID, let beforeEntryID):
            guard expectedSessionID == piSessionID else {
                completion(.failure(code: "stale_session", message: "Refresh the thread before acting."))
                return
            }
            guard let run = subagents.first(where: { $0.runID == runID }), let file = run.sessionFile else {
                completion(.failure(code: "unknown_run", message: "That subagent is no longer listed."))
                return
            }
            serveTranscript(runID: runID, file: file, beforeEntryID: beforeEntryID, completion: completion)
        case .backgroundOutput(let expectedSessionID, let taskID):
            guard expectedSessionID == piSessionID else {
                completion(.failure(code: "stale_session", message: "Refresh the thread before acting."))
                return
            }
            serveBackgroundOutput(taskID: taskID, completion: completion)
        case .send(let expectedSessionID, let generation, let operationID, _, _, _, _, _, _),
             .abort(let expectedSessionID, let generation, let operationID),
             .answer(let expectedSessionID, let generation, let operationID, _, _),
             .setModel(let expectedSessionID, let generation, let operationID, _),
             .setThinking(let expectedSessionID, let generation, let operationID, _),
             .subagentCommand(let expectedSessionID, let generation, let operationID, _, _, _, _),
             .queue(let expectedSessionID, let generation, let operationID, _),
             .compact(let expectedSessionID, let generation, let operationID, _),
             .retry(let expectedSessionID, let generation, let operationID, _, _),
             .setServiceTier(let expectedSessionID, let generation, let operationID, _),
             .stopBackgroundTask(let expectedSessionID, let generation, let operationID, _),
             .goal(let expectedSessionID, let generation, let operationID, _, _, _, _):
            guard expectedSessionID == piSessionID, generation == self.generation else {
                completion(.failure(code: "stale_session", message: "Refresh the thread before acting."))
                return
            }
            let fingerprint: Data
            do { fingerprint = try Self.operationFingerprint(request, alone: olderClient || isolateSend) }
            catch {
                completion(.failure(code: "invalid", message: "The request could not be encoded."))
                return
            }
            let key = operationID.uuidString.uppercased()
            if let index = operations.firstIndex(where: { $0.id == key }) {
                guard operations[index].operation.fingerprint == fingerprint else {
                    completion(.failure(code: "operation_conflict", message: "Operation ID was reused with a different payload."))
                    return
                }
                if let result = operations[index].operation.result {
                    completion(result)
                } else {
                    operations[index].operation.waiters.append(completion)
                }
                return
            }
            let operation = Operation(fingerprint: fingerprint)
            operations.append((key, operation))
            trimOperations(protecting: [key])
            perform(request, operationID: operationID, alone: olderClient || isolateSend,
                    recoveryBinding: recoveryBinding, recoveryAuthorization: recoveryAuthorization, inputAuthorization: inputAuthorization,
                    localReviewRetry: localReviewRetry) { [weak self] result in
                let answer: NativeThreadResult = if let self, self.generation != generation {
                    .failure(code: "stale_session", message: "Refresh the thread before acting.")
                } else { result }
                // An in-flight operation retains its waiters even if the outcome cache evicts
                // it. Never look up a newer operation that happens to reuse this identifier.
                operation.result = answer
                let waiters = operation.waiters
                operation.waiters = []
                if let self, self.generation == generation {
                    // One revision: the change the action made, or the answer alone.
                    let revision = self.revision
                    self.commit()
                    if self.revision == revision { self.bumpRevision() }
                }
                completion(answer)
                waiters.forEach { $0(answer) }
            }
        }
    }

    /// A waiting send's result is tied to its effective payload, independent of the session and
    /// generation that changed while pi was starting. Its thread owns the operation table.
    static func operationFingerprint(_ request: NativeThreadRequest, alone: Bool = false) throws -> Data {
        let canonical = request.withDesignReferences(request.designReferences?.map { reference in
            var reference = reference
            if reference.width == 0 { reference.width = 0 }
            if reference.height == 0 { reference.height = 0 }
            return reference
        })
        if case .send = canonical, let item = heldItem(for: canonical, alone: alone) {
            return heldSendFingerprint(item)
        }
        var normalized = canonical
        if case .send(let session, let generation, let operation, let text, let delivery, let images, let context, let references, let elements) = normalized {
            normalized = .send(expectedSessionID: session, generation: generation, operationID: operation, text: text, delivery: delivery,
                               images: images?.map { NativeImage(mimeType: $0.mimeType, data: Data(SHA256.hash(data: $0.data)), name: $0.name) },
                               designContext: context, designReferences: references, browserElements: elements)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(normalized)
        let text = String(decoding: data, as: UTF8.self).precomposedStringWithCanonicalMapping
        return Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// Content identity for a held send. Image bytes are represented by their digest, while all
    /// visible content, attachments, fences and delivery remain in the hash. `goesAlone` is a
    /// client capability detail, so upgrading clients does not turn a legitimate retry into a conflict.
    static func heldSendFingerprint(_ item: QueueItem) -> Data {
        struct Image: Encodable {
            var mimeType: String
            var name: String?
            var digest: Data
        }
        struct Payload: Encodable {
            var id: UUID
            var text: String
            var imageMetadata: [NativeQueuedImage]
            var images: [Image]
            var elements: [BrowserElement]
            var delivery: NativeThreadDelivery
            var context: String?
            var designPayloads: [UUID]
            var direct: Bool
            var fleetResultID: UUID?
            var imagesWereProvided: Bool
        }
        let payload = Payload(id: item.entry.id, text: item.entry.text, imageMetadata: item.entry.images,
                              images: item.images.map { Image(mimeType: $0.mimeType, name: $0.name, digest: Data(SHA256.hash(data: $0.data))) },
                              elements: item.entry.elements, delivery: item.sendDelivery ?? .followUp,
                              context: item.context?.replacingOccurrences(of: #"nonce="[0-9a-fA-F]{12}""#,
                                                                          with: #"nonce="000000000000""#,
                                                                          options: .regularExpression),
                              designPayloads: item.designPayloads,
                              direct: item.direct, fleetResultID: item.fleetResultID,
                              imagesWereProvided: item.sendImagesWereProvided ?? !item.images.isEmpty)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = (try? encoder.encode(payload)) ?? Data()
        let text = String(decoding: encoded, as: UTF8.self).precomposedStringWithCanonicalMapping
        return Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// Records the accepted result when a pre-start send moves into the live thread. Retries
    /// then replay that result, and a changed payload conflicts, without sending a second time.
    func registerHeldOperation(_ id: UUID, fingerprint: Data?) {
        guard let fingerprint else { return }
        let key = id.uuidString.uppercased()
        guard !operations.contains(where: { $0.id == key }) else { return }
        let operation = Operation(fingerprint: fingerprint)
        operation.result = .accepted(operationID: id)
        operations.append((key, operation))
        trimOperations(protecting: [key])
    }

    static func dispatchFailure(_ result: Result<RPCResponse, RPCError>) -> NativeThreadResult? {
        switch result {
        case .success(let response) where response.success:
            return nil
        case .success(let response):
            return .failure(code: "dispatch_failed", message: response.error.map { "The agent refused it: \($0)" } ?? "The agent refused it.")
        case .failure(.timeout):
            return .failure(code: "outcome_unknown", message: "The agent did not answer in time. Check the thread before trying again; nothing will be resent automatically.")
        case .failure(let error):
            return .failure(code: "dispatch_failed", message: error.description)
        }
    }

    /// The fence a send puts ahead of its words: its references', else its design view record's.
    /// References go only to an ordinary thread and a view record only to a design's chat, so one
    /// send never carries both; if one did, the view record is dropped, since every display
    /// surface takes off only the one fence a message starts with.
    /// A browser elements fence follows the design one, so a message's words come last.
    static func sendContext(_ designContext: NativeDesignContext?, references: [DesignReferenceRecord]?,
                            elements: [BrowserElement]? = nil) -> String? {
        let design = references.flatMap { DesignReferenceFence.fenced($0) } ?? designContext?.valid?.fenced()
        let browser = elements.flatMap { BrowserElementFence.fenced($0) }
        guard design != nil || browser != nil else { return nil }
        return (design ?? "") + (browser ?? "")
    }

    /// Last host signal for a reconnecting children extension. A new turn starts with no signal.
    var parentInputWaiting: Bool?
    var onParentInput: ((Bool) -> Void)?

    func signalParentInput(waiting: Bool) {
        parentInputWaiting = waiting
        onParentInput?(waiting)
    }

    /// Whether the latest message handed to pi came from a person (a client's send), or from another agent: a peer's task, a Fleet
    /// result or message, a design's brief. Nil before any since this pi started: its opening prompt says (`SessionServer.spawnByPerson`).
    /// What agent_spawn reads while Threads can start threads is off. pi's own extensions (a helper's result) never pass here.
    var lastInputFromPerson: Bool?

    private func perform(_ request: NativeThreadRequest, operationID: UUID, alone: Bool,
                         recoveryBinding: CheckpointRecoveryBinding?, recoveryAuthorization: @escaping () -> Bool,
                         inputAuthorization: @escaping () -> Bool, localReviewRetry: Bool,
                         completion: @escaping (NativeThreadResult) -> Void) {
        let accepted = NativeThreadResult.accepted(operationID: operationID)
        let settle: (Result<RPCResponse, RPCError>) -> Void = { result in
            completion(Self.dispatchFailure(result) ?? accepted)
        }
        // A client reconciles its picked value on the first pull after acceptance. Publish pi's
        // effective settings first, including a thinking level clamped to what the model supports.
        let settingGeneration = generation
        func settleSetting(_ result: Result<RPCResponse, RPCError>) {
            guard Self.dispatchFailure(result) == nil, generation == settingGeneration else { settle(result); return }
            let sequence = stateRefreshSequence &+ 1
            refreshState { [weak self] read in
                defer { settle(result) }
                guard let self, self.generation == settingGeneration, self.stateRefreshSequence == sequence else { return }
                let success = (try? read.get())?.success == true
                if case .setModel(_, _, _, let model) = request {
                    // A successful read carries the new model and its effective level together.
                    // Never reuse the previous model's level when the read fails.
                    if success, let current = self.model {
                        let update: ThinkingUpdate = self.thinkingLevelsPending ? .unchanged : .reported(self.thinking, levels: self.thinkingLevels)
                        self.onSettingChanged?(current, update)
                    } else {
                        self.onSettingChanged?(model, .replace(nil))
                    }
                }
                if case .setThinking(_, _, _, let level) = request {
                    let value = success ? self.thinking : level
                    self.onSettingChanged?(nil, .reported(value, levels: success ? self.thinkingLevels : nil))
                }
            }
        }
        switch request {
        case .send(_, _, _, let text, let delivery, let images, let designContext, let designReferences, let browserElements):
            let images = images ?? []
            let elements = Array((browserElements ?? []).prefix(BrowserElement.maxPerMessage)).map(\.clamped)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty else {
                completion(.failure(code: "invalid", message: "Send requires text or images."))
                return
            }
            guard NativeImage.fitOneSend(images) else {
                completion(.failure(code: "invalid", message: "Send accepts up to \(NativeImage.maxPerSend) images of \(NativeImage.maxBytes / 1024 / 1024) MiB each."))
                return
            }
            // A record that breaks the grammar is dropped whole; the message still goes. Design
            // references reach here only as the server read them (`SessionServer.nativeThread`).
            let context = Self.sendContext(designContext, references: designReferences, elements: elements)
            let interruptsBackgroundWait = running && delivery == .followUp
            lastInputFromPerson = true
            send(id: operationID, text: text, delivery: delivery, images: images,
                 // A message with references or elements goes to pi on its own: joined, its fence
                 // would give way.
                 alone: alone || !(designReferences ?? []).isEmpty || !elements.isEmpty, context: context,
                 designPayloads: (designReferences ?? []).compactMap(\.payloadID),
                 elements: elements.map(\.withoutHTML), authorization: inputAuthorization) { [weak self] result in
                if interruptsBackgroundWait, case .accepted = result { self?.signalParentInput(waiting: true) }
                completion(result)
            }
        case .abort:
            // Stopping refuses what pi is waiting on: a question has no Dismiss, and a turn
            // waiting on an answer would not stop.
            stop(explicit: true, ifCurrent: inputAuthorization) { settle($0) }
        case .queue(_, _, _, let action):
            perform(action, operationID: operationID, authorization: inputAuthorization,
                    localReviewRetry: localReviewRetry, completion: completion)
        case .setModel(_, _, _, let model):
            guard inputAuthorization() else {
                completion(.failure(code: "send_cancelled", message: "The work changed before its model could be switched."))
                return
            }
            // "provider/id"; ids may themselves contain "/" so split on the first one only.
            guard let slash = model.firstIndex(of: "/"), slash > model.startIndex, model.index(after: slash) < model.endIndex else {
                completion(.failure(code: "invalid", message: "Model must be provider/id."))
                return
            }
            let provider = String(model[..<slash])
            let id = String(model[model.index(after: slash)...])
            session.request(.setModel(provider: provider, modelId: id), completion: settleSetting)
        case .setThinking(_, _, _, let level):
            // pi clamps a level the model lacks to the nearest one it takes.
            guard ThinkingLevel(rawValue: level) != nil else {
                completion(.failure(code: "invalid", message: "Thinking level must be one of "
                    + ThinkingLevel.allCases.map(\.rawValue).joined(separator: ", ") + "."))
                return
            }
            session.request(.setThinkingLevel(level: level), completion: settleSetting)
        case .goal(_, _, _, let action, let expectedID, let expectedRevision, let expectedState):
            guard goalsEnabled && goalsAvailable else { completion(.failure(code: "unsupported", message: "Enable Goals in Settings > Experiments.")); return }
            guard !handOffBegan else { completion(Self.goalWhileMoving); return }
            guard action.isValid else { completion(.failure(code: "invalid", message: "A goal needs text up to 32768 characters.")); return }
            if action == .pause || action == .resume || action == .confirm {
                guard let goal, expectedID == goal.id, expectedRevision == goal.revision, expectedState == goal.state else {
                    completion(.failure(code: "stale_goal", message: "Use the displayed goal state and revision.")); return
                }
            }
            guard expectedID == nil || expectedID == goal?.id,
                  expectedRevision == nil || expectedRevision == goal?.revision,
                  expectedState == nil || expectedState == goal?.state else {
                completion(.failure(code: "stale_goal", message: "The goal changed. Refresh it before acting.")); return
            }
            var command = action.command
            if expectedID != nil || expectedRevision != nil || expectedState != nil,
               var object = try? JSONSerialization.jsonObject(with: Data(command.dropFirst("/shepherd-goal ".count).utf8)) as? [String: Any] {
                if let expectedID { object["expectedGoalID"] = expectedID }
                if let expectedRevision { object["expectedGoalRevision"] = expectedRevision }
                if let expectedState { object["expectedGoalState"] = expectedState.rawValue }
                if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                    command = "/shepherd-goal " + String(decoding: data, as: UTF8.self)
                }
            }
            guard goalCommand == nil else { completion(.failure(code: "busy", message: "Another goal command is pending.")); return }
            if action == .pause { refusedResume = nil }
            goalCommand = operationID
            goalCommandFailure = nil
            let generation = generation
            let endStop: () -> Void = switch action {
            case .resume, .set: stopEnder()
            default: {}
            }
            session.request(.prompt(message: command, streamingBehavior: .steer), timeout: Self.promptTimeout) { [weak self] result in
                guard let self, self.generation == generation else {
                    completion(.failure(code: "stale_session", message: "The session changed while the goal command was pending.")); return
                }
                let error = self.goalCommandFailure
                self.goalCommand = nil
                self.goalCommandFailure = nil
                if let error { completion(.failure(code: "goal_rejected", message: error)) }
                else {
                    if Self.dispatchFailure(result) == nil { endStop() }
                    settle(result)
                }
            }
        case .setServiceTier(_, _, _, let raw):
            guard let tier = ServiceTier(rawValue: raw) else {
                completion(.failure(code: "invalid", message: "Speed must be one of "
                    + ServiceTier.allCases.map(\.rawValue).joined(separator: ", ") + "."))
                return
            }
            // The model decides what is offered: a tier it lacks would change nothing, and saying so
            // beats a Speed control that lies.
            guard serviceTiers.contains(tier) else {
                completion(.failure(code: "unsupported", message: "This model has no \(tier.title) speed."))
                return
            }
            guard let applyServiceTier else {
                completion(.failure(code: "dispatch_failed", message: "The host can't change this agent's speed."))
                return
            }
            guard enginesKeepServiceTier else {
                applyServiceTier(tier) { error in
                    completion(error.map { .failure(code: "dispatch_failed", message: $0) } ?? accepted)
                }
                return
            }
            let previous = serviceTier
            session.request(.setServiceTier(tier: tier.rawValue)) { [weak self] result in
                if let failure = Self.dispatchFailure(result) { completion(failure); return }
                applyServiceTier(tier) { error in
                    guard let error else { completion(accepted); return }
                    // The record kept the old speed: so does the engine.
                    self?.session.request(.setServiceTier(tier: previous.rawValue)) { _ in }
                    completion(.failure(code: "dispatch_failed", message: error))
                }
            }
        case .answer(_, _, _, let dialogID, let answer):
            guard let index = dialogs.firstIndex(where: { $0.id == dialogID }), dialogs[index].unavailable == nil else {
                completion(.failure(code: "dialog_unavailable", message: "Dialog answer not accepted. Refresh the thread."))
                return
            }
            if let receive = consultationAnswers[dialogID] {
                let hidden = dialogs[index].consultation?.surface == .leadDecision && index != 0
                switch hidden ? .unavailable : receive(answer) {
                case .accepted: completion(accepted)
                case .invalid:
                    completion(.failure(code: "invalid_answer", message: "Check the answer format and omit sensitive data. The question is still open."))
                case .unavailable:
                    completion(.failure(code: "dialog_unavailable", message: "This consultation is no longer available."))
                }
                return
            }
            if case .choices(let values, let text) = answer {
                let dialog = dialogs[index]
                guard let multiple = dialog.multiple, multiple.takes(values.count), Set(values).count == values.count,
                      values.allSatisfy({ dialog.options?.contains($0) == true }),
                      text == nil || multiple.allowsText == true else {
                    completion(.failure(code: "dialog_unavailable", message: "Dialog answer not accepted. Refresh the thread."))
                    return
                }
            }
            let command: RPCCommand
            switch answer {
            case .choices(let values, let text):
                command = .extensionUIResponse(id: dialogID, value: text, values: values)
            case .select(let value), .input(let value), .editor(let value):
                command = .extensionUIResponse(id: dialogID, value: value)
            case .confirm(let value):
                command = .extensionUIResponse(id: dialogID, confirmed: value)
            case .cancel:
                command = .extensionUIResponse(id: dialogID, cancelled: true)
            }
            // pi never answers extension_ui_response; the write is the dispatch.
            guard session.send(command) else {
                completion(.failure(code: "dispatch_failed", message: "The agent's input is closed or full. Try again."))
                return
            }
            let dialog = dialogs.remove(at: index)
            recordQuestion(dialog, answer: answer)
            completion(accepted)
        case .subagentCommand(_, _, _, let runID, let action, let text, let mode):
            // Unknown runs and empty replies never reach the socket; the dispatch itself is the
            // server's (it owns the children extension's connection).
            guard subagents.contains(where: { $0.runID == runID }) else {
                completion(.failure(code: "unknown_run", message: "That subagent is no longer listed."))
                return
            }
            if action == .message, (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                completion(.failure(code: "invalid", message: "A subagent message needs text."))
                return
            }
            guard let dispatchSubagentCommand else {
                completion(.failure(code: "dispatch_failed", message: "The subagent runtime is not connected."))
                return
            }
            dispatchSubagentCommand(runID, action, text, mode) { error in
                completion(error.map { .failure(code: "child_command_failed", message: $0) } ?? accepted)
            }
        case .stopBackgroundTask(_, _, _, let taskID):
            guard backgroundTasks.contains(where: { $0.task.id == taskID && $0.task.state == .running }) else {
                completion(.failure(code: "unknown_task", message: "That task has already ended."))
                return
            }
            session.request(.harness(type: "stop_background_task", fields: ["taskID": .string(taskID)])) { result in
                completion(Self.dispatchFailure(result) ?? accepted)
            }
        case .compact(_, _, _, let instructions):
            compact(instructions: instructions, operationID: operationID, completion: completion)
        case .retry(_, _, _, let entryID, let checkpoint):
            retryTurn(entryID: entryID, checkpoint: checkpoint, operationID: operationID, binding: recoveryBinding,
                      authorized: recoveryAuthorization, completion: completion)
        case .snapshot, .transcriptSnapshot, .subagentTranscript, .image, .questionPreview, .backgroundOutput:
            completion(.failure(code: "invalid", message: "Not an action."))
        }
    }

    // MARK: - Images

    private func serveQuestionPreview(_ request: NativeQuestionPreview, authorized: @escaping () -> Bool,
                                      completion: @escaping (NativeThreadResult) -> Void) {
        let unavailable = NativeThreadResult.failure(code: NativeImageCode.unknown, message: "Question preview unavailable.")
        let token = request.token
        func current() -> NativeQuestionPicture? {
            guard authorized(), request.sessionID == piSessionID, request.generation == generation,
                  let dialog = dialogs.first, dialog.id == request.dialogID, dialog.unavailable == nil,
                  request.option > 0, request.option <= (dialog.options?.count ?? 0) else { return nil }
            return dialog.pictures?.first { $0.option == request.option && $0.previewToken == token }
        }
        func reply(_ data: Data) {
            let chunk = ThreadImages.chunk(token.uuidString, mimeType: "image/png", data: data, offset: request.offset)
            completion(chunk.map { .imageChunk(value: $0) } ?? unavailable)
        }
        guard let picture = current(), let preview = previewSources[token],
              (0..<NativeQuestionPreview.maxBytes).contains(request.offset),
              request.offset.isMultiple(of: NativeImage.chunkBytes) else { return completion(unavailable) }
        if request.offset != 0 {
            guard case .image(let held) = Self.previewCache.value(owner: readCacheOwner, name: token.uuidString) else {
                return completion(unavailable)
            }
            return reply(held.data)
        }
        guard let reservation = Self.previewCache.reserve(bytes: 1) else { return completion(unavailable) }
        preview.render(preview.source) { [self, reservation] drawn in
            queue.async { [self, reservation] in
                defer { withExtendedLifetime(reservation) {} }
                guard current() == picture, previewSources[token] != nil, let drawn,
                      drawn.png.count <= NativeQuestionPreview.maxBytes,
                      max(drawn.width, drawn.height) > max(picture.width ?? 0, picture.height ?? 0) else {
                    return completion(unavailable)
                }
                if drawn.png.count > NativeImage.chunkBytes {
                    Self.previewCache.insert(.image(("image/png", drawn.png)), bytes: drawn.png.count,
                                             owner: readCacheOwner, name: token.uuidString)
                }
                reply(drawn.png)
            }
        }
    }

    /// Whether the thread's history names `imageID`: an image pi saved, or a file one of its replies shows.
    private func names(_ imageID: String) -> Bool {
        history.contains { $0.blocks.contains { $0.imageID == imageID || $0.replyImages?.contains { $0.imageID == imageID } == true } }
    }

    /// One piece of an image of this thread. Nothing a client sends names a file: the id must be one the thread's
    /// history named, and pi returns the bytes for its hash from its own saved history (`get_image`), or the host reads the
    /// file its own copy of the reply names (`ReplyImages`). Server queue in, server
    /// queue out: the decode, the hash and the header read run on a utility queue, and the answer is given only if the session
    /// is still the one asked about.
    private func serveImage(_ imageID: String, offset: Int, localReviewRetry: Bool,
                            completion: @escaping (NativeThreadResult) -> Void) {
        let notHere = NativeThreadResult.failure(code: NativeImageCode.unknown, message: "That image is not in this thread.")
        if imageID.hasPrefix("queue-review|") {
            guard localReviewRetry, offset >= 0 else { completion(notHere); return }
            let parts = imageID.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4, let operationID = UUID(uuidString: String(parts[1])),
                  parts[2].count == 64, parts[2].allSatisfy(\.isHexDigit),
                  let index = Int(parts[3]), index >= 0,
                  let item = items.first(where: { $0.entry.id == operationID && $0.reviewFingerprint != nil }),
                  String(parts[2]) == localReviewImageToken(for: item), item.images.indices.contains(index) else {
                completion(notHere)
                return
            }
            let image = item.images[index]
            guard let chunk = ThreadImages.chunk(imageID, mimeType: image.mimeType, data: image.data, offset: offset) else {
                completion(notHere)
                return
            }
            let token = String(parts[2])
            var coverage = inspectedLocalReviewAttachments[token]?[index]
                ?? LocalReviewImageCoverage(totalBytes: chunk.totalBytes)
            coverage.record(offset: chunk.offset, count: chunk.data.count, totalBytes: chunk.totalBytes)
            inspectedLocalReviewAttachments[token, default: [:]][index] = coverage
            completion(.imageChunk(value: chunk))
            return
        }
        // An open question's picture, held here rather than in pi's history.
        if let data = questionPictureData.values.lazy.compactMap({ $0[imageID] }).first {
            completion(ThreadImages.chunk(imageID, mimeType: "image/png", data: data, offset: offset).map { .imageChunk(value: $0) }
                       ?? .failure(code: NativeImageCode.unknown, message: "That part of the image is past its end."))
            return
        }
        guard let want = ThreadImages.parse(imageID), offset >= 0, names(imageID) else {
            completion(notHere)
            return
        }
        let generation = generation
        let sessionID = piSessionID
        let stale = NativeThreadResult.failure(code: "stale_session", message: "Refresh the thread before acting.")
        let answer: (VerifiedImage?) -> Void = { [weak self] found in
            guard let self, generation == self.generation, sessionID == self.piSessionID else { completion(stale); return }
            guard self.names(imageID), let found else {
                completion(notHere); return
            }
            if let chunk = ThreadImages.chunk(imageID, mimeType: found.mimeType, data: found.data, offset: offset) {
                completion(.imageChunk(value: chunk))
            } else {
                completion(.failure(code: NativeImageCode.unknown, message: "That part of the image is past its end."))
            }
        }
        if case .image(let found) = readCache.value(owner: readCacheOwner, name: imageID) {
            verifiedImageOrder.removeAll { $0 == imageID }
            verifiedImageOrder.append(imageID)
            answer(found)
            return
        }
        if let waiting = imageReads[imageID] {
            guard waiting.count < 64 else { completion(notHere); return }
            imageReads[imageID]?.append(answer)
            return
        }
        guard imageReads.count < 4, let reservation = readCache.reserve(bytes: ThreadReadCache.imageWorkBytes) else {
            completion(notHere); return
        }
        imageReads[imageID] = [answer]
        if let shown = history.lazy.flatMap(\.blocks).compactMap(\.replyImages).joined().first(where: { $0.imageID == imageID }) {
            let directory = session.cwd, hook = beforeImageVerification
            DispatchQueue.global(qos: .utility).async { [self, reservation] in
                hook?()
                let read = ReplyImages.load(shown.source, directory: directory)
                queue.async { [self, reservation] in
                    defer { withExtendedLifetime(reservation) {} }
                    guard generation == self.generation else { return }
                    if let read, read.meta.hash == want.hash {
                        finishImageRead(imageID, found: (read.meta.mimeType, read.data))
                    } else {
                        // The file is not what the snapshot described: the thread names what is there now, or nothing.
                        renameReplyImage(imageID, as: ReplyImages.renamed(shown, meta: read?.meta))
                        finishImageRead(imageID, found: nil)
                    }
                }
            }
            return
        }
        // Retain the owner through this bounded request so deletion still answers every waiter.
        session.request(.getImage(sha256: want.hash), timeout: 30) { [self, reservation] result in
            defer { withExtendedLifetime(reservation) {} }
            guard generation == self.generation else { return }
            guard case .success(let response) = result, response.success,
                  let mime = response.data?["mimeType"]?.stringValue, let base64 = response.data?["data"]?.stringValue else {
                self.finishImageRead(imageID, found: nil)
                return
            }
            let hook = self.beforeImageVerification
            self.imageVerificationCount += 1
            DispatchQueue.global(qos: .utility).async { [self] in
                hook?()
                let found = ThreadImages.verified(imageID, mimeType: mime, base64: base64)
                self.queue.async { [self, reservation] in
                    defer { withExtendedLifetime(reservation) {} }
                    guard generation == self.generation else { return }
                    self.finishImageRead(imageID, found: found)
                }
            }
        }
    }

    private func renameReplyImage(_ imageID: String, as image: NativeReplyImage?) {
        guard let row = history.firstIndex(where: { $0.blocks.contains { $0.replyImages?.contains { $0.imageID == imageID } == true } }),
              let block = history[row].blocks.firstIndex(where: { $0.replyImages?.contains { $0.imageID == imageID } == true }) else { return }
        let images = history[row].blocks[block].replyImages?.compactMap { $0.imageID == imageID ? image : $0 } ?? []
        history[row].blocks[block].replyImages = images.isEmpty ? nil : images
        historyBytes[row] = -1
        historyVersion += 1
        commit()
    }

    private func finishImageRead(_ imageID: String, found: VerifiedImage?) {
        if let found {
            while verifiedImageBytes + found.data.count > Self.verifiedImageCacheBytes || verifiedImageOrder.count >= 4 {
                guard let first = verifiedImageOrder.first else { break }
                verifiedImageOrder.removeFirst()
                readCache.remove(owner: readCacheOwner, name: first)
            }
            readCache.insert(.image(found), bytes: found.data.count, owner: readCacheOwner, name: imageID)
            verifiedImageOrder.append(imageID)
        }
        let waiting = imageReads.removeValue(forKey: imageID) ?? []
        waiting.forEach { $0(found) }
    }

    /// Forgets the image bytes held, as the shared budget does under pressure (tests).
    func dropVerifiedImages() { resetVerifiedImages() }

    private func resetVerifiedImages() {
        readCache.remove(owner: readCacheOwner)
        verifiedImageOrder.removeAll()
        let waiting = imageReads.values.flatMap { $0 }
        imageReads.removeAll()
        waiting.forEach { $0(nil) }
    }

    // MARK: - Subagent transcript

    /// What a listed task printed. The file is the one its harness named for it, read off this queue.
    private func serveBackgroundOutput(taskID: String, completion: @escaping (NativeThreadResult) -> Void) {
        let unread = NativeThreadResult.failure(code: "output_unavailable", message: "This task's output can't be read.")
        guard let file = backgroundTasks.first(where: { $0.task.id == taskID })?.outputFile, transcriptRequests < 32 else {
            completion(unread)
            return
        }
        transcriptRequests += 1
        let ownerQueue = queue
        transcriptReader.queue.async { [weak self] in
            let output = BackgroundOutputFile.tail(file, taskID: taskID)
            ownerQueue.async {
                self?.transcriptRequests -= 1
                completion(output.map { .backgroundOutput(value: $0) } ?? unread)
            }
        }
    }

    private func serveTranscript(runID: String, file: String, beforeEntryID: String?, completion: @escaping (NativeThreadResult) -> Void) {
        guard transcriptRequests < 32 else {
            completion(.failure(code: "transcript_unavailable", message: "Too many transcript reads. Try again."))
            return
        }
        transcriptRequests += 1
        let generation = generation, hook = beforeTranscriptRead, reader = transcriptReader, ownerQueue = queue
        reader.queue.async { [weak self] in
            hook?()
            let (result, built) = reader.read(runID: runID, file: file, generation: generation, before: beforeEntryID)
            ownerQueue.async { [weak self] in
                guard let self else {
                    completion(.failure(code: "stale_session", message: "Refresh the thread before acting.")); return
                }
                self.transcriptRequests -= 1
                if built { self.transcriptBuildCount += 1 }
                guard self.generation == generation else {
                    completion(.failure(code: "stale_session", message: "Refresh the thread before acting.")); return
                }
                guard self.subagents.contains(where: { $0.runID == runID && $0.sessionFile == file }) else {
                    completion(.failure(code: "unknown_run", message: "That subagent is no longer listed.")); return
                }
                completion(result)
            }
        }
    }

    /// One page of a child's pi session JSONL, projected with the same rules as history.
    /// Entry ids are the session entry ids ("c:<id>"); a stale cursor fails like history paging.
    static func transcript(runID: String, file: String, beforeEntryID: String?) -> NativeThreadResult {
        guard let projected = transcriptMessages(file: file) else {
            return .failure(code: "transcript_unavailable", message: "The subagent's session file is not readable.")
        }
        return transcriptPage(runID: runID, projected: projected, beforeEntryID: beforeEntryID)
    }

    static func transcriptMessages(file: String) -> [NativeThreadMessage]? {
        guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map(Int.init) ?? 0
        let start = max(0, size - transcriptReadLimit)
        try? handle.seek(toOffset: UInt64(start))
        var data = (try? handle.read(upToCount: size - start)) ?? Data()
        if start > 0, let newline = data.firstIndex(of: UInt8(ascii: "\n")) { data = data[data.index(after: newline)...] }
        struct Entry: Decodable { let type: String; let id: String?; let message: RPCMessage? }
        let decoder = JSONDecoder()
        var entries: [(id: String, message: RPCMessage)] = []
        // Non-Pi helpers store bare messages, one a line, each named by its time.
        let bare = file.hasSuffix(".harness-transcript") || file.hasSuffix("/messages.jsonl")
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if bare {
                guard let message = try? decoder.decode(RPCMessage.self, from: line), !message.role.isEmpty, message.role != "compactionSummary" else { continue }
                if message.role == "custom" && message.display != true { continue }
                entries.append(("k\(Int(message.timestamp ?? Double(entries.count)))", message))
                continue
            }
            guard let entry = try? decoder.decode(Entry.self, from: line), entry.type == "message", let id = entry.id, let message = entry.message else { continue }
            if message.role == "custom" && message.display != true { continue }
            entries.append((id, message))
        }
        let fromUser = userMessageIDs(entries, sent: userMessages(beside: file))
        var arguments: [String: JSONValue] = [:]
        var callTimes: [String: Double] = [:]
        for entry in entries where entry.message.role == "assistant" {
            for case .toolCall(let id, _, let args) in entry.message.content {
                if let args { arguments[id] = args }
                if let time = entry.message.timestamp { callTimes[id] = time }
            }
        }
        let projected = entries.flatMap { entry -> [NativeThreadMessage] in
            let args = entry.message.role == "toolResult" ? entry.message.toolCallId.flatMap { arguments[$0] } : nil
            var value = project(entryID: "c:\(entry.id)", message: entry.message, args: args)
            if entry.message.role == "toolResult" { value.startedAt = entry.message.toolCallId.flatMap { callTimes[$0] } }
            if fromUser.contains(entry.id) { value.origin = .user }
            return [value] + nestedRows(entry.message, parentEntryID: value.entryID)
        }
        return projected
    }

    static func transcriptPage(runID: String, projected: [NativeThreadMessage], beforeEntryID: String?) -> NativeThreadResult {
        var end = projected.count
        if let beforeEntryID {
            guard let index = projected.firstIndex(where: { $0.entryID == beforeEntryID }) else {
                return .failure(code: "stale_cursor", message: "History changed. Refresh the recent page.")
            }
            end = index
        }
        var pageStart = end
        var page: [NativeThreadMessage] = []
        // Reserve the envelope and cursor before admitting rows, like the parent history page.
        var pageBytes = bytes(NativeSubagentTranscript(runID: runID, messages: [], olderCursor: nil, earlierCount: end)) + 1024
        while pageStart > 0, page.count < pageSize {
            let value = projected[pageStart - 1]
            let nextBytes = bytes(value) + 1 + jsonStringBytes(value.entryID)
            guard pageBytes + nextBytes <= snapshotLimit else {
                if page.isEmpty {
                    return .failure(code: "transcript_unavailable", message: "A transcript entry exceeds the page limit.")
                }
                break
            }
            pageBytes += nextBytes
            page.insert(value, at: 0)
            pageStart -= 1
        }
        return .transcript(value: NativeSubagentTranscript(
            runID: runID, messages: page, olderCursor: pageStart > 0 ? page.first?.entryID : nil, earlierCount: pageStart))
    }

    /// What the user sent the child whose session is `file`, oldest first; none for a run
    /// without the file, such as a run from an older extension.
    static func userMessages(beside file: String) -> [(text: String, at: Double)] {
        let path = URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent(userMessagesFile).path
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map(Int.init) ?? 0
        let start = max(0, size - userMessagesReadLimit)
        try? handle.seek(toOffset: UInt64(start))
        var data = (try? handle.read(upToCount: size - start)) ?? Data()
        if start > 0, let newline = data.firstIndex(of: UInt8(ascii: "\n")) { data = data[data.index(after: newline)...] }
        struct Line: Decodable { let text: String; let at: Double }
        let decoder = JSONDecoder()
        return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            (try? decoder.decode(Line.self, from: line)).map { ($0.text, $0.at) }
        }
    }

    /// The user messages among `entries` that the user sent: each record claims the first
    /// message with its text written no earlier than it was sent.
    static func userMessageIDs(_ entries: [(id: String, message: RPCMessage)], sent: [(text: String, at: Double)]) -> Set<String> {
        guard !sent.isEmpty else { return [] }
        var unclaimed = sent
        var ids: Set<String> = []
        for entry in entries where entry.message.role == "user" {
            let text = entry.message.texts.joined()
            // pi stamps the message after the extension records it; a second of slack covers rounding.
            let written = entry.message.timestamp ?? .infinity
            guard let index = unclaimed.firstIndex(where: { $0.text == text && written >= $0.at - 1000 }) else { continue }
            unclaimed.remove(at: index)
            ids.insert(entry.id)
            if unclaimed.isEmpty { break }
        }
        return ids
    }

    // MARK: - Refresh

    private var stateRefreshSequence: UInt64 = 0

    static func thinkingLevelsForActiveModel(_ levels: [String], reportedFor model: String,
                                             activeModel: String?) -> [String]? {
        guard activeModel == model else { return nil }
        return levels
    }

    func refreshState(timeout: TimeInterval = 10, acceptLateResponse: Bool = false,
                      done: ((Result<RPCResponse, RPCError>) -> Void)? = nil) {
        // Pi answers requests in order, so its levels arrive just before state. Adapters may
        // answer after state; in either case, bind the result to this refresh's active model.
        stateRefreshSequence &+= 1
        let refreshSequence = stateRefreshSequence
        let generation = generation
        var stateArrived = false
        var stateModel: String?
        var stateReportedLevels = false
        var earlyLevels: [String]?
        let receiveLevels: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            guard let self, self.generation == generation, self.stateRefreshSequence == refreshSequence,
                  case .success(let response) = result, let levels = response.thinkingLevels else { return }
            guard stateArrived else {
                earlyLevels = levels
                return
            }
            guard !stateReportedLevels, let model = stateModel,
                  let current = Self.thinkingLevelsForActiveModel(levels, reportedFor: model, activeModel: self.model) else { return }
            // Even an unchanged empty list can be the final answer after a pending placeholder.
            self.thinkingLevelsPending = false
            self.onLevelsChanged?(model, current)
            guard current != self.thinkingLevels || self.thinking.map({ !current.contains($0) }) == true else { return }
            self.thinkingLevels = current
            if let thinking = self.thinking, !current.contains(thinking) {
                self.thinking = nil
            }
            self.commit()
        }
        session.request(.getAvailableThinkingLevels, timeout: timeout,
                        onLateResponse: acceptLateResponse ? { receiveLevels(.success($0)) } : nil,
                        completion: receiveLevels)
        let receive: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            var waitsForOrigins = false
            defer {
                if !waitsForOrigins { done?(result); self?.refreshSkillsIfIdle() }
            }
            guard let self, self.generation == generation, self.stateRefreshSequence == refreshSequence,
                  case .success(let response) = result, response.success, let data = response.data else { return }
            if let id = data["sessionId"]?.stringValue, id != self.piSessionID {
                let switched = self.piSessionID != nil
                let goalController = self.goalsAvailable
                if switched { self.resetForNewSession() }
                self.piSessionID = id
                if let store = self.originStore {
                    waitsForOrigins = true
                    self.originsPending = true
                    let requestedIn = self.generation, queue = self.queue
                    store.loadSession(sessionID: id) { [weak self] loaded in
                        queue.async { [weak self] in
                            defer { done?(result) }
                            guard let self, self.generation == requestedIn else { return }
                            self.applyOrigins(loaded, initial: true)
                            self.originsPending = false
                            let waiting = self.afterOpeningOriginReads
                            self.afterOpeningOriginReads.removeAll()
                            waiting.forEach { $0() }
                            self.commit()
                            self.announceIfServable()
                            self.refreshSkillsIfIdle()
                        }
                    }
                }
                if switched {
                    self.refreshMessages(timeout: timeout)
                    self.refreshStats(timeout: timeout, verifiesHistory: true)
                    // session_start's restored widget can precede this get_state response.
                    if goalController {
                        self.session.request(.prompt(message: "/shepherd-goal {\"action\":\"status\"}", streamingBehavior: .steer)) { _ in }
                    }
                }
            }
            // Retry needs both fields even when the transcript names no model.
            // Check before joining them because the model ID itself can contain slashes.
            if let m = data["model"], let provider = m["provider"]?.stringValue, let id = m["id"]?.stringValue,
               self.startup?.retry == nil || (!provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                                              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                self.model = "\(provider)/\(id)"
                // A harness that says what its model takes is believed; pi's are read from the shared table.
                if case .array(let offered)? = m["serviceTiers"] {
                    let tiers = offered.compactMap { $0.stringValue.flatMap(ServiceTier.init(rawValue:)) }
                    self.serviceTiers = tiers.count > 1 ? tiers : []
                } else {
                    self.serviceTiers = ServiceTierSupport.tiers(for: ServiceTierModel(provider: provider, id: id, api: m["api"]?.stringValue))
                }
            } else {
                self.model = nil
                self.serviceTiers = []
            }
            let activeModel = self.model
            stateArrived = true
            stateModel = activeModel
            let reported = data["thinkingLevels"]?.arrayValue
            let pending = reported?.isEmpty == true && data["thinkingLevelsPending"]?.boolValue == true
            stateReportedLevels = reported != nil && !pending
            self.thinkingLevelsPending = pending && earlyLevels == nil
            if activeModel != nil, let reported {
                self.thinkingLevels = stateReportedLevels ? reported.compactMap(\.stringValue) : earlyLevels ?? []
            } else if activeModel == nil {
                self.thinkingLevels = nil
            } else if let activeModel, let levels = earlyLevels,
                      let current = Self.thinkingLevelsForActiveModel(levels, reportedFor: activeModel,
                                                                      activeModel: self.model) {
                self.thinkingLevels = current
            }
            self.checkpointRecovery = data["checkpointRecovery"].flatMap { value in
                (try? JSONEncoder().encode(value)).flatMap { try? JSONDecoder().decode(NativeCheckpointRecovery.self, from: $0) }
            }
            self.thinking = data["thinkingLevel"]?.stringValue
            // A resumed Muse session can resolve discovery before state, or
            // include its cached list directly. Apply the same check as a late reply.
            if let activeModel, let levels = self.thinkingLevels, reported != nil, !self.thinkingLevelsPending {
                if let level = self.thinking, !levels.contains(level) { self.thinking = nil }
                self.onLevelsChanged?(activeModel, levels)
            }
            self.autoCompaction = data["autoCompactionEnabled"]?.boolValue
            self.updateContext()
            if let streaming = data["isStreaming"]?.boolValue, streaming != self.running {
                self.running = streaming
                // A settle this thread did not see (it came before the bootstrap) still lets the
                // queue go.
                if !streaming {
                    self.drainIfReady()
                    self.idleAfterQueue()
                }
            }
            self.commit()
            self.announceIfServable()
        }
        session.request(.getState, timeout: timeout,
                        onLateResponse: acceptLateResponse ? { receive(.success($0)) } : nil, completion: receive)
    }

    /// A late bootstrap reply must not flush unread prompts while the timed-out
    /// process is being reaped. Retry takes them only after the process exits.
    func expireStartup() {
        startupTerminated = true
        session.kill()
    }

    private func announceIfServable() {
        guard bootComplete, !announcedServable else { return }
        func refuse(_ stop: PiStartRecord.Stop, _ reason: String) {
            startupTerminated = true
            onStartupMismatch?(stop)
            startup?.finish(.failed(reason))
            session.kill()
        }
        // A successful inventory probe cannot attest to the route the child actually opened.
        guard isServable else { return refuse(.routeMismatch, AgentStartup.routeMismatch) }
        // Validate the whole review before moving even its first row to staging.
        // Exiting here keeps the unread input and its grant checks on the next card.
        if let reviewed = startup?.retry?.held.operations {
            let operations = Set(reviewed)
            for item in openingPrompts where operations.contains(item.entry.id) && item.reviewFingerprint == nil {
                if heldTransportAuthorizations[item.entry.id]?.check() == false {
                    let reason = "A sender no longer has access. Refresh the thread and review the messages before Retry."
                    return refuse(.reviewFailed(reason), reason)
                }
                if !NativeImage.fitOneSend(item.images) || !item.images.allSatisfy(ThreadImages.reviewable) {
                    return refuse(.reviewFailed(ThreadImages.unreadableNotice), ThreadImages.unreadableNotice)
                }
            }
        }
        announcedServable = true
        if let startup {
            if stopRequested {
                startup.finish(.cancelled)
            } else {
                guard session.isAlive, piSessionID?.isEmpty == false, !historyUnread else {
                    startup.finish(.failed("Could not verify the harness session and history."))
                    session.kill()
                    return
                }
                startup.ready()
            }
        }
        bootstrapFailure = nil
        bootstrapTimeout = nil
        let held = openingPrompts
        openingPrompts = []
        if stopRequested {
            // Stop arrived before bootstrap finished: never dispatch or unpause held prompts.
            // Unattended openings were already withdrawn; keep any human prompts paused.
            let remaining = held.filter { !isAutomation($0) }
            if !remaining.isEmpty {
                NativeQueueRules.insert(remaining, atQueuedIndex: 0, into: &items)
                paused = true
                commit()
            }
            onServable?()
            return
        }
        stagingOpenings = held
        deliverOpeningPrompts(held[...])
        onServable?()
    }

    #if DEBUG
    func pauseServableForTest() {
        historyPending = true
        announcedServable = false
    }

    func resumeServableForTest() {
        historyPending = false
        announceIfServable()
    }
    #endif

    /// A new agent's opening prompt (`OpeningPrompt`), sent the moment the thread serves: in the
    /// same queue turn, before any request is answered, so the first snapshot a client gets shows
    /// it (pending until pi starts it) and none shows the thread without it.
    func sendOpeningPrompt(_ text: String, images: [NativeImage] = [], id: UUID, review: ReviewDispatch? = nil) {
        // Fresh staged input owns `id` directly; drop its pre-launch crash copy so normal
        // startup does not feed it through both `restoreRecovery` and live submission.
        removeOpeningCrashCopy(id)
        hold(QueueItem(entry: NativeQueuedMessage(id: id, text: text, images: images.map { NativeQueuedImage(mimeType: $0.mimeType, name: $0.name) },
                                                  sentAt: Date().timeIntervalSince1970 * 1000), images: images, goesAlone: review != nil, review: review))
    }

    /// A Goal loop's step stopped before its thread serves: there is no turn to abort, and its opening prompt (`id`) must
    /// not go. What a person sent meanwhile stays.
    func withdrawOpeningPrompt(id: UUID) {
        if startup?.openingID == id { startup?.finish(.cancelled) }
        sendingOpenings.remove(id)
        for item in openingPrompts + stagingOpenings where item.entry.id == id {
            if let review = item.review { onReviewWithdrawn?(review) }
        }
        openingPrompts.removeAll { $0.entry.id == id }
        if stagingOpenings.contains(where: { $0.entry.id == id }) {
            stagingOpenings.removeAll { $0.entry.id == id }
            // The retry callback for the removed opening will no longer drive
            // the remaining, human-authored messages.
            if awaitingSaveRetry { queueStagedOpenings(notice: nil) }
        }
        if recoveryPreparations.values.contains(where: { $0.operation == id })
            || preparingPrompts[id] != nil
            || dispatches.contains(where: { $0.id == id || $0.items.contains { $0.entry.id == id } }) {
            _ = cancelExecutionPrompt(id)
        }
        items.removeAll { $0.entry.id == id && $0.entry.state == .queued }
        commit()
    }

    /// Takes over a message the thread's stopped harness never read. Its crash copy, saved while that one started, is the
    /// same message: left there, it would keep this one from going until it was restored, and be restored beside it.
    func takeOver(_ item: QueueItem) {
        removeOpeningCrashCopy(item)
        hold(item)
    }

    /// Takes over messages the thread's stopped harness never read, keeping them ahead of anything
    /// collected since the replacement spawned.
    func takeOver(_ incoming: [QueueItem]) {
        guard !incoming.isEmpty else { return }
        for item in incoming { removeOpeningCrashCopy(item) }
        if isServable {
            for item in incoming { hold(item) }
        } else {
            for (offset, item) in incoming.enumerated() {
                hold(item, at: offset)
            }
        }
    }

    func removeOpeningCrashCopy(_ item: QueueItem) {
        removeOpeningCrashCopy(item.entry.id)
    }

    func removeOpeningCrashCopy(_ id: UUID) {
        if var saved = recoveryAtLaunch {
            saved.pending.removeAll { $0.entry.id == id }
            saved.items.removeAll { $0.entry.id == id }
            saved.unreadOpenings?.removeAll { $0 == id }
            if saved.unreadOpenings?.isEmpty == true { saved.unreadOpenings = nil }
            let holdsWork = saved.active || !saved.pending.isEmpty || !saved.items.isEmpty || saved.operationID != nil || saved.question != nil
            recoveryAtLaunch = holdsWork ? saved : nil
        }
    }

    /// Drops every delivery capability for an item moved into local review.
    func revokeHeldSendAuthorization(_ id: UUID) {
        heldAuthorizations[id] = nil
        heldTransportAuthorizations[id] = nil
        stagingOpenings.removeAll { $0.entry.id == id }
    }

    /// Holds `item` until the thread serves (once per id), or sends it now when it does.
    /// A transferred check is grant-level (it survived a restart already): keep it for the next one too.
    func hold(_ original: QueueItem, authorization: (() -> Bool)? = nil, at index: Int? = nil) {
        var item = original
        let fingerprint = Self.heldSendFingerprint(item)
        if let cached = item.operationFingerprint, cached != fingerprint {
            item.reviewFingerprint = item.reviewFingerprint ?? fingerprint
        }
        item.operationFingerprint = fingerprint
        registerHeldOperation(item.entry.id, fingerprint: item.operationFingerprint)
        if item.reviewFingerprint != nil {
            revokeHeldSendAuthorization(item.entry.id)
        } else if let authorization {
            heldAuthorizations[item.entry.id] = authorization
            heldTransportAuthorizations[item.entry.id] = HeldTransportAuthorization(
                fingerprint: item.operationFingerprint ?? Self.heldSendFingerprint(item), check: authorization)
        } else if item.remoteHeld == true, heldTransportAuthorizations[item.entry.id] == nil {
            // Fail closed: a remote-held send without live transport authority requires local review.
            holdForLocalReview(item)
            return
        }
        guard isServable else {
            if !openingPrompts.contains(where: { $0.entry.id == item.entry.id }) {
                if let index {
                    openingPrompts.insert(item, at: min(index, openingPrompts.count))
                } else {
                    openingPrompts.append(item)
                }
            }
            commit()
            return
        }
        deliverOpeningPrompt(item)
    }

    /// What a client's send becomes while it waits for pi: the item the queue would keep for it, with the fence pi reads ahead of
    /// its words (design references, a design view, page elements) and the design references' copies it carries. Nil for one
    /// with nothing to send, or images over the limits. `alone`: it goes to pi on its own, as `perform` sends it.
    static func heldItem(for request: NativeThreadRequest, alone: Bool) -> QueueItem? {
        guard case .send(_, _, let operationID, let text, let delivery, let sent, let designContext, let designReferences, let browserElements) = request else {
            return nil
        }
        let images = sent ?? []
        let elements = Array((browserElements ?? []).prefix(BrowserElement.maxPerMessage)).map(\.clamped)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty, NativeImage.fitOneSend(images) else { return nil }
        let references = designReferences ?? []
        return QueueItem(entry: NativeQueuedMessage(id: operationID, text: text, images: images.map { NativeQueuedImage(mimeType: $0.mimeType, name: $0.name) },
                                                    sentAt: Date().timeIntervalSince1970 * 1000, elements: elements.map(\.withoutHTML)),
                         images: images, goesAlone: alone || !references.isEmpty || !elements.isEmpty,
                         context: sendContext(designContext, references: designReferences, elements: elements),
                         designPayloads: references.compactMap(\.payloadID), sendDelivery: delivery,
                         sendImagesWereProvided: sent != nil)
    }

    /// A client's send while pi starts (`handle(holdsSendsWhileStarting:)`): held with the opening prompt and sent to pi after it,
    /// in order, the moment the thread serves, whatever it carries (`heldItem`). Answered at once, so the composer never waits
    /// for pi. The operation is recorded as accepted, so a client that asks again with the same operation gets the same answer
    /// and nothing goes twice.
    private func holdSend(_ request: NativeThreadRequest, alone: Bool, authorization: @escaping () -> Bool = { true },
                          transportAuthorization: @escaping () -> Bool = { true }, remoteHeld: Bool = false,
                          completion: @escaping (NativeThreadResult) -> Void) -> Bool {
        guard case .send(_, _, let operationID, _, _, _, _, _, _) = request, bootstrapFailure == nil, session.isAlive,
              var item = Self.heldItem(for: request, alone: alone),
              let fingerprint = try? Self.operationFingerprint(request, alone: alone) else { return false }
        item.operationFingerprint = fingerprint
        if remoteHeld { item.remoteHeld = true }
        let key = operationID.uuidString.uppercased()
        if let index = operations.firstIndex(where: { $0.id == key }) {
            guard operations[index].operation.fingerprint == fingerprint else {
                completion(.failure(code: "operation_conflict", message: "Operation ID was reused with a different payload."))
                return true
            }
            completion(operations[index].operation.result ?? .accepted(operationID: operationID))
            return true
        }
        guard workAdmission() else {
            completion(.failure(code: "host_updating", message: "Host update in progress."))
            return true
        }
        let accept: () -> Void = { [weak self] in
            guard let self else { return }
            if let index = self.operations.firstIndex(where: { $0.id == key }) {
                guard self.operations[index].operation.fingerprint == fingerprint else {
                    completion(.failure(code: "operation_conflict", message: "Operation ID was reused with a different payload."))
                    return
                }
                completion(self.operations[index].operation.result ?? .accepted(operationID: operationID))
                return
            }
            let accepted = NativeThreadResult.accepted(operationID: operationID)
            let operation = Operation(fingerprint: fingerprint)
            operation.result = accepted
            self.operations.append((key, operation))
            self.trimOperations(protecting: [key])
            self.lastInputFromPerson = true
            self.heldAuthorizations[operationID] = authorization
            if remoteHeld {
                self.heldTransportAuthorizations[operationID] = HeldTransportAuthorization(fingerprint: fingerprint,
                                                                                           check: transportAuthorization)
            }
            if self.isServable {
                // The thread served while the stage landed: deliver at once instead of
                // stranding the message in a list the serve already drained.
                self.hold(item)
            } else {
                self.openingPrompts.append(item)
            }
            self.commit()
            self.bumpRevision()
            completion(accepted)
        }
        guard let stage = onStageOpening else {
            accept()
            return true
        }
        stage(item) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .staged:
                accept()
            case .conflict:
                completion(.failure(code: "operation_conflict", message: "Operation ID was reused with a different payload."))
            case .failed:
                completion(.failure(code: "persist_failed", message: "The message could not be saved. Try again once the agent is running."))
            }
        }
        return true
    }

    /// The held messages, one after another in the order they were held: each is sent once the one before it was taken (the
    /// first goes to pi, the rest to the queue behind it), as a person's sends are.
    private func deliverOpeningPrompts(_ held: ArraySlice<QueueItem>) {
        guard let opening = held.first else { return }
        deliverOpeningPrompt(opening) { [weak self] in
            guard let self else { return }
            guard self.stopRequested, self.paused, !self.stagingOpenings.isEmpty else {
                self.deliverOpeningPrompts(held.dropFirst())
                return
            }
            // Stop came while this one was on its way: the rest wait in the paused queue, behind it if it went back there.
            let staged = self.takeAuthorizedStagedOpenings()
            if !staged.isEmpty {
                let own = self.items.filter { $0.entry.state == .queued }.firstIndex { $0.entry.id == opening.entry.id }
                NativeQueueRules.insert(staged, atQueuedIndex: own.map { $0 + 1 } ?? 0, into: &self.items)
            }
            self.commit()
        }
    }

    /// `attempt`: a held message the queue could not save, because every save slot was busy or the turn ahead of it changed
    /// meanwhile (`persist_failed`, which took nothing), is sent again after a while; then it waits in the paused queue.
    /// A held message that pi refused gives back the design references' copies it carried (`onDesignPayloadsWithdrawn`).
    /// Its sender was already told it was taken, so the thread says why it wasn't, with its words.
    private func deliverOpeningPrompt(_ item: QueueItem, attempt: Int = 0, then next: @escaping () -> Void = {}) {
        let id = item.entry.id
        if item.reviewFingerprint != nil {
            heldAuthorizations[id] = nil
            heldTransportAuthorizations[id] = nil
            stagingOpenings.removeAll { $0.entry.id == id }
            holdForLocalReview(item)
            next()
            return
        }
        let sessionID = session.id, generation = generation
        let currentFingerprint = Self.heldSendFingerprint(item)
        if item.operationFingerprint.map({ $0 != currentFingerprint }) == true
            || heldTransportAuthorizations[id].map({ $0.fingerprint != currentFingerprint }) == true {
            heldAuthorizations[id] = nil
            heldTransportAuthorizations[id] = nil
            var uncertain = item
            uncertain.operationFingerprint = currentFingerprint
            uncertain.reviewFingerprint = uncertain.reviewFingerprint ?? currentFingerprint
            stagingOpenings.removeAll { $0.entry.id == id }
            holdForLocalReview(uncertain)
            next()
            return
        }
        // Stop cancels pending automation starts and the opening it raced, but a person's later message still goes, as a fresh send does.
        guard !stopRequested || (startup?.openingID != id && !isAutomation(item)) else {
            stagingOpenings.removeAll { $0.entry.id == id }
            if startup?.openingID == id { startup?.finish(.cancelled) }
            else if !isAutomation(item) {
                NativeQueueRules.insert([item], atQueuedIndex: 0, into: &items)
                paused = true
            }
            queueStagedOpenings(notice: nil)
            commit()
            return
        }
        guard startup?.permits(id) != false else {
            stagingOpenings.removeAll { $0.entry.id == id }
            startup?.refused(id, reason: AutomationDeliveryReview.changed)
            if !item.designPayloads.isEmpty { onDesignPayloadsWithdrawn?(item.designPayloads) }
            commit()
            return
        }
        let input = heldAuthorizations[id]
        let transport = heldTransportAuthorizations[id]
        let authorization: @Sendable () -> Bool = { input?() != false && transport?.check() != false }
        guard authorization() else {
            heldAuthorizations[id] = nil
            heldTransportAuthorizations[id] = nil
            stagingOpenings.removeAll { $0.entry.id == id }
            ShepherdLog.warning("rpc session \(sessionID) dropped held send \(id): authorization revoked")
            if !item.designPayloads.isEmpty { onDesignPayloadsWithdrawn?(item.designPayloads) }
            next()
            return
        }
        guard NativeImage.fitOneSend(item.images) else {
            startup?.refused(id, reason: "Opening images exceed the size limit.")
            heldAuthorizations[id] = nil
            heldTransportAuthorizations[id] = nil
            ShepherdLog.warning("rpc session \(sessionID) refused its opening prompt: its images are over the limits")
            stagingOpenings.removeAll { $0.entry.id == id }
            if !item.designPayloads.isEmpty { onDesignPayloadsWithdrawn?(item.designPayloads) }
            next()
            return
        }
        pushRunArmed = true
        pushAwaitingStart = !running
        sendingOpenings.insert(id)
        send(id: id, text: item.entry.text, delivery: .followUp, images: item.images, alone: item.goesAlone, context: item.context,
             designPayloads: item.designPayloads, elements: item.entry.elements,
             authorizationID: transport == nil ? nil : UUID(), review: item.review,
             authorization: { [queueCheck = queueAuthorization([item])] in queueCheck() && authorization() }) { [weak self] result in
            // A withdrawn opening no longer owns a retry, even if cancellation
            // synchronously completes a pending checkpoint with false.
            guard self?.sendingOpenings.remove(id) != nil else {
                self?.queueStagedOpenings(notice: nil)
                self?.commit()
                return
            }
            if case .failure("persist_failed", _) = result, let self, self.generation == generation, self.session.isAlive {
                self.sendOpeningLater(item, attempt: attempt, then: next)
                return
            }
            self?.heldAuthorizations[id] = nil
            self?.heldTransportAuthorizations[id] = nil
            self?.stagingOpenings.removeAll { $0.entry.id == id }
            if case .failure(let code, let message) = result {
                if code != "outcome_unknown" {
                    self?.startup?.refused(id, reason: message.isEmpty ? code : message)
                    // An unknown outcome may still land (or transfer to a retry): keep its binding.
                    if let review = item.review { self?.onReviewWithdrawn?(review) }
                }
                ShepherdLog.warning("rpc session \(sessionID) refused its opening prompt: \(code) \(message)")
                let words = item.entry.text.isEmpty ? "" : "\n\nYour message: \(item.entry.text)"
                self?.recordHostNotice(message + words)
                if !item.designPayloads.isEmpty { self?.onDesignPayloadsWithdrawn?(item.designPayloads) }
            }
            // Also on a first try: one held behind a refused message is queued after what was sent during the wait.
            self?.moveAheadOfLaterSends(item)
            next()
        }
    }

    private func sendOpeningLater(_ item: QueueItem, attempt: Int, then next: @escaping () -> Void) {
        let id = item.entry.id
        if !stagingOpenings.contains(where: { $0.entry.id == id }) { stagingOpenings.append(item) }
        let retry: (RPCThreadState) -> Void = { thread in
            // Stop or withdrawal may have removed or queued it meanwhile.
            guard !thread.stopRequested, thread.stagingOpenings.contains(where: { $0.entry.id == id }) else { return }
            thread.deliverOpeningPrompt(item, attempt: attempt + 1, then: next)
        }
        if !stopRequested, retryAfterSaveRefusal(attempt: attempt, retry) {
            commit()
            return
        }
        startup?.refused(id, reason: "The opening message could not be saved.")
        queueStagedOpenings(notice: stopRequested ? nil : "A message could not be saved for recovery, so the queue is waiting. Resume the queue to send it.")
        commit()
        idleAfterQueue()
    }

    /// The held messages not yet handed to pi go to the head of the queue, in order, and the queue waits.
    func queueStagedOpenings(notice: String?) {
        awaitingSaveRetry = false
        guard !stagingOpenings.isEmpty else { return }
        let authorized = takeAuthorizedStagedOpenings()
        guard !authorized.isEmpty else { return }
        NativeQueueRules.insert(authorized, atQueuedIndex: 0, into: &items)
        paused = true
        queueNotice = notice
    }

    /// The staged held messages still authorized to go, in order, drained from staging. A
    /// revoked one is dropped (its sender was already told it was taken) and gives back the
    /// design references' copies it carried.
    private func takeAuthorizedStagedOpenings() -> [QueueItem] {
        var authorized: [QueueItem] = []
        for var item in stagingOpenings {
            let check = heldAuthorizations.removeValue(forKey: item.entry.id)
            let transport = heldTransportAuthorizations.removeValue(forKey: item.entry.id)
            if check?() == false || transport?.check() == false {
                if !item.designPayloads.isEmpty { onDesignPayloadsWithdrawn?(item.designPayloads) }
                continue
            }
            if let transport {
                // Stop can park this opening for an arbitrary time. Carry both live checks
                // to dispatch. Only the ID crosses a restart, so missing authority blocks delivery.
                let key = UUID()
                queuedAuthorizations[key] = { check?() != false && transport.check() }
                item.authorizationIDs = (item.authorizationIDs ?? []) + [key]
                item.operationFingerprint = transport.fingerprint
            }
            authorized.append(item)
        }
        stagingOpenings = []
        return authorized
    }

    /// A message held before others were sent goes to pi before them, though its save took longer.
    private func moveAheadOfLaterSends(_ item: QueueItem) {
        let queued = items.filter { $0.entry.state == .queued }
        guard let own = queued.firstIndex(where: { $0.entry.id == item.entry.id }),
              let later = queued.firstIndex(where: { $0.entry.id != item.entry.id && $0.entry.sentAt > item.entry.sentAt }),
              later < own else { return }
        NativeQueueRules.move(item.entry.id, toQueuedIndex: later, in: &items)
        commit()
    }

    /// Bootstrap keeps late history answers and never serves a timed-out fetch as empty history. Returns the request's sequence.
    @discardableResult
    func refreshMessages(timeout: TimeInterval = 10, bootstrap: Bool = false,
                         done: ((Result<RPCResponse, RPCError>) -> Void)? = nil) -> UInt64 {
        let generation = generation
        historyRequestSequence += 1
        let sequence = historyRequestSequence
        historyReadsPending.insert(sequence)
        // This read is the one the reason asked for.
        refetchReason = nil
        let started = ContinuousClock.now
        let measured: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            let elapsed = started.duration(to: .now).components
            self?.onDiagnosticDuration?("history.refresh", Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            if let self {
                self.historyReadsPending.remove(sequence)
                if self.supersedingRead == sequence { self.supersedingRead = nil }
                if self.foldAfterRead, !self.readCouldInstall {
                    self.foldAfterRead = false
                    self.requestFold()
                }
            }
            done?(result)
        }
        let receive: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            guard let self else { return }
            guard generation == self.generation, sequence > self.appliedHistorySequence else { measured(result); return }
            // The live rows that had ended when pi answered are the ones this history holds. One that ends while the images
            // below are read (the next message pi starts, a Steer now's above all) is not in it, and stays live.
            let persisted = Set(self.live.filter(Self.persisted).map(\.value.entryID))
            guard case .success(let response) = result, response.success, let messages = response.messages else {
                self.finishRefresh(result, generation: generation, sequence: sequence, bootstrap: bootstrap, projected: nil, persisted: persisted, done: measured)
                return
            }
            // What pi announced before it answered is in the answer, but for a message saved in the step that wrote the
            // answer (`unread`). The tail starts over: what comes after this answer folds once the read has installed.
            let pending = self.tail + self.foldingMessages
            self.tail.removeAll()
            self.tailBytes = 0
            // Projecting the whole history (and reading + hashing its images) is O(messages); it runs here, off the thread's
            // queue, from a snapshot of the small tables the projection consults. The queue only swaps in the result.
            let hook = self.beforeHistoryImages
            let stopped = self.stoppedReplies, stalled = self.stalledReplies
            let sentReferences = self.origins.compactMapValues(\.references)
            let adjust = self.historyAdjuster()
            let reportArchive = self.piSessionID.flatMap { self.originStore?.reports($0) }
            let sessionID = self.session.id, directory = self.session.cwd
            self.enqueueHistoryProjection(sequence: sequence, superseded: { measured(result) }) { [weak self] in
                guard let self else { return }
                self.historyProjectionCount += 1
                // Hooks do not occupy a compute slot: held tests can still exercise newer answers.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    hook?()
                    Self.historySlots.wait()
                    let interval = Self.signposter.beginInterval("History projection", id: Self.signposter.makeSignpostID())
                    // One pass: marking only turns an error into an abort, which the estimate's baseline skips alike.
                    let ordered = Self.chronological(Self.markingStopped(messages, stopped: stopped, stalled: stalled))
                    let extra = Self.unread(pending, in: ordered)
                    if !extra.isEmpty { ShepherdLog.info("rpc session \(sessionID): \(extra.count) messages pi announced are not in its answer; adding them") }
                    var projector = HistoryProjector()
                    let all = extra.isEmpty ? ordered : ordered + Self.markingStopped(extra, stopped: stopped, stalled: stalled)
                    let images = ThreadImages.hasImages(all) ? ThreadImages.table(for: projector.shown(all)) : [:]
                    var history = projector.append(all, sentReferences: sentReferences, images: images, adjust: adjust)
                    reportArchive?.restore(in: &history)
                    ReplyImages.name(in: &history, directory: directory)
                    let estimate = projector.estimator.estimate()
                    Self.signposter.endInterval("History projection", interval)
                    Self.historySlots.signal()
                    self?.queue.async { [weak self] in
                        self?.reconcileHistory(history, estimate: estimate, projector: projector, messageCount: all.count, result: result,
                                               generation: generation, sequence: sequence, bootstrap: bootstrap, persisted: persisted) { [weak self] result in
                            measured(result)
                            self?.finishHistoryProjection()
                        }
                    }
                }
            }
        }
        let receiveAfterOrigins: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            guard let self else { return }
            if self.originsPending { self.afterOpeningOriginReads.append { receive(result) } }
            else { receive(result) }
        }
        readHistoryPages(timeout: timeout, bootstrap: bootstrap, generation: generation, completion: receiveAfterOrigins)
        return sequence
    }

    /// pi's saved history, read in pages well under the record limit and answered as one response. A 23-hour thread's history
    /// was 270 MB in one record (OpenAI's encrypted reasoning was half of it), over the limit: the reader dropped it, the
    /// read timed out, and the thread was never ready. Each page is its own request with its own timeout, and during
    /// bootstrap each one that lands re-arms the readiness deadline. A pi that does not page answers whole, with no `next`.
    private func readHistoryPages(after: String? = nil, gathered: [RPCMessage] = [], restarts: Int = 0, timeout: TimeInterval,
                                  bootstrap: Bool, generation: String, completion: @escaping (Result<RPCResponse, RPCError>) -> Void) {
        let page: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            guard let self, generation == self.generation, case .success(let response) = result else { completion(result); return }
            if response.success, let next = response.nextPage, let messages = response.messages {
                if bootstrap { self.bootstrapProgressed() }
                self.readHistoryPages(after: next, gathered: gathered + messages, restarts: restarts, timeout: timeout,
                                      bootstrap: bootstrap, generation: generation, completion: completion)
            } else if response.success, !gathered.isEmpty, let messages = response.messages {
                var whole = response
                whole.payload = .messages(gathered + messages)
                completion(.success(whole))
            } else if !response.success, response.error == "history_changed", restarts < 3 {
                // The branch moved under the read (a tree switch): start again from its root.
                self.readHistoryPages(restarts: restarts + 1, timeout: timeout, bootstrap: bootstrap, generation: generation, completion: completion)
            } else {
                completion(result)
            }
        }
        session.request(.getMessagesPage(after: after, maxBytes: session.recordLimit / 8), timeout: timeout,
                        onLateResponse: bootstrap ? { page(.success($0)) } : nil, completion: page)
    }

    /// Two in flight preserve newer-success progress while an older answer hydrates. Only
    /// successful answers enter this lane; a newer failure can never supersede useful work.
    private func enqueueHistoryProjection(sequence: UInt64, superseded: @escaping () -> Void, start: @escaping () -> Void) {
        if activeHistoryJobs < 2 {
            activeHistoryJobs += 1
            start()
        } else if let pending = pendingHistoryJob, pending.sequence > sequence {
            superseded()
        } else {
            pendingHistoryJob?.superseded()
            pendingHistoryJob = (sequence, start, superseded)
        }
    }

    private func finishHistoryProjection() {
        activeHistoryJobs -= 1
        if let pending = pendingHistoryJob {
            pendingHistoryJob = nil
            activeHistoryJobs += 1
            pending.start()
        }
    }

    private struct ReconciledHistory {
        var history: [NativeThreadMessage]
        var estimate: ContextEstimate
        var changed: Bool
        var sizes: [Int]
        /// What the next fold appends to, and what `history` holds of records and the latest row start.
        var projector: HistoryProjector
        var maxStart: Double
        var recordIDs: Set<String>
        var messageCount: Int
    }

    private func reconcileHistory(_ projected: [NativeThreadMessage], estimate: ContextEstimate, projector: HistoryProjector, messageCount: Int,
                                  result: Result<RPCResponse, RPCError>, generation: String, sequence: UInt64,
                                  bootstrap: Bool, persisted: Set<String>, done: @escaping (Result<RPCResponse, RPCError>) -> Void) {
        guard generation == self.generation, sequence > appliedHistorySequence else { done(result); return }
        let version = historyVersion, previous = history, records = placedRecords
        let questions = questions, notices = commandNotices, hook = beforeHistoryReconciliation
        historyReconciliationCount += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            hook?()
            Self.historySlots.wait()
            let interval = Self.signposter.beginInterval("History reconciliation", id: Self.signposter.makeSignpostID())
            let kept = Self.keepingSummarized(previous: previous, next: Self.interleave(records, into: projected))
            let changed = kept != previous
            let sizes = changed ? Array(repeating: -1, count: kept.count) : []
            var maxStart = -Double.infinity
            for row in kept where !Self.isRecordRow(row) {
                if let start = Self.rowStart(row) { maxStart = max(maxStart, start) }
            }
            let recordIDs = Self.handledRecordIDs(records)
            Self.signposter.endInterval("History reconciliation", interval)
            Self.historySlots.signal()
            self?.queue.async { [weak self] in
                guard let self else { return }
                guard generation == self.generation, sequence > self.appliedHistorySequence else { done(result); return }
                guard version == self.historyVersion, questions == self.questions, notices == self.commandNotices else {
                    self.reconcileHistory(projected, estimate: estimate, projector: projector, messageCount: messageCount, result: result,
                                          generation: generation, sequence: sequence, bootstrap: bootstrap, persisted: persisted, done: done)
                    return
                }
                self.finishRefresh(result, generation: generation, sequence: sequence, bootstrap: bootstrap,
                                   projected: ReconciledHistory(history: kept, estimate: estimate, changed: changed, sizes: sizes, projector: projector,
                                                                maxStart: maxStart, recordIDs: recordIDs, messageCount: messageCount),
                                   persisted: persisted, done: done)
            }
        }
    }

    /// A live row pi has persisted: a fetch of its history from then on holds it.
    static func persisted(_ item: LiveItem) -> Bool {
        switch item.kind {
        case .assistant, .user, .compaction: item.ended
        case .tool: item.value.status == "complete" || item.value.status == "aborted"
        case .pending, .question, .notice: false
        }
    }

    /// The per-message touch-ups `projectHistory` applies, closed over a copy of the tables they read so the projection
    /// can run off the thread's queue.
    private func historyAdjuster() -> (inout NativeThreadMessage, RPCMessage) -> Void {
        let compactionNotes = compactionNotes, toolStarts = toolStarts, stoppedCalls = stoppedCalls
        let thinkingByTimestamp = thinkingByTimestamp, timingByTimestamp = timingByTimestamp
        let origins = origins, operationsByEntry = operationsByEntry
        return { value, message in
            if message.role == "compactionSummary", let summary = message.summary,
               let note = Self.compactionNote(compactionNotes, summary: summary, timestamp: message.timestamp) {
                value.compaction?.reason = note.reason
                value.compaction?.tokensAfter = note.after
            }
            if let id = message.toolCallId, message.role == "toolResult", let started = toolStarts[id] {
                value.startedAt = started
            }
            if let id = message.toolCallId, message.role == "toolResult", stoppedCalls.contains(id) {
                value.status = "aborted"
            }
            if message.role == "assistant", let time = message.timestamp {
                value.thinkingSeconds = thinkingByTimestamp[time]
                value.timing = timingByTimestamp[time]
            }
            if message.role == "user" {
                let text = message.texts.joined()
                // A design comment's origin is its fence (`project`), which pi keeps.
                if value.origin == nil {
                    value.origin = origins[value.entryID]?.origin(text: DesignViewRecord.strippingFence(from: text))
                }
                value.typedCommand = origins[value.entryID]?.command
                value.fleetResultID = origins[value.entryID]?.fleetResultID
                let record = origins[value.entryID]
                value.projectInput = value.projectInput ?? record?.projectInput
                value.restoreDelivery(operation: operationsByEntry[value.entryID] ?? record?.operationID,
                                      batch: record?.workReportBatch, agent: record?.agentMessage)
            }
        }
    }

    private func finishRefresh(_ result: Result<RPCResponse, RPCError>, generation: String, sequence: UInt64, bootstrap: Bool,
                               projected: ReconciledHistory?, persisted: Set<String>,
                               done: ((Result<RPCResponse, RPCError>) -> Void)?) {
        do {
            defer { done?(result) }
            guard generation == self.generation, sequence > appliedHistorySequence else { return }
            // During bootstrap a timeout is not an empty history. The readiness deadline
            // surfaces the failure; a late answer can still recover the full conversation.
            if bootstrap, case .failure(.timeout) = result { return }
            // Other failed history fetches serve as incomplete until a later refresh succeeds.
            defer {
                self.historyPending = false
                self.commit()
                self.announceIfServable()
                self.drainIfReady()
            }
            guard let projected else {
                self.historyUnread = true
                return
            }
            // The whole history is here again: what it could not read, and the live rows `trimLive`
            // dropped, are in it.
            self.appliedHistorySequence = sequence
            self.historyUnread = false
            self.liveLeftOut = 0
            self.projector = projected.projector
            self.historyMaxStart = projected.maxStart
            self.historyRecordIDs = projected.recordIDs
            self.historyReadMessageCount += projected.messageCount
            if projected.changed {
                self.history = projected.history
                self.historyBytes = projected.sizes
                self.historyVersion += 1
            }
            if projected.estimate != self.estimate { self.estimate = projected.estimate }
            // message_end precedes persistence: what had ended when pi answered is now history.
            self.live.removeAll { item in
                switch item.kind {
                // History places it now.
                case .question, .notice: true
                default: persisted.contains(item.value.entryID) && Self.persisted(item)
                }
            }
            self.updateContext()
            // A read made after a count mismatch holds what pi saved: the next check starts from here.
            if let after = self.rebaselineAfter, sequence > after {
                self.rebaselineAfter = nil
                self.countCheckpoint = nil
                self.refreshStats(verifiesHistory: true)
            }
        }
    }

    /// pi's error replies to a Stop, as the stops they were.
    private static func markingStopped(_ messages: [RPCMessage], stopped: Set<Double>, stalled: [Double: String]) -> [RPCMessage] {
        guard !stopped.isEmpty || !stalled.isEmpty else { return messages }
        return messages.map { message in
            guard message.role == "assistant", let time = message.timestamp else { return message }
            var marked = message
            if let failure = stalled[time] {
                marked.stopReason = "error"
                marked.errorMessage = failure
            } else if message.stopReason == "error", stopped.contains(time) {
                marked.stopReason = "aborted"
            }
            return marked
        }
    }

    // MARK: - Folds

    /// pi saved `message` (its `message_end`, which pi emits and saves in one step): keep it for the next fold, or note that
    /// only a whole read can show it.
    private func readSaved(_ message: RPCMessage) {
        switch message.role {
        case "user", "assistant", "toolResult", "system":
            savedMessageEvents.add(role: message.role)
            appendToTail(message)
        case "custom" where message.display == true && message.customType != "shepherd-child":
            // pi saves it with the time it saved it, which the event does not carry.
            if refetchReason == nil { refetchReason = .displayedMessage }
        case "custom":
            // Hidden: no row, and its time names nothing.
            appendToTail(message)
        default:
            if refetchReason == nil { refetchReason = .unknownMessage }
        }
    }

    private func appendToTail(_ message: RPCMessage) {
        tail.append(message)
        tailBytes += Self.approximateBytes(message)
        guard tailBytes > tailByteLimit else { return }
        if isServable {
            requestFold()
        } else {
            // Nothing folds before the first read lands: keep none of it, and read the whole history once serving.
            tail.removeAll()
            tailBytes = 0
            if refetchReason == nil { refetchReason = .droppedRecord }
        }
    }

    /// pi announced an entry it appended outside any message's events. Only a custom message is in pi's transcript with a
    /// row of its own; the entries that carry state, usage or edits are in none of it.
    private func entryAppended(_ entry: RPCSessionEntry) {
        switch entry.type {
        case "custom_message":
            if let message = entry.message { appendToTail(message) } else if refetchReason == nil { refetchReason = .entry }
            // A Stop hook's row shows at once.
            requestFold()
        case "custom", "usage", "context_edit", "label", "session_info", "model_change", "thinking_level_change":
            break
        default:
            // A compaction, a branch summary, an entry of a newer pi.
            if refetchReason == nil { refetchReason = .entry }
            requestFold()
        }
    }

    private func rememberParent(_ parent: String, of id: String) {
        if toolParents[id] == nil {
            toolParentOrder.append(id)
            if toolParentOrder.count > Self.timingLimit { toolParents[toolParentOrder.removeFirst()] = nil }
        }
        toolParents[id] = parent
    }

    private func recordDropped() {
        if refetchReason == nil { refetchReason = .droppedRecord }
        requestFold()
    }

    /// An extension command was answered. It can move pi's session or tree without an event, and pi answers only once its
    /// handler returned, so the history is read after `get_state` (which shows a switched session).
    func readAfterCommand() {
        refreshState()
        if refetchReason == nil { refetchReason = .command }
        requestFold()
    }

    /// Folds what pi saved into history: at the end of the event being handled, or on the queue's next turn.
    func requestFold() {
        guard !foldDue else { return }
        foldDue = true
        queue.async { [weak self] in self?.runDueFold() }
    }

    private func runDueFold() {
        guard foldDue else { return }
        foldDue = false
        foldTail()
    }

    private func recordNeeds() -> RecordNeeds {
        Self.recordNeeds(in: history, records: placedRecords, placed: historyRecordIDs, maxStart: historyMaxStart)
    }

    /// Appends what pi saved since the last fold to `history`, in O(the tail), or reads the whole history where the events
    /// cannot say what pi saved. A fold starts only when no read could install: an older answer would lose what it appends.
    private func foldTail() {
        let needs = recordNeeds()
        guard !tail.isEmpty || refetchReason != nil || historyUnread || needs.hasNew || needs.late else { return }
        guard isServable else { foldAfterRead = true; return }
        if readCouldInstall {
            // An older answer may still install over what a fold would append. Read again once (a newer answer ends the
            // older one's chance), or wait for the one already asked.
            if supersedingRead == nil, !tail.isEmpty || refetchReason != nil {
                lastRefetchReason = .readInFlight
                supersedingRead = refreshMessages()
            } else {
                foldAfterRead = true
            }
            return
        }
        if let reason = refetchReason ?? (historyUnread ? .unread : nil) ?? (needs.late ? .records : nil) {
            lastRefetchReason = reason
            ShepherdLog.info("rpc session \(session.id) reads its history whole: \(reason.rawValue)")
            refreshMessages()
            return
        }
        if foldToken != nil { foldAfterFold = true; return }
        let messages = tail, bytes = tailBytes
        tail.removeAll()
        tailBytes = 0
        // The projector is moved, not copied: the job that appends to it is its only owner.
        let box = ProjectorBox(projector)
        projector = HistoryProjector()
        let adjust = historyAdjuster(), stopped = stoppedReplies, stalled = stalledReplies, sent = origins.compactMapValues(\.references)
        let generation = generation, applied = appliedHistorySequence, directory = session.cwd
        let work: () -> Fold = {
            let interval = Self.signposter.beginInterval("History fold", id: Self.signposter.makeSignpostID())
            defer { Self.signposter.endInterval("History fold", interval) }
            let marked = Self.markingStopped(messages, stopped: stopped, stalled: stalled)
            let images = ThreadImages.hasImages(marked) ? ThreadImages.table(for: box.value.shown(marked)) : [:]
            var rows = box.value.append(marked, sentReferences: sent, images: images, adjust: adjust)
            ReplyImages.name(in: &rows, directory: directory)
            return Fold(rows: rows, messages: messages, projector: box.value, estimate: box.value.estimator.estimate(),
                        generation: generation, applied: applied, token: nil)
        }
        if messages.count <= 256, bytes <= 512 << 10, !ThreadImages.hasImages(messages), !ReplyImages.mentioned(in: messages) {
            installFold(work())
        } else {
            let token = UUID()
            foldToken = token
            foldingMessages = messages
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                Self.historySlots.wait()
                var fold = work()
                Self.historySlots.signal()
                fold.token = token
                self?.queue.async { self?.installFold(fold) }
            }
        }
    }

    private func installFold(_ fold: Fold) {
        if let token = fold.token {
            // A session reset discarded it.
            guard token == foldToken else { return }
            foldToken = nil
            foldingMessages = []
        }
        defer { if foldAfterFold { foldAfterFold = false; requestFold() } }
        // A read installed since (it holds these messages), or the session changed: the fold is moot.
        guard fold.generation == generation, fold.applied == appliedHistorySequence else { return }
        projector = fold.projector
        // A read asked for meanwhile merges these messages. If it fails, `historyUnread` makes the next fold a read.
        guard !readCouldInstall else { return }
        let needs = recordNeeds()
        let placed = Self.placingRecords(needs, among: fold.rows, maxStart: historyMaxStart, placed: historyRecordIDs)
        if !fold.rows.isEmpty || !placed.newRecordIDs.isEmpty {
            history.removeSubrange(needs.trailingStart...)
            historyBytes.removeSubrange(needs.trailingStart...)
            history += placed.rows
            historyBytes += repeatElement(-1, count: placed.rows.count)
            historyVersion += 1
        }
        historyRecordIDs = placed.recordIDs
        historyMaxStart = max(historyMaxStart, fold.rows.compactMap(Self.rowStart).max() ?? -.infinity)
        if fold.estimate != estimate { estimate = fold.estimate }
        for index in Self.liveRowsLeaving(live, folded: fold.messages, rows: fold.rows, placedRecordIDs: placed.newRecordIDs,
                                          parents: toolParents).reversed() {
            live.remove(at: index)
        }
        liveLeftOut = 0
        historyFoldCount += 1
        historyFoldedMessageCount += fold.messages.count
        updateContext()
        commit()
        if needs.late, refetchReason == nil {
            refetchReason = .records
            requestFold()
        }
    }

    /// pi's message count, from a `get_session_stats` answer, against the message events this host saw since the last time
    /// they agreed. It catches a message pi saved with no event (or an event repeated). A mismatch keeps the old checkpoint
    /// until a read made after it lands: the answer and an event can cross, and the next check then starts from a read.
    private func verifyHistoryCount(_ pi: SavedMessageCounts?) {
        guard let pi else { return }
        let host = savedMessageEvents
        guard let last = countCheckpoint else { countCheckpoint = (pi, host); return }
        guard Self.countsDisagree(piDelta: pi - last.pi, hostDelta: host - last.host) else { countCheckpoint = (pi, host); return }
        ShepherdLog.info("rpc session \(session.id): pi saved \(pi.total - last.pi.total) messages, this host saw \(host.total - last.host.total); reading the history again")
        if refetchReason == nil { refetchReason = .countMismatch }
        rebaselineAfter = historyRequestSequence
        requestFold()
    }

    /// `verifiesHistory`: pi's message count in the answer is checked against the message events this host saw.
    func refreshStats(timeout: TimeInterval = 10, acceptLateResponse: Bool = false, verifiesHistory: Bool = false) {
        let generation = generation
        if verifiesHistory { verifyingStats += 1 }
        var counted = verifiesHistory
        let receive: (Result<RPCResponse, RPCError>) -> Void = { [weak self] result in
            guard let self else { return }
            // Counted until the request's completion has run once: a timeout, then a late answer, is one request.
            if counted {
                counted = false
                self.verifyingStats -= 1
            }
            guard !acceptLateResponse || self.generation == generation,
                  case .success(let response) = result, response.success, let data = response.data else { return }
            let reportsPressure = self.usesMuseContext || self.usesCodexContext || self.usesAntigravityContext
            self.contextPressure = reportsPressure ? data["contextUsage"]?["pressure"]?.stringValue : nil
            if self.usesClaudeContext { self.claudeContext = ClaudeContextBreakdown(data["contextBreakdown"]) }
            self.stats = Self.projectStats(data, zeroIsKnown: reportsPressure)
            if verifiesHistory, self.generation == generation { self.verifyHistoryCount(SavedMessageCounts(stats: data)) }
            self.updateContext()
            self.commit()
        }
        session.request(.getSessionStats, timeout: timeout,
                        onLateResponse: acceptLateResponse ? { receive(.success($0)) } : nil, completion: receive)
    }

    /// get_session_stats → stats. pi estimates the context from the thread's messages, so a
    /// session with none yet (a first turn before pi's first reply) reports 0: unknown, not a
    /// figure to show.
    static func projectStats(_ data: JSONValue, zeroIsKnown: Bool = false) -> NativeThreadStats {
        let usage = data["contextUsage"]
        let tokens = usage?["tokens"]?.countValue.flatMap { zeroIsKnown || $0 > 0 ? $0 : nil }
        return NativeThreadStats(
            contextTokens: tokens,
            contextWindow: usage?["contextWindow"]?.countValue,
            contextPercent: tokens == nil ? nil : usage?["percent"]?.doubleValue,
            totalTokens: data["tokens"]?["total"]?.countValue,
            cost: data["cost"]?.doubleValue
        )
    }

    /// Commands of pi's own built-in extensions that only work in its terminal UI: in RPC mode
    /// pi's handler answers "available in interactive mode" and does nothing else (llama.cpp's
    /// `/llama`). pi lists a built-in extension's file as `builtin:<name>` (`<inline:<name>>`
    /// before pi 0.99, which a host still on an older engine reports), so a user's own command of
    /// the same name is kept.
    static let terminalOnlyBuiltIns: Set<String> = ["llama"]

    /// Documentation files pi loads as prompt templates: it takes every `.md` in a prompts folder, so the
    /// inventory `README.md` a user's pi home carries (copied in by `YourPiImport`), and the `LICENSE.md` /
    /// `AGENTS.md` / `CHANGELOG.md` a bundle can drop beside the templates, would otherwise offer `/readme`
    /// in every thread's menu. These basenames (lowercased) document a folder; they are not commands. Only
    /// prompt templates are filtered: an extension command of the same name is its author's, and stays.
    static let documentationTemplateNames: Set<String> = ["readme", "license", "licence", "changelog", "agents",
                                                          "claude", "contributing", "security", "copying", "notice"]

    /// Whether `path`, the `sourceInfo.path` pi lists a command under, is one of pi's own
    /// built-in extensions rather than a file.
    static func isBuiltInExtension(path: String?) -> Bool {
        guard let path else { return false }
        return path.hasPrefix("builtin:") || path.hasPrefix("<inline:")
    }

    /// `commands` from `allCommands`: nothing hidden lists everything, else the rest in pi's order.
    private func rebuildCommands() {
        let visible = allCommands?.filter { !hiddenCommands.contains($0.name) && (goalsEnabled || $0.name != "goal") }
        if visible != commands { commands = visible }
    }

    /// get_commands → capped, byte-limited list. Over-long names are dropped, descriptions clipped.
    /// A command no thread can run is left out: the host's own `/shepherd-retry`, pi's
    /// terminal-only built-ins, and documentation files pi listed as prompt templates.
    /// An `argumentHint` pi sends is kept (pi 1.0 sends none; `readArgumentHints` reads
    /// a prompt template's from its file).
    static func projectCommands(_ value: JSONValue?) -> [NativeCommand] {
        guard let items = value?.arrayValue else { return [] }
        var result: [NativeCommand] = []
        for item in items {
            guard let name = item["name"]?.stringValue, !name.isEmpty, name.utf8.count <= NativeCommand.maxNameBytes,
                  name != retryCommand, name != "shepherd-goal" else { continue }
            if terminalOnlyBuiltIns.contains(name), isBuiltInExtension(path: item["sourceInfo"]?["path"]?.stringValue) { continue }
            if item["source"]?.stringValue == "prompt", documentationTemplateNames.contains(name.lowercased()) { continue }
            var description = item["description"]?.stringValue
            if let text = description, text.utf8.count > NativeCommand.maxDescriptionBytes {
                description = String(decoding: Array(text.utf8.prefix(NativeCommand.maxDescriptionBytes)), as: UTF8.self)
            }
            result.append(NativeCommand(name: name, description: description, source: item["source"]?.stringValue,
                                        arguments: argumentHint(item["argumentHint"]?.stringValue) ?? (name == "goal" ? "[task]" : nil)))
            if result.count == NativeCommand.maxCount { break }
        }
        return result
    }

    /// A hint worth showing: trimmed, one line, within `NativeCommand.maxArgumentsBytes`.
    static func argumentHint(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, !text.contains("\n"),
              text.utf8.count <= NativeCommand.maxArgumentsBytes else { return nil }
        return text
    }

    /// The prompt templates get_commands listed, by name, with the file pi read each from.
    static func promptTemplateFiles(_ value: JSONValue?) -> [String: String] {
        var files: [String: String] = [:]
        for item in value?.arrayValue ?? [] where item["source"]?.stringValue == "prompt" && item["argumentHint"] == nil {
            guard let name = item["name"]?.stringValue, let path = item["sourceInfo"]?["path"]?.stringValue,
                  path.hasSuffix(".md") else { continue }
            files[name] = path
            if files.count == NativeCommand.maxCount { break }
        }
        return files
    }

    /// How much of a template file is read for its frontmatter.
    static let frontmatterBytes = 4096

    /// A prompt template's `argument-hint` from its YAML frontmatter, as pi reads it for its own
    /// autocomplete ("argument-hint: \"[tag]\""); nil when the file has none.
    static func argumentHint(frontmatter text: String) -> String? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).makeIterator()
        guard lines.next()?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        while let line = lines.next() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { return nil }
            guard trimmed.hasPrefix("argument-hint:") else { continue }
            var value = trimmed.dropFirst("argument-hint:".count).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            return argumentHint(value)
        }
        return nil
    }

    /// Reads each prompt template's argument hint off the queue (small files, but file work all
    /// the same), then adds them to the commands still listed, and commits once if any changed.
    private func readArgumentHints(_ files: [String: String]) {
        guard !files.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var hints: [String: String] = [:]
            for (name, path) in files {
                guard let handle = FileHandle(forReadingAtPath: path) else { continue }
                defer { try? handle.close() }
                let head = (try? handle.read(upToCount: Self.frontmatterBytes)) ?? Data()
                if let hint = Self.argumentHint(frontmatter: String(decoding: head, as: UTF8.self)) { hints[name] = hint }
            }
            guard !hints.isEmpty, let self else { return }
            self.queue.async { [weak self] in
                guard let self, var commands = self.allCommands else { return }
                var changed = false
                for index in commands.indices where commands[index].arguments == nil {
                    if let hint = hints[commands[index].name] {
                        commands[index].arguments = hint
                        changed = true
                    }
                }
                if changed {
                    self.allCommands = commands
                    self.commit()
                    self.onCommandsListed?(commands)
                }
            }
        }
    }

    /// pi switched sessions (new_session / switch): nothing from the previous
    /// session may be acted on with the old generation.
    private func resetForNewSession() {
        startup?.finish(.cancelled)
        backgroundWork = nil
        backgroundTasks = []
        cancelRecovery()
        stagingOpenings = []
        awaitingSaveRetry = false
        drainSaveRefusals = 0
        historyPending = true
        onConsultationEnd(true)
        generation = UUID().uuidString
        // The turn that finished was the last conversation's.
        dropSuggestion()
        suggestedTurn = turnSequence
        diagnosticTimings.removeAll(keepingCapacity: true)
        // The first caller lives in its operation's completion; drain duplicate callers when
        // discarding the old generation. Clear them before invoking reentrant completions.
        let waiters = operations.flatMap { entry in
            let waiters = entry.operation.waiters
            entry.operation.waiters = []
            return waiters
        }
        operations.removeAll()
        waiters.forEach { $0(.failure(code: "stale_session", message: "Refresh the thread before acting.")) }
        live.removeAll()
        toolStarts.removeAll()
        streamingCalls.removeAll()
        thinkingSpans.removeAll()
        thinkingByTimestamp.removeAll()
        timingByTimestamp.removeAll()
        request = nil
        requestKey = nil
        requestSeq = nil
        responseMarks.removeAll()
        stoppedCalls.removeAll()
        fileCalls.removeAll()
        stoppedReplies.removeAll()
        stalledReplies.removeAll()
        widgets.removeAll()
        goal = nil
        goalReported = false
        goalsAvailable = false
        goalCommand = nil
        goalCommandFailure = nil
        onGoalChanged?(nil)
        history.removeAll()
        historyBytes.removeAll()
        // Folds restart with the new session. Read bookkeeping (`historyReadsPending`, `supersedingRead`, `foldAfterRead`)
        // spans sessions: request sequences are global, and an old answer is dropped by its generation.
        tail.removeAll()
        tailBytes = 0
        foldingMessages.removeAll()
        foldToken = nil
        foldAfterFold = false
        projector = HistoryProjector()
        refetchReason = nil
        countCheckpoint = nil
        rebaselineAfter = nil
        historyMaxStart = -.infinity
        historyRecordIDs.removeAll()
        toolParents.removeAll()
        toolParentOrder.removeAll()
        resetVerifiedImages()
        historyVersion += 1
        currentAssistant = nil
        historyUnread = false
        liveLeftOut = 0
        operationsByEntry.removeAll()
        questions.removeAll()
        origins.removeAll()
        originOrder.removeAll()
        originsGeneration = nil
        originsProblem = nil
        pendingOriginChanges.removeAll()
        commandNotices.removeAll()
        cancelWaitingInputs()
        inputLaneID = nil
        inputActive = false
        inputOutcomeUnknown = false
        // A question still open from the last session is not this one's to record.
        askedAt.removeAll()
        estimate = nil
        compactingRun = nil
        compactionNotes.removeAll()
        if nativeContextPolicy { stats = nil; contextPressure = nil }
        context = nil
        retryDispatch = nil
        checkpointRecovery = nil
        restartRequestID = nil
        recoveryResumePending = false
        recoveryDispatchID = nil
        recoveryToken = nil
        recoveryFence = nil
        recoveryAttempts = 0
        recoveryAtLaunch = nil
        restoringRecovery = false
        parentInputWaiting = nil
        resetQueueForNewSession()
        signature = 0
        bumpRevision()
    }

    /// Takes history from `index` on out of what the thread shows, until the next refresh
    /// brings pi's own (Retry: the turn it retries leaves at once).
    func dropHistory(from index: Int) {
        guard history.indices.contains(index) else { return }
        history.removeSubrange(index...)
        historyBytes.removeSubrange(index...)
        historyVersion += 1
    }

    // MARK: - Live rows

    private func applyOrigins(_ loaded: ThreadOriginStore.Snapshot, initial: Bool = false, rebased: Bool = false) {
        guard initial || rebased || originsGeneration != loaded.generation || originsProblem != loaded.problem else { return }
        originsGeneration = loaded.generation
        originsProblem = loaded.problem
        // Keep displaying the live lists if a file we already loaded goes bad.
        if initial || loaded.problem == nil {
            origins = Dictionary(loaded.entries.map { ($0.id, $0.record) }, uniquingKeysWith: { $1 })
            originOrder = loaded.entries.map(\.id)
            questions = loaded.questions
            harnessSwitches = loaded.switches
            // Lines of this launch alone stay beside the ones the file keeps.
            let held = Set(commandNotices.map(\.id))
            commandNotices = (commandNotices + loaded.notices.filter { !held.contains($0.id) }).sorted { $0.at < $1.at }
            // A write acknowledgement can arrive after the thread records a newer change.
            // Keep those changes visible; never replay changes the store already refused.
            for pending in pendingOriginChanges { applyOriginChange(pending.change) }
            let questionIDs = Set(questions.map(\.id))
            live.removeAll { if case .question(let id) = $0.kind { !questionIDs.contains(id) } else { false } }
            if !initial { refreshMessages() }
        }
        if initial {
            for pending in pendingOriginChanges { saveOriginChange(pending.change, id: pending.id) }
        } else { commit() }
    }

    /// Full snapshot requests check for damage or repair. Incremental updates use memory only.
    private func recheckOrigins(_ done: @escaping () -> Void) {
        guard let store = originStore, let id = piSessionID else { done(); return }
        let requestedIn = generation, queue = queue
        store.loadSession(sessionID: id) { [weak self] loaded in
            queue.async { [weak self] in
                if let self, self.generation == requestedIn { self.applyOrigins(loaded) }
                done()
            }
        }
    }

    func recordOrigin(_ origin: NativeMessageOrigin, entryID: String) {
        guard let details = ThreadOriginStore.Record(origin) else { return }
        keepOriginChange(.origin(id: entryID) { record in
            record.steered = details.steered
            record.parts = details.parts
        })
    }

    /// Records the prompt template command the user typed for the message `entryID`, so the
    /// thread names the template instead of showing its text (and after a relaunch).
    func recordCommand(_ command: String, entryID: String) {
        keepOriginChange(.origin(id: entryID) { $0.command = command })
    }

    /// Records that the user sent the message `entryID` in this thread with these design
    /// references' copies, so the thread draws its fence as chips (and after a relaunch).
    func recordReferences(_ payloads: [String], entryID: String) {
        keepOriginChange(.origin(id: entryID) { $0.references = payloads })
    }

    private func applyOriginChange(_ change: ThreadOriginStore.Change) {
        switch change {
        case .origin(let id, let edit):
            edit(&origins[id, default: ThreadOriginStore.Record()])
            originOrder.removeAll { $0 == id }
            originOrder.append(id)
            if originOrder.count > ThreadOriginStore.limit {
                for id in originOrder.prefix(originOrder.count - ThreadOriginStore.limit) { origins[id] = nil }
                originOrder.removeFirst(originOrder.count - ThreadOriginStore.limit)
            }
        case .question(let question):
            ThreadOriginStore.keep(question, in: &questions)
        case .harnessSwitch(let mark):
            ThreadOriginStore.keep(mark, in: &harnessSwitches)
        case .notice(let notice):
            if !commandNotices.contains(where: { $0.id == notice.id }) { commandNotices.append(notice) }
        }
    }

    func keepOriginChange(_ change: ThreadOriginStore.Change) {
        applyOriginChange(change)
        guard originStore != nil else { return }
        let id = UUID()
        pendingOriginChanges.append((id, change))
        saveOriginChange(change, id: id)
    }

    private func saveOriginChange(_ change: ThreadOriginStore.Change, id: UUID) {
        guard let piSessionID, let originStore, let originsGeneration else { return }
        let builtIn = generation
        originStore.update(sessionID: piSessionID, change: change, generation: originsGeneration) { [weak self] loaded in
            self?.queue.async { [weak self] in
                guard let self, self.generation == builtIn else { return }
                self.pendingOriginChanges.removeAll { $0.id == id }
                if let loaded { self.applyOrigins(loaded, rebased: loaded.problem == nil) }
            }
        }
    }

    /// The id history will give a live user message, so the row keeps it when it settles: a
    /// repeat of the same key (two messages pi stamped in one millisecond) counts the earlier
    /// ones in history and the run so far.
    func liveEntryID(for message: RPCMessage) -> String {
        guard let time = message.timestamp.flatMap(Self.millisecondKey) else {
            sequence += 1
            return "provisional:user:\(sequence)"
        }
        let key = "user:\(time)"
        func matches(_ id: String) -> Bool { id == key || id.hasPrefix(key + "#") }
        let repeats = history.count { matches($0.entryID) } + live.count { $0.kind == .user && matches($0.value.entryID) }
        return repeats == 0 ? key : "\(key)#\(repeats)"
    }

    /// pi finished writing a user message it read (persisted at message_end).
    private func userMessageEnded(_ message: RPCMessage) {
        guard let index = live.lastIndex(where: { $0.kind == .user && !$0.ended && $0.value.timestamp == message.timestamp }) else { return }
        live[index].ended = true
    }

    /// Everything in the run, in pi's order, then the prompts pi has not read yet.
    var liveRows: [NativeThreadMessage] {
        live.filter { if case .pending = $0.kind { return false } else { return true } }.map(\.value)
            + live.filter { if case .pending = $0.kind { return true } else { return false } }.map(\.value)
    }

    /// At most a page of assistant messages and a page of tool calls stay live (oldest go
    /// first); user rows always stay, since they open the turns the rest belong to.
    func trimLive() {
        func trim(_ matches: (LiveItem.Kind) -> Bool) {
            guard live.count(where: { matches($0.kind) }) > Self.pageSize, let first = live.firstIndex(where: { matches($0.kind) }) else { return }
            let dropped = live.remove(at: first)
            liveLeftOut += 1
            if Self.persisted(dropped) { requestFold() }
        }
        trim { if case .assistant = $0 { true } else { false } }
        trim { if case .tool = $0 { true } else { false } }
    }

    private func upsertAssistant(_ raw: RPCMessage, ended: Bool, thinking: [Int: String] = [:]) {
        guard let key = currentAssistant else { return }
        var value = Self.project(entryID: "provisional:assistant:\(key)", message: raw, thinking: thinking)
        value.status = ended ? (raw.stopReason ?? "complete") : "streaming"
        let now = Date().timeIntervalSince1970 * 1000
        var hasThinking = false, answered = false
        for block in raw.content {
            switch block {
            case .thinking: hasThinking = true
            case .text(let text) where !text.isEmpty: answered = true
            case .toolCall: answered = true
            default: break
            }
        }
        if hasThinking, thinkingSpans[key] == nil {
            if thinkingSpans.count >= Self.timingLimit, let oldest = thinkingSpans.keys.min() { thinkingSpans[oldest] = nil }
            thinkingSpans[key] = (now, nil)
        }
        if var span = thinkingSpans[key], span.end == nil, answered || ended {
            span.end = now
            thinkingSpans[key] = span
        }
        if let span = thinkingSpans[key] {
            let seconds = ((span.end ?? now) - span.start) / 1000
            value.thinkingSeconds = seconds
            if ended, let time = raw.timestamp {
                if thinkingByTimestamp[time] == nil, thinkingByTimestamp.count >= Self.timingLimit,
                   let oldest = thinkingByTimestamp.keys.min() { thinkingByTimestamp[oldest] = nil }
                thinkingByTimestamp[time] = seconds
            }
        }
        let existing = live.firstIndex(where: { $0.kind == .assistant(key) })
        value.timing = existing.flatMap { live[$0].value.timing } ?? raw.timestamp.flatMap { timingByTimestamp[$0] } ?? (key == requestKey ? request : nil)
        var item = LiveItem(kind: .assistant(key), value: value, raw: raw, ended: ended)
        if let index = existing {
            // A revision needs to know that the row changed, not rehash its entire growing
            // reply. Equality also preserves no-op deltas and repeated message records.
            if value == live[index].value {
                item.hash = live[index].hash
                item.bytes = live[index].bytes
            } else if let previous = live[index].hash {
                var changed = Hasher()
                changed.combine(previous)
                changed.combine(revision)
                item.hash = changed.finalize()
            }
            live[index] = item
        } else {
            live.append(item)
            trimLive()
        }
    }

    private func upsertTool(id: String, name: String, args: JSONValue?, content: [RPCContentBlock], isError: Bool?, status: String,
                            projectAction: NativeProjectAction? = nil, designBoard: UUID? = nil, details: JSONValue? = nil, argumentBytes: Int? = nil) {
        let index = live.firstIndex { $0.kind == .tool(id) }
        let previous = index.map { live[$0].value }
        var message = RPCMessage(role: "toolResult", content: content, toolName: name, toolCallId: id, isError: isError, projectAction: projectAction)
        message.designBoard = designBoard
        if name == "codemode" { message.details = details }
        var value = Self.project(entryID: "provisional:tool:\(id)", message: message, args: args, running: status == "running")
        if value.argumentsText == nil { value.argumentsText = previous?.argumentsText }
        value.status = status
        // Only while the model writes the call: once it runs, its arguments are whole.
        value.argumentBytes = status == "streaming" ? argumentBytes ?? previous?.argumentBytes : nil
        // One clock for the call: from when the host first saw it, which is when the model named
        // it, through its run into history.
        if toolStarts[id] == nil {
            if toolStarts.count >= Self.timingLimit, let oldest = toolStarts.min(by: { $0.value < $1.value })?.key { toolStarts[oldest] = nil }
            toolStarts[id] = Date().timeIntervalSince1970 * 1000
        }
        value.startedAt = toolStarts[id]
        if status == "complete", value.timestamp == nil { value.timestamp = Date().timeIntervalSince1970 * 1000 }
        if let index {
            // Unchanged rows stay as they are: a commit rehashes only what was assigned.
            if live[index].value != value { live[index].value = value }
        } else {
            live.append(LiveItem(kind: .tool(id), value: value, raw: nil, ended: false))
            trimLive()
        }
    }

    // MARK: - Response timing

    /// Server queue: a moment of a model request as the agent's pi reported it (the status
    /// extension's provider hooks). The extension socket and pi's stdout are two channels, so a
    /// mark may land after the stream it describes has started; `seq` keeps it on its request.
    /// `at` is pi's clock, which is this host's.
    func recordResponseMark(_ mark: ResponseTimingMark, seq: Int, at: Double) {
        guard at.isFinite, at > 0, seq > 0 else { return }
        if responseMarks[seq] == nil, responseMarks.count >= Self.timingLimit,
           let oldest = responseMarks.keys.min() { responseMarks[oldest] = nil }
        var marks = responseMarks[seq] ?? ResponseMarks()
        switch mark {
        case .sent:
            guard marks.timing.sentAt == nil else { return }
            marks.timing.sentAt = at
            if seq >= (requestSeq ?? 0) {
                requestSeq = seq
                // Only an unbound live message may provisionally take a send. The message
                // correlation below corrects it even if stdout is a whole request ahead.
                if var current = request, current.sentAt == nil, requestKey != nil {
                    current.sentAt = at
                    request = current
                } else {
                    request = marks.timing
                    requestKey = nil
                }
            }
        case .headers, .firstEvent:
            Self.apply(mark, at: at, to: &marks.timing)
            if seq == requestSeq, var current = request {
                Self.apply(mark, at: at, to: &current)
                request = current
            }
        case .message:
            marks.timestamp = at
        }
        responseMarks[seq] = marks
        if let time = marks.timestamp {
            let index = live.firstIndex { $0.value.role == "assistant" && $0.raw?.timestamp == time }
            let historyIndex = history.firstIndex { $0.role == "assistant" && $0.timestamp == time }
            var timing = index.flatMap { live[$0].value.timing } ?? historyIndex.flatMap { history[$0].timing }
                ?? timingByTimestamp[time] ?? NativeResponseTiming()
            // An evicted/incomplete correlation record must not erase already measured marks.
            timing.sentAt = marks.timing.sentAt ?? timing.sentAt
            timing.headersAt = marks.timing.headersAt ?? timing.headersAt
            if let first = marks.timing.firstEventAt { Self.apply(.firstEvent, at: first, to: &timing) }
            if let index {
                live[index].value.timing = timing
                if !live[index].ended, seq == requestSeq, case .assistant(let key) = live[index].kind {
                    request = timing
                    requestKey = key
                }
            }
            if let historyIndex, history[historyIndex].timing != timing {
                // History may have replaced the provisional row before the socket was read.
                // Its observer invalidates encoded row sizes; the version notifies clients.
                history[historyIndex].timing = timing
                historyBytes[historyIndex] = -1
                historyVersion += 1
            }
            if timingByTimestamp[time] == nil, timingByTimestamp.count >= Self.timingLimit,
               let oldest = timingByTimestamp.keys.min() { timingByTimestamp[oldest] = nil }
            timingByTimestamp[time] = timing
            if timing.endedAt != nil, seq == requestSeq { request = nil; requestKey = nil }
        } else {
            applyRequestToLive()
        }
        commit()
    }

    /// A headers or first-event mark: the first headers stand, and the earlier first event (pi's
    /// stream, as this host read it, may have shown one first).
    static func apply(_ mark: ResponseTimingMark, at: Double, to timing: inout NativeResponseTiming) {
        switch mark {
        case .sent, .message: break
        case .headers: if timing.headersAt == nil { timing.headersAt = at }
        case .firstEvent: timing.firstEventAt = min(timing.firstEventAt ?? at, at)
        }
    }

    /// A timing mark from a harness adapter on stdout RPC without a sequence number (e.g., Claude
    /// Code's raw SSE `message_start` reporting `firstEvent`).
    private func recordUnsequencedResponseMark(_ mark: ResponseTimingMark, at: Double) {
        guard at.isFinite, at > 0 else { return }
        switch mark {
        case .sent:
            request = NativeResponseTiming(sentAt: at)
            requestSeq = nil
            requestKey = nil
        case .headers, .firstEvent:
            if var current = request {
                Self.apply(mark, at: at, to: &current)
                request = current
                applyRequestToLive()
            } else if let key = currentAssistant, let index = live.firstIndex(where: { $0.kind == .assistant(key) }),
                      var timing = live[index].value.timing {
                Self.apply(mark, at: at, to: &timing)
                live[index].value.timing = timing
            }
        case .message:
            break
        }
    }

    /// Non-Pi harnesses have no provider HTTP hooks (`shepherd-status.ts`): start timing the next
    /// model step when a turn begins or all running tools finish.
    private func beginHarnessStep() {
        guard usesHarnessTiming, running, !stopRequested, currentAssistant == nil,
              runningTools.isEmpty, askingCalls.isEmpty, dialogs.isEmpty else { return }
        request = NativeResponseTiming(sentAt: Date().timeIntervalSince1970 * 1000, harnessTimed: true)
        requestSeq = nil
        requestKey = nil
    }

    /// pi started an assistant message: the request in flight made it. One that started before
    /// its send was reported (or with no hooks at all) is timed from here on without a send.
    private func requestStarted(key: Int, timestamp: Double? = nil) {
        if let timestamp, let linked = responseMarks.first(where: { $0.value.timestamp == timestamp }) {
            // The socket may be ahead by several requests. Never consume a newer send for
            // the older assistant whose stdout is only now being read.
            if linked.key == requestSeq { requestKey = key; request = linked.value.timing }
            return
        }
        if usesHarnessTiming, var current = request, requestKey == nil {
            current.endedAt = nil
            request = current
            requestKey = key
            return
        }
        if request == nil || requestKey != nil {
            request = NativeResponseTiming()
            requestSeq = nil
        }
        requestKey = key
    }

    /// The first event, thinking and visible text of the response, as pi's stream showed them.
    /// Once each is set this is a few comparisons per delta: no clock is read.
    private func observeStream(_ delta: RPCAssistantDelta) {
        guard let key = currentAssistant, let index = live.firstIndex(where: { $0.kind == .assistant(key) }),
              var timing = live[index].value.timing else { return }
        let thinking = delta.type == "thinking_start" || delta.type == "thinking_delta"
        let text = delta.type == "text_delta" && timing.firstTextAt == nil && (delta.delta ?? "").contains { !$0.isWhitespace }
        let mixed = timing.mixedPhases != true && (delta.type == "toolcall_start" || (thinking && timing.firstTextAt != nil))
        guard timing.firstEventAt == nil || (thinking && timing.firstThinkingAt == nil) || text || mixed else { return }
        let now = Date().timeIntervalSince1970 * 1000
        if timing.firstEventAt == nil { timing.firstEventAt = now }
        if thinking, timing.firstThinkingAt == nil { timing.firstThinkingAt = now }
        if text { timing.firstTextAt = now }
        if mixed { timing.mixedPhases = true }
        live[index].value.timing = timing
        if requestKey == key { request = timing }
    }

    /// The response ended: its timing joins the message for good, with the usage and ids the
    /// provider reported.
    private func requestEnded(_ message: RPCMessage) {
        guard let key = currentAssistant, let index = live.firstIndex(where: { $0.kind == .assistant(key) }),
              var timing = live[index].value.timing else { return }
        timing.endedAt = Date().timeIntervalSince1970 * 1000
        timing.inputTokens = message.usage?.prompt
        timing.outputTokens = message.usage?.output.flatMap { Int(reportedCount: $0) }.flatMap { $0 > 0 ? $0 : nil }
        timing.provider = message.provider.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        timing.model = message.model.flatMap { $0.isEmpty ? nil : String($0.prefix(128)) }
        live[index].value.timing = timing
        if requestKey == key { request = timing }
        if let time = message.timestamp {
            if timingByTimestamp.count >= Self.timingLimit, let oldest = timingByTimestamp.keys.min() { timingByTimestamp[oldest] = nil }
            timingByTimestamp[time] = timing
        }
    }

    /// After `upsertAssistant` used it for the ended message: nothing is in flight, except on
    /// non-Pi harnesses that split thinking and text into consecutive assistant messages within one
    /// step (Codex, Muse, Antigravity).
    private func requestDone(_ ended: RPCMessage) {
        guard requestKey == currentAssistant else { return }
        if usesHarnessTiming, running, !stopRequested, runningTools.isEmpty,
           ended.stopReason != "error", ended.stopReason != "aborted", ended.stopReason != "toolUse",
           !ended.content.contains(where: { if case .toolCall = $0 { true } else { false } }) {
            let hasVisibleText = ended.content.contains { block in
                if case .text(let text) = block { return text.contains { !$0.isWhitespace } }
                return false
            }
            if !hasVisibleText {
                // Thinking-only segment before the reply: keep the live wait line in `.started`.
                request?.endedAt = nil
            }
            requestKey = nil
            return
        }
        request = nil
        requestKey = nil
    }

    /// The live message the request made shows its timing as it changes.
    private func applyRequestToLive() {
        guard let key = requestKey, let index = live.firstIndex(where: { $0.kind == .assistant(key) }),
              live[index].value.timing != request else { return }
        live[index].value.timing = request
    }

    /// The request in flight, for the thread's live line; nil when none is, or the agent is idle.
    var liveRequest: NativeResponseTiming? {
        running && request?.endedAt == nil ? request : nil
    }

    // MARK: - Tool calls being written

    /// A tool call is a row from the moment the model names it, so the thread shows it ("Writing
    /// src/big.txt") while its arguments stream instead of a finished paragraph and nothing
    /// moving. The row carries only the fields an activity line names; `tool_execution_start`
    /// makes the same row the running call, with its complete arguments. pi 1.0.0's events:
    /// `toolcall_start` names the call (`id`, `toolName`), each `toolcall_delta` carries the next
    /// fragment of the arguments' JSON text (not the text so far), and `toolcall_end` the finished
    /// call. A provider that sends its calls whole ends up here too, in one step.
    private func streamToolCall(_ delta: RPCAssistantDelta, in message: RPCMessage) {
        switch delta.type {
        case "toolcall_start":
            guard let id = delta.id, !id.isEmpty, let name = delta.toolName, !name.isEmpty else { return }
            streamingCalls[id] = StreamingToolArguments()
            upsertTool(id: id, name: name, args: nil, content: [], isError: nil, status: "streaming")
        case "toolcall_delta":
            guard let index = delta.contentIndex, message.content.indices.contains(index),
                  case .toolCall(let id, let name, _) = message.content[index], streamingCalls[id] != nil else { return }
            let before = streamingCalls[id]?.shownBytes
            let grew = streamingCalls[id]?.append(delta.delta ?? "") == true
            let shown = streamingCalls[id]?.shownBytes
            // The row changes when a field it names grew or its count reached the next step; most
            // fragments do neither, and cost only their own length.
            guard grew || shown != before else { return }
            upsertTool(id: id, name: name, args: streamingCalls[id]?.arguments, content: [], isError: nil, status: "streaming", argumentBytes: shown)
        case "toolcall_end":
            guard case .toolCall(let id, let name, let arguments?)? = delta.toolCall, streamingCalls[id] != nil,
                  let args = StreamingToolArguments.named(in: arguments) else { return }
            upsertTool(id: id, name: name, args: args, content: [], isError: nil, status: "streaming")
        default:
            break
        }
    }

    /// Takes the calls still being written out of the thread, except `keeping`: the ones a
    /// finished reply hands to pi, which run next and continue their rows. Nothing else ever
    /// runs a call that was still streaming (a stopped or failed request, the end of the run).
    private func dropStreamingCalls(keeping: Set<String> = []) {
        var dropped: [String] = []
        live.removeAll { item in
            guard case .tool(let id) = item.kind, item.value.status == "streaming", !keeping.contains(id) else { return false }
            dropped.append(id)
            return true
        }
        for id in dropped { toolStarts[id] = nil }
        if !streamingCalls.isEmpty { streamingCalls = streamingCalls.filter { keeping.contains($0.key) } }
    }

    private func updateThinking(_ delta: RPCAssistantDelta, in raw: RPCMessage) {
        guard let index = delta.contentIndex, index >= 0 else { return }
        for (position, block) in raw.content.enumerated() where streamingThinking[position] == nil {
            if case .thinking(let text) = block {
                var accumulator = StreamingThinking()
                accumulator.append(text)
                streamingThinking[position] = accumulator
            }
        }
        switch delta.type {
        case "thinking_start":
            streamingThinking[index] = StreamingThinking()
        case "thinking_delta":
            if streamingThinking[index] == nil {
                var accumulator = StreamingThinking()
                if raw.content.indices.contains(index), case .thinking(let text) = raw.content[index] {
                    accumulator.append(text)
                }
                streamingThinking[index] = accumulator
            }
            streamingThinking[index]?.append(delta.delta ?? "")
        case "thinking_end":
            if let content = delta.content {
                var accumulator = StreamingThinking()
                accumulator.append(content == RPCContentBlock.redactedThinkingPlaceholder ? "" : content)
                streamingThinking[index] = accumulator
            }
        case "text_start", "text_delta", "text_end", "toolcall_start", "toolcall_end":
            streamingThinking[index] = nil
        default: break
        }
    }

    static func apply(_ delta: RPCAssistantDelta, to message: inout RPCMessage) {
        guard let index = delta.contentIndex, index >= 0 else { return }
        while message.content.count <= index { message.content.append(.text("")) }
        switch delta.type {
        case "text_start":
            message.content[index] = .text("")
        case "text_delta":
            if case .text(var text) = message.content[index] {
                // Take the buffer out first so the append grows it in place instead of copying the block.
                message.content[index] = .text("")
                text.append(delta.delta ?? "")
                message.content[index] = .text(text)
            } else {
                message.content[index] = .text(delta.delta ?? "")
            }
        case "text_end":
            if let content = delta.content { message.content[index] = .text(content) }
        case "thinking_start":
            message.content[index] = .thinking("")
        case "thinking_delta":
            if case .thinking(var text) = message.content[index] {
                message.content[index] = .thinking("")
                text.append(delta.delta ?? "")
                message.content[index] = .thinking(text)
            } else {
                message.content[index] = .thinking(delta.delta ?? "")
            }
        case "thinking_end":
            // Streamed without its `redacted` flag; message_end brings the block itself.
            if let content = delta.content {
                message.content[index] = .thinking(content == RPCContentBlock.redactedThinkingPlaceholder ? "" : content)
            }
        case "toolcall_start":
            message.content[index] = .toolCall(id: delta.id ?? "", name: delta.toolName ?? "", arguments: nil)
        case "toolcall_end":
            if let call = delta.toolCall { message.content[index] = call }
        default:
            break
        }
    }

    // MARK: - Dialogs and widgets

    /// Cancels every question pi waits on that can be answered here (its asker gets pi's
    /// cancelled answer); the next commit drops them from the thread, which records each as
    /// not answered.
    func refuseDialogs() {
        for receive in Array(consultationAnswers.values) { _ = receive(.cancel) }
        let open = dialogs.filter { $0.unavailable == nil }
        guard !open.isEmpty else { return }
        for dialog in open where consultationAnswers[dialog.id] == nil { session.send(.extensionUIResponse(id: dialog.id, cancelled: true)) }
        dialogs.removeAll { $0.unavailable == nil }
        if session.isAlive { for dialog in open { recordQuestion(dialog, answer: .cancel) } }
    }

    /// A question its asker took back unanswered (the call that asked it was cancelled): the thread stops showing it and
    /// records it as not answered.
    func withdrawDialog(id: String) {
        guard consultationAnswers[id] == nil else { return }
        guard let index = dialogs.firstIndex(where: { $0.id == id }) else { return }
        recordQuestion(dialogs.remove(at: index), answer: nil)
        commit()
    }

    /// pi auto-resolves a timed dialog on its side; we only stop showing it, and the thread says it went unanswered.
    private func expireDialog(_ id: String, after delay: DispatchTimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let index = self.dialogs.firstIndex(where: { $0.id == id }) else { return }
            self.recordQuestion(self.dialogs.remove(at: index), answer: nil)
            self.commit()
            // pi may already have settled and its fold beaten this timer.
            // Place the record in history even when no later turn will fold.
            self.requestFold()
        }
    }

    // These live only for the waiting tool call. Never forward their answers to harness stdin.
    enum ConsultationResponse { case accepted, invalid, unavailable }
    private var consultationAnswers: [String: (NativeDialogAnswer) -> ConsultationResponse] = [:]
    private var consultationOverrides = Set<String>()
    private var consultationDrawn: [String: () -> Void] = [:]

    func afterConsultationDrawing(_ question: UUID, resume: @escaping () -> Void) {
        let id = "consult:" + question.uuidString
        if questionPictureDrawings[id] == nil { resume() }
        else { consultationDrawn[id] = resume }
    }

    func consultationPicturesReady(_ notice: WorkerConsultation) -> Bool {
        let id = "consult:" + notice.address.questionID.uuidString
        guard let dialog = dialogs.first(where: { $0.id == id }) else { return false }
        return notice.untrusted.pictures.enumerated().allSatisfy { index, ref in
            if ref.isEmpty { return true }
            guard let image = dialog.pictures?.first(where: { $0.option == index + 1 })?.imageID else { return false }
            return questionPictureData[id]?[image] != nil
        }
    }

    func presentConsultation(_ notice: WorkerConsultation, worker: RPCThreadState, dock: WorkerConsultation.Dock,
                             receive: @escaping (NativeDialogAnswer) -> ConsultationResponse) -> Bool {
        let id = "consult:" + notice.address.questionID.uuidString
        guard dialogs.count < Self.dialogLimit, !dialogs.contains(where: { $0.id == id }) else { return false }
        let prompt = notice.untrusted
        let options = ConsultationPolicy.offered(prompt)
        let isOverride = dock.surface == .workerOverride
        let title = "W\(notice.address.work) · " + (isOverride ? "Override lead: " : "")
            + prompt.question + (prompt.details.map { "\n\n" + $0 } ?? "")
        var dialog = NativeThreadDialog(id: id, kind: .input, title: title,
                                        options: options.isEmpty ? nil : options, placeholder: KestrelAsk.freeAnswer)
        dialog.consultation = dock
        // Resolve and render with the worker's roots, never with the lead's filesystem access.
        let specs = KestrelAsk.pictureSpecs(prompt.pictures.map(JSONValue.string), count: options.count, cwd: worker.session.cwd)
        let draw = isOverride ? worker.drawQuestionPictures : nil
        if !isOverride {
            guard worker.consultationPicturesReady(notice),
                  let original = worker.dialogs.first(where: { $0.id == id }) else { return false }
            questionPictureData[id] = worker.questionPictureData[id]
            dialog.pictures = original.pictures?.map { original in
                var picture = original
                picture.previewToken = nil
                if let key = original.previewToken, let preview = worker.previewSources[key] {
                    let token = UUID()
                    previewSources[token] = preview
                    picture.previewToken = token
                }
                return picture
            }
        } else if let specs, draw != nil {
            dialog.pictures = specs.enumerated().compactMap { index, spec in
                spec.map { _ in NativeQuestionPicture(option: index + 1) }
            }
        }
        consultationAnswers[id] = receive
        if isOverride { consultationOverrides.insert(id) }
        askedAt[id] = Date().timeIntervalSince1970 * 1000
        dialogs.append(dialog)
        commit()
        if let specs, let draw {
            let token = UUID()
            questionPictureDrawings[id] = token
            let pictures = specs.map { spec in
                spec.map { QuestionPictureSpec(design: $0.design, board: $0.board, crop: $0.crop, path: $0.path) }
            }
            draw(pictures) { [weak self] images in
                self?.queue.async { self?.questionPicturesDrawn(id, drawing: token, specs: pictures, images) }
            }
        }
        return true
    }

    var hasHarnessGate: Bool { dialogs.contains { $0.consultation == nil } }

    /// A lead that couldn't be reached leaves a visible, human-only worker card.
    func requirePersonForConsultation(_ question: UUID) {
        let id = "consult:" + question.uuidString
        guard consultationOverrides.remove(id) != nil, let index = dialogs.firstIndex(where: { $0.id == id }) else { return }
        dialogs[index].title = "Lead unavailable · " + dialogs[index].title
        commit()
    }

    func endConsultation(_ question: UUID, humanAnswer: NativeDialogAnswer?) {
        let id = "consult:" + question.uuidString
        guard consultationAnswers.removeValue(forKey: id) != nil else { return }
        consultationOverrides.remove(id)
        consultationDrawn[id] = nil
        defer { askedAt[id] = nil }
        guard let index = dialogs.firstIndex(where: { $0.id == id }) else { return }
        let dialog = dialogs.remove(at: index)
        if let humanAnswer { recordQuestion(dialog, answer: humanAnswer) }
        commit()
        // The worker owns the waiting call. The resting lead has no agent_settled
        // coming to release input held under its card. Defer past any concurrent Stop.
        if dialog.consultation?.surface == .leadDecision, dialogs.isEmpty {
            let expected = generation
            queue.async { [weak self] in
                guard let self, self.generation == expected, !self.stopRequested, self.dialogs.isEmpty else { return }
                self.drainIfReady()
            }
        }
    }

    private func handleUIRequest(_ request: RPCExtensionUIRequest) {
        guard !request.id.hasPrefix("consult:") else { return }
        switch request.method {
        case "select", "confirm", "input", "editor":
            guard let kind = NativeThreadDialog.Kind(rawValue: request.method) else { return }
            var dialog = NativeThreadDialog(
                id: request.id, kind: kind, title: request.title ?? "", options: request.options,
                message: request.message, placeholder: request.placeholder, prefill: request.prefill, timeout: request.timeout,
                multiple: request.multiple
            )
            // ask_user's pictures (AskPics) trail its options: one spec (or null) per option.
            var pictureSpecs: [QuestionPictureSpec?] = []
            if kind == .input, dialog.placeholder == "Say anything",
               let trailer = dialog.title.range(of: "\n\nPictures:\n", options: .backwards),
               let specs = try? JSONDecoder().decode([QuestionPictureSpec?].self, from: Data(dialog.title[trailer.upperBound...].utf8)),
               specs.count <= 16 {
                pictureSpecs = specs
                dialog.title = String(dialog.title[..<trailer.lowerBound])
            }
            if kind == .input, Self.bytes(dialog) <= Self.dialogBytes, dialog.placeholder == "Say anything",
                      let suffix = dialog.title.range(of: "\n\nOptions:\n", options: .backwards),
                      let choices = try? JSONDecoder().decode([String].self, from: Data(dialog.title[suffix.upperBound...].utf8)),
                      !choices.isEmpty, choices.count <= 16, Set(choices).count == choices.count,
                      choices.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 256 }),
                      dialog.title[..<suffix.lowerBound].utf8.count <= 2000 {
                // project_question uses a supported input, not a select accepting unoffered values.
                // Normalize its human-readable fallback hints before persisting or presenting it.
                dialog.options = choices
                dialog.title = String(dialog.title[..<suffix.lowerBound])
                // Older clients still draw the offered hints above their ordinary input field.
                dialog.message = choices.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
                // Each picture waits for its drawing; the dock draws a placeholder meanwhile.
                pictureSpecs = Array(pictureSpecs.prefix(choices.count))
                let pending = pictureSpecs.enumerated().compactMap { index, spec in
                    spec.map { _ in NativeQuestionPicture(option: index + 1) }
                }
                dialog.pictures = pending.isEmpty || drawQuestionPictures == nil ? nil : pending
            }
            if Self.bytes(dialog) > Self.dialogBytes {
                dialog = NativeThreadDialog(id: request.id, kind: kind, title: "Dialog too large for native thread", unavailable: "payload-limit")
            }
            // A dialog an asking tool opens carries that call's reason (the newest, should two run).
            // One assignment, so the question changes once and its reason is not pruned first.
            var next = dialogs.filter { $0.id != request.id }
            next.append(dialog)
            dialogReasons[request.id] = askingCalls.last?.reason ?? nil
            askedAt[request.id] = Date().timeIntervalSince1970 * 1000
            // A question asked again under the same id is a new one: the old one's pictures and drawing go.
            questionPictureData[request.id] = nil
            questionPictureDrawings[request.id] = nil
            dialogs = next
            if dialog.pictures != nil, let draw = drawQuestionPictures {
                let dialogID = request.id
                let drawing = UUID()
                questionPictureDrawings[dialogID] = drawing
                draw(pictureSpecs) { [weak self, pictureSpecs] drawn in
                    self?.queue.async { self?.questionPicturesDrawn(dialogID, drawing: drawing, specs: pictureSpecs, drawn) }
                }
            }
            if let delay = Self.dialogTimeout(request.timeout) { expireDialog(request.id, after: delay) }
        case "setWidget":
            guard let key = request.widgetKey else { return }
            let text = request.widgetLines.map { $0.map(Self.stripANSI).joined(separator: "\n") }
            if key == "shepherd.goal" {
                guard goalsEnabled else { return }
                guard let text else {
                    goalsAvailable = false
                    if goal != nil { goal = nil; onGoalChanged?(nil) }
                    return
                }
                guard text.hasPrefix("SHEPHERD_GOAL:") else { return }
                let next = NativeGoal.readWidget(text)
                guard next != nil || text == "SHEPHERD_GOAL:null" else { return }
                goalsAvailable = true
                if !goalReported, next == nil, goal == nil { onGoalAbsent?() }
                goalReported = true
                if next != goal {
                    let prior = goal
                    goal = next
                    // Fleet/sidebar state does not carry a live clock or token counter.
                    if prior?.id != next?.id || prior?.state != next?.state || prior?.reason != next?.reason {
                        onGoalChanged?(next)
                    }
                    // Its question answered, a goal goes on in the same run, which the move still waits for.
                    if goalYieldsToMove, prior?.isActive != true { yieldGoalToQueue() }
                }
                return
            }
            // Some extensions publish machine payloads for their own TUI component
            // rather than human-readable text. Those are not for people.
            if let text, Self.isMachineWidget(text) { setWidget(nil, key: key); return }
            setWidget(text.map { NativeThreadWidget(namespace: "pi", key: key, kind: .text, text: $0) }, key: key)
        case "notify":
            // A TUI toast ("Ponytail loaded: full", "Task queued"). The native thread has no
            // toast surface and the message rarely matters after the moment; dropping it beats
            // parking it above the composer. One the user's own command is answering is what that
            // command said back, and the thread keeps it.
            recordNotify(request)
        case "setStatus" where request.statusKey == "shepherd.hook":
            // A hook's status message while it runs: the thread's live line.
            let text = request.statusText.map(Self.stripANSI)?.trimmingCharacters(in: .whitespacesAndNewlines)
            hookStatus = text.flatMap { $0.isEmpty ? nil : String($0.prefix(Self.hookStatusLimit)) }
        default:
            // Other setStatus keys are the TUI footer slot (ponytail, goal, codex-fast park persistent
            // chrome there), not conversation content; setTitle / set_editor_text likewise.
            break
        }
    }

    /// An open question's pictures, drawn: each takes its image id (served by `serveImage`); one that
    /// couldn't be drawn leaves its option without a picture.
    private func questionPicturesDrawn(_ dialogID: String, drawing: UUID, specs: [QuestionPictureSpec?],
                                       _ drawn: [Int: QuestionPictureDrawn]) {
        guard questionPictureDrawings[dialogID] == drawing else { return }
        questionPictureDrawings[dialogID] = nil
        guard let index = dialogs.firstIndex(where: { $0.id == dialogID }), let pictures = dialogs[index].pictures else { return }
        var data: [String: Data] = [:]
        let kept = pictures.compactMap { picture -> NativeQuestionPicture? in
            guard let image = drawn[picture.option], specs.indices.contains(picture.option - 1),
                  let spec = specs[picture.option - 1] else { return nil }
            var picture = picture
            // Open whole board must not be available while a crop is still unverified.
            picture.design = spec.design
            picture.board = spec.board
            let id = "q:\(dialogID)|\(picture.option - 1)|\(image.sha256)"
            data[id] = image.png
            if let source = image.source, let drawQuestionPreview {
                let token = UUID()
                previewSources[token] = (source, drawQuestionPreview)
                picture.previewToken = token
            }
            picture.imageID = id
            picture.width = image.width
            picture.height = image.height
            picture.byteCount = image.png.count
            return picture
        }
        var next = dialogs
        next[index].pictures = kept.isEmpty ? nil : kept
        questionPictureData[dialogID] = data
        dialogs = next
        commit()
        consultationDrawn.removeValue(forKey: dialogID)?()
    }

    /// pi exited (on its own or stopped): its questions keep their words, which the thread still shows, but
    /// their pictures go and any drawing under way is dropped when it finishes.
    func questionPicturesEnd() {
        questionPictureDrawings.removeAll()
        questionPictureData.removeAll()
        guard dialogs.contains(where: { $0.pictures != nil }) else { return }
        dialogs = dialogs.map { dialog in
            var dialog = dialog
            dialog.pictures = nil
            return dialog
        }
        commit()
    }

    /// The most characters of a hook's status the live line carries.
    static let hookStatusLimit = 200
    static let backgroundWorkLimit = 200
    static let backgroundTaskLimit = 20

    /// nil clears. Over-limit items are dropped with a log line, never fatal.
    /// `UPPER_SNAKE:` marker prefixes and bare JSON objects/arrays are machine widgets.
    static func isMachineWidget(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return true }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let marker = trimmed[..<colon]
        return marker.count >= 4 && marker.allSatisfy { $0.isUppercase || $0 == "_" || $0.isNumber }
    }

    private func setWidget(_ item: NativeThreadWidget?, key: String) {
        let id = "pi\u{0}\(key)"
        guard let item else {
            widgets.removeAll { $0.id == id }
            return
        }
        guard !key.isEmpty, key.utf8.count <= 128 else {
            ShepherdLog.warning("rpc session \(session.id) widget key rejected (1–128 bytes)")
            return
        }
        guard item.text.utf8.count <= Self.widgetTextBytes, (item.title ?? "").utf8.count <= Self.widgetTitleBytes else {
            ShepherdLog.warning("rpc session \(session.id) widget '\(key)' dropped: text exceeds \(Self.widgetTextBytes) bytes or title exceeds \(Self.widgetTitleBytes)")
            return
        }
        let existing = widgets.firstIndex { $0.id == id }
        guard existing != nil || widgets.count < Self.widgetItems else {
            ShepherdLog.warning("rpc session \(session.id) widget '\(key)' dropped: at most \(Self.widgetItems) items")
            return
        }
        var next = widgets.filter { $0.id != id }
        next.append((id, item))
        guard Self.bytes(next.map(\.value)) <= Self.widgetAggregateBytes else {
            ShepherdLog.warning("rpc session \(session.id) widget '\(key)' dropped: items exceed the \(Self.widgetAggregateBytes)-byte budget")
            return
        }
        widgets = next
    }

    static func stripANSI(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return ansi.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    // MARK: - Snapshot

    /// A changed recovery state reaches its checkpoint before any client sees it. A paused, idle queue is shown even when
    /// that write fails: nothing goes to pi from it, and hiding it would hide the notice that says why it waits.
    private func recoveryAllowsPublishing() -> Bool {
        if onRecoveryChanged?() != false { return true }
        guard !restoringRecovery, let unsaved = recoveryCheckpoint(sessionID: piSessionID ?? "") else { return false }
        return unsaved.paused && !unsaved.active
    }

    /// Everything a snapshot shows, as one signature: a change anywhere moves the revision, and
    /// nothing else does. Each part's hash is taken once per change: the lists here when they are
    /// assigned, a live row by the first commit after its value changed.
    func commit() {
        guard recoveryAllowsPublishing() else { return }
        pruneQueuedAuthorizations()
        var hasher = Hasher()
        hasher.combine(history.count)
        hasher.combine(historyVersion)
        hasher.combine(live.count)
        for index in live.indices where live[index].hash == nil {
            live[index].hash = entryHash(live[index].value)
        }
        for item in live { hasher.combine(item.hash) }
        hasher.combine(dialogsHash)
        hasher.combine(widgetsHash)
        hasher.combine(goal)
        hasher.combine(goalsAvailable)
        hasher.combine(historyUnread)
        hasher.combine(originsProblem)
        hasher.combine(originsPending)
        hasher.combine(liveLeftOut)
        hasher.combine(running || retryDispatch != nil)
        hasher.combine(publishedRecovery)
        hasher.combine(model)
        hasher.combine(thinking)
        hasher.combine(thinkingLevels)
        hasher.combine(serviceTier)
        hasher.combine(serviceTiers)
        hasher.combine(piSessionID)
        hasher.combine(openingPrompts.map(\.entry.id))
        hasher.combine(stagingOpenings.map(\.entry.id))
        hasher.combine(stats)
        hasher.combine(context)
        hasher.combine(commandsHash)
        hasher.combine(subagentsHash)
        hasher.combine(turnChangesHash)
        hasher.combine(retry)
        hasher.combine(liveRequest)
        hasher.combine(hookStatus)
        hasher.combine(backgroundWork)
        hasher.combine(backgroundSince)
        hasher.combine(backgroundTasks)
        hasher.combine(parkedForUpdate)
        hasher.combine(movesTo)
        hasher.combine(offeredSuggestion)
        hasher.combine(queueHash())
        #if DEBUG
        bytesHashedByLastCommit = bytesHashedSinceCommit
        bytesHashedSinceCommit = 0
        #endif
        let next = hasher.finalize()
        if next != signature {
            signature = next
            bumpRevision()
        }
        suggestIfReady()
    }

    private func bumpRevision() {
        revision += 1
        onRevision?()
    }

    private func entryHash(_ value: NativeThreadMessage) -> Int {
        #if DEBUG
        bytesHashedSinceCommit += value.blocks.reduce(0) { $0 + $1.text.utf8.count } + (value.argumentsText?.utf8.count ?? 0)
            + (value.origin?.parts?.reduce(0) { $0 + $1.text.utf8.count } ?? 0)
        #endif
        return value.hashValue
    }

    private func queueHash() -> Int {
        let queue = queueValue
        if queue == hashedQueue { return queueHashValue }
        hashedQueue = queue
        #if DEBUG
        bytesHashedSinceCommit += queue.items.reduce(0) { $0 + $1.text.utf8.count } + (queue.notice?.utf8.count ?? 0)
        #endif
        queueHashValue = queue.hashValue
        return queueHashValue
    }

    private func queueBytes(_ queue: NativeQueue) -> Int {
        if queue == sizedQueue { return queueBytesValue }
        sizedQueue = queue
        queueBytesValue = measured(queue)
        return queueBytesValue
    }

    private var historyIndexVersion = -1
    private var historyIndexByEntryID: [String: Int] = [:]

    private func historyIndex(of entryID: String) -> Int? {
        if historyIndexVersion != historyVersion {
            var map: [String: Int] = [:]
            map.reserveCapacity(history.count)
            for (index, row) in history.enumerated() where map[row.entryID] == nil {
                map[row.entryID] = index
            }
            historyIndexByEntryID = map
            historyIndexVersion = historyVersion
        }
        return historyIndexByEntryID[entryID]
    }

    private func snapshot(beforeEntryID: String?) -> NativeThreadResult {
        var end = history.count
        if let beforeEntryID {
            // Entry ids name messages (`historyEntryID`), so resolve the cursor by id in O(1).
            guard let index = historyIndex(of: beforeEntryID) else {
                return .failure(code: "stale_cursor", message: "History changed. Refresh the recent page.")
            }
            end = index
        }
        #if DEBUG
        encodesSinceSnapshot = 0
        bytesEncodedSinceSnapshot = 0
        #endif
        let dialogs = Array(self.dialogs.prefix(Self.dialogLimit))
        // What this snapshot shortens or could not read: older history is not one of them (it is
        // `olderCursor`'s), and a too large question says so itself in the dock.
        let clips = NativeThreadClips(history: historyUnread, live: liveLeftOut)
        let initializing = !isServable
        var base = NativeThreadSnapshot(
            piSessionID: initializing ? "" : (piSessionID ?? ""), generation: generation, revision: revision, running: running || retryDispatch != nil,
            model: model, thinking: thinking, thinkingLevels: thinkingLevels,
            supportedActions: initializing ? ["answer"] + (startup == nil ? [] : ["abort"]) : Self.supportedActions.filter { !compactsItself || $0 != "compact" } + (goalsAvailable ? ["goal"] : []) + (checkpointRecovery?.version == 1 ? ["checkpointRecovery"] : []) + (backgroundTasks.isEmpty ? [] : ["backgroundTasks"]), dialogsSupported: true,
            dialogs: [], widgets: snapshotWidgets, messages: [], provisional: [],
            clipped: !clips.isEmpty,
            runtime: "rpc", stats: stats, commands: commands, subagents: snapshotSubagents, context: context,
            turnChanges: snapshotTurnChanges, retry: retry,
            serviceTier: serviceTier.rawValue, serviceTiers: serviceTiers.map(\.rawValue), goal: goal,
            clips: clips.isEmpty ? nil : clips, liveRequest: liveRequest,
            initializing: initializing ? true : nil, checkpointRecovery: initializing ? nil : publishedRecovery
        )
        base.hookStatus = running ? hookStatus : nil
        base.backgroundWork = running ? backgroundWork : nil
        base.backgroundSince = base.backgroundWork == nil ? nil : backgroundSince
        base.backgroundTasks = running && !backgroundTasks.isEmpty ? backgroundTasks.map(\.task) : nil
        base.parkedForUpdate = running && parkedForUpdate ? true : nil
        base.movesTo = running ? movesTo : nil
        base.suggestedPrompt = offeredSuggestion
        base.originsProblem = originsProblem
        // The rest encodes without the queue, which adds `,"queue":` and its cached size.
        let queue = queueValue
        let baseBytes = measured(base) + Self.queueFieldBytes + queueBytes(queue)
        base.queue = queue
        // Keep queued decisions off the wire until the preceding card is gone. Size
        // alongside the original indices; unrelated native gates are never filtered.
        let hasQueuedDecision = dialogs.dropFirst().contains { $0.consultation?.surface == .leadDecision }
        let sizedDialogs = zip(dialogs, dialogSizes()).enumerated().compactMap { index, pair -> Sized<NativeThreadDialog>? in
            if index > 0, pair.0.consultation?.surface == .leadDecision { return nil }
            if index == 0, hasQueuedDecision {
                var head = pair.0
                head.pendingQuestionCount = dialogs.count
                return Sized(value: head, bytes: measured(head))
            }
            return Sized(value: pair.0, bytes: pair.1)
        }
        var active = activeEntries()
        let shownHeld = initializing ? openingPrompts : stagingOpenings.filter { opening in
            !active.contains { $0.value.operationID == opening.entry.id } && !items.contains { $0.entry.id == opening.entry.id }
        }
        for (index, opening) in shownHeld.enumerated() {
            let row = NativeThreadMessage.pendingSend(operationID: opening.entry.id, text: opening.entry.text, images: opening.images.count,
                                                      timestamp: opening.entry.sentAt)
            active.insert(Sized(value: row, bytes: Self.bytes(row)), at: index)
        }
        let budgeted = Self.budget(
            base, baseBytes: baseBytes, active: active, dialogs: sizedDialogs,
            historyEnd: end, history: { self.historyEntry($0) }
        )
        // The budget left ended rows out: fold them into history.
        if beforeEntryID == nil, (budgeted.snapshot.clips?.live ?? 0) > liveLeftOut, live.contains(where: Self.persisted) { requestFold() }
        #if DEBUG
        encodesByLastSnapshot = encodesSinceSnapshot
        bytesEncodedByLastSnapshot = bytesEncodedSinceSnapshot
        bytesOfLastSnapshot = budgeted.bytes
        #endif
        return .snapshot(value: budgeted.snapshot)
    }

    /// Fills `value`, which holds no messages yet, with the page of `history` that ends before `end`: up to `rowLimit`
    /// entries (nil for no limit), newest last, within what is left of the snapshot budget. `olderCursor` marks older
    /// history, in `history` or, with `moreBefore`, before it.
    static func fillPage(_ value: inout NativeThreadSnapshot, from history: [NativeThreadMessage], end: Int, moreBefore: Bool = false,
                         rowLimit: Int? = pageSize) {
        var size = bytes(value)
        var index = end - 1
        while index >= 0 {
            let message = history[index]
            let messageBytes = bytes(message)
            size += messageBytes + 1
            // What does not fit is an older page (`olderCursor`), not clipped.
            if size > snapshotLimit, !value.messages.isEmpty || messageBytes > RPCSession.maxRecordBytes || bytes(message.entryID) > textLimit * 8 { break }
            value.messages.append(message)
            index -= 1
            if value.messages.count == rowLimit { break }
        }
        value.messages.reverse()
        if index >= 0 || moreBefore, let first = value.messages.first { value.olderCursor = first.entryID }
    }

    /// An element of a snapshot list and its encoded size.
    struct Sized<Value> {
        let value: Value
        let bytes: Int
    }

    /// Applies the snapshot budgets to `base`, whose dialogs, messages and provisional lists are
    /// empty and which encodes to `baseBytes`, by arithmetic over each element's encoded size: a
    /// list adds its elements and the commas between them, and `clipped` turning true saves a
    /// byte. Active output targets `activeLimit` (dropping oldest provisional rows except user
    /// rows and the newest live row; then the newest dialogs), then
    /// history fills the rest of `snapshotLimit` from `historyEnd` back, a
    /// page at most. A base that weighs more than the snapshot may never leaves the live rows
    /// less than `activeReserve` nor history less than `historyReserve`. The decisions are the
    /// ones encoding the growing snapshot made; returns the snapshot and its exact encoded size.
    static func budget(
        _ base: NativeThreadSnapshot,
        baseBytes: Int,
        active: [Sized<NativeThreadMessage>],
        dialogs: [Sized<NativeThreadDialog>],
        historyEnd: Int,
        history: (Int) -> Sized<NativeThreadMessage>
    ) -> (snapshot: NativeThreadSnapshot, bytes: Int) {
        func list(_ count: Int, _ sum: Int) -> Int { count == 0 ? 0 : sum + count - 1 }
        // What this snapshot leaves out of the live run or the questions joins `clips`; `clipped`
        // and `clips` turn on together, and what they add to the encoded size is counted in `clipDelta`.
        var clips = base.clips ?? NativeThreadClips()
        let clipsField = ",\"clips\":".utf8.count
        let baseClips = base.clips.map { Self.bytes($0) + clipsField } ?? 0
        var clipDelta = 0
        func clipped() {
            let flag = (base.clipped || !clips.isEmpty) == base.clipped ? 0 : -1
            clipDelta = (clips.isEmpty ? 0 : Self.bytes(clips) + clipsField) - baseClips + flag
        }
        var dropped = Set<Int>()
        var activeSum = active.reduce(0) { $0 + $1.bytes }
        var dialogCount = dialogs.count
        var dialogSum = dialogs.reduce(0) { $0 + $1.bytes }
        func size() -> Int {
            baseBytes + clipDelta + list(active.count - dropped.count, activeSum) + list(dialogCount, dialogSum)
        }
        // Live content may use up to `activeLimit` of the snapshot, but a heavy base never leaves it
        // less than `activeReserve`, or a long thread's run would draw nothing while it streams.
        let activeCap = max(activeLimit, baseBytes + activeReserve)
        var next = 0
        while size() > activeCap {
            while next < active.count, active[next].value.role == "user" { next += 1 }
            guard next < active.count - 1 else { break }
            activeSum -= active[next].bytes
            dropped.insert(next)
            next += 1
            clips.live += 1
            clipped()
        }
        while size() > activeCap, dialogCount > 0 {
            dialogCount -= 1
            dialogSum -= dialogs[dialogCount].bytes
            clips.questions += 1
            clipped()
        }
        // Each message is counted with a comma, as when the growing snapshot was encoded. History
        // always has `historyReserve` to fill. Keep one complete message even when it exceeds
        // the page budget, otherwise a long prompt has neither a row nor a paging cursor.
        // Runaway records and producer IDs remain bounded.
        var budgeted = size()
        let limit = max(snapshotLimit, budgeted + historyReserve)
        var page: [Sized<NativeThreadMessage>] = []
        var index = historyEnd - 1
        while index >= 0 {
            let entry = history(index)
            budgeted += entry.bytes + 1
            // Older history that does not fit is a page away (`olderCursor`), not clipped.
            if budgeted > limit, !page.isEmpty || entry.bytes > RPCSession.maxRecordBytes || bytes(entry.value.entryID) > textLimit * 8 { break }
            page.append(entry)
            index -= 1
            if page.count == pageSize { break }
        }
        page.reverse()
        var value = base
        value.provisional = active.indices.filter { !dropped.contains($0) }.map { active[$0].value }
        value.dialogs = dialogs[..<dialogCount].map(\.value)
        value.messages = page.map(\.value)
        value.clips = clips.isEmpty ? nil : clips
        value.clipped = base.clipped || !clips.isEmpty
        var bytes = size() + list(page.count, page.reduce(0) { $0 + $1.bytes })
        if index >= 0, let first = page.first {
            value.olderCursor = first.value.entryID
            // ,"olderCursor":"…"
            bytes += 15 + jsonStringBytes(first.value.entryID)
        }
        return (value, bytes)
    }

    /// The length of `text` as JSONEncoder writes it: quoted, with `"`, `\`, `/` and control
    /// characters escaped.
    static func jsonStringBytes(_ text: String) -> Int {
        var bytes = 2
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), 0x08, 0x09, 0x0A, 0x0C, 0x0D: bytes += 2
            case ..<0x20: bytes += 6
            default: bytes += 1
            }
        }
        return bytes
    }

    /// `liveRows`, each sized once for as long as it stays unchanged.
    private func activeEntries() -> [Sized<NativeThreadMessage>] {
        var entries: [Sized<NativeThreadMessage>] = []
        var pending: [Sized<NativeThreadMessage>] = []
        entries.reserveCapacity(live.count)
        for index in live.indices {
            let bytes = live[index].bytes ?? measured(live[index].value)
            live[index].bytes = bytes
            let entry = Sized(value: live[index].value, bytes: bytes)
            if case .pending = live[index].kind { pending.append(entry) } else { entries.append(entry) }
        }
        return entries + pending
    }

    /// The sizes of the dialogs a snapshot can carry (the first `dialogLimit`).
    private func dialogSizes() -> [Int] {
        if let dialogBytes { return dialogBytes }
        let sizes = dialogs.prefix(Self.dialogLimit).map { measured($0) }
        dialogBytes = sizes
        return sizes
    }

    /// History rows are immutable until the next refresh replaces them, so each is sized once.
    private func historyEntry(_ index: Int) -> Sized<NativeThreadMessage> {
        if historyBytes[index] < 0 { historyBytes[index] = measured(history[index]) }
        return Sized(value: history[index], bytes: historyBytes[index])
    }

    private func measured<T: Encodable>(_ value: T) -> Int {
        let bytes = Self.bytes(value)
        #if DEBUG
        encodesSinceSnapshot += 1
        bytesEncodedSinceSnapshot += bytes
        #endif
        return bytes
    }

    /// A value that cannot be encoded counts as over every budget, without overflowing a sum.
    static func bytes<T: Encodable>(_ value: T) -> Int {
        (try? encoder.encode(value).count) ?? Int(Int32.max)
    }

    // MARK: - Projection

    /// pi's message list as thread history, with the same rules wherever it comes from (pi's
    /// `get_messages`, or its session file read from disk): custom messages are model-only
    /// unless their extension marked them display. A model-only completion report is the
    /// usual case), and child reports ("Child native-… (worker): complete … Session: …") restate
    /// the card and ledger, which own that information here (the TUI still shows them). pi keeps
    /// a call's arguments and start on the assistant's toolCall block; the toolResult row is
    /// what the thread shows, so both are handed across by call id (`HistoryProjector`). `adjust` sees each row with
    /// its message last.
    ///
    /// `sentReferences` names, by entry id, the design references' copies of each message the
    /// user sent in this thread (`ThreadOriginStore`): only those messages show their references
    /// as chips; any other fence shows as text.
    static func projectHistory(
        _ messages: [RPCMessage],
        sentReferences: [String: [String]] = [:],
        images: [String: ThreadImages.Meta] = [:],
        adjust: (inout NativeThreadMessage, RPCMessage) -> Void = { _, _ in }
    ) -> [NativeThreadMessage] {
        var projector = HistoryProjector()
        return projector.append(chronological(messages), sentReferences: sentReferences, images: images, adjust: adjust)
    }

    /// The messages history shows, in order, each with the entry id history gives it. The one place that decides which messages
    /// are hidden and how the rest are numbered (`HistoryProjector`): `projectHistory` and `ThreadImages.table` both read it, so an
    /// image id the snapshot offered always names its own message's image (a hidden message with a repeated timestamp cannot shift
    /// the numbers).
    static func shownHistory(_ messages: [RPCMessage]) -> [(entryID: String, message: RPCMessage)] {
        HistoryProjector().shown(chronological(messages))
    }

    /// Native metadata keeps invocation order and arguments; our display-only details keep
    /// bounded output. Missing output in an older session is not an empty successful result.
    static func nestedRows(_ message: RPCMessage, parentEntryID: String,
                           adjust: (inout NativeThreadMessage, RPCMessage) -> Void = { _, _ in }) -> [NativeThreadMessage] {
        guard message.role == "toolResult", let nested = message.nestedCalls else { return [] }
        let details = message.details?["calls"]?.arrayValue ?? []
        let saved = Dictionary(details.prefix(256).compactMap { value -> (String, JSONValue)? in
            value["id"]?.stringValue.map { ($0, value) }
        }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        return nested.calls.compactMap { call in
            guard !call.id.isEmpty, !call.name.isEmpty, call.id != message.toolCallId, seen.insert(call.id).inserted else { return nil }
            let detail = saved[call.id]
            let stopped = call.status == "unfinished" || detail?["status"]?.stringValue == "cancelled"
            var text = detail?["output"]?.stringValue ?? call.error ?? "Pi did not save this nested call's output."
            if detail?["outputTruncated"]?.boolValue == true {
                text += "\nOutput excerpt limited to 8,192 characters per call and 32,768 per script. Remaining output was not saved."
            }
            if call.argumentsBytes != nil { text += "\nPi omitted this call's arguments because they exceeded its metadata limit." }
            var raw = RPCMessage(role: "toolResult", content: text.isEmpty ? [] : [.text(text)], toolName: call.name,
                                 toolCallId: call.id, isError: call.status == "error", stopReason: stopped ? "aborted" : "complete",
                                 timestamp: detail?["timestamp"]?.doubleValue)
            if call.name == "design_show", call.status == "ok", !stopped {
                raw.designBoard = NativeThreadMessage.designBoard(toolName: call.name, details: detail, isError: false)
            }
            var row = project(entryID: "\(parentEntryID):nested:\(call.id)", message: raw, args: call.arguments)
            row.startedAt = detail?["startedAt"]?.doubleValue
            adjust(&row, raw)
            return row
        }
    }

    /// When a dialog pi opened with `timeout` (ms) stops showing; nil for none. An extension
    /// passes any number, and one past `Int.max` milliseconds waits as long as Dispatch can.
    static func dialogTimeout(_ timeout: Double?) -> DispatchTimeInterval? {
        guard let timeout, timeout > 0, let milliseconds = Int(reportedCount: timeout) else { return nil }
        return .milliseconds(milliseconds)
    }

    /// pi's millisecond timestamp as an entry id writes it; nil for one no `Int64` holds.
    static func millisecondKey(_ time: Double) -> Int64? {
        Int64(exactly: time.rounded(.towardZero))
    }

    /// A history entry's id names the message, never its place in pi's list, so a message keeps
    /// its id across refreshes and when it is read from pi's session file before pi answers
    /// (history pages start at different places). A tool result is its call ("t:<call id>");
    /// anything else with pi's millisecond timestamp is "<role>:<ms>", a repeat of that within
    /// the list becoming "#<n>"; a message without a timestamp (never from pi itself) keeps its
    /// position ("m:<index>").
    static func historyEntryID(_ message: RPCMessage, index: Int, seen: inout [String: Int]) -> String {
        guard let key = historyEntryKey(message) else { return "m:\(index)" }
        let repeats = seen[key, default: 0]
        seen[key] = repeats + 1
        return historyEntryID(key: key, repeats: repeats)
    }

    /// What an entry id is made of before its repeat: nil for a message without a timestamp, which history numbers by place.
    static func historyEntryKey(_ message: RPCMessage) -> String? {
        if message.role == "toolResult", let call = message.toolCallId, !call.isEmpty {
            return "t:\(call)"
        } else if let time = message.timestamp.flatMap(millisecondKey) {
            return "\(message.role.isEmpty ? "custom" : message.role):\(time)"
        }
        return nil
    }

    static func historyEntryID(key: String, repeats: Int) -> String { repeats == 0 ? key : "\(key)#\(repeats)" }

    ///
    /// A user message's design references fence comes off (its records become the message's
    /// `designReferences`) only when `sentReferences` names every copy it carries: a message the
    /// user sent in this thread. Otherwise it stays, as text.
    /// `images` is what `ThreadImages.table(for:)` read of the history this message is in, keyed by entry and position. The projection only
    /// looks an image up: it never decodes or hashes one (it runs on the thread's queue), and an image with no entry, as in a live row, whose
    /// id history does not yet number, is named by nothing and stays the "Image" chip until the history is read again.
    static func project(entryID: String, message: RPCMessage, args: JSONValue? = nil, sentReferences: [String]? = nil,
                        images: [String: ThreadImages.Meta] = [:], thinking: [Int: String] = [:], running: Bool = false) -> NativeThreadMessage {
        // Bound tool excerpts, not conversation text. Pi expands prompt templates and skills
        // before returning user messages, so even a short send can produce a very long row.
        let bounded = message.role == "toolResult"
        var remaining = bounded ? (message.toolName == "project_plan" ? 128 * 1024 : textLimit) : Int.max
        var truncated = false
        func clip(_ value: String) -> String {
            let bytes = value.utf8.count
            if bytes <= remaining {
                remaining -= bytes
                return value
            }
            truncated = true
            let text = clippedText(value, limit: remaining)
            remaining = 0
            return text
        }
        // A command's exit code, error and test totals are its last lines: cut its middle, not its end.
        let shell = bounded && runsCommands(message.toolName ?? "")
        func clipOutput(_ value: String) -> String {
            guard shell else { return clip(value) }
            // A running call draws only its newest lines; a small tail also keeps each update cheap.
            let limit = running ? min(remaining, runningOutputBytes) : remaining
            guard value.utf8.count > limit else { return clip(value) }
            truncated = true
            remaining = 0
            return running ? clippedTail(value, limit: limit) : clippedMiddle(value, limit: limit)
        }
        var result = NativeThreadMessage(entryID: entryID, role: message.role.isEmpty ? "custom" : message.role, blocks: [], customType: message.customType)
        result.projectAction = message.projectAction
        result.designBoard = message.designBoard
        result.projectInput = message.shepherdInput
        if message.role == "custom", message.customType == "shepherd.hook" { result.hook = NativeHookRecord(details: message.details) }
        if let toolName = message.toolName { result.toolName = clip(toolName) }
        if let toolCallID = message.toolCallId { result.toolCallID = clip(toolCallID) }
        if let args { result.argumentsText = clip(json(Self.fitting(args, within: remaining))) }
        // A design view record the viewer's message carried is pi's to read, not the thread's.
        var fenced = message.role == "user"
        var goalDetailsAdded = false
        var imageIndex = 0
        for (blockIndex, block) in message.content.enumerated() {
            if bounded && (result.blocks.count >= 128 || remaining == 0) {
                truncated = true
                break
            }
            switch block {
            case .text(let text):
                if fenced, let comment = DesignCommentFence.parse(text), comment.fence.reply != true {
                    // A design comment: the chat draws its card.
                    result.origin = .designComment(id: comment.fence.comment)
                }
                if fenced, let markup = DesignMarkupFence.parse(text) {
                    // Pencil markup: the chat draws what the agent read.
                    result.origin = .designMarkup(strokes: markup.markup.strokes.count, notes: markup.markup.noteCount)
                }
                var shown = fenced ? DesignViewRecord.strippingFence(from: text, references: false, elements: false) : text
                if !goalDetailsAdded, message.role == "custom", message.customType == "shepherd.goal.check", let details = message.details {
                    goalDetailsAdded = true
                    if let model = details["checkedBy"]?.stringValue {
                        let label = "Checked by " + String(model.prefix(256)).replacingOccurrences(of: #"[\p{Cc}\p{Zl}\p{Zp}]"#, with: " ", options: .regularExpression)
                        if let marker = shown.range(of: "\n\nDetails:\n") { shown.insert(contentsOf: "\n" + label, at: marker.lowerBound) }
                        else { shown += "\n" + label }
                    }
                    var diagnostic: [String] = []
                    if let feedback = details["verdict"]?["reason"]?.stringValue { diagnostic.append("Evaluator feedback:\n" + feedback) }
                    if let error = details["error"]?.stringValue { diagnostic.append(error) }
                    let missing = details["missingEvidence"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    if !missing.isEmpty { diagnostic.append("Missing evidence:\n" + missing.joined(separator: "\n")) }
                    let proof = details["verdict"]?["evidence"]?.arrayValue?.compactMap { row -> String? in
                        guard let quote = row["quote"]?.stringValue else { return nil }
                        return (row["entryId"]?.stringValue.map { $0 + ": " } ?? "") + quote
                    } ?? []
                    if !proof.isEmpty { diagnostic.append("Tool evidence:\n" + proof.joined(separator: "\n")) }
                    if !diagnostic.isEmpty {
                        shown += (shown.contains("\n\nDetails:\n") ? "\n\n" : "\n\nDetails:\n") + diagnostic.joined(separator: "\n\n")
                    }
                }
                if fenced, let sentReferences, let parsed = DesignReferenceFence.parse(text),
                   let ids = DesignReferenceFence.payloadIDs(parsed.records), Set(ids).isSubset(of: sentReferences) {
                    shown = String(parsed.text)
                    result.designReferences = parsed.records.map(\.withoutFiles)
                }
                // Elements picked in the Browser: the composer and the queue draw them as chips,
                // but no board draws one on a sent bubble, so the human line stays as the words.
                if fenced, let parsed = BrowserElementFence.parse(shown) {
                    shown = String(parsed.text)
                    result.browserElements = parsed.elements.map(\.withoutHTML)
                }
                fenced = false
                result.blocks.append(NativeThreadBlock(kind: .text, text: clipOutput(shown)))
            case .thinking(let text):
                // Streamed thinking arrives raw (pi-ai ends each summary part with a blank line);
                // what a reader sees is normalized, the growing text as much as the settled one.
                result.blocks.append(NativeThreadBlock(kind: .thinking, text: clip(thinking[blockIndex] ?? RPCContentBlock.normalizedThinking(text))))
            case .image:
                // Design inspection images go to the model. Preserve indices of unrelated script images.
                if message.role == "toolResult",
                   message.toolName == "board_render" || message.toolName == "board_interact"
                    || (message.toolName == "codemode" && message.details?["inspectionImages"]?.arrayValue?.contains(.number(Double(imageIndex))) == true) {
                    imageIndex += 1
                    continue
                }
                // Metadata only, never the bytes: the client fetches them (`NativeThreadRequest.image`).
                var block = NativeThreadBlock(kind: .unsupportedImage, text: clip("[Image unavailable in native thread]"))
                if let meta = images[ThreadImages.key(entryID: entryID, index: imageIndex)] {
                    block.imageID = ThreadImages.id(entryID: entryID, index: imageIndex, meta: meta)
                    block.mimeType = meta.mimeType
                    block.width = meta.width
                    block.height = meta.height
                    block.byteCount = meta.byteCount
                }
                imageIndex += 1
                result.blocks.append(block)
            case .toolCall:
                // The tool row (name, arguments, result) is the call's surface; dumping the
                // call JSON as prose duplicated it.
                break
            case .unknown:
                break
            }
        }
        if message.nestedCalls?.complete == false {
            result.blocks.append(NativeThreadBlock(kind: .text, text: clip("Pi's nested call log is incomplete; some calls or arguments were not saved.")))
        }
        // A stopped run's "Request was aborted" says nothing its `aborted` status does not.
        if let error = message.errorMessage, !error.isEmpty, message.stopReason != "aborted" {
            result.blocks.append(NativeThreadBlock(kind: .text, text: clip(error)))
        }
        if message.stopReason == "error" {
            result.provider = message.provider.map(clip)
            result.model = message.model.map(clip)
        }
        if message.role == "compactionSummary" {
            result.compaction = NativeCompaction(phase: .done, tokensBefore: message.tokensBefore.flatMap(Int.init(reportedCount:)),
                                                 summary: message.summary.map(clip))
        }
        if let isError = message.isError { result.isError = isError }
        if let stop = message.stopReason, !stop.isEmpty { result.status = clip(stop) }
        result.timestamp = message.timestamp
        result.truncated = truncated
        return result
    }

    /// `args` that fit `limit` bytes of JSON: when they do not, each long string of the call (a `write`'s `content`) is cut to
    /// `argumentStringBytes`, so the call stays valid JSON and its short fields (the `path`, which sorts after `content`) survive; the
    /// cut `content` leaves its true line count in `contentLines`. Clipping the encoded text instead would end it mid-string and lose
    /// the path of exactly the big files an activity line and the Changes card name.
    static func fitting(_ args: JSONValue, within limit: Int) -> JSONValue {
        guard case .object(var fields) = args, json(args).utf8.count > limit else { return args }
        for (key, value) in fields {
            guard case .string(let text) = value, text.utf8.count > argumentStringBytes else { continue }
            fields[key] = .string(clippedText(text, limit: argumentStringBytes))
            if key == "content" {
                fields["contentLines"] = .number(Double(text.split(separator: "\n", omittingEmptySubsequences: false).count - (text.hasSuffix("\n") ? 1 : 0)))
            }
        }
        return .object(fields)
    }

    /// The most a long string argument keeps in a row that has to be clipped.
    static let argumentStringBytes = 1024

    private static let argumentEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private static func json(_ value: JSONValue) -> String {
        (try? argumentEncoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

// MARK: - Handing over to another build

/// What an update carries of a live thread to the next build of the host (`HostHandoff`): what the engine is in the middle of
/// saying and what this host holds for it. The conversation itself is not here: the next build reads it from the engine, which
/// never stopped, exactly as a bootstrap does. Every field is optional, so a build that adds one still takes an older build's
/// threads.
extension RPCThreadState {
    struct Handoff: Codable {
        struct Row: Codable {
            var kind: LiveItem.Kind
            var value: NativeThreadMessage
            var raw: RPCMessage?
            var ended: Bool
        }
        struct Span: Codable { var start: Double; var end: Double? }
        struct Asking: Codable { var id: String; var reason: String? }
        struct Widget: Codable { var id: String; var value: NativeThreadWidget }
        struct Deleted: Codable { var item: QueueItem; var index: Int }
        struct Input: Codable { var id: UUID; var input: NativeProjectInput }
        /// A send this host already took: the same operation asked again after the update still answers the same.
        struct Taken: Codable { var id: String; var fingerprint: Data; var result: NativeThreadResult }

        // The run.
        var running: Bool?
        var supportsConsultations: Bool?
        var hookStatus: String?
        var retry: NativeThreadRetry?
        var compactingRun: NativeCompactionRun?
        var compactionNotes: [CompactionNote]?
        var runFailed: Bool?
        var runError: String?
        var turnDiskFailure: String?
        var stopRequested: Bool?
        var stoppedCalls: Set<String>?
        var stoppedReplies: Set<Double>?
        var stalledReplies: [Double: String]?
        var stallMessage: String?
        var fileCalls: Set<String>?
        var runningTools: Set<String>?
        var runningCommands: Set<String>?
        var backgroundWork: String?
        var backgroundSince: Double?
        var backgroundTasks: [RPCBackgroundTask]?
        var movesTo: String?
        var turnSequence: Int?
        var automationTurnIDs: Set<UUID>?
        var actualTurnSettled: Bool?
        var reviewCandidate: RPCMessage?
        var reviewDispatch: ReviewDispatch?
        /// The suggested prompt, and the turn it was asked for: the next build shows it and asks for no other.
        var suggestedPrompt: String?
        var suggestedTurn: Int?
        var doneHeld: Bool?
        // What it is writing now.
        var live: [Row]?
        var liveLeftOut: Int?
        var sequence: Int?
        var currentAssistant: Int?
        var streamingThinking: [Int: StreamingThinking]?
        var streamingCalls: [String: StreamingToolArguments]?
        var toolStarts: [String: Double]?
        var toolParents: [String: String]?
        var thinkingSpans: [Int: Span]?
        var thinkingByTimestamp: [Double: Double]?
        var timingByTimestamp: [Double: NativeResponseTiming]?
        var request: NativeResponseTiming?
        var requestSeq: Int?
        var requestKey: Int?
        // What it asks and shows.
        var dialogs: [NativeThreadDialog]?
        var dialogReasons: [String: String]?
        var questionPictureData: [String: [String: Data]]?
        var askingCalls: [Asking]?
        var askedAt: [String: Double]?
        var widgets: [Widget]?
        var goal: NativeGoal?
        var goalsAvailable: Bool?
        var goalYields: Bool?
        var goalYieldsToMove: Bool?
        var subagents: [NativeSubagent]?
        /// pi says this only when it changes, so the next build would not hear it again.
        var childResultPending: Bool?
        var commandNotices: [CommandNotice]?
        // What waits for it.
        var items: [QueueItem]?
        var deleted: [Deleted]?
        var paused: Bool?
        var queueNotice: String?
        var mode: NativeQueueMode?
        var unboundSteers: [UUID]?
        var piSteering: [String]?
        var piFollowUp: [String]?
        var unknownQueueChildren: Set<UUID>?
        var operations: [Taken]?
        var operationsByEntry: [String: UUID]?
        var projectInputMark: String?
        var projectInputs: [Input]?
        var projectResultDeliveryID: UUID?
        var parentInputWaiting: Bool?
        var lastInputFromPerson: Bool?
        var pushRunArmed: Bool?
        var pushAwaitingStart: Bool?
        var pushQuestion: String?
        var inputOutcomeUnknown: Bool?
        // A turn an earlier restart is still recovering.
        var recoveryAttempts: Int?
        var recoveryDispatchID: UUID?
        var recoveryToken: String?
        var recoveryFence: String?
        var recoveryResumePending: Bool?
        var serviceTier: ServiceTier?
    }

    /// Why this thread can't be handed over right now, nil when it can: a message on its way to the engine, a stop being
    /// answered, a turn being captured. Each settles in moments. A question left open, a queue, a steer the engine has not
    /// read, a running tool or helper is no blocker: those are carried. Must run under the session's queue hierarchy.
    var handoffBlocker: String? {
        if startup != nil { return "starting" }
        // An engine that never became ready is handed over as it is, and asked again by the next build.
        guard bootstrapFailure == nil else { return nil }
        if !isServable || !openingPrompts.isEmpty || !stagingOpenings.isEmpty { return "starting" }
        if restoringRecovery, recoveryAtLaunch != nil { return "resuming after a restart" }
        if awaitingSaveRetry || inputActive || !waitingInputs.isEmpty || !dispatches.isEmpty || !preparingPrompts.isEmpty || steersInFlight > 0
            || settleAwaitingSteers || !sendingDesignPayloads.isEmpty || startingQueueChild != nil || !commandWindows.isEmpty {
            return "taking a message"
        }
        if retryDispatch != nil || recoveryPending != nil || !recoveryPreparations.isEmpty || recoveryWritePending { return "continuing" }
        if interrupting != nil || interruptAbortPending { return "stopping its turn" }
        if settleCapture != nil || sendAfterCapture != nil { return "recording its turn" }
        if goalCommand != nil || pendingGoalPolicy != nil || pendingGoalDisable { return "changing its goal" }
        return pendingOriginChanges.isEmpty ? nil : "saving where its messages came from"
    }

    /// Must run under the session's queue hierarchy, in the queue turn that ends in `execve`.
    var handoff: Handoff {
        var out = Handoff()
        out.projectInputMark = projectInputMark
        guard bootstrapFailure == nil else { return out }
        out.running = running
        out.supportsConsultations = supportsConsultations
        out.hookStatus = hookStatus
        out.retry = retry
        out.compactingRun = compactingRun
        out.compactionNotes = compactionNotes
        out.runFailed = runFailed
        out.runError = runError
        out.turnDiskFailure = turnDiskFailure
        out.stopRequested = stopRequested
        out.stoppedCalls = stoppedCalls
        out.stoppedReplies = stoppedReplies
        out.stalledReplies = stalledReplies
        out.stallMessage = stallMessage
        out.fileCalls = fileCalls
        out.runningTools = runningTools
        out.runningCommands = runningCommands
        out.backgroundWork = backgroundWork
        out.backgroundSince = backgroundSince
        out.backgroundTasks = backgroundTasks
        out.movesTo = movesTo
        out.turnSequence = turnSequence
        out.automationTurnIDs = automationTurnIDs.isEmpty ? nil : automationTurnIDs
        out.actualTurnSettled = actualTurnSettled
        out.reviewCandidate = reviewPass.candidate
        out.reviewDispatch = reviewPass.dispatch
        out.suggestedPrompt = suggestedPrompt
        // An answer still on its way ends with this build: the next asks again.
        out.suggestedTurn = suggestionAsk == nil ? suggestedTurn : nil
        out.doneHeld = doneHeld
        out.live = live.map { Handoff.Row(kind: $0.kind, value: $0.value, raw: $0.raw, ended: $0.ended) }
        out.liveLeftOut = liveLeftOut
        out.sequence = sequence
        out.currentAssistant = currentAssistant
        out.streamingThinking = streamingThinking
        out.streamingCalls = streamingCalls
        out.toolStarts = toolStarts
        out.toolParents = toolParents
        out.thinkingSpans = thinkingSpans.mapValues { Handoff.Span(start: $0.start, end: $0.end) }
        out.thinkingByTimestamp = thinkingByTimestamp
        out.timingByTimestamp = timingByTimestamp
        out.request = request
        out.requestSeq = requestSeq
        out.requestKey = requestKey
        out.dialogs = dialogs.filter { consultationAnswers[$0.id] == nil }
        out.dialogReasons = dialogReasons
        out.questionPictureData = questionPictureData.filter { consultationAnswers[$0.key] == nil }
        out.askingCalls = askingCalls.map { Handoff.Asking(id: $0.id, reason: $0.reason) }
        out.askedAt = askedAt.filter { consultationAnswers[$0.key] == nil }
        out.widgets = widgets.map { Handoff.Widget(id: $0.id, value: $0.value) }
        out.goal = goal
        out.goalsAvailable = goalsAvailable
        out.goalYields = goalYieldGeneration == generation
        out.goalYieldsToMove = goalYieldsToMove
        out.subagents = subagents
        out.childResultPending = childResultPending
        out.commandNotices = commandNotices
        out.items = items
        out.deleted = deleted.map { Handoff.Deleted(item: $0.item, index: $0.index) }
        out.paused = paused
        out.queueNotice = queueNotice
        out.mode = modeOverride
        out.unboundSteers = unboundSteers
        out.piSteering = piSteering
        out.piFollowUp = piFollowUp
        out.unknownQueueChildren = unknownQueueChildren
        out.operations = operations.compactMap { entry in
            entry.operation.result.map { Handoff.Taken(id: entry.id, fingerprint: entry.operation.fingerprint, result: $0) }
        }
        out.operationsByEntry = operationsByEntry
        out.projectInputs = projectInputs.map { Handoff.Input(id: $0.id, input: $0.input) }
        out.projectResultDeliveryID = projectResultDeliveryID
        out.parentInputWaiting = parentInputWaiting
        out.lastInputFromPerson = lastInputFromPerson
        out.pushRunArmed = pushRunArmed
        out.pushAwaitingStart = pushAwaitingStart
        out.pushQuestion = pushQuestion
        out.inputOutcomeUnknown = inputOutcomeUnknown
        out.recoveryAttempts = recoveryAttempts
        out.recoveryDispatchID = recoveryDispatchID
        out.recoveryToken = recoveryToken
        out.recoveryFence = recoveryFence
        out.recoveryResumePending = recoveryResumePending
        out.serviceTier = serviceTier
        return out
    }

    /// Takes up where the previous build stood, before the bootstrap reads the conversation: the engine's next event continues
    /// the reply it was writing. Must run before the session is read (`RPCSession.start`).
    func adopt(_ saved: Handoff) {
        // Nothing here is a restart: no turn is resumed and no message sent again.
        restoringRecovery = false
        recoveryAtLaunch = nil
        projectInputMark = saved.projectInputMark
        supportsConsultations = saved.supportsConsultations ?? false
        running = saved.running ?? false
        backgroundWork = saved.backgroundWork
        backgroundSince = saved.backgroundSince
        backgroundTasks = saved.backgroundTasks ?? []
        movesTo = saved.movesTo
        hookStatus = saved.hookStatus
        retry = saved.retry
        compactingRun = saved.compactingRun
        compactionNotes = saved.compactionNotes ?? []
        runFailed = saved.runFailed ?? false
        runError = saved.runError
        turnDiskFailure = saved.turnDiskFailure
        stopRequested = saved.stopRequested ?? false
        stoppedCalls = saved.stoppedCalls ?? []
        stoppedReplies = saved.stoppedReplies ?? []
        stalledReplies = saved.stalledReplies ?? [:]
        stallMessage = saved.stallMessage
        fileCalls = saved.fileCalls ?? []
        runningTools = saved.runningTools ?? []
        runningCommands = saved.runningCommands ?? []
        turnSequence = saved.turnSequence ?? 0
        automationTurnIDs = saved.automationTurnIDs ?? []
        actualTurnSettled = saved.actualTurnSettled ?? false
        reviewPass = ReviewPass(dispatch: saved.reviewDispatch)
        if let candidate = saved.reviewCandidate { reviewPass.observe(candidate) }
        suggestedPrompt = saved.suggestedPrompt
        suggestedTurn = saved.suggestedTurn ?? 0
        doneHeld = saved.doneHeld ?? false
        live = (saved.live ?? []).map { LiveItem(kind: $0.kind, value: $0.value, raw: $0.raw, ended: $0.ended) }
        liveLeftOut = saved.liveLeftOut ?? 0
        sequence = saved.sequence ?? 0
        currentAssistant = saved.currentAssistant
        streamingThinking = saved.streamingThinking ?? [:]
        streamingCalls = saved.streamingCalls ?? [:]
        toolStarts = saved.toolStarts ?? [:]
        toolParents = saved.toolParents ?? [:]
        toolParentOrder = Array(toolParents.keys)
        thinkingSpans = (saved.thinkingSpans ?? [:]).mapValues { ($0.start, $0.end) }
        thinkingByTimestamp = saved.thinkingByTimestamp ?? [:]
        timingByTimestamp = saved.timingByTimestamp ?? [:]
        request = saved.request
        requestSeq = saved.requestSeq
        requestKey = saved.requestKey
        askingCalls = (saved.askingCalls ?? []).map { ($0.id, $0.reason) }
        askedAt = saved.askedAt ?? [:]
        // Set ahead of the dialogs they belong to, which prune what no open dialog has.
        questionPictureData = saved.questionPictureData ?? [:]
        dialogReasons = saved.dialogReasons ?? [:]
        dialogs = saved.dialogs ?? []
        for dialog in dialogs {
            guard case .milliseconds(let bound)? = Self.dialogTimeout(dialog.timeout) else { continue }
            let waited = Date().timeIntervalSince1970 * 1000 - (askedAt[dialog.id] ?? 0)
            expireDialog(dialog.id, after: .milliseconds(max(0, bound - (Int(reportedCount: waited) ?? 0))))
        }
        widgets = (saved.widgets ?? []).map { ($0.id, $0.value) }
        goal = saved.goal
        goalsAvailable = saved.goalsAvailable ?? false
        goalYieldGeneration = saved.goalYields == true ? generation : nil
        goalYieldsToMove = saved.goalYieldsToMove ?? false
        subagents = saved.subagents ?? []
        childResultPending = saved.childResultPending ?? false
        commandNotices = saved.commandNotices ?? []
        items = saved.items ?? []
        deleted = (saved.deleted ?? []).map { ($0.item, $0.index) }
        if deleted.contains(where: { !$0.item.designPayloads.isEmpty }) { scheduleDesignPayloadWithdrawal() }
        paused = saved.paused ?? false
        queueNotice = saved.queueNotice
        modeOverride = saved.mode
        unboundSteers = saved.unboundSteers ?? []
        piSteering = saved.piSteering ?? []
        piFollowUp = saved.piFollowUp ?? []
        unknownQueueChildren = saved.unknownQueueChildren ?? []
        operations = (saved.operations ?? []).map { taken in
            let operation = Operation(fingerprint: taken.fingerprint)
            operation.result = taken.result
            return (taken.id, operation)
        }
        operationsByEntry = saved.operationsByEntry ?? [:]
        projectInputs = (saved.projectInputs ?? []).map { ($0.id, $0.input) }
        projectResultDeliveryID = saved.projectResultDeliveryID
        parentInputWaiting = saved.parentInputWaiting
        lastInputFromPerson = saved.lastInputFromPerson
        pushRunArmed = saved.pushRunArmed ?? false
        pushAwaitingStart = saved.pushAwaitingStart ?? false
        pushQuestion = saved.pushQuestion
        inputOutcomeUnknown = saved.inputOutcomeUnknown ?? false
        recoveryAttempts = saved.recoveryAttempts ?? 0
        recoveryDispatchID = saved.recoveryDispatchID
        recoveryToken = saved.recoveryToken
        recoveryFence = saved.recoveryFence
        recoveryResumePending = saved.recoveryResumePending ?? false
        serviceTier = saved.serviceTier ?? .standard
        if !runningCommands.isEmpty { onCommandActivity?(true) }
        // An older build left rows running in a settled thread: they end as they are read.
        if running { watchForStall() } else { endUnfinishedWork() }
    }
}

/// A turn's edges, as the Changes engine hears them.
enum TurnEvent: Equatable {
    /// pi started a run.
    case started
    /// A user message joined the thread (the first one names the turn).
    case message(timestamp: Double?, text: String)
    /// pi's run settled.
    case settled
    /// An `edit` or `write` call began on `path`, as pi was given it. Nested calls count.
    case callStarted(id: String, path: String)
    /// That call ended; a failed or stopped one is not `ok`.
    case callEnded(id: String, ok: Bool)
}
