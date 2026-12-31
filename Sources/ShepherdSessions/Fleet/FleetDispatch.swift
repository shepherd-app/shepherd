import CryptoKit
import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The branch names dispatches have chosen and not yet made (`FleetDispatch.claimedBranches`).
final class FleetBranchClaims: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []

    /// Chooses a name with `pick` (given the names already claimed) and claims it, as one step.
    func claim(_ pick: (Set<String>) -> String) -> String {
        lock.withLock {
            let name = pick(names)
            names.insert(name)
            return name
        }
    }

    func release(_ name: String) { lock.withLock { _ = names.remove(name) } }
}

/// A number read from any thread.
final class FleetCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The agents doing something now, readable from any thread (`FleetPressureSample.commandAgents`).
final class FleetAgentSet: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Set<AgentID> = []
    var members: Set<AgentID> { lock.withLock { stored } }
    func set(_ id: AgentID, _ present: Bool) {
        lock.withLock { if present { stored.insert(id) } else { stored.remove(id) } }
    }
}

/// A cancel on its way: the dispatch, and the Mac being told.
struct FleetCancel: Hashable {
    var id: UUID
    var host: UUID
}

/// A dispatch the host refused, with the code a thread (or the log) reads.
struct FleetDispatchRefusal: Error, Equatable {
    var code: String
    var message: String
    var detail: String?
}

struct FleetCloseProcesses: Sendable {
    let sessionsStopped: Bool
    let sweep: ThreadProcessSweep.Report?

    // After a host restart there may be no launch marker. Keep the pre-sweep cleanup
    // criteria in that case; an attempted but incomplete sweep still blocks file cleanup.
    var allowsBuildCleanup: Bool { sessionsStopped && sweep?.complete != false }
    var summary: String {
        let sessions = sessionsStopped ? "Tracked sessions stopped." : "Could not confirm tracked session exit."
        return sessions + " " + (sweep?.summary ?? "No process ownership marker available; escaped processes were not checked.")
    }
}

/// What the dispatch engine needs of the server that hosts it: the threads, the settings, and how to
/// start, stop and message a thread. Closures, so the engine holds no reference to the server.
struct FleetDispatchHost: @unchecked Sendable {
    /// The workspace as the server holds it (any thread).
    var state: @Sendable () -> ShepherdState = { ShepherdState() }
    /// The fleet policy settings the app last reported (`fleetThreadsCanSend`, `fleetThreadCap`, the weights).
    var settings: @Sendable () -> HostSettings? = { nil }
    /// Delivers `text` to a thread as a task (`pushMessage`): false when its pi isn't connected.
    var wakeParent: @Sendable (AgentID, String, UUID, NativeAgentMessage?) async -> Bool = { _, _, _, _ in false }
    /// The model a thread takes when it names none ("anthropic/claude-x"), for the provider whose limit holds it; nil when pi has none set.
    var defaultModel: @Sendable () -> String? = { nil }
    /// Starts a thread as a client's create does (`SessionServer.startFleetThread`): its model is resolved against what this Mac can
    /// start now, with no default harness, and what its engine does next is the start's own to say (`FleetStartedThread.startup`).
    var createThread: @Sendable (RemoteCreateAgentRequest) async -> Result<FleetStartedThread, FleetStartFailure> = { _ in
        .failure(FleetStartFailure(message: "host cannot create threads"))
    }
    /// Whether a thread on `model` (its harness named or not) at `thinking` could start here now, before anything is built for it: nil,
    /// or why not (`SessionServer.resolveLaunch`). Nothing is started.
    var admit: @Sendable (_ model: String, _ thinking: String?) async -> LaunchInventory.Problem? = { _, _ in nil }
    /// Sends a thread just started its first message with design pieces (`DesignReference.string`), resolved against this Mac's designs, once
    /// its pi serves, as a person's send with them is. Throws why they didn't go.
    var sendDesignReferences: @Sendable (AgentID, String, [String]) async throws -> Void = { _, _, _ in
        throw RemoteCreateAgentError("This Mac can't send design pieces to its threads.")
    }
    /// Stops a thread's turn, as Stop does (server queue).
    var stopThread: @Sendable (AgentID) -> Void = { _ in }
    var terminateThread: @Sendable (AgentID) -> Void = { _ in }
    /// Private launch evidence for ordinary local stops. Inspection never signals; completion runs on the server queue.
    var localStopMarkers: @Sendable (FleetDispatchRecord) -> Set<String>? = { _ in nil }
    var confirmLocalExit: @Sendable (FleetDispatchRecord, Set<String>, @escaping @Sendable (Bool) -> Void) -> Void = { _, _, done in done(false) }
    var stopWorker: @Sendable (FleetDispatch.WorkerLaunch) -> Task<Bool, Never> = { _ in Task { false } }
    var closeThread: @Sendable (AgentID, UUID) async throws -> FleetCloseProcesses = { _, _ in .init(sessionsStopped: false, sweep: nil) }
    enum MessageResult { case accepted, starting, refused }
    /// Tries the native send once. A starting thread has accepted nothing.
    var messageThread: @Sendable (AgentID, String, NativeThreadDelivery) async -> MessageResult = { _, _, _ in .refused }
    /// Server queue. Answers with the name Pi confirmed, or the same refusal as a local rename.
    var renameThread: @Sendable (AgentID, String, @escaping (Result<String, FleetDispatchRefusal>) -> Void) -> Void = { _, _, reply in
        reply(.failure(.init(code: "not_running", message: "This Mac can't rename threads right now.")))
    }
    /// What a thread is doing (server queue); nil when it is gone. Does not read its transcript.
    var threadFacts: @Sendable (AgentID) -> FleetThreadFacts? = { _ in nil }
    /// The text of the last assistant message, read only when a run ends (server queue).
    var threadResult: @Sendable (AgentID) -> String? = { _ in nil }
    /// The folders that may hold a checkout of a repository: this Mac's spaces, the main checkout of each thread's worktree, what the
    /// content index reads and where spaces were bound before (server queue).
    var repoPlaces: @Sendable () -> [FleetRepoFinder.Place] = { [] }
    /// Puts a checkout in the workspace as a space (server queue): the one already at that path, else a new one. Nil when it couldn't.
    var bindSpace: @Sendable (FleetSpaceBinding) -> Space? = { _ in nil }
    var asksBeforeDispatch: @Sendable (Agent, ShepherdState) -> Bool = { _, _ in true }
    var workerModels: @Sendable () -> ModelListing? = { nil }
    /// Threads that run without a person (automation runs): they stay where they are (server queue).
    var unattended: @Sendable () -> Set<AgentID> = { [] }
    /// A move's source (server queue): the thread's pi session, its conversation file and the folder pi runs in. Nil when it isn't a thread here.
    var moveSource: @Sendable (AgentID) -> FleetMoveSource? = { _ in nil }
    /// The messages waiting in a thread's queue (server queue).
    var queuedMessages: @Sendable (AgentID) -> FleetQueuedMessages = { _ in FleetQueuedMessages() }
    /// Stops a thread's pi but not its agent, for a move, and returns once it has stopped.
    var stopPiForMove: @Sendable (AgentID) async -> Void = { _ in }
    /// Writes a move's tombstone (`Agent.movedTo`) and closes the thread's terminals, as one step that is saved before it returns (server
    /// queue). False when the workspace couldn't be saved, and then nothing changed.
    var tombstone: @Sendable (AgentID, MovedTo) -> Bool = { _, _ in false }
    /// Takes the tombstone of `moveID` away again, when the other Mac answered that it started no thread (server queue).
    var untombstone: @Sendable (AgentID, UUID) -> Bool = { _, _ in false }
}

/// A thread this Mac made for a dispatch or a move (`FleetDispatchHost.createThread`).
struct FleetStartedThread: Sendable {
    var agentID: AgentID
    /// What this start of its engine does, in order, ending with how it ended (`AgentStartupReceipt.updates`). Nil for a thread that
    /// keeps its place with no engine started (`refused`), and for a moved one, which is its new Mac's from the hand over.
    var startup: AsyncStream<AgentStartupReceipt.Status>?
    /// The engine process `startup` speaks for: a later start of the same thread (Retry) is another.
    var sessionID: SessionID?
    /// The thread was made and its engine couldn't be started: it waits on this Mac for Retry, and this is why.
    var refused: String?
}

/// No thread was made (`FleetDispatchHost.createThread`).
struct FleetStartFailure: Error, Sendable {
    var message: String
    /// This Mac can't start the model that was asked for, as its own check says: never answered by starting another.
    var problem: LaunchInventory.Problem?
}

/// A checkout a dispatch is to work in, as a space (`FleetDispatchHost.bindSpace`).
struct FleetSpaceBinding: Sendable {
    /// The fleet's space for the repository, when the sender named one: the checkout binds to it, so it is one space on every Mac.
    var id: SpaceID?
    var name: String
    var path: String
    var repoKey: String
    var worktreeBase: String?
}

/// A dispatched thread as the host that runs it reads it.
struct FleetThreadFacts: Sendable {
    var status: AgentStatus
    var waitingOn: String?
    var lastThreadEventAt: Double?
    var completedAt: Double?
    var worktree: String?
    var failure: TurnFailure?
    /// The bound pi already exited; retained by the host even if Fleet had no run to notify yet.
    var stopProblem: NativeStartProblem? = nil
    /// The thread serves in this process (its conversation is read), so its last message can be read.
    var served = true
    /// Its turn ended to wait on background helpers (`SessionServer+Helpers.swift`).
    var waitingOnHelpers = false
    /// Its bound session is actually alive right now. Distinct from `served`: a dead session can still read servable.
    var alive = true
    var sessionID: SessionID? = nil
}

/// Dispatch (`fleet.dispatch.v1`): a thread on this Mac sends work to another, which makes a fresh
/// worktree at the pinned commit and runs a thread there; the result comes back as a task for the
/// parent. Every piece of state belongs to the server queue. One engine plays both sides: the sender's
/// records (`dispatches.json`) and the receiver's (`dispatches-inbound.json`, the idempotency index).
///
/// A dispatch to this very Mac is the same path with the link replaced by a direct call, so Auto can
/// keep work here when no other Mac has more room. Nothing here re-sends by itself after a restart
/// (docs/rules.md, Features that act on their own): unplaced records come back held.
final class FleetDispatch: @unchecked Sendable {
    struct Inbound: Codable, Hashable {
        var record: FleetDispatchRecord
        /// The thread's next settled turn is a result to send back.
        var expectsResult = true
        /// The lead saved this delivering receipt before our .done transition.
        var acknowledgedWorkerRevision: UInt64?
        /// Receiver-private binding: never send a checkout path back to the lead.
        var workerProjectPath: String?
        /// Fences branch facts gathered off-queue against a new run taking their place.
        var finishingRun: UUID?
        /// The thread has worked since the dispatch started or was last messaged.
        var startedWorking = false
        /// What the sender hasn't been told of.
        var unsent = false
        /// The Mac's own folder for the thread's worktree, for reading branch facts.
        var worktree: String?
        /// Known build-output folders that did not exist before the dispatched thread started.
        var cleanupCandidates: [String]?
        var acceptedAt: Double = 0
        /// The folder a clone for this dispatch is being made in (made by it, so it is the one thing a restart may remove).
        var cloneDirectory: String?
        /// A move (`kind == .move`): the thread it brings, its conversation (a content kept with the snapshot's), the space whose checkout the
        /// worktree was built in and whether it made the fleet ref. Kept across a restart: the sender decides what becomes of it.
        var handoff: FleetMoveHandoff?
        var transcript: FleetBlobRef?
        var spaceID: SpaceID?
        var madeRef = false
        /// The sender let this try go (`cancel`): a later create of the same dispatch is a new one.
        var cancelledBySender = false
        /// Local only, never sent on the wire or used to authorize signals. Frozen before the receiver records cancellation.
        var localStopMarkers: Set<String>?
        /// Local only. Its pre-crash launch markers are gone (cold-restart orphan): exit can never be proven,
        /// so a Stop must retain forever rather than settle or substitute a later session's markers.
        var localStopUnprovable = false
        var workerLaunch: WorkerLaunch?
        var workerStop: WorkerStop?
    }

    let queue: DispatchQueue
    let hostID: UUID
    let clock: @Sendable () -> Date
    var host = FleetDispatchHost()
    /// Whether this host took over from the build before it, so the agents' turns go on (`SessionServer.tookOver`).
    var tookOver = false
    /// After a take-over, how long a move waiting for its turn also waits for its Mac's link.
    var linksDueBy: ContinuousClock.Instant?
    /// Receiver's available capacity on the local volume holding Shepherd's worktrees.
    var freeWorktreeBytes: @Sendable (String) -> UInt64? = { path in
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.uint64Value
    }
    static let worktreeDiskFloor: UInt64 = 20 << 30
    /// This Mac's name as other Macs see it.
    var hostName: () -> String = { "This Mac" }
    /// The paired Macs: id, name, whether the link is up.
    var peers: () -> [(hostID: UUID, name: String, connected: Bool)] = { [] }
    /// The connected link to a Mac.
    var client: (UUID) -> RemoteHostClient? = { _ in nil }
    var pressure: FleetPressure
    /// Server queue: the Fleet page should read again.
    var onChange: (() -> Void)?
    /// Server queue: a thread that was there to fix something on the Mac `hostID` ended (`FleetDispatchRecord.fixes`).
    var onFixEnded: ((UUID) -> Void)?
    /// Fix dispatches whose end has been told of.
    var fixesEnded: Set<UUID> = []
    var onWorker: ((AgentID, UUID) -> Void)?
    var workerNotifications: [UUID: WorkerNotice] = [:]
    var workerReceipts: [UUID: FleetDispatchRecord] = [:]
    var hasAnswerViewer: () -> Bool = { false }
    var servesWorkerFacts: () -> Bool = { false }
    var verifyReviewOpen: @Sendable (OrchestratorRevision, Space) async -> Bool = { _, _ in false }
    var workerThread: (AgentID) -> RPCThreadState? = { _ in nil }
    var pendingViews: Set<UUID> = []
    var pendingReviewFacts: Set<UUID> = []
    var workerTickets: [UUID: ViewerTicket] = [:]
    var consultations: [UUID: PendingConsultation] = [:]
    var workerTransport: @Sendable (RemoteHostClient, FleetWorkerCall) async throws -> WorkerView = { try await $0.fleetWorker($1) }
    var workerHistory: () -> FleetReliability.History = { .init() }
    var orchestratorReservations: [UUID: UUID] = [:]
    /// Server queue: a loop step this Mac placed changed (where it runs, how it ended, its report): its loop moves its cycle.
    var onLoopStep: ((FleetDispatchRecord) -> Void)?
    /// What each loop step's loop was last told (`loopStepSignature`), so each change is told once.
    var loopStepsTold: [UUID: String] = [:]

    let directory: URL
    var outbound: [UUID: FleetDispatchRecord] = [:]
    var inbound: [UUID: Inbound] = [:]
    // A retired worker UUID is deny-only for every caller, even a create stripped of
    // worker fields. No task, result, or authority to read/control a thread survives.
    private(set) var retiredWitness: UUID?
    private(set) var inboundReadable = true
    var retiredIndexReadable = true
    var receiverReadable: Bool { inboundReadable && retiredIndexReadable }
    static let retiredFile = "dispatches-retired-workers.json"

    /// Serializes all runtime receiver SQLite reads and writes off the server queue.
    let historyQueue = DispatchQueue(label: "shepherd.fleet.dispatch-history")
    /// Test hook invoked on `historyQueue` before a lookup or retirement step.
    var beforeHistoryStep: (@Sendable (String) -> Void)?

    struct PendingCreate {
        let create: FleetDispatchCreate
        let sender: UUID
        let reply: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void
        var cancelled = false
        var cancelReplies: [(Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void] = []
        var queuedCreates: [(create: FleetDispatchCreate, sender: UUID, reply: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)] = []
        var queuedControls: [(control: FleetDispatchControl, sender: UUID, reply: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)] = []
    }

    var pendingCreates: [UUID: PendingCreate] = [:]
    var retiringWorkerIDs: Set<UUID> = []
    private var pendingRetirements: [UUID] = []
    private var retirementInFlight = false

    private func retiredIndex() throws -> DispatchHistory? {
        guard let retiredWitness else { return nil }
        let index = try DispatchHistory(in: directory, create: false)
        guard try index.lookup(retiredWitness.uuidString) != nil else { throw DispatchHistory.unavailable }
        return index
    }

    func createFence(_ create: FleetDispatchCreate) -> FleetDispatchRefusal? {
        guard inboundReadable, retiredIndexReadable else { return Self.writeRefusal }
        do {
            if try retiredIndex()?.lookup(create.dispatchID.uuidString) != nil { return Self.workerOwnershipRefusal }
            return nil
        } catch { return Self.writeRefusal }
    }

    /// Awaits all in-flight receiver SQLite lookups and retirements without blocking the server queue.
    func drainHistory() async {
        while true {
            await queue.run {}
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                historyQueue.async { done.resume() }
            }
            let idle = await queue.run {
                !self.retirementInFlight && self.pendingRetirements.isEmpty && self.pendingCreates.isEmpty
            }
            if idle { return }
        }
    }

    func scheduleWorkerRetirement(_ ids: [UUID]) {
        guard inboundReadable, retiredIndexReadable else { return }
        for id in ids where !retiringWorkerIDs.contains(id) && !pendingRetirements.contains(id) {
            pendingRetirements.append(id)
        }
        pumpWorkerRetirement()
    }

    private func pumpWorkerRetirement() {
        guard !stopped, !retirementInFlight, inboundReadable, retiredIndexReadable else { return }
        let batch = pendingRetirements.filter { id in
            guard let entry = inbound[id] else { return false }
            return entry.workerStop == nil && !entry.record.state.isLive && !entry.unsent && entry.record.orchestratorWork != nil
        }
        pendingRetirements.removeAll()
        guard !batch.isEmpty else { return }
        retirementInFlight = true
        retiringWorkerIDs.formUnion(batch)
        let directory = directory
        let witness = retiredWitness
        let write = writeLedger
        let hook = beforeHistoryStep
        historyQueue.async { [weak self] in
            hook?("retire")
            let outcome: Result<UUID, Error> = Result {
                guard let nextWitness = batch.last else { throw DispatchHistory.unavailable }
                if let witness {
                    let index = try DispatchHistory(in: directory, create: false)
                    guard try index.lookup(witness.uuidString) != nil else { throw DispatchHistory.unavailable }
                    try index.archive(batch.lazy.map { ($0.uuidString, 0..<0) })
                } else {
                    try DispatchHistory.archiveWorkersBootstrap(in: directory, ids: batch)
                }
                guard write(try JSONEncoder().encode(nextWitness), directory.appendingPathComponent(Self.retiredFile)) else {
                    throw DispatchHistory.unavailable
                }
                return nextWitness
            }
            self?.queue.async { [weak self] in
                self?.finishWorkerRetirement(batch, outcome: outcome)
            }
        }
    }

    private func finishWorkerRetirement(_ batch: [UUID], outcome: Result<UUID, Error>) {
        retirementInFlight = false
        retiringWorkerIDs.subtract(batch)
        switch outcome {
        case .success(let nextWitness):
            retiredWitness = nextWitness
            var removed = false
            for id in batch {
                if let entry = inbound[id], entry.workerStop == nil, !entry.record.state.isLive, !entry.unsent, entry.record.orchestratorWork != nil {
                    inbound[id] = nil
                    removed = true
                }
            }
            if removed { _ = commitLedger(.inboundLedger) }
        case .failure:
            // Retain unarchived rows in `inbound` and keep unrelated ledger saves working.
            ShepherdLog.warning("Fleet could not archive retired worker receipts")
        }
        if !pendingRetirements.isEmpty { pumpWorkerRetirement() }
    }

    /// For tests: turns work away once this many run, as a Mac on an older build does. This build has no limit.
    var olderAdmissionLimit: Int?
    /// Branches chosen for dispatches whose worktree isn't made yet. `prepare` runs off the queue, so two dispatches
    /// of one title would both see the name free; the claim is made under this lock and held until the thread exists.
    let claimedBranches = FleetBranchClaims()
    /// Dispatches a create is on its way for (never twice at once).
    var sending: Set<UUID> = []
    /// Of those, the ones whose create is on another Mac's link: a cancel waits for its answer, or it could get there first.
    var creating: Set<UUID> = []
    var deliveryProbes: Set<UUID> = []
    var delivering: Set<UUID> = []
    /// Results the sending thread's model has already read whole from `fleet_wait` or `fleet_read`: they are not sent to it
    /// again as a message. In memory only: when it is lost, a result still waiting goes as a message, as it would unread.
    private(set) var readResults: Set<UUID> = []
    var placing: Set<UUID> = []
    /// Threads the person started whose first placement is under way (`dispatchUserThread`): one that stays here is dropped.
    var firstPlacements: Set<UUID> = []
    /// Pushes to the sending Mac on their way (never twice at once).
    var pushing: Set<UUID> = []
    var closingThreads: Set<UUID> = []
    /// Cancels on their way to another Mac (never twice at once).
    var cancelling: Set<FleetCancel> = []
    /// Cancels still owed apart from a record's own: for one Try again replaced, or one sent on to another Mac. The id, and the Macs to
    /// tell. Saved (`cancelsFile`).
    var owedCancels: [UUID: Set<UUID>] = [:]
    /// The Mac a dispatch was on when it was sent again without a Mac named: it is owed a cancel once another is chosen (`decide`).
    /// Saved (`leftFile`).
    var leftBehind: [UUID: UUID] = [:]
    /// Dispatches a full Mac turned away, as they stood when the try under way began: what is shown until that try is answered (`shown`).
    var roomWaits: [UUID: FleetDispatchRecord] = [:]
    /// What the person asked of one of those during a try (`retry`): done once the try is over (`takePress`).
    var roomPresses: [UUID: (target: UUID?, reply: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)] = [:]
    /// Receiver: the git work going on for each dispatch (a worktree, a clone), which a new try of it waits for.
    var working: [UUID: Int] = [:]
    var launchingWorkers = Set<AgentID>()
    var stoppingWorkers = Set<UUID>()
    /// Tool calls waiting on a placement that is under way, answered together.
    var waiters: [UUID: [(Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void]] = [:]
    var timer: DispatchSourceTimer?
    var stopped = false
    /// The content index (`fleet.snapshot.v1`): the sender's source of a snapshot, and where the receiver looks for files it already holds.
    var indexService: FleetIndexService?
    /// What the sender worked out for each dispatch whose snapshot is on its way (in memory: nothing resumes it after a restart).
    var snapshots: [UUID: FleetSnapshotSender.Built] = [:]
    /// Where each dispatch was pinned (the checkout it is read from). Saved beside the records (`pinsFile`), never on them: a record goes to
    /// other Macs and devices, and a folder of this Mac's doesn't.
    var pins: [UUID: FleetDispatchGit.Pin] = [:]
    var transferring: Set<UUID> = []
    /// How often each transfer lost its link with nothing more arriving.
    var transferStalls: [UUID: Int] = [:]
    /// Receiver: the pieces of each snapshot that is arriving.
    var snapshotsIn: [UUID: SnapshotIn] = [:]
    /// Tests: what the receiver did to build each worktree, and a way to change a content on the wire.
    var applyStats: [UUID: FleetSnapshotApply.Stats] = [:]
    var senderLog: [UUID: (phases: [String], git: [String])] = [:]
    var wire: (@Sendable (FleetBlobChunk) async throws -> FleetBlobChunk)?
    /// Tests: where a snapshot warns and where it is refused.
    var caps: (warn: UInt64, refuse: UInt64) = (FleetSnapshotCap.warnAbove, FleetSnapshotCap.refuseAbove)
    /// How long each snapshot took on this Mac as the sender: working it out and pushing it (milliseconds).
    var timings: [UUID: (build: Int, transfer: Int)] = [:]
    /// When the sending record was last written for progress (progress is saved at most twice a second).
    var progressSavedAt: Double = 0
    /// The spare of each repository and what dispatches sent this Mac (`<directory>/spares`, `<directory>/snapshot-blobs`).
    let spares: FleetSpares
    let blobs: FleetSnapshotBlobs
    /// Finds a checkout of a repository this Mac already has, and keeps which it chose (slice 4f).
    let finder: FleetRepoFinder
    /// Receiver: the clone running for each dispatch, so Stop can end it, and the ones started (tests).
    var clones: [UUID: FleetRepoClone] = [:]
    var cloneCount = 0
    /// Receiver: when each clone's progress was last pushed (at most twice a second).
    var clonePushedAt: [UUID: Double] = [:]
    /// Where a clone goes first: `~/Developer`, when it is there. Tests point it at a scratch folder.
    var developerFolder: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer", isDirectory: true)
    /// Sender: dispatches that carry the repository itself, because the target couldn't clone it from origin.
    var repoBundles: Set<UUID> = []
    /// Dispatches whose repository was asked for again and whose new create the target hasn't answered yet: a second telling of the failure
    /// that caused it (the push and the answer to a status question both bring it) is the same one, already answered.
    var awaitingRepository: Set<UUID> = []
    /// Dispatches whose target has the repository but lacks the commit: the bundle is only what it lacks, not the whole repository.
    var incrementalBundles: Set<UUID> = []
    /// How long a stopped turn is given to end before the thread's pi is stopped anyway (seconds). Tests shorten it.
    var moveStopGrace: TimeInterval = 10
    /// When each move began stopping its thread's turn (in memory: a restart ends a move that hadn't handed over).
    var stopStarted: [UUID: ContinuousClock.Instant] = [:]
    /// Tests: a move that is ready to hand the thread over waits (it is held at the point its tombstone would be written).
    var holdCommit = false
    /// Tests: a move that wrote its tombstone doesn't tell the other Mac yet.
    var holdHandover = false
    /// Tests: what a Mac is taken to offer, in place of what its link says (a Mac on an older Shepherd).
    var capabilityOverride: ((UUID) -> Set<String>?)?
    /// Sender: the conversation each move sends, copied to a file of its own.
    var moveTranscripts: [UUID: (ref: FleetBlobRef, url: URL)] = [:]
    /// Sender: the report attestations each move carries, verified against the conversation it sends.
    var moveReportAttribution: [UUID: [FleetReportAttestation]] = [:]
    /// Receiver: answers waiting for a move's thread to start (`FleetDispatchControl.commit`).
    var commitWaiters: [UUID: [(Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void]] = [:]
    private let reservedCount = FleetCounter()
    /// Told whenever the count of promised places changes (the host reads it for its samples).
    var reservedSink: FleetCounter?

    static let outboundFile = "dispatches.json"
    static let inboundFile = "dispatches-inbound.json"
    static let pinsFile = "dispatch-pins.json"
    static let cancelsFile = "dispatch-cancels.json"
    static let leftFile = "dispatch-left.json"
    /// Finished records kept, newest first.
    static let keptFinished = 100
    /// While anything waits, the engine looks again this often.
    static let evaluateInterval: TimeInterval = 3
    /// The longest a title is kept.
    static let titleLimit = 120

    init(queue: DispatchQueue, directory: URL, hostID: UUID, pressure: FleetPressure, clock: @escaping @Sendable () -> Date = Date.init) {
        self.queue = queue
        self.directory = directory
        self.hostID = hostID
        self.pressure = pressure
        self.clock = clock
        spares = FleetSpares(directory: directory.appendingPathComponent("spares", isDirectory: true))
        blobs = FleetSnapshotBlobs(directory: directory.appendingPathComponent("snapshot-blobs", isDirectory: true))
        finder = FleetRepoFinder(directory: directory, clock: clock)
    }

    /// The receiver's state for one snapshot that is arriving.
    final class SnapshotIn: @unchecked Sendable {
        let header: FleetSnapshotHeader
        var space: Space?
        let requestedBranch: String?
        let began = ContinuousClock.now
        /// When the sender last sent any of it (`handoffBlocker`).
        var lastArrival = ContinuousClock.now
        var parts: [Int: FleetSnapshotPart] = [:]
        /// Where the repository comes from, when this Mac has no checkout of it yet (`space` is nil until it has one).
        var repo: FleetRepoSource?
        /// Everything is in, and the build waits for a checkout (a clone that is running or a bundle to clone from).
        var pendingBuild = false
        /// Looking for a checkout this Mac already has is over.
        var lookedUp = false
        var manifest: FleetSnapshotManifest?
        /// The contents still missing, once the manifest is whole; nil before. `needOrder` is the order they are asked for.
        var needs: Set<FleetHash>?
        var needOrder: [FleetHash] = []
        var computing = false
        var building = false
        /// Milliseconds since the create arrived at each step of the arrival (parts whole, contents worked out, contents in), for the log.
        var events: [String] = []
        func mark(_ name: String) { events.append("\(name) \(Int((ContinuousClock.now - began) / .milliseconds(1)))") }
        /// The branch name, chosen while the snapshot is still arriving (its git calls then overlap the transfer).
        var branch: Task<String, Never>?
        init(header: FleetSnapshotHeader, space: Space?, requestedBranch: String?) { (self.header, self.space, self.requestedBranch) = (header, space, requestedBranch) }

        /// Parts held, counted from the first with none missing.
        var held: Int {
            var count = 0
            while parts[count] != nil { count += 1 }
            return count
        }
    }

    var now: Double { (clock().timeIntervalSince1970 * 1000).rounded() }

    /// Places this host has promised dispatches that haven't started yet (`FleetPressureSample.reserved`): readable from any thread.
    var reserved: Int { reservedCount.value }

    // MARK: Persistence

    /// Loads the records, and makes a restart safe (Q9): nothing unplaced resumes, running work is
    /// re-followed (`reconcile`), nothing is ever sent again by itself. `tookOver`: this host became the next build in place, which is
    /// no restart, so what waited goes on waiting.
    func load(tookOver: Bool = false) {
        if let data = try? Data(contentsOf: directory.appendingPathComponent(Self.outboundFile)),
           let saved = try? JSONDecoder().decode([FleetDispatchRecord].self, from: data) {
            outbound = Dictionary(saved.map { ($0.id, $0) }) { first, _ in first }
        }
        inboundReadable = true
        retiredIndexReadable = true
        retiredWitness = nil
        inbound = [:]
        let inboundURL = directory.appendingPathComponent(Self.inboundFile)
        let retiredURL = directory.appendingPathComponent(Self.retiredFile)
        let historyURL = directory.appendingPathComponent(DispatchHistory.file)
        let hasInboundFile = DispatchHistory.pathExists(inboundURL)
        let hasRetiredFile = DispatchHistory.pathExists(retiredURL)
        let hasHistoryFile = DispatchHistory.pathExists(historyURL)
        var loadedInbound: [Inbound] = []
        if hasInboundFile {
            do {
                loadedInbound = try JSONDecoder().decode([Inbound].self, from: Data(contentsOf: inboundURL))
            } catch {
                inboundReadable = false
                ShepherdLog.warning("Fleet could not read the receiver inbound ledger")
            }
        } else if hasRetiredFile || hasHistoryFile || host.state().agents.contains(where: { $0.dispatchedFrom != nil }) {
            // Established receiver state cannot legitimately lose its inbound ledger.
            inboundReadable = false
            ShepherdLog.warning("Fleet receiver inbound ledger is missing")
        }
        var openedIndex: DispatchHistory?
        if inboundReadable {
            do {
                if hasRetiredFile {
                    let data = try Data(contentsOf: retiredURL)
                    do {
                        retiredWitness = try JSONDecoder().decode(UUID.self, from: data)
                    } catch is DecodingError {
                        // Previous builds kept a bounded JSON array. Replace it only after indexing.
                        let legacy = try JSONDecoder().decode([UUID].self, from: data)
                        if let witness = legacy.last {
                            try DispatchHistory.archiveWorkersBootstrap(in: directory, ids: legacy)
                            guard writeLedger(try JSONEncoder().encode(witness), retiredURL) else {
                                throw DispatchHistory.unavailable
                            }
                            retiredWitness = witness
                        }
                    }
                    if let witness = retiredWitness {
                        let index = try DispatchHistory(in: directory, create: false)
                        guard try index.lookup(witness.uuidString) != nil else { throw DispatchHistory.unavailable }
                        openedIndex = index
                    }
                }
                if retiredWitness == nil, hasHistoryFile {
                    let index = try DispatchHistory(in: directory, create: false)
                    if let recovered = try index.workerWitness() {
                        guard writeLedger(try JSONEncoder().encode(recovered), retiredURL) else {
                            throw DispatchHistory.unavailable
                        }
                        retiredWitness = recovered
                        openedIndex = index
                    }
                    // Otherwise: valid schema with 0 rows and no witness file (interrupted bootstrap).
                }
            } catch {
                retiredIndexReadable = false
                ShepherdLog.warning("Fleet could not read the receiver retirement index")
            }
            if retiredIndexReadable, let openedIndex {
                do {
                    // A crash between the two replacements can leave both copies on disk.
                    let current = try loadedInbound.filter { try openedIndex.lookup($0.record.id.uuidString) == nil }
                    inbound = Dictionary(current.map { ($0.record.id, $0) }) { first, _ in first }
                } catch {
                    retiredIndexReadable = false
                    inbound = Dictionary(loadedInbound.map { ($0.record.id, $0) }) { first, _ in first }
                    ShepherdLog.warning("Fleet could not reconcile the receiver retirement index")
                }
            } else {
                // Keep live inbound rows visible and cancellable even when the retirement index is unreadable.
                inbound = Dictionary(loadedInbound.map { ($0.record.id, $0) }) { first, _ in first }
            }
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent(Self.pinsFile)),
           let saved = try? JSONDecoder().decode([String: FleetDispatchGit.Pin].self, from: data) {
            pins = Dictionary(saved.compactMap { key, pin in UUID(uuidString: key).map { ($0, pin) } }) { first, _ in first }
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent(Self.cancelsFile)) {
            // One Mac per id is what an earlier build of this branch saved.
            let saved: [String: Set<UUID>] = (try? JSONDecoder().decode([String: Set<UUID>].self, from: data))
                ?? (try? JSONDecoder().decode([String: UUID].self, from: data))?.mapValues { [$0] } ?? [:]
            owedCancels = Dictionary(saved.compactMap { key, targets in UUID(uuidString: key).map { ($0, targets) } }) { first, _ in first }
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent(Self.leftFile)),
           let saved = try? JSONDecoder().decode([String: UUID].self, from: data) {
            leftBehind = Dictionary(saved.compactMap { key, host in UUID(uuidString: key).map { ($0, host) } }) { first, _ in first }
        }
        savedOutbound = outbound
        savedInbound = inbound
        savedPins = pins
        // A crash between staging retry pins and publishing the new ID can
        // leave an extra pin. It is not an attempt and cannot be resumed.
        pins = pins.filter { outbound[$0.key] != nil }
        savedCancels = owedCancels
        savedLeft = leftBehind
        // A crash after outbound publication can leave a redundant sidecar.
        for (id, target) in leftBehind where outbound[id]?.targetHostID == target {
            outbound[id]?.neverSent = nil
        }
        leftBehind = leftBehind.filter { outbound[$0.key]?.targetHostID != $0.value }
        // A fix that ended before this host started is not news.
        fixesEnded = Set(outbound.values.filter { !$0.fixes.isEmpty && Self.fixEnded.contains($0.state) }.map(\.id))
        // Nor is a loop step's: its cycle was interrupted when this host stopped (`recoverLoopCycles`).
        loopStepsTold = Dictionary(outbound.values.filter { $0.kind == .loopStep }.map { ($0.id, Self.loopStepSignature($0)) }) { a, _ in a }
        var changed = false
        for (id, record) in outbound {
            let held = switch record.state {
            // Whoever asked for this placement went with the old process.
            case .placing: true
            // Placement committed before sendCreate crossed the wire: nothing was sent.
            case .preparing where record.neverSent == true && record.orchestratorWork == nil: true
            case .preparing where record.orchestratorWork != nil && record.workerUnsent == true: !tookOver
            // One an older build saved without saying its checkout can't go by itself with its edits.
            case .waitingRoom, .waitingWake, .heldLimit: !tookOver || (wantsSnapshot(record) && pins[id] == nil)
            default: false
            }
            guard held else { continue }
            outbound[id]?.state = .heldRestart
            outbound[id]?.updatedAt = now
            changed = true
        }
        // A move that hadn't handed over when this Mac went down ends: the thread stays (the other Mac drops what it holds when told).
        if tookOver { linksDueBy = .now + .seconds(30) }
        settleMovesAfterRestart()
        for (id, entry) in inbound where entry.record.kind == .move && entry.record.state == .preparing && entry.record.move?.stage == .starting {
            // The thread's start was cut short: the sender's repeated hand over starts it (it is made once, by its id).
            inbound[id]?.record.move?.stage = .staged
            changed = true
        }
        // Older workers persisted the activity, but their tool calls and viewer
        // tickets cannot survive a restart or handoff. Refresh only our own receipts.
        for (id, entry) in inbound where entry.record.orchestratorWork != nil &&
            entry.record.state == .running && entry.record.activity == "consulting" && consultations[id] == nil {
            inbound[id]?.record.activity = entry.record.remoteAgentID.flatMap(host.threadFacts).map { Self.activity($0, worker: true) }
            inbound[id]?.unsent = true
            changed = true
        }
        // A reserved create may already have spawned, even without a running receipt.
        // Cold starts never replay a worker's prompt. Handoffs keep running sessions.
        for (id, entry) in inbound where entry.workerLaunch != nil && entry.workerStop == nil &&
            (entry.record.state == .preparing || (!tookOver && entry.record.state == .running)) {
            inbound[id]?.workerStop = .interrupted
            changed = true
        }
        // The receipt died with the old host. Follow only a live turn or evidence of
        // completion; otherwise keep the thread and fail the record below, never resend.
        let agents = Set(host.state().agents.map(\.id))
        for (id, entry) in inbound where entry.workerStop == nil && entry.record.state == .preparing && entry.record.kind != .move {
            guard let agent = entry.record.remoteAgentID, agents.contains(agent), let facts = host.threadFacts(agent),
                  facts.stopProblem == nil else { continue }
            let completed = facts.status == .done && (facts.completedAt ?? 0) > entry.acceptedAt
            guard completed || (facts.alive && facts.status == .working) else { continue }
            inbound[id]?.startedWorking = true
            inbound[id]?.record.activity = Self.activity(facts)
            inbound[id]?.record.state = .running
            inbound[id]?.expectsResult = true
            inbound[id]?.unsent = true
            changed = true
        }
        // No confirmed start. Keep the idempotency record, including any created thread.
        for (id, entry) in inbound where entry.workerStop == nil && entry.record.state == .preparing && !(entry.record.kind == .move && entry.record.move?.stage == .staged) {
            // A clone that was running has left a folder. One under Shepherd's own `repos` goes. One in `~/Developer` stays:
            // the person may have finished it, or put their own work there, while the host was down.
            if let folder = entry.cloneDirectory, FleetDispatch.isOwnClone(folder, in: directory) { FleetDispatch.discardClone(folder) }
            inbound[id]?.cloneDirectory = nil
            inbound[id]?.record.clone = nil
            inbound[id]?.record.state = .failed
            inbound[id]?.expectsResult = false
            inbound[id]?.record.failure = FleetDispatchCode.restarted
            // A sender on an older Shepherd shows the detail: "It wasn't sent: restarted".
            inbound[id]?.record.failureDetail = "restarted"
            inbound[id]?.unsent = true
            changed = true
        }
        if changed { save() }
        updateReserved()
    }

    /// Tests inject a failed atomic replacement at a particular ledger boundary.
    var writeLedger: @Sendable (Data, URL) -> Bool = FleetStore.write

    // Last successful replacements, not the last attempted save. A sidecar failure
    // must neither publish a dependent change nor erase the previous receipt.
    private(set) var savedInbound: [UUID: Inbound] = [:]
    private var savedOutbound: [UUID: FleetDispatchRecord] = [:]
    private var savedPins: [UUID: FleetDispatchGit.Pin] = [:]
    private var savedCancels: [UUID: Set<UUID>] = [:]
    private var savedLeft: [UUID: UUID] = [:]

    static let writeRefusal = FleetDispatchRefusal(code: FleetDispatchCode.hostNotReady,
        message: "Cannot save the Fleet dispatch.")
    static let workerWriteRefusal = writeRefusal

    func save() { _ = commitLedger() }

    private func flushLedger(_ file: String) -> Bool {
        let fd = Darwin.open(directory.appendingPathComponent(file).path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return fcntl(fd, F_FULLFSYNC, 0) == 0
    }

    enum Receipt {
        case inbound(UUID), outbound(UUID), inboundLedger, outboundLedger
    }

    /// Each file is atomic independently. Check the requested receipt, not the
    /// aggregate health of this Mac's ledger, before acknowledging or launching.
    func commitLedger(_ required: Receipt? = nil, replacing previous: UUID? = nil) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func write<T: Encodable>(_ value: T, _ name: String) -> Bool {
            guard let data = try? encoder.encode(value), writeLedger(data, directory.appendingPathComponent(name)) else {
                ShepherdLog.warning("Fleet could not persist \(name)")
                return false
            }
            return true
        }
        func sidecar<T: Encodable>(_ values: [UUID: T], _ name: String) -> Bool {
            write(Dictionary(uniqueKeysWithValues: values.map { ($0.key.uuidString, $0.value) }), name)
        }
        pruneInMemory()
        stampWorkerReceipts()
        pruneWorkerTickets()
        // Add pins before publishing their records, retire them only after the
        // old live records are gone. A failed outbound replacement can still
        // leave the previous dispatch waiting for its checkout on restart.
        var stagedPins = pins
        for (id, pin) in savedPins where pins[id] == nil && savedOutbound[id] != nil {
            stagedPins[id] = pin
        }
        if sidecar(stagedPins, Self.pinsFile) { savedPins = stagedPins }
        if sidecar(owedCancels, Self.cancelsFile) { savedCancels = owedCancels }
        // The former target may exist only in leftBehind. Don't erase its
        // sole durable identity until the cancellation debt has replaced it.
        var stagedLeft = leftBehind
        // A failed retry rolls back its new debt in memory. Keep the old
        // sidecar through outbound publication so the next save can safely
        // remove that debt even if rewriting leftBehind fails or is interrupted.
        var retiring = Set<UUID>()
        var replacingWithDebt = false
        for (id, target) in savedLeft where leftBehind[id] == nil {
            let owed = owedCancels[id]?.contains(target) == true
            guard owed || outbound[id]?.targetHostID == target else { continue }
            stagedLeft[id] = target
            retiring.insert(id)
            if owed { replacingWithDebt = true }
        }
        if sidecar(stagedLeft, Self.leftFile) { savedLeft = stagedLeft }

        let taken = inbound.values.sorted { ($0.record.createdAt, $0.record.id.uuidString) < ($1.record.createdAt, $1.record.id.uuidString) }
        let received = inboundReadable && write(taken, Self.inboundFile)
        var publish = outbound
        var blocked = Set(outbound.keys.filter { id in
            // An obsolete pin left on disk cannot prevent a dispatch from ending.
            (pins[id] != nil && pins[id] != savedPins[id]) ||
                owedCancels[id] != savedCancels[id] || (!retiring.contains(id) && leftBehind[id] != savedLeft[id])
        })
        // A failed retry changes IDs. The removal and insertion are one
        // outbound replacement, dependent on both the new pin and old debt.
        if let previous, case .outbound(let next) = required {
            if owedCancels[previous] != savedCancels[previous] || (!retiring.contains(previous) && leftBehind[previous] != savedLeft[previous]) {
                blocked.insert(next)
            }
            if blocked.contains(next) { publish[previous] = savedOutbound[previous] }
        }
        for id in blocked { publish[id] = savedOutbound[id] }
        let sent = publish.values.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        let published = write(sent, Self.outboundFile)
        if received {
            savedInbound = inbound
            updateReserved()
        }
        if published {
            savedOutbound = publish
            // Atomic rename alone isn't a power-loss barrier. If the flush
            // or cleanup fails, the extra copy is harmless on reload.
            if !retiring.isEmpty, retiring.isDisjoint(with: blocked),
               previous == nil || blocked.isEmpty,
               (!replacingWithDebt || flushLedger(Self.cancelsFile)), flushLedger(Self.outboundFile) {
                let remaining = savedLeft.filter { !retiring.contains($0.key) }
                if sidecar(remaining, Self.leftFile) { savedLeft = remaining }
            }
            if blocked.isEmpty, stagedPins.count != pins.count, sidecar(pins, Self.pinsFile) {
                savedPins = pins
            }
            notifyFixesEnded(in: publish)
            notifyLoopSteps(in: publish)
            notifyWorkers(in: publish)
        }
        if published || received { onChange?() }
        switch required {
        case .inbound(let id): return received && inbound[id] != nil
        case .outbound(let id): return published && !blocked.contains(id) && publish[id] != nil && publish[id] == outbound[id]
        case .inboundLedger: return received
        case .outboundLedger: return published && blocked.isEmpty
        case nil: return received && published && blocked.isEmpty
        }
    }

    /// A thread that was there to fix something on a Mac (`FleetDispatchRecord.fixes`) has ended, however it did: the Mac is asked to look at
    /// itself again, once per dispatch. A record that had already ended when this host started is not news.
    private func notifyFixesEnded(in outbound: [UUID: FleetDispatchRecord]) {
        for (id, record) in outbound where !record.fixes.isEmpty && Self.fixEnded.contains(record.state) && !fixesEnded.contains(id) {
            fixesEnded.insert(id)
            if let target = record.targetHostID { onFixEnded?(target) }
        }
    }

    private static let fixEnded: Set<FleetDispatchState> = [.delivering, .done, .failed, .cancelled]

    private func pruneInMemory() {
        // A clone is something a dispatch that is still preparing is doing.
        for (id, record) in outbound where record.clone != nil && record.state != .preparing { outbound[id]?.clone = nil }
        let pendingHere = Set(outbound.values.filter(localStopPending).map(\.id))
            .union(savedOutbound.values.filter(localStopPending).map(\.id))
        func expired<T>(_ items: [UUID: T], finished: (T) -> Bool, order: (T) -> Double) -> [UUID] {
            let done = items.filter { finished($0.value) }.sorted { order($0.value) > order($1.value) }
            return done.dropFirst(Self.keptFinished).map(\.key)
        }
        if inboundReadable {
            let retiring = expired(inbound, finished: { $0.workerStop == nil && !$0.record.state.isLive && !$0.unsent && !pendingHere.contains($0.record.id) }, order: { $0.record.updatedAt })
            let workers = retiring.filter { inbound[$0]?.record.orchestratorWork != nil }
            for id in retiring where inbound[id]?.record.orchestratorWork == nil { inbound[id] = nil }
            // Keep worker rows in `inbound` until SQLite archival and witness persistence succeed off-queue.
            if !workers.isEmpty { scheduleWorkerRetirement(workers) }
        }
        for id in expired(outbound, finished: { !$0.state.isLive && $0.cancelPending != true && !pendingHere.contains($0.id) }, order: \.updatedAt) {
            outbound[id] = nil
        }
        leftBehind = leftBehind.filter { outbound[$0.key] != nil }
        roomWaits = roomWaits.filter { id, _ in outbound[id].map { $0.state == .waitingRoom || $0.state == .preparing } ?? false }
        // A pin goes with its record, once nothing can send it again. A failed dispatch keeps it: Try again sends the same checkout.
        pins = pins.filter { id, _ in
            guard let record = outbound[id] else { return false }
            return record.state != .done && record.state != .cancelled && (record.kind != .move || record.state.isLive)
        }
    }

    private func updateReserved() {
        let cutoff = now - FleetDispatchProtocol.reservationLifetime * 1000
        let count = inbound.values.filter { entry in
            entry.record.state == .preparing || (entry.record.state == .running && !entry.startedWorking && entry.acceptedAt > cutoff)
        }.count
        reservedCount.value = count
        reservedSink?.value = count
    }

    // MARK: Reading (server queue)

    /// The Dispatches log: this Mac's sent dispatches, newest first, without their text.
    func log() -> [FleetDispatchRecord] {
        outbound.values.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }.map { shown($0).summary }
    }

    /// `record` as the person sees it: work a full Mac turned away is tried again every few seconds, and still waits for room until a
    /// Mac takes it.
    func shown(_ record: FleetDispatchRecord) -> FleetDispatchRecord {
        if record.state == .preparing { return roomWaits[record.id] ?? record }
        return stopStatus(record)
    }

    /// Keep the sender terminal for late results, but don't tell readers it stopped before acknowledgment.
    func stopStatus(_ record: FleetDispatchRecord) -> FleetDispatchRecord {
        if localStopPending(record) {
            var copy = record
            copy.state = .running
            copy.activity = "Stop pending"
            return copy
        }
        return record
    }

    // Desk ticks and callbacks read the same published receipt, never a
    // speculative result awaiting a successful outbound replacement.
    func record(_ id: UUID) -> FleetDispatchRecord? { savedOutbound[id] }

    /// The providers limiting the fleet now and how many of this Mac's dispatches wait for each (the Fleet page's strip).
    func limitStatuses() -> [FleetLimitStatus] {
        pressure.limits().map { limit in
            FleetLimitStatus(provider: limit.provider, seconds: limit.seconds,
                             waiting: outbound.values.filter { $0.state == .waitingRoom && $0.limitProvider == limit.provider }.count)
        }
    }

    /// The dispatch `key` names for `agentID`, as the extension asked (a UUID or the tool call's own id).
    func dispatch(forKey key: String, agent agentID: AgentID) -> FleetDispatchRecord? {
        let id = Self.identifier(key: key, agent: agentID)
        guard let record = outbound[id], record.parentAgentID == agentID else { return nil }
        return record
    }

    /// The id a thread's `key` stands for: the key itself when it is a UUID, otherwise a stable id made from
    /// the thread and the key, so a retried tool call names the dispatch it already made and no thread can
    /// name another's.
    static func identifier(key: String, agent: AgentID) -> UUID {
        if let uuid = UUID(uuidString: key.trimmingCharacters(in: .whitespacesAndNewlines)) { return uuid }
        let digest = SHA256.hash(data: Data("fleet-dispatch:\(agent.rawValue):\(key)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: Updates

    /// How long after the last of a snapshot arrived an update still waits for the rest.
    static let arrivalPatience: Duration = .seconds(60)

    /// Why the host can't become another build yet (`SessionServer.handoffBlocker`): what is being sent or taken is in memory only. A sender
    /// that has gone quiet stops holding the update; its dispatch isn't failed for it, since a Mac that slept carries on.
    var handoffBlocker: String? {
        guard !stopped else { return nil }
        if !launchingWorkers.isEmpty || !stoppingWorkers.isEmpty { return "settling a Fleet worker" }
        if !sending.isEmpty || !transferring.isEmpty || !waiters.isEmpty || outbound.values.contains(where: { $0.state == .placing }) {
            return "sending a thread to another Mac"
        }
        if !pendingCreates.isEmpty { return "taking a thread from another Mac" }
        let now = ContinuousClock.now
        let taking = inbound.contains { id, entry in
            // A move's worktree that waits to be handed over is kept across the update.
            guard entry.record.state == .preparing, !(entry.record.kind == .move && entry.record.move?.stage == .staged) else { return false }
            guard clones[id] == nil, let snapshot = snapshotsIn[id] else { return true }
            return snapshot.building || now - snapshot.lastArrival < Self.arrivalPatience
        }
        return taking ? "taking a thread from another Mac" : nil
    }

    // MARK: Lifecycle

    func start(tookOver: Bool = false) {
        stopped = false
        load(tookOver: tookOver)
        drainWorkerStops()
        takeUpEndedRuns()
        scheduleEvaluation()
        reconcile()
    }

    func stop() {
        stopped = true
        workerTickets.removeAll()
        for id in Array(consultations.keys) { endConsultation(id) }
        timer?.cancel()
        timer = nil
        // A clone that is running ends and takes its folder with it.
        for job in clones.values { job.cancel() }
    }

    /// The links changed or a sample came in: look at everything that waits.
    func linkChanged() {
        pruneWorkerTickets()
        guard !stopped else { return }
        evaluate()
        reconcile()
        pushPending()
    }

    private var hasWork: Bool {
        outbound.values.contains { [.waitingRoom, .waitingWake, .heldLimit, .waitingTurn, .delivering, .preparing, .running].contains($0.state) || $0.move?.cancelPending == true || $0.cancelPending == true }
            || !owedCancels.isEmpty || !roomPresses.isEmpty
            || inbound.values.contains { $0.workerStop != nil || $0.unsent || $0.record.state == .delivering }
    }

    func scheduleEvaluation() {
        guard !stopped, timer == nil, hasWork else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + Self.evaluateInterval, repeating: Self.evaluateInterval, leeway: .milliseconds(200))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.evaluate()
            self.pushPending()
            if !self.hasWork { self.timer?.cancel(); self.timer = nil }
        }
        timer = source
        source.resume()
    }

    /// Looks again at every record that waits: a Mac with room, a Mac that woke,
    /// a result for a parent whose pi is back. Never re-sends a record the person has to decide on
    /// (`heldRestart`).
    func evaluate() {
        guard !stopped else { return }
        drainWorkerStops()
        for id in Array(roomPresses.keys) where !placing.contains(id) && !sending.contains(id) { takePress(id) }
        let waiting = outbound.values.sorted { $0.createdAt < $1.createdAt }
        for record in waiting {
            switch record.state {
            case .preparing where record.checkingDelivery == true:
                probeDelivery(record)
            case .waitingRoom:
                if !placing.contains(record.id) { place(record.id, completion: nil) }
            case .waitingWake:
                if let target = record.targetHostID, isConnected(target) { send(record.id, completion: nil) }
            case .heldLimit: // Held by an older build, which had a limit.
                if !placing.contains(record.id) { place(record.id, completion: nil) }
            case .delivering:
                deliverResult(record.id)
            case .cancelled where record.cancelPending == true, .failed where record.cancelPending == true:
                sendCancel(record.id)
            default: break
            }
        }
        for id in Array(owedCancels.keys) { sendCancel(id) }
        evaluateMoves()
        scheduleEvaluation()
    }

    func isConnected(_ hostID: UUID) -> Bool {
        hostID == self.hostID || peers().contains { $0.hostID == hostID && $0.connected }
    }

    // MARK: Sending (server queue)

    /// A thread's `fleet_dispatch`. Answers once the dispatch is placed and the target has taken it (or
    /// was found unable to), or at once when it waits or is held.
    func dispatch(from agentID: AgentID, key: String?, task: String, title: String?, host named: String?, model: String?, thinking: String?,
                  reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard host.settings()?.fleetThreadsCanSend == true else {
            return reply(.failure(.init(code: FleetDispatchCode.sendOff, message: "Threads can't send work to other Macs. Turn on Settings ▸ Fleet ▸ Threads can send work.")))
        }
        let id = key.map { Self.identifier(key: $0, agent: agentID) } ?? UUID()
        if let existing = outbound[id] {
            guard existing.parentAgentID == agentID else {
                return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "That dispatch id belongs to another thread.")))
            }
            guard savedOutbound[id] == existing || commitLedger(.outbound(id)) else { return reply(.failure(Self.writeRefusal)) }
            return reply(.success(existing))
        }
        if placing.contains(id) { waiters[id, default: []].append(reply); return }
        if let problem = Self.thinkingProblem(thinking) { return reply(.failure(problem)) }
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTask.isEmpty, trimmedTask.utf8.count <= FleetDispatchProtocol.maxTaskBytes else {
            return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "The task is empty or longer than \(FleetDispatchProtocol.maxTaskBytes / 1024) KiB.")))
        }
        let state = host.state()
        guard let agent = state.agents.first(where: { $0.id == agentID }), let space = state.spaces.first(where: { $0.id == agent.spaceID }) else {
            return reply(.failure(.init(code: FleetDispatchCode.repoMissing, message: "This thread's project isn't a repository another Mac can find.")))
        }
        let depth = agent.threadDepth
        let cwd = ((state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.cwd ?? space.path) as NSString).expandingTildeInPath
        placing.insert(id)
        waiters[id, default: []].append(reply)
        let (spaceID, folder, known) = (space.id, space.path, space.repoKey)
        // The snapshot will need the commit's tree: it starts being listed the moment the commit is known, while the dispatch is placed.
        let prefetching = indexService != nil && (host.settings()?.fleetUncommitted ?? .sendThem) == .sendThem
        Task.detached { [weak self] in
            let pinned = FleetDispatchGit.pin(cwd: cwd, prefetchingTree: prefetching)
            let comparison = FleetDispatchGit.comparisonBranch(cwd: cwd, configured: [agent.worktreeBase, space.worktreeBase])
            let origin = FleetDispatchGit.origin(cwd: (folder as NSString).expandingTildeInPath)
            // A repository with no origin is named by its first commit: another Mac can't clone it, so it is sent the repository itself.
            let key = known ?? FleetRepoKeys.localKey(folder: (folder as NSString).expandingTildeInPath)
            self?.queue.async {
                guard let self else { return }
                let waiting = self.waiters.removeValue(forKey: id) ?? []
                func answer(_ result: Result<FleetDispatchRecord, FleetDispatchRefusal>) { for done in waiting { done(result) } }
                guard let repoKey = key else {
                    self.placing.remove(id)
                    return answer(.failure(.init(code: FleetDispatchCode.repoMissing, message: "This thread's project has no origin remote and no commits, so no other Mac can find its repository.")))
                }
                switch pinned {
                case .failure:
                    self.placing.remove(id)
                    answer(.failure(.init(code: FleetDispatchCode.repoMissing, message: "This thread's folder isn't a git checkout.")))
                case .success(let pin):
                    self.pins[id] = pin
                    var record = FleetDispatchRecord(
                        id: id, parentAgentID: agentID, parentHostID: self.hostID, parentHostName: self.hostName(), parentTitle: agent.name,
                        requestedHost: FleetPlacement.isAuto(named) ? nil : named?.trimmingCharacters(in: .whitespacesAndNewlines),
                        state: .placing, title: Self.title(title, task: trimmedTask), titleGiven: Self.titleGiven(title), task: trimmedTask, repoKey: repoKey,
                        commitSHA: pin.sha, subdir: pin.subdir, model: model?.fleetNonEmpty, thinking: thinking?.fleetNonEmpty,
                        spaceID: spaceID, origin: origin, createdAt: self.now)
                    record.updatedAt = record.createdAt
                    record.parentDepth = depth
                    record.comparisonBranch = comparison
                    record.neverSent = true
                    self.outbound[id] = record
                    guard self.commitLedger(.outbound(id)) else {
                        self.placing.remove(id)
                        self.outbound[id] = nil
                        self.pins[id] = nil
                        return answer(.failure(Self.writeRefusal))
                    }
                    self.waiters[id] = waiting
                    self.place(id) { [weak self] result in self?.finishPlacement(id, result) }
                }
            }
        }
    }

    private func finishPlacement(_ id: UUID, _ result: Result<FleetDispatchRecord, FleetDispatchRefusal>) {
        placing.remove(id)
        let waiting = waiters.removeValue(forKey: id) ?? []
        for done in waiting { done(result) }
        scheduleEvaluation()
    }

    /// A title for the log and the branch: the one given, else the task's first line.
    static func title(_ given: String?, task: String) -> String {
        let source = given?.trimmingCharacters(in: .whitespacesAndNewlines).fleetNonEmpty
            ?? task.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Dispatch"
        let flat = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count <= titleLimit ? flat : String(flat.prefix(titleLimit - 1)) + "…"
    }

    /// Whether the sender named the dispatch, as opposed to `title` taking the task's first line.
    static func titleGiven(_ given: String?) -> Bool { given?.fleetNonEmpty != nil }

    // MARK: Placement

    /// Decides where `id` goes, with a fresh sample of this Mac and of any peer whose newest is stale
    /// (`fleetPressureNow`), then sends it. `completion` hears the outcome once the target answered or
    /// the dispatch settled into waiting or refusal.
    func place(_ id: UUID, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) {
        guard outbound[id] != nil else { return completion?(.failure(.init(code: FleetDispatchCode.invalid, message: "No such dispatch."))) ?? () }
        guard !placing.contains(id) || completion != nil else { return }
        if holdForLimit(id) {
            guard persistPlacement(id, completion: completion) else { return }
            return completion?(.success(outbound[id]!)) ?? ()
        }
        placing.insert(id)
        let stale = peers().filter { peer in
            guard peer.connected else { return false }
            let state = pressure.macs(thisMac: hostID, peerIDs: [peer.hostID]).first { $0.hostID == peer.hostID }
            // A peer whose report lists something missing is asked too: it looks again before it answers, and the tool may be installed now.
            if let readiness = state?.readiness, !readiness.missing.isEmpty || readiness.noXcode { return true }
            return state?.sampleAge.map { $0 > FleetRoom.staleAfter / 2 } ?? true
        }
        let asks = stale.compactMap { peer in client(peer.hostID).map { (peer.hostID, $0) } }
        Task.detached { [weak self, pressure] in
            _ = await pressure.sampleNow()
            var fresh: [(UUID, FleetPressureSample, FleetReadinessReport?)] = []
            for (peerID, link) in asks {
                if let answer = try? await link.fleetPressureNow() { fresh.append((peerID, answer.sample, answer.readiness)) }
            }
            self?.queue.async {
                guard let self else { return }
                for (peerID, sample, readiness) in fresh {
                    self.pressure.received(sample, from: peerID)
                    if let readiness { self.pressure.received(readiness, from: peerID) }
                }
                self.placing.remove(id)
                self.decide(id, completion: completion)
            }
        }
    }

    /// Provider holds key on the model provider, not the harness prefix. Keep launch parsing
    /// here so the shared launch resolver can replace it without changing placement or retries.
    static func launchProvider(_ model: String?) -> String? {
        FleetPlacement.provider(ofModel: model.map { AgentEngine.parse($0).model })
    }

    /// The provider whose limit holds this dispatch: the one of its model (the default model's when it names none), while the fleet has it limited.
    func limitedProvider(of record: FleetDispatchRecord) -> String? {
        guard let provider = Self.launchProvider(record.model ?? host.defaultModel()) else { return nil }
        return pressure.limitRemaining(provider) == nil ? nil : provider
    }

    /// A dispatch for a provider the fleet has limited waits for the limit to lift instead of piling on: it keeps its place (`waitingRoom`, so an
    /// older build shows it waiting) and the same look every few seconds starts it when the limit is gone. Other providers' work is not held.
    /// True when `id` is held (the caller says so); false lets it be placed, and clears what an earlier hold wrote.
    private func holdForLimit(_ id: UUID) -> Bool {
        // A move carries a thread that already runs; the limit holds new threads, not that one.
        guard var record = outbound[id], record.kind != .move, [.placing, .waitingRoom, .heldLimit].contains(record.state) else { return false }
        guard let provider = limitedProvider(of: record) else {
            if record.limitProvider != nil { outbound[id]?.limitProvider = nil; save() }
            return false
        }
        if record.state != .waitingRoom || record.limitProvider != provider {
            record.state = .waitingRoom
            record.limitProvider = provider
            if record.orchestratorWork == nil {
                record.targetHostID = nil
                record.targetHostName = nil
            }
            record.hostRunningDispatches = nil
            record.updatedAt = now
            outbound[id] = record
            save()
        }
        scheduleEvaluation()
        return true
    }

    /// Does what the person asked of `id` during a try that has now ended. False when nobody did, or when the try took it to the Mac
    /// they asked for.
    @discardableResult
    private func takePress(_ id: UUID) -> Bool {
        guard let press = roomPresses.removeValue(forKey: id) else { return false }
        if let record = outbound[id], record.state == .preparing || record.state == .running {
            if record.checkingDelivery == true {
                press.reply(.failure(Self.refusal(FleetDispatchCode.invalid, "Checking delivery on the original Mac.")))
                return false
            }
            if let waiting = roomWaits[id] {
                outbound[id] = waiting
            } else if press.target == nil || press.target == record.targetHostID {
                press.reply(.success(record.summary))
                return false
            } else {
                // The original Mac accepted while this press waited. Cancellation alone
                // cannot prove that worker has stopped.
                press.reply(.failure(Self.refusal(FleetDispatchCode.invalid, "The original Mac already accepted this dispatch.")))
                return false
            }
        }
        retry(id, host: press.target, reply: press.reply)
        return true
    }

    private func decide(_ id: UUID, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) {
        // Only the engine's own tries, which nobody waits for, leave room for a press.
        if completion == nil, takePress(id) { return }
        guard var record = outbound[id] else { return }
        guard [.placing, .waitingRoom, .heldLimit].contains(record.state) else { return completion?(.success(record)) ?? () }
        if record.orchestratorWork != nil {
            // Receiver declined admission and kept nothing. Retry only on the pinned Mac.
            guard acceptsWorker(record) else { return }
            outbound[id]?.limitProvider = nil
            send(id, completion: completion)
            return
        }
        let macs = placementMacs(for: record)
        let batteryHalf = host.settings()?.fleetBatteryCountsHalf ?? true
        let outcome = FleetPlacement.place(host: record.requestedHost, macs: macs, needsXcode: needsXcode(record),
                                           provider: Self.launchProvider(record.model), model: record.model, batteryCountsHalf: batteryHalf)
        // A move waits for nothing: the thread is stopped, and a Mac that can't take it now leaves it where it is.
        if record.kind == .move {
            switch outcome {
            case .place: break
            case .waitForRoom, .waitForWake:
                let refusal = Self.refusal(FleetDispatchCode.hostNotReady, "unreachable")
                failMove(id, refusal.code, refusal.detail)
                return completion?(.failure(refusal)) ?? ()
            case .refuse(let code, let detail):
                let refusal = Self.refusal(code, detail)
                failMove(id, code, detail)
                return completion?(.failure(refusal)) ?? ()
            }
        }
        record.hostRunningDispatches = nil
        func hasPriorTarget(_ target: UUID) -> Bool {
            leftBehind[id] == target
                || savedLeft[id] == target
                || owedCancels[id]?.contains(target) == true
                || (record.targetHostID == target && record.neverSent != true)
                || (savedOutbound[id]?.targetHostID == target && savedOutbound[id]?.neverSent != true)
        }
        switch outcome {
        case .place(let target, let reasons):
            // A thread the person started (or a loop's step) that stays on this Mac isn't a dispatch: the app (the loop) starts it itself.
            if record.kind == .userThread || record.kind == .loopStep, target == hostID, firstPlacements.remove(id) != nil {
                outbound[id] = nil
                save()
                return completion?(.failure(.init(code: Self.keptHere, message: "It stays on this Mac."))) ?? ()
            }
            let priorTarget = hasPriorTarget(target)
            leave(&record, goingTo: target)
            record.neverSent = priorTarget ? nil : true
            record.targetHostID = target
            record.targetHostName = macs.first { $0.hostID == target }?.name
            record.reasonCodes = reasons
            record.limitProvider = nil
            // What the target lacks of MCP servers doesn't stop it: the thread starts without them, and the sender is told which.
            record.without = macs.first { $0.hostID == target }?.withoutCommands ?? []
            record.state = .preparing
            record.updatedAt = now
            if roomWaits[id] != nil { roomWaits[id] = outbound[id] }
            outbound[id] = record
            guard persistPlacement(id, completion: completion) else { return }
            sendCancel(id)
            send(id, completion: completion)
        case .waitForRoom:
            record.state = .waitingRoom
            record.targetHostID = nil
            record.targetHostName = nil
            record.updatedAt = now
            outbound[id] = record
            guard persistPlacement(id, completion: completion) else { return }
            completion?(.success(record))
        case .waitForWake(let target, let reasons):
            let priorTarget = hasPriorTarget(target)
            leave(&record, goingTo: target)
            record.neverSent = priorTarget ? nil : true
            record.targetHostID = target
            record.targetHostName = macs.first { $0.hostID == target }?.name
            record.reasonCodes = reasons
            record.state = .waitingWake
            record.updatedAt = now
            outbound[id] = record
            guard persistPlacement(id, completion: completion) else { return }
            sendCancel(id)
            completion?(.success(record))
        case .refuse(let code, let detail):
            leave(&record, goingTo: nil)
            record.neverSent = nil
            record.state = .failed
            record.failure = code
            record.failureDetail = detail
            record.updatedAt = now
            outbound[id] = record
            save()
            sendCancel(id)
            // A named Mac is named in the refusal: the person picked it.
            let named = FleetPlacement.isAuto(record.requestedHost) ? nil : FleetPlacement.named(record.requestedHost ?? "", in: macs)?.name
            completion?(.failure(Self.refusal(code, detail, host: named)))
        }
    }

    /// `record` was on a Mac and is now going to `chosen` (`retry`): another Mac than that one is owed a cancel, and gets a snapshot
    /// of its own.
    private func leave(_ record: inout FleetDispatchRecord, goingTo chosen: UUID?) {
        guard let left = leftBehind.removeValue(forKey: record.id), left != chosen else { return }
        forgetSnapshot(of: &record)
        owe(record.id, to: left)
    }

    /// Records that the Mac `target` still has to be told to drop `id`.
    func owe(_ id: UUID, to target: UUID) {
        guard target != hostID else { return }
        owedCancels[id, default: []].insert(target)
        scheduleEvaluation()
    }

    /// Whether this dispatch's repository has an Xcode project at its top level (here: it is the sending Mac's checkout that is looked at),
    /// the only reason a Mac without Xcode is refused.
    func needsXcode(_ record: FleetDispatchRecord) -> Bool {
        let spaces = host.state().spaces.filter { $0.id == record.spaceID || (!record.repoKey.isEmpty && $0.repoKey == record.repoKey) }
        return FleetReadiness.needsXcode(spaces: spaces.map { ($0.name, $0.path) })
    }

    /// Every Mac as placement sees it: this Mac and each paired one.
    func placementMacs(for record: FleetDispatchRecord) -> [FleetPlacement.Mac] {
        let settings = host.settings()
        let states = pressure.macs(thisMac: hostID, peerIDs: peers().map(\.hostID))
        func weight(_ id: UUID) -> FleetSendWeight { settings?.fleetWeights[FleetSendWeight.settingKey(hostID: id)] ?? .normal }
        func inFlight(_ id: UUID) -> Int {
            outbound.values.filter { $0.targetHostID == id && $0.state == .preparing }.count
        }
        var macs: [FleetPlacement.Mac] = []
        let local = states.first { $0.hostID == hostID }
        macs.append(FleetPlacement.Mac(
            hostID: hostID, name: hostName(), isLocal: true, connected: true, hasRepo: true,
            lacks: ((local?.readiness ?? pressure.localReadiness)?.lacks ?? []) + ((local?.check ?? pressure.localCheck?.report)?.lacks ?? []),
            sample: local?.sample, sampleAge: local?.sampleAge, weight: weight(hostID), inFlight: inFlight(hostID),
            models: (local?.readiness ?? pressure.localReadiness)?.models,
            unverified: Set((local?.readiness ?? pressure.localReadiness)?.unverifiedHarnesses ?? [])))
        for peer in peers() {
            let state = states.first { $0.hostID == peer.hostID }
            let readiness = state?.readiness
            // A Mac that hasn't said what it holds isn't known to have the repo; one that says so with no keys
            // (an older build) has none this dispatch can name.
            let hasRepo: Bool? = readiness.map { $0.repoKeys.contains(record.repoKey) }
            // Design pieces go only to a Mac that holds the fleet's designs (`fleet.designs.v2`): an older one isn't ready for them.
            let designs = !record.designReferences.isEmpty && peer.connected
                && capabilities(of: peer.hostID)?.contains(RemoteProtocol.fleetDesignsCapability) != true ? [FleetPlacement.Lack.sharedDesigns] : []
            // A loop's step goes only to a Mac that runs one for another (`fleet.dispatch.loop.v1`).
            let loops = record.kind == .loopStep && peer.connected && !runsLoopSteps(peer.hostID) ? [FleetPlacement.Lack.loopSteps] : []
            macs.append(FleetPlacement.Mac(
                hostID: peer.hostID, name: peer.name, isLocal: false, connected: peer.connected, hasRepo: hasRepo,
                lacks: (readiness?.lacks ?? []) + (state?.check?.lacks ?? []) + designs + loops, sample: state?.sample, sampleAge: state?.sampleAge,
                weight: weight(peer.hostID), inFlight: inFlight(peer.hostID), models: readiness?.models,
                unverified: Set(readiness?.unverifiedHarnesses ?? [])))
        }
        return macs
    }

    /// `host`: the Mac the sender named, when it did.
    static func refusal(_ code: String, _ detail: String?, host: String? = nil) -> FleetDispatchRefusal {
        let message: String = switch code {
        case FleetDispatchCode.modelMissing:
            host.map { "\($0) has no model \(detail ?? "by that name"): its provider isn't installed or signed in there. Choose another model, or another Mac." }
                ?? "No Mac that could take it has the model \(detail ?? "it names"): its provider isn't installed or signed in there. Choose another model."
        case FleetDispatchCode.noSuchHost: "No Mac named \(detail ?? "that") is in the fleet. fleet_hosts lists them."
        case FleetDispatchCode.repoMissing: detail.map { "\($0) doesn't have this repository." } ?? "No Mac that can take work has this repository."
        case FleetDispatchCode.cloneFailed: "That Mac couldn't clone this repository\(detail.map { ": \($0)" } ?? "")."
        case FleetDispatchCode.repoAmbiguous: "More than one folder on that Mac is this repository: \(detail ?? "")."
        case FleetDispatchCode.diskLow: "That Mac has less than 20 GiB of free disk space for Fleet worktrees. Free disk space and try again."
        case FleetDispatchCode.hostNotReady where detail == FleetPlacement.noModels:
            "That Mac isn't ready: no harness there has a model it can start. Sign in or turn one on there."
        case FleetDispatchCode.hostNotReady: "That Mac isn't ready: \(detail.map { $0 == "unknown" ? "it hasn't reported yet" : "\($0) isn't installed" } ?? "it can't run this work")."
        case FleetDispatchCode.commitUnreachable: "That Mac can't reach this commit from its origin."
        case FleetDispatchCode.fleetOff: "Fleet is off on that Mac, which runs an older Shepherd. Update it."
        default: detail.map { "\(code): \($0)" } ?? code
        }
        return FleetDispatchRefusal(code: code, message: message, detail: detail)
    }

    // MARK: Create

    /// Sends `id`'s create to its target (this Mac included). The target answers at once with the record it
    /// made; what happens after comes back as pushes. An answer that never came leaves the dispatch waiting
    /// on that Mac: a retry carries the same id, so it can't start twice.
    func send(_ id: UUID, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) {
        guard let record = outbound[id] else { return }
        guard record.checkingDelivery != true, let target = record.targetHostID, !sending.contains(id) else { return completion?(.success(record)) ?? () }
        guard isConnected(target) else {
            outbound[id]?.state = .waitingWake
            outbound[id]?.updatedAt = now
            save()
            return completion?(.success(outbound[id] ?? record)) ?? ()
        }
        sending.insert(id)
        if outbound[id]?.state != .preparing { outbound[id]?.state = .preparing; outbound[id]?.updatedAt = now; save() }
        // A snapshot leaves out what the Mac it was made for holds, which this one may lack: it gets one of its own.
        if record.kind != .move, let made = snapshots[id]?.madeFor, made != target, var fresh = outbound[id] {
            forgetSnapshot(of: &fresh)
            outbound[id] = fresh
        }
        // One kept through a wait for room holds edits the person has since chosen to leave behind. How the repository goes still stands.
        if record.kind != .move, let kept = snapshots[id], kept.waited, !kept.header.repoOnly, !wantsSnapshot(record), var fresh = outbound[id] {
            let repository = repoBundles.contains(id), incremental = incrementalBundles.contains(id)
            forgetSnapshot(of: &fresh)
            outbound[id] = fresh
            if repository { repoBundles.insert(id) }
            if incremental { incrementalBundles.insert(id) }
        }
        // A dispatch from a checkout carries a snapshot of it (slice 4c): worked out once, before the create, and looked at again after a
        // wait for room.
        if snapshots[id]?.waited != false, wantsSnapshot(record) || repoBundles.contains(id) {
            buildSnapshot(id) { [weak self] outcome in
                guard let self else { return }
                if self.roomPresses[id] != nil {
                    self.sending.remove(id)
                    self.takePress(id)
                    return
                }
                switch outcome {
                case .success:
                    if record.orchestratorWork != nil,
                       self.stopped || self.outbound[id]?.state != .preparing || self.outbound[id]?.workerRevision != record.workerRevision {
                        self.sending.remove(id)
                        return
                    }
                    self.sendCreate(id, completion: completion)
                case .failure(let refusal): self.sending.remove(id); self.snapshotFailed(id, refusal, completion: completion)
                }
            }
            return
        }
        sendCreate(id, completion: completion)
    }

    /// Do not report a queued dispatch or contact a Mac for a placement we could lose.
    private func persistPlacement(_ id: UUID, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) -> Bool {
        if commitLedger(.outbound(id)) { return true }
        if outbound[id]?.kind == .move {
            failMove(id, Self.writeRefusal.code, Self.writeRefusal.message)
        } else {
            let target = outbound[id]?.targetHostID
            let priorTarget = target.map { target in
                target != hostID && outbound[id]?.orchestratorWork == nil && (
                    savedLeft[id] == target ||
                    (savedOutbound[id]?.targetHostID == target && savedOutbound[id]?.neverSent != true)
                )
            } ?? false
            outbound[id]?.state = .failed
            outbound[id]?.failure = Self.writeRefusal.code
            outbound[id]?.failureDetail = Self.writeRefusal.message
            if priorTarget {
                // A terminal replacement still owes the former worker a stop.
                // The placement commit may already have retired savedLeft
                // before the final pre-create write fails.
                outbound[id]?.cancelPending = true
                outbound[id]?.neverSent = nil
                scheduleEvaluation()
            } else {
                outbound[id]?.cancelPending = nil
                if savedOutbound[id]?.neverSent == true { outbound[id]?.neverSent = true }
            }
            releaseSnapshot(id: id)
            save()
        }
        completion?(.failure(Self.writeRefusal))
        return false
    }

    /// The create itself, with the snapshot's header when there is one. `sending` holds `id`.
    func sendCreate(_ id: UUID, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) {
        guard let record = outbound[id], let target = record.targetHostID else { sending.remove(id); return }
        let willSend = target == hostID || (client(target) != nil
            && (record.orchestratorWork == nil || acceptsWorker(record))
            && (record.kind != .move || handoff(for: record) != nil)
            && (record.kind != .loopStep || runsLoopSteps(target)))
        // Clear proven non-send in the pre-create barrier before contacting
        // the target so any post-barrier crash assumes possible delivery.
        if willSend, record.neverSent == true { outbound[id]?.neverSent = nil }
        guard persistPlacement(id, completion: completion) else { sending.remove(id); return }
        if record.orchestratorWork != nil, record.pendingAssignment != nil || !acceptsWorker(record) {
            sending.remove(id)
            cancel(id, workerOwner: record.parentAgentID)
            return completion?(.failure(Self.refusal(FleetDispatchCode.hostNotReady, "Worker admission changed"))) ?? ()
        }
        // Where a Mac with no checkout gets the repository: this Mac's origin, and the space it is, so the checkout becomes that space there.
        if record.kind == .move, handoff(for: record) == nil {
            sending.remove(id)
            return failMove(id, FleetDispatchCode.moveRefused, "The thread is gone.")
        }
        // A loop's step sent to a Mac that can't run one (named, and asleep when it was placed) is refused here, never sent: an older
        // Shepherd would start it as an ordinary thread with no step tool, and the cycle would wait on a report that can't come.
        if record.kind == .loopStep, target != hostID, !runsLoopSteps(target) {
            sending.remove(id)
            let refusal = Self.refusal(FleetDispatchCode.hostNotReady, FleetPlacement.Lack.loopSteps.name)
            outbound[id]?.state = .failed
            outbound[id]?.failure = refusal.code
            outbound[id]?.failureDetail = refusal.detail
            outbound[id]?.updatedAt = now
            save()
            return completion?(.failure(refusal)) ?? ()
        }
        let space = record.spaceID.flatMap { wanted in host.state().spaces.first { $0.id == wanted } }
        let repo = FleetRepoSource(origin: record.origin, spaceID: record.spaceID, name: space?.name, worktreeBase: space?.worktreeBase)
        var create = FleetDispatchCreate(
            dispatchID: id, kind: record.kind, task: record.task, title: record.title, repoKey: record.repoKey, commitSHA: record.commitSHA,
            subdir: record.subdir, branch: record.branch ?? record.start?.branch.map { record.start?.place == .existingBranch ? ($0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : $0) : $0 },
            model: record.model, thinking: record.thinking,
            from: FleetDispatchSender(hostID: hostID, hostName: hostName(), agentID: record.parentAgentID, agentTitle: record.parentTitle, depth: record.parentDepth),
            snapshot: snapshots[id]?.header, repo: repo, start: record.start, move: record.kind == .move ? handoff(for: record) : nil,
            comparisonBranch: record.comparisonBranch, designReferences: record.designReferences, loopStep: record.loopStep)
        create.orchestratorWork = record.orchestratorWork
        create.workerDependency = record.workerDependency
        // A legacy receiver must reject even after a link downgrade: an ordinary
        // agent dispatch without a commit is invalid. Only affinity restores it.
        if record.workerDependency != nil { create.commitSHA = nil }
        let finish: @Sendable (Result<FleetDispatchRecord, Error>) -> Void = { [weak self] result in
            self?.queue.async { self?.created(id, result, completion: completion) }
        }
        if target == hostID {
            receiveCreate(create, from: hostID) { reply in
                switch reply {
                case .success(let record): finish(.success(record))
                case .failure(let refusal): finish(.failure(RemoteHostClientError.rejected(code: refusal.code, message: refusal.message)))
                }
            }
        } else if let link = client(target) {
            // A cancel still owed to this Mac, from when the work was sent elsewhere, goes first on the same link: it would stop this try
            // if it came after, and the old record would answer for this one.
            let owed = owedCancels[id]?.contains(target) == true
            if record.orchestratorWork != nil {
                // Burn the proof only with a link and immediately before handing off to transport.
                // A failed local commit cannot have transmitted anything; never invent proof for retries.
                outbound[id]?.workerUnsent = nil
                guard !owed, commitLedger(.outbound(id)) else {
                    outbound[id]?.workerUnsent = record.workerUnsent
                    sending.remove(id)
                    cancel(id, workerOwner: record.parentAgentID)
                    return completion?(.failure(Self.writeRefusal)) ?? ()
                }
            }
            if !owed { creating.insert(id) }
            Task { [weak self] in
                do {
                    if owed {
                        try await Self.tellCancel(id, over: link)
                        let wanted = await self?.queue.run { self?.readyToCreate(id, on: target) ?? false } ?? false
                        guard wanted else { return finish(.failure(RemoteHostClientError.disconnected)) }
                    }
                    finish(.success(try await link.fleetDispatchCreate(create)))
                } catch { finish(.failure(error)) }
            }
        } else {
            sending.remove(id)
            outbound[id]?.state = .waitingWake
            save()
            completion?(.success(outbound[id] ?? record))
        }
    }

    /// The Mac `target` answered the cancel it was owed: whether the work still goes there. It can have been stopped during the wait.
    private func readyToCreate(_ id: UUID, on target: UUID) -> Bool {
        cancelSettled(id, on: target)
        guard let record = outbound[id], record.targetHostID == target, record.state.isLive,
              commitLedger(.outbound(id)) else { return false }
        creating.insert(id)
        return true
    }

    func created(_ id: UUID, _ result: Result<FleetDispatchRecord, Error>, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) {
        sending.remove(id)
        creating.remove(id)
        awaitingRepository.remove(id)
        guard var record = outbound[id] else { return }
        record.neverSent = nil
        guard record.state == .preparing || record.state == .waitingWake else {
            // The person stopped it, or the target already reported: nothing to add. A cancel that waited for this answer goes now.
            sendCancel(id)
            completion?(.success(stopStatus(outbound[id] ?? record)))
            takePress(id)
            return
        }
        switch result {
        case .success(let theirs):
            guard matchesWorker(theirs, record) else {
                // A mismatched acknowledgement proves neither acceptance nor refusal.
                roomWaits[id] = nil
                record.checkingDelivery = true
                outbound[id] = record
                save()
                scheduleEvaluation()
                completion?(.success(record))
                return
            }
            roomWaits[id] = nil
            if theirs.state == .waitingRoom {
                // The target is full and kept nothing. Auto can choose again; a named request
                // still waits for that Mac and can show its last reported running count.
                record.state = .waitingRoom
                // A move's thread is stopped, so its copy can't go stale.
                if record.kind != .move { snapshots[id]?.waited = true }
                if FleetPlacement.isAuto(record.requestedHost) {
                    record.targetHostID = nil
                    record.targetHostName = nil
                } else {
                    record.hostRunningDispatches = theirs.hostRunningDispatches
                }
            } else {
                merge(theirs, into: &record)
            }
            record.updatedAt = now
            if record.state == .waitingRoom, record.kind != .move { roomWaits[id] = record }
            outbound[id] = record
            // The target took the work and is waiting for the rest of the snapshot.
            let needsTransfer = theirs.state == .preparing && snapshots[id] != nil
            if !commitLedger(.outbound(id)), needsTransfer {
                return snapshotFailed(id, Self.writeRefusal, completion: completion)
            }
            completion?(.success(record))
            if !takePress(id), needsTransfer { transfer(id) }
        case .failure(let error):
            if case RemoteHostClientError.rejected(let code, _) = error, !Self.transportCodes.contains(code) {
                let known = [FleetDispatchCode.repoMissing, FleetDispatchCode.repoAmbiguous, FleetDispatchCode.commitUnreachable, FleetDispatchCode.cloneFailed,
                             FleetDispatchCode.hostNotReady, FleetDispatchCode.modelMissing, FleetDispatchCode.snapshotTooLarge, FleetDispatchCode.snapshotMismatch,
                             FleetDispatchCode.snapshotFailed, FleetDispatchCode.invalid, FleetDispatchCode.alreadyHere, FleetDispatchCode.moveRefused, FleetDispatchCode.diskLow]
                if record.kind == .move {
                    failMove(id, known.contains(code) ? code : FleetDispatchCode.refused, known.contains(code) ? nil : code)
                    return completion?(.failure(Self.refusal(outbound[id]?.failure ?? code, outbound[id]?.failureDetail))) ?? ()
                }
                record.state = .failed
                record.failure = known.contains(code) ? code : FleetDispatchCode.refused
                record.failureDetail = known.contains(code) ? nil : code
                record.updatedAt = now
                outbound[id] = record
                save()
                completion?(.failure(Self.refusal(record.failure ?? code, record.failureDetail)))
            } else {
                if record.kind == .move {
                    // Moves have their own commit handshake.
                    record.state = .waitingWake
                } else {
                    record.state = .preparing
                    record.checkingDelivery = true
                    roomWaits[id] = nil
                }
                record.updatedAt = now
                outbound[id] = record
                save()
                completion?(.success(record))
            }
            takePress(id)
        }
        scheduleEvaluation()
    }

    /// Codes that say the request didn't get an answer, not that it was refused.
    static let transportCodes: Set<String> = ["not_sent", "timeout", "closed", "disconnected", "protocol"]

    private func mergeTitle(_ theirs: FleetDispatchRecord, into record: inout FleetDispatchRecord) {
        guard let revision = theirs.titleRevision, revision > (record.titleRevision ?? 0) else { return }
        let title = SessionServer.cleanSessionName(theirs.title)
        guard !title.isEmpty else { return }
        record.title = title
        record.titleRevision = revision
        record.updatedAt = now
    }

    /// Older peers included dialog text in activity. Neither archive it nor project it into a W.
    static func receivedActivity(_ activity: String?, for record: FleetDispatchRecord) -> String? {
        guard record.orchestratorWork != nil, let activity else { return activity }
        if activity == "consulting" { return activity }
        if activity.hasPrefix("waiting on you") { return "waiting on you" }
        return activity == "working" || activity == "idle" ? activity : nil
    }

    /// Takes what the target says into the sender's record. A finished sender record never moves back.
    func merge(_ theirs: FleetDispatchRecord, into record: inout FleetDispatchRecord) {
        guard matchesWorker(theirs, record) else { return }
        mergeTitle(theirs, into: &record)
        if record.checkingDelivery == true, [.running, .failed, .cancelled].contains(theirs.state) {
            record.checkingDelivery = nil
        }
        guard record.state.isLive else { return }
        if record.orchestratorWork != nil, record.state == .delivering { return }
        if record.kind == .move { return mergeMove(theirs, into: &record) }
        // A failed clone told a second time (the push and the answer to a status question both bring it) is the same attempt, already
        // answered: the repository is on its way, and a clone from it never says this.
        // (`clone_failed` is only ever said while preparing: once the thread runs it is stale.)
        if theirs.state == .failed, [FleetDispatchCode.cloneFailed, FleetDispatchCode.commitUnreachable].contains(theirs.failure ?? ""),
           record.state != .preparing || awaitingRepository.contains(record.id) { return }
        if record.orchestratorWork != nil {
            if theirs.state == .failed, theirs.failure == FleetDispatchCode.commitUnreachable,
               record.state == .preparing, record.remoteAgentID == nil, theirs.remoteAgentID == nil,
               theirs.workerStarted == false, record.workerBundle == nil, canSendRepository(record),
               pins[record.id]?.sha == record.commitSHA {
                // commitLedger writes pins before outbound. A crash between writes leaves
                // the older revision, so the failure still passes the normal newer fence.
                pins[record.id]?.workerCommitRetry = theirs
                record.workerRevision = theirs.workerRevision
                record.workerStarted = theirs.workerStarted
                record.checkingDelivery = true
                record.updatedAt = now
                let id = record.id
                queue.async { [weak self] in
                    guard let self, !self.stopped, let current = self.outbound[id], current.checkingDelivery == true else { return }
                    self.probeDelivery(current)
                }
                return
            }
            record.workerRevision = theirs.workerRevision
            record.workerStarted = theirs.workerStarted
            record.checkingDelivery = nil
            if [.done, .delivering].contains(theirs.state), let text = theirs.resultText {
                record.resultText = String(text.prefix(FleetDispatchProtocol.maxResultBytes))
                record.resultBranchFacts = theirs.resultBranchFacts
                record.state = .delivering
                record.activity = nil
                releaseSnapshot(id: record.id)
            }
        }
        record.remoteAgentID = theirs.remoteAgentID ?? record.remoteAgentID
        record.branch = theirs.branch ?? record.branch
        record.activity = Self.receivedActivity(theirs.activity, for: record) ?? record.activity
        record.targetHostName = record.targetHostName ?? theirs.targetHostName
        // Where a clone on the target stands, while it is cloning.
        record.clone = theirs.state == .preparing ? theirs.clone : nil
        // The target has the repository and can't fetch the commit from its origin: the commits it lacks go as a bundle of their own,
        // once. Its word decides, not this Mac's remote-tracking refs: a branch GitHub deleted after a squash merge stays in them until
        // a prune, so a commit that looks pushed here can be one origin no longer serves.
        if record.orchestratorWork == nil, theirs.state == .failed, theirs.failure == FleetDispatchCode.commitUnreachable, record.state == .preparing, canSendRepository(record),
           snapshots[record.id]?.header.bundle == nil {
            record.failure = nil
            record.failureDetail = nil
            record.updatedAt = now
            let id = record.id
            awaitingRepository.insert(id)
            queue.async { [weak self] in self?.sendRepository(id, incremental: true) }
            return
        }
        // The target couldn't clone the repository from origin: send it the repository itself, when there is a snapshot to send it with.
        if record.orchestratorWork == nil, theirs.state == .failed, theirs.failure == FleetDispatchCode.cloneFailed, record.state == .preparing, canSendRepository(record) {
            record.failure = nil
            record.failureDetail = nil
            let named = record.spaceID.flatMap { wanted in host.state().spaces.first { $0.id == wanted }?.name }
            record.clone = FleetCloneProgress(name: FleetRepoClone.folderName(repoKey: record.repoKey, name: named), source: hostName(), viaBundle: true)
            record.updatedAt = now
            let id = record.id
            awaitingRepository.insert(id)
            queue.async { [weak self] in self?.sendRepository(id) }
            return
        }
        switch theirs.state {
        case .preparing: if record.state != .running { record.state = .preparing }
        case .running: record.state = .running
        case .failed:
            record.state = .failed
            record.activity = nil
            // No way to send the repository: the clone's own failure is the dispatch's, with git's words.
            record.failure = theirs.failure == FleetDispatchCode.cloneFailed ? FleetDispatchCode.repoMissing : theirs.failure ?? FleetDispatchCode.refused
            record.failureDetail = theirs.failureDetail
        case .cancelled:
            record.state = .cancelled
            record.activity = nil
        default: break
        }
        record.updatedAt = now
        if !record.state.isLive || record.state == .running { releaseSnapshot(id: record.id) }
    }

    // MARK: Following (sender, server queue)

    /// Whether what `peer` says of `record` is about this try: one still owed a cancel speaks of an earlier one, which it is to drop.
    func speaks(_ peer: UUID, for record: FleetDispatchRecord) -> Bool {
        record.targetHostID == peer && owedCancels[record.id]?.contains(peer) != true
    }

    /// The Mac running a dispatch told us where it stands (`fleetDispatchChanged`).
    func changed(_ theirs: FleetDispatchRecord, from peer: UUID) -> Bool {
        guard var record = outbound[theirs.id], speaks(peer, for: record), matchesWorker(theirs, record) else { return false }
        record.neverSent = nil
        // The thread this sent work to moved on to another Mac: the work is that Mac's now, and so is its result.
        if let moved = theirs.movedOn, !localStopPending(record), record.kind != .move, record.orchestratorWork == nil, record.checkingDelivery != true {
            mergeTitle(theirs, into: &record)
            record.targetHostID = moved.hostID
            record.targetHostName = moved.hostName
            record.updatedAt = now
            outbound[record.id] = record
            // Told to drop an earlier try, it would stop this one, and until then it isn't heard.
            if record.state.isLive { cancelSettled(record.id, on: moved.hostID) }
            return commitLedger(.outbound(record.id))
        }
        merge(theirs, into: &record)
        outbound[record.id] = record
        return commitLedger(.outbound(record.id))
    }

    /// The thread finished a run (`fleetDispatchResult`): keep the result, then wake the parent with it. A loop step's report goes to
    /// its loop (`onLoopStep`).
    func result(_ id: UUID, text: String, facts: FleetBranchFacts?, loopReport: LoopStepReport? = nil, from peer: UUID) -> Bool {
        guard var record = outbound[id], record.orchestratorWork == nil, speaks(peer, for: record) else { return false }
        // A dispatch that was stopped, or already failed, takes no result; the target is told it arrived.
        guard record.state.isLive else {
            return savedOutbound[id] == record || commitLedger(.outbound(id))
        }
        record.checkingDelivery = nil
        record.resultText = String(text.prefix(FleetDispatchProtocol.maxResultBytes))
        record.resultBranchFacts = facts
        if record.kind == .loopStep { record.loopReport = loopReport }
        record.activity = nil
        record.state = .delivering
        record.updatedAt = now
        outbound[id] = record
        guard commitLedger(.outbound(id)) else { return false }
        deliverResult(id)
        return true
    }

    /// Wakes the parent with the result, once. A parent whose pi isn't connected keeps the record in
    /// `delivering`; it goes when that pi next serves (`parentConnected`) or the next evaluation.
    func deliverResult(_ id: UUID) {
        guard let record = outbound[id], record.state == .delivering, record.orchestratorWork == nil, !delivering.contains(id) else { return }
        guard savedOutbound[id] == record || commitLedger(.outbound(id)) else { return }
        guard let parent = record.parentAgentID else {
            // A thread the person started has no parent: its result is the thread.
            outbound[id]?.state = .done
            outbound[id]?.updatedAt = now
            return save()
        }
        guard host.state().agents.contains(where: { $0.id == parent }) else {
            outbound[id]?.state = .cancelled
            outbound[id]?.failureDetail = "parent_gone"
            outbound[id]?.updatedAt = now
            return save()
        }
        if readResults.contains(id) {
            outbound[id]?.state = .done
            outbound[id]?.updatedAt = now
            return save()
        }
        delivering.insert(id)
        let sent = Self.resultDelivery(record)
        let wake = host.wakeParent
        Task.detached { [weak self] in
            let delivered = await wake(parent, sent.text, id, sent.agent)
            self?.queue.async {
                guard let self else { return }
                self.delivering.remove(id)
                // Stopped while it was on its way: it stays stopped, and the parent isn't woken twice.
                guard self.outbound[id]?.state == .delivering else { return }
                if delivered {
                    self.outbound[id]?.state = .done
                    self.outbound[id]?.updatedAt = self.now
                    self.save()
                } else {
                    self.scheduleEvaluation()
                }
            }
        }
    }

    /// The text a parent is woken with: the thread's last message, framed as another agent's words, and
    /// the facts of its branch.
    static func resultMessage(_ record: FleetDispatchRecord) -> String {
        resultDelivery(record).text
    }

    /// The result wake and the trusted record the host carries beside it. The sender is the
    /// dispatched thread, known by its remote id when one was named.
    static func resultDelivery(_ record: FleetDispatchRecord) -> (text: String, agent: NativeAgentMessage) {
        let place = record.targetHostName ?? "another Mac"
        var body = "Result from \(record.title) on \(place):\n\(record.resultText ?? "")"
        if let facts = record.resultBranchFacts, facts.head != nil {
            let commits = facts.ahead == 1 ? "1 commit" : "\(facts.ahead) commits"
            let files = facts.filesChanged == 1 ? "1 file" : "\(facts.filesChanged) files"
            let push = facts.originCheckFailed == true ? "could not verify origin" : facts.pushed ? "pushed to origin" : "not on origin"
            body += "\n\nBranch \(facts.branch): \(commits) ahead of \(facts.comparedTo ?? "the start"), \(push), "
                + "\(files) changed (+\(facts.insertions) -\(facts.deletions))."
        } else if let branch = record.branch ?? record.resultBranchFacts?.branch {
            body += "\n\nBranch \(branch): branch work unavailable."
        }
        if record.resultBranchFacts?.uncommittedCheckFailed == true {
            body += " Could not check the checkout for uncommitted work."
        } else {
            let modified = record.resultBranchFacts?.uncommittedModified ?? 0
            let untracked = record.resultBranchFacts?.uncommittedUntracked ?? 0
            let (total, overflow) = modified.addingReportingOverflow(untracked)
            if !overflow, modified >= 0, untracked >= 0, total > 0 {
                let parts = [modified > 0 ? "\(modified) modified" : nil, untracked > 0 ? "\(untracked) untracked" : nil].compactMap { $0 }
                body += " Uncommitted in the checkout on \(place): \(total) \(total == 1 ? "file" : "files") (\(parts.joined(separator: ", "))). Counts include any edits sent with the dispatch."
            }
        }
        let sender = "\(record.title) on \(place)"
        return (AgentMessageFraming.framed(from: sender, body),
                NativeAgentMessage(senderID: record.remoteAgentID?.rawValue, senderName: sender, body: body))
    }

    /// `agentID`'s model was given `output` by `fleet_wait` or `fleet_read`: notes the results that are in it whole. One cut short, or
    /// longer than `limit`, isn't: its message still goes.
    func resultRead(by agentID: AgentID, in output: String, limit: Int) {
        for record in outbound.values where record.parentAgentID == agentID && [.delivering, .done].contains(record.state) {
            guard let text = record.resultText, !text.isEmpty, text.utf8.count <= limit,
                  output.contains("dispatch \(record.id.uuidString.lowercased()): "), output.contains("\n<<<\n\(text)\n>>>") else { continue }
            readResults.insert(record.id)
        }
    }

    /// A parent thread's pi connected: results held for it go now.
    func parentConnected(_ agentID: AgentID) {
        for record in outbound.values where record.parentAgentID == agentID && record.state == .delivering { deliverResult(record.id) }
    }

    // MARK: Stopping

    // A local status miss (including an owner mismatch) isn't a receiver receipt.
    // Stop must still fence that attempt even if reconciliation already marked it failed.
    private func localStatusMiss(_ record: FleetDispatchRecord) -> Bool {
        record.targetHostID == hostID && record.orchestratorWork == nil && record.kind != .move
            && record.state == .failed && record.failure == FleetDispatchCode.peerGone
    }

    static let stopPendingRefusal = FleetDispatchRefusal(code: FleetDispatchCode.hostNotReady,
        message: "Stop requested. This Mac has not confirmed that the dispatched thread stopped.")

    func localStopPending(_ record: FleetDispatchRecord) -> Bool {
        record.targetHostID == hostID && record.state == .cancelled && record.cancelPending == true
            && record.orchestratorWork == nil && record.kind != .move
    }

    /// Agents in host state that this dispatch try owns but its receiver record never named: a crash between
    /// `createThread` and `prepared` orphaned them. Fast-settling must adopt (then prove) or retain, never skip them.
    private func orphanStopThreads(for record: FleetDispatchRecord) -> [Agent] {
        guard record.remoteAgentID == nil else { return [] }
        return host.state().agents.filter { agent in
            guard let origin = agent.dispatchedFrom,
                  origin.dispatchID == record.id,
                  origin.hostID == record.parentHostID,
                  origin.agentID == record.parentAgentID,
                  origin.at == record.createdAt else { return false }
            return true
        }
    }

    /// A thread came out for a try that will not run it (stopped first, orphaned by a crash, or its design pieces
    /// failed): name it on the receipt with its launch markers, so a local Stop proves its exit instead of missing it.
    /// True when the naming reached disk; a failure leaves the entry dirty for the caller to restore or recommit.
    @discardableResult
    func noteCreatedThread(_ id: UUID, _ agent: AgentID) -> Bool {
        guard var entry = inbound[id] else { return false }
        entry.record.remoteAgentID = agent
        if let owned = host.localStopMarkers(entry.record), !owned.isEmpty {
            entry.localStopMarkers = owned
        } else {
            entry.localStopUnprovable = true
        }
        inbound[id] = entry
        return commitLedger(.inbound(id))
    }

    /// Same queue, two independent durable receipts. Never route a generic
    /// cancel to a worker, moved thread or another parent's dispatch.
    private func cancelHere(_ id: UUID) {
        guard let mine = outbound[id], localStopPending(mine), mine.parentHostID == hostID else { return }
        func matches(_ other: FleetDispatchRecord) -> Bool {
            other.id == id && other.kind == mine.kind && other.orchestratorWork == nil && other.movedOn == nil
                && !localStatusMiss(other)
                && other.parentHostID == hostID && other.targetHostID == hostID && other.parentAgentID == mine.parentAgentID
                && other.repoKey == mine.repoKey && other.commitSHA == mine.commitSHA
                && (mine.remoteAgentID == nil || mine.remoteAgentID == other.remoteAgentID)
        }
        let cancel = FleetCancel(id: id, host: hostID)
        guard !cancelling.contains(cancel), let entry = inbound[id], matches(entry.record),
              let saved = savedInbound[id], matches(saved.record),
              saved.record.createdAt == entry.record.createdAt else { return }
        // A cold-restart orphan whose pre-crash markers are gone can never prove exit: a later session must
        // neither fast-settle nor substitute its markers. Retain forever instead of settling without proof.
        if entry.localStopUnprovable { return }
        // Nothing to stop, durably: no thread was ever made for this try and creation has drained. A thread
        // that arrives late names itself on the receipt first (`prepared`), which takes the proof path below.
        // A crash between `createThread` and `prepared` orphans the thread in host state instead: adopt it
        // (fence first, then the one signal it is still owed) so the stop proves its exit on retry.
        if entry == saved, !entry.record.state.isLive, entry.record.remoteAgentID == nil,
           working[id] == nil, clones[id] == nil {
            let orphans = orphanStopThreads(for: entry.record)
            if orphans.isEmpty { return cancelSettled(id, on: hostID) }
            if orphans.count == 1, orphans[0].movedTo == nil {
                // Fence first, durably: only a committed adoption earns its signal.
                guard noteCreatedThread(id, orphans[0].id) else {
                    inbound[id] = entry
                    return
                }
                host.terminateThread(orphans[0].id)
            }
            return
        }
        // The run ended before the stop arrived: its thread idles in a live serving session and no turn or helper
        // is running. The idle thread is spared, as a remote stop spares it. Anything else — a receipt this stop
        // already drove to `cancelled`, frozen markers, an unserved or helping thread, or an unverified owner —
        // still proves the exit below.
        if entry == saved, [.done, .failed].contains(entry.record.state),
           working[id] == nil, clones[id] == nil, let agent = entry.record.remoteAgentID,
           entry.localStopMarkers == nil, let facts = host.threadFacts(agent),
           facts.served, facts.alive, !facts.waitingOnHelpers, facts.stopProblem == nil,
           facts.status == .idle || facts.status == .done,
           let owned = host.localStopMarkers(entry.record), !owned.isEmpty {
            return cancelSettled(id, on: hostID)
        }
        // No receipt yet and nothing durably frozen means no signal went out (control signals only after it
        // commits), so the fence follows the thread as it stands. Already-frozen markers stand as they are:
        // a later session's markers cannot substitute for them, and a cold restart must not wedge on them.
        if !entry.cancelledBySender, entry.record.remoteAgentID != nil, saved.localStopMarkers == nil {
            guard let owned = host.localStopMarkers(entry.record), !owned.isEmpty else { return }
            inbound[id]?.localStopMarkers = owned
        }
        func verify(_ receipt: FleetDispatchRecord) {
            guard matches(receipt), !receipt.state.isLive,
                  let durable = savedInbound[id], durable.record == receipt, durable.cancelledBySender,
                  outbound[id] == mine, working[id] == nil, clones[id] == nil,
                  inbound[id] == durable else { return }
            // A durably committed provably-empty receipt settles at once instead of waiting for the next tick:
            // no thread was ever named and none hides in host state.
            if receipt.remoteAgentID == nil, orphanStopThreads(for: receipt).isEmpty {
                return cancelSettled(id, on: hostID)
            }
            guard let markers = durable.localStopMarkers, !markers.isEmpty else { return }
            // The receiver saves before requesting termination. A terminal record
            // alone (including after restart) says nothing about process exit.
            cancelling.insert(cancel)
            host.confirmLocalExit(receipt, markers) { [weak self] quiet in
                guard let self else { return }
                self.cancelling.remove(cancel)
                guard quiet, !self.stopped, self.inbound[id] == durable, self.savedInbound[id] == durable,
                      self.outbound[id] == mine, self.savedOutbound[id] == mine,
                      self.working[id] == nil, self.clones[id] == nil else { return }
                self.cancelSettled(id, on: self.hostID)
            }
        }
        if entry.cancelledBySender, entry == saved, !entry.record.state.isLive {
            // Do not rewrite or re-signal a terminal receipt on every evaluation.
            verify(entry.record)
        } else {
            control(id, .cancel, from: hostID) { result in
                if case .success(let receipt) = result { verify(receipt) }
            }
        }
    }

    /// Stop or delete on a thread cancels every live dispatch it owns: the records end `cancelled` and no
    /// result wakes the thread back up. The thread there is stopped when the target is reachable.
    func cancelDispatches(ownedBy agentID: AgentID) {
        var any = false
        for record in outbound.values where record.parentAgentID == agentID && (record.state.isLive || localStatusMiss(record)) {
            cancel(record.id, save: false, workerOwner: agentID)
            any = true
        }
        if any { save() }
    }

    /// Cancels one dispatch the sender holds and stops its thread (best effort, now or when the Mac is reachable).
    func cancel(_ id: UUID, save shouldSave: Bool = true, workerOwner: AgentID? = nil) {
        guard var record = outbound[id] else { return }
        if localStopPending(record) { return sendCancel(id) }
        let missed = localStatusMiss(record)
        guard record.state.isLive || missed else { return }
        if record.orchestratorWork != nil, workerOwner == nil || workerOwner != record.parentAgentID { return }
        if record.kind == .move { return cancelMove(id) }
        // A held one with a target may be running there: the answer to its create can have been lost before the restart.
        let unsent = record.orchestratorWork != nil && record.workerUnsent == true
        let accepted = missed || record.state == .running || record.state == .delivering
        let sent = !unsent && record.targetHostID != nil && record.neverSent != true && (accepted || [.preparing, .waitingWake, .heldRestart].contains(record.state))
        record.checkingDelivery = nil
        if missed { record.failure = nil }
        record.neverSent = nil
        record.state = .cancelled
        // Local create installs an entry on this queue before returning. A stop
        // before admission has no receiver to chase.
        let local = record.targetHostID == hostID
        let needsStop = !local || (record.orchestratorWork == nil
            && (accepted || sending.contains(id) || creating.contains(id) || inbound[id] != nil || savedInbound[id] != nil))
        record.cancelPending = sent && needsStop ? true : nil
        record.updatedAt = now
        outbound[id] = record
        releaseSnapshot(id: id)
        if let left = leftBehind.removeValue(forKey: id) { owe(id, to: left) }
        if shouldSave { save() }
        if owedCancels[id] != nil || record.cancelPending == true {
            sendCancel(id)
            scheduleEvaluation()
        }
        if local, sent, record.orchestratorWork != nil {
            queue.async { [weak self] in self?.control(id, .cancel, from: self?.hostID ?? UUID()) { _ in } }
        }
    }

    /// Tells each Mac still to be told that `id` stopped, until it answers or says it has none.
    func sendCancel(_ id: UUID) {
        // Never clear an unsaved debt (including a local "no longer paired"
        // answer) before its handoff from leftBehind has committed.
        if owedCancels[id] != savedCancels[id] || pendingCancel(id) != nil && savedOutbound[id] != outbound[id] {
            guard commitLedger(.outbound(id)) else { return }
        }
        var targets = owedCancels[id] ?? []
        if let pending = pendingCancel(id) { targets.insert(pending) }
        for target in targets { sendCancel(id, to: target) }
    }

    private func sendCancel(_ id: UUID, to target: UUID) {
        // The Mac the work is going to again is told by the create itself (`sendCreate`), and one a create is on its way to is told once
        // it has answered (`created`), so the two can't cross.
        if let record = outbound[id], record.targetHostID == target, record.state.isLive || creating.contains(id) { return }
        if target == hostID { return cancelHere(id) }
        // A Mac that left the fleet can't be told.
        guard peers().contains(where: { $0.hostID == target }) else { return cancelSettled(id, on: target) }
        let cancel = FleetCancel(id: id, host: target)
        guard !cancelling.contains(cancel), let link = client(target) else { return }
        cancelling.insert(cancel)
        Task { [weak self] in
            let settled: Bool
            do { try await Self.tellCancel(id, over: link); settled = true }
            catch { settled = false }
            self?.queue.async {
                guard let self else { return }
                self.cancelling.remove(cancel)
                if settled { self.cancelSettled(id, on: target) }
            }
        }
    }

    /// Returns once the Mac over `link` has answered the cancel, a refusal included; throws when it didn't answer.
    private static func tellCancel(_ id: UUID, over link: RemoteHostClient) async throws {
        do { _ = try await link.fleetDispatchControl(id, .cancel) }
        catch RemoteHostClientError.rejected(let code, _) where !transportCodes.contains(code) && code != writeRefusal.code {}
    }

    /// The Mac still to be told that the record `id` itself stopped.
    private func pendingCancel(_ id: UUID) -> UUID? {
        guard let record = outbound[id], [.cancelled, .failed].contains(record.state), record.cancelPending == true else { return nil }
        return record.targetHostID
    }

    private func cancelSettled(_ id: UUID, on target: UUID) {
        let pending = pendingCancel(id) == target
        guard pending || owedCancels[id]?.contains(target) == true else { return }
        if pending { outbound[id]?.cancelPending = nil }
        owedCancels[id]?.remove(target)
        if owedCancels[id]?.isEmpty == true { owedCancels[id] = nil }
        save()
        if target == hostID, savedOutbound[id]?.cancelPending == true { outbound[id]?.cancelPending = true }
    }

    /// Controls a dispatch only for the thread that sent it.
    func agentControl(from agentID: AgentID, key: String, _ control: FleetDispatchControl,
                      reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        guard let record = dispatch(forKey: key, agent: agentID) else {
            return reply(.failure(.init(code: FleetDispatchProtocol.Code.unknownDispatch, message: "This thread has no dispatch \(key).")))
        }
        if record.orchestratorWork != nil, control != .status {
            return reply(.failure(Self.workerOwnershipRefusal))
        }
        switch control {
        case .status:
            readStatus(record, reply: reply)
        case .cancel:
            cancel(record.id)
            if let current = outbound[record.id], localStopPending(current) { return reply(.failure(Self.stopPendingRefusal)) }
            reply(.success(outbound[record.id] ?? record))
        case .close:
            closeRemoteThread(record, reply: reply)
        case .rename:
            renameRemoteThread(record, control: control, reply: reply)
        case .worker, .workerFact, .commit:
            reply(.failure(.init(code: FleetDispatchCode.invalid, message: "Not available to thread tools.")))
        case .message(let text, let delivery):
            // Once the other Mac has made the thread, it answers for it (still starting, or stopped): only a dispatch with no thread yet
            // is answered here.
            if record.state == .preparing, record.remoteAgentID == nil {
                return reply(.failure(.init(code: "starting", message: "The dispatch is still being prepared.")))
            }
            guard record.closeReport == nil, let target = record.targetHostID,
                  [.preparing, .running, .delivering, .done].contains(record.state) else {
                return reply(.failure(.init(code: "not_running", message: "That dispatch isn't running, so there is no thread to message (it is \(record.state.rawValue)).")))
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return reply(.failure(.init(code: FleetDispatchCode.invalid, message: "The message is empty.")))
            }
            let send: @Sendable (Result<FleetDispatchRecord, Error>) -> Void = { [weak self] result in
                self?.queue.async {
                    guard let self else { return }
                    switch result {
                    case .success(let theirs):
                        guard var mine = self.outbound[record.id], mine.state != .cancelled, mine.closeReport == nil else {
                            return reply(.failure(.init(code: "not_running", message: "The dispatch was stopped or closed.")))
                        }
                        // A new run begins: the earlier result is spent and the next one is delivered when it comes.
                        if theirs.state == .running {
                            mine.state = .running
                            self.readResults.remove(record.id)
                            mine.resultText = nil
                            mine.resultBranchFacts = nil
                            mine.activity = Self.receivedActivity(theirs.activity, for: mine)
                        }
                        mine.remoteAgentID = theirs.remoteAgentID ?? mine.remoteAgentID
                        mine.updatedAt = self.now
                        self.outbound[mine.id] = mine
                        self.save()
                        // The receiver can finish a very short turn before the send acknowledgement
                        // reopens our record. Recover its result if that push arrived in the meantime.
                        self.readStatus(mine, reply: reply)
                    case .failure(let error):
                        if case RemoteHostClientError.rejected(let code, let message) = error {
                            reply(.failure(.init(code: code, message: message)))
                        } else {
                            reply(.failure(.init(code: "unreachable", message: "That Mac didn't answer in time. The message may still arrive.")))
                        }
                    }
                }
            }
            if !askThread(on: target, record.id, .message(text: text, delivery: delivery), then: send) {
                reply(.failure(.init(code: "unreachable", message: "That Mac isn't connected right now.")))
            }
        }
    }

    /// Sends `command` about dispatch `id` to the Mac running it, this one included. False, with `then` never called, when
    /// there is no link to that Mac.
    @discardableResult
    func askThread(on target: UUID, _ id: UUID, _ command: FleetDispatchControl,
                   then: @escaping @Sendable (Result<FleetDispatchRecord, Error>) -> Void) -> Bool {
        if target == hostID {
            control(id, command, from: hostID) { result in
                then(result.mapError { refusal -> Error in RemoteHostClientError.rejected(code: refusal.code, message: refusal.message) })
            }
        } else if let link = client(target) {
            Task { do { then(.success(try await link.fleetDispatchControl(id, command))) } catch { then(.failure(error)) } }
        } else {
            return false
        }
        return true
    }

    private func renameRemoteThread(_ record: FleetDispatchRecord, control command: FleetDispatchControl,
                                    reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        if record.state == .preparing { return reply(.failure(.init(code: "starting", message: "The dispatch is still being prepared."))) }
        guard record.kind == .agentDispatch, record.closeReport == nil, let target = record.targetHostID else {
            return reply(.failure(.init(code: "not_running", message: "That dispatch has no thread to rename.")))
        }
        let offline = FleetDispatchRefusal(code: "unreachable", message: "That Mac isn't reachable right now. No rename was sent.")
        let unknown = FleetDispatchRefusal(code: "rename_unconfirmed", message: "That Mac didn't confirm the rename. The outcome is unknown; check the current name before retrying.")
        let finish: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void = { [weak self] result in
            if case .success(let renamed) = result {
                guard let self, var current = self.outbound[record.id], current.targetHostID == target,
                      renamed.id == record.id, let revision = renamed.titleRevision else { return reply(.failure(unknown)) }
                self.mergeTitle(renamed, into: &current)
                guard let confirmed = current.titleRevision, confirmed >= revision else { return reply(.failure(unknown)) }
                self.outbound[record.id] = current
                self.save()
                return reply(.success(current))
            }
            reply(result)
        }
        if target == hostID { return control(record.id, command, from: hostID, reply: finish) }
        guard let link = client(target) else { return reply(.failure(offline)) }
        guard capabilities(of: target)?.contains(RemoteProtocol.fleetDispatchRenameCapability) == true else {
            return reply(.failure(.init(code: "unsupported", message: "Update Shepherd on that Mac to rename dispatched threads.")))
        }
        Task {
            let result: Result<FleetDispatchRecord, FleetDispatchRefusal>
            do {
                result = .success(try await link.fleetDispatchControl(record.id, command))
            } catch RemoteHostClientError.rejected("not_sent", _) {
                result = .failure(offline)
            } catch RemoteHostClientError.rejected(let code, let message) where !Self.transportCodes.contains(code) {
                result = .failure(.init(code: code, message: message))
            } catch {
                result = .failure(unknown)
            }
            queue.async { finish(result) }
        }
    }

    private func closeRemoteThread(_ record: FleetDispatchRecord, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        if record.closeReport != nil { return reply(.success(record)) }
        guard record.kind == .agentDispatch, !record.state.isLive, let target = record.targetHostID else {
            return reply(.failure(.init(code: "not_settled", message: "Only a settled dispatch can be closed. Stop it first if needed.")))
        }
        if target == hostID {
            return control(record.id, .close, from: hostID) { result in
                if case .success(let closed) = result { self.rememberClose(closed) }
                reply(result)
            }
        }
        guard let link = client(target) else {
            return reply(.failure(.init(code: "unreachable", message: "That Mac isn't connected right now.")))
        }
        guard link.capabilities.contains(RemoteProtocol.fleetDispatchCloseCapability) else {
            return reply(.failure(.init(code: "unsupported", message: "Update Shepherd on that Mac to close dispatched threads.")))
        }
        Task {
            let outcome: Result<FleetDispatchRecord, FleetDispatchRefusal>
            do {
                outcome = .success(try await link.fleetDispatchControl(record.id, .close))
            } catch RemoteHostClientError.rejected(let code, let message) {
                outcome = .failure(.init(code: code, message: message))
            } catch {
                outcome = .failure(.init(code: "unreachable", message: "Close wasn't acknowledged. Try again to check."))
            }
            queue.async {
                if case .success(let closed) = outcome { self.rememberClose(closed) }
                reply(outcome)
            }
        }
    }

    private func rememberClose(_ record: FleetDispatchRecord) {
        guard let report = record.closeReport, outbound[record.id] != nil else { return }
        outbound[record.id]?.closeReport = report
        outbound[record.id]?.remoteAgentID = nil
        save()
    }

    /// Ask the receiver on demand: the sender's log can miss pushes, and pi can make progress
    /// without changing status. A live read never rewrites the log or starts the remote thread.
    private func readStatus(_ record: FleetDispatchRecord, reply: @escaping (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void) {
        if localStopPending(record) { return reply(.failure(Self.stopPendingRefusal)) }
        guard record.state == .running, record.kind != .move, let target = record.targetHostID else {
            return reply(.success(record))
        }
        let id = record.id
        let finish: @Sendable (FleetDispatchRecord?) -> Void = { [weak self] theirs in
            self?.queue.async {
                guard let self else { return }
                var latest = self.outbound[id] ?? record
                if latest.state == .running, latest.targetHostID == target, let theirs, theirs.id == id, self.matchesWorker(theirs, latest) {
                    switch theirs.state {
                    case .running:
                        latest.activity = Self.receivedActivity(theirs.activity, for: latest) ?? latest.activity
                        latest.lastThreadEventAt = theirs.lastThreadEventAt
                    case .delivering, .done, .failed, .cancelled:
                        // A missed terminal update still has the usual result/delivery semantics.
                        self.reconciled(id, .success(theirs), from: target)
                        latest = self.outbound[id] ?? latest
                    default: break
                    }
                }
                reply(.success(self.stopStatus(latest)))
            }
        }
        if target == hostID {
            control(id, .status, from: hostID) { finish(try? $0.get()) }
        } else if let link = client(target) {
            Task { finish(try? await link.fleetDispatchStatus(id)) }
        } else {
            reply(.success(record))
        }
    }

    // MARK: Following after a restart

    /// Asks the Mac each running dispatch is on how it stands: following is not resuming, the work lives
    /// on that Mac under its own recovery rules. A Mac that never heard of it ends a running dispatch
    /// `peer_gone` and leaves a preparing one held for the person.
    func reconcile() {
        guard !stopped else { return }
        evaluateMoves()
        for record in outbound.values where record.state == .preparing || record.state == .running {
            guard let target = record.targetHostID, isConnected(target), !sending.contains(record.id) else { continue }
            if record.checkingDelivery == true { probeDelivery(record); continue }
            // A move is followed by its own hand over (`evaluateMoves`); what it holds of the other Mac's progress is read when its link is back.
            if record.kind == .move {
                if record.state == .preparing, record.move?.committed != true, [.conversation, .worktree, .staged].contains(record.move?.stage) { askTarget(record.id, target) }
                continue
            }
            let id = record.id
            let finish: @Sendable (Result<FleetDispatchRecord, Error>) -> Void = { [weak self] result in
                self?.queue.async { self?.reconciled(id, result, from: target) }
            }
            askThread(on: target, id, .status, then: finish)
        }
    }

    /// An uncertain create is never repeated on a timer. Ask only the original receiver,
    /// and ignore a late answer after Stop or a newer authoritative push.
    private func probeDelivery(_ record: FleetDispatchRecord) {
        let id = record.id
        guard let target = record.targetHostID, isConnected(target), !sending.contains(id),
              deliveryProbes.insert(id).inserted else { return }
        let sent = askThread(on: target, id, .status) { [weak self] result in
            self?.queue.async {
                guard let self else { return }
                self.deliveryProbes.remove(id)
                guard !self.stopped, self.outbound[id]?.checkingDelivery == true else { return }
                self.reconciled(id, result, from: target)
            }
        }
        if !sent { deliveryProbes.remove(id) }
    }

    private func reconciled(_ id: UUID, _ result: Result<FleetDispatchRecord, Error>, from target: UUID) {
        guard var record = outbound[id], record.state == .preparing || record.state == .running, speaks(target, for: record) else { return }
        switch result {
        case .success(let theirs):
            // Never merge this as new state. Only an exact status from the original
            // receiver can restart the same dispatch before it accepted the header.
            if record.orchestratorWork != nil, record.state == .preparing,
               let revision = record.workerRevision, theirs.workerRevision == revision,
               matchesWorkerIdentity(theirs, record), pins[id]?.workerCommitRetry == theirs,
               theirs.state == .failed, theirs.failure == FleetDispatchCode.commitUnreachable,
               theirs.remoteAgentID == nil, theirs.workerStarted == false {
                guard !sending.contains(id), !transferring.contains(id), acceptsWorker(record), commitLedger() else { return }
                outbound[id]?.checkingDelivery = nil
                repoBundles.insert(id)
                incrementalBundles.insert(id)
                send(id, completion: nil)
                return
            }
            guard matchesWorker(theirs, record) else { return }
            let checking = record.checkingDelivery == true
            if checking {
                guard theirs.id == id, theirs.parentHostID == hostID, theirs.parentAgentID == record.parentAgentID,
                      theirs.targetHostID == target, theirs.commitSHA == record.commitSHA else { return }
                record.checkingDelivery = nil
            }
            merge(theirs, into: &record)
            outbound[id] = record
            save()
            // A result the Mac still holds for us comes now (it pushes it too).
            if record.orchestratorWork == nil, theirs.state == .delivering || theirs.state == .done, let text = theirs.resultText {
                _ = self.result(id, text: text, facts: theirs.resultBranchFacts, loopReport: theirs.loopReport, from: target)
            }
            if theirs.state == .preparing {
                if record.orchestratorWork == nil, checking, snapshots[id] != nil { transfer(id) }
                else { resumeSending(id) }
            }
        case .failure(let error):
            guard case RemoteHostClientError.rejected(let code, _) = error, code == FleetDispatchProtocol.Code.unknownDispatch else { return }
            record.checkingDelivery = nil
            if record.state == .running {
                record.state = .failed
                record.failure = FleetDispatchCode.peerGone
            } else {
                record.state = .heldRestart
            }
            record.updatedAt = now
            outbound[id] = record
            save()
        }
    }
}

extension FleetDispatch {
    /// The target still waits for a snapshot nothing here is sending: the process that was sending it is gone. It goes again under the same
    /// id from the saved pin, and the target says where it stands; with nothing to make it from, the dispatch ends.
    private func resumeSending(_ id: UUID) {
        guard let record = outbound[id], record.state == .preparing, record.kind != .move, record.snapshotBytes != nil,
              !sending.contains(id), !transferring.contains(id) else { return }
        if record.orchestratorWork != nil { return resumeWorkerBundle(record) }
        guard snapshots[id] == nil else { return }
        if pins[id] != nil, wantsSnapshot(record) { return send(id, completion: nil) }
        var failed = record
        endSending(&failed, FleetDispatchCode.snapshotFailed, "interrupted while sending")
    }
}

extension FleetDispatch.Inbound {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        record = try c.decode(FleetDispatchRecord.self, forKey: .record)
        expectsResult = try c.decode(Bool.self, forKey: .expectsResult)
        workerProjectPath = try c.decodeIfPresent(String.self, forKey: .workerProjectPath)
        acknowledgedWorkerRevision = try c.decodeIfPresent(UInt64.self, forKey: .acknowledgedWorkerRevision)
        startedWorking = try c.decode(Bool.self, forKey: .startedWorking)
        unsent = try c.decode(Bool.self, forKey: .unsent)
        worktree = try c.decodeIfPresent(String.self, forKey: .worktree)
        cleanupCandidates = try c.decodeIfPresent([String].self, forKey: .cleanupCandidates)
        acceptedAt = try c.decode(Double.self, forKey: .acceptedAt)
        cloneDirectory = try c.decodeIfPresent(String.self, forKey: .cloneDirectory)
        handoff = try c.decodeIfPresent(FleetMoveHandoff.self, forKey: .handoff)
        transcript = try c.decodeIfPresent(FleetBlobRef.self, forKey: .transcript)
        spaceID = try c.decodeIfPresent(SpaceID.self, forKey: .spaceID)
        madeRef = try c.decodeIfPresent(Bool.self, forKey: .madeRef) ?? false
        cancelledBySender = try c.decodeIfPresent(Bool.self, forKey: .cancelledBySender) ?? false
        localStopMarkers = try c.decodeIfPresent(Set<String>.self, forKey: .localStopMarkers)
        localStopUnprovable = try c.decodeIfPresent(Bool.self, forKey: .localStopUnprovable) ?? false
        workerLaunch = try c.decodeIfPresent(FleetDispatch.WorkerLaunch.self, forKey: .workerLaunch)
        workerStop = try c.decodeIfPresent(FleetDispatch.WorkerStop.self, forKey: .workerStop)
    }
}

extension DispatchQueue {
    /// Runs `body` on this queue and returns its value to an async caller.
    func run<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in self.async { continuation.resume(returning: body()) } }
    }

    /// `run` for a `body` that throws.
    func runThrowing<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            self.async { continuation.resume(with: Result { try body() }) }
        }
    }
}

extension String {
    var fleetNonEmpty: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
