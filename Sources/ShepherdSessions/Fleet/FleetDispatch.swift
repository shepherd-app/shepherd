import CryptoKit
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
    var wakeParent: @Sendable (AgentID, String, UUID) async -> Bool = { _, _, _ in false }
    /// The model a thread takes when it names none ("anthropic/claude-x"), for the provider whose limit holds it; nil when pi has none set.
    var defaultModel: @Sendable () -> String? = { nil }
    /// Starts a thread the way a remote client's create does (`onRemoteCreateAgent`).
    var createThread: @Sendable (RemoteCreateAgentRequest) async -> Result<AgentID, RemoteCreateAgentError> = { _ in
        .failure(RemoteCreateAgentError("host cannot create threads"))
    }
    /// Sends a thread just started its first message with design pieces (`DesignReference.string`), resolved against this Mac's designs, once
    /// its pi serves, as a person's send with them is. Throws why they didn't go.
    var sendDesignReferences: @Sendable (AgentID, String, [String]) async throws -> Void = { _, _, _ in
        throw RemoteCreateAgentError("This Mac can't send design pieces to its threads.")
    }
    /// Stops a thread's turn, as Stop does (server queue).
    var stopThread: @Sendable (AgentID) -> Void = { _ in }
    var terminateThread: @Sendable (AgentID) -> Void = { _ in }
    var authorizeRetirement: @Sendable (FleetWorkerClose) async throws -> FleetDispatchRecord = { _ in
        throw FleetDispatch.unsafeRetirement
    }
    /// Server-queue precheck for receiver-side thread/recovery/pending-input safety before sealing the owner.
    var workerRetirementSafe: @Sendable (AgentID) -> Bool = { _ in true }
    var closeThread: @Sendable (AgentID, UUID) async throws -> FleetCloseProcesses = { _, _ in .init(sessionsStopped: false, sweep: nil) }
    /// On the server queue; never queue a follow-up behind unrelated input.
    var sendWorkerTurn: (FleetWorkerTurn, String, @escaping () -> Bool, @escaping (Bool) -> Void) -> Void = { _, _, _, reply in reply(false) }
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
    /// What a restart does to a record: the held ones stay held, `heldRestart` explains why.
    struct Inbound: Codable, Hashable {
        var record: FleetDispatchRecord
        /// The thread's next settled turn is a result to send back.
        var expectsResult = true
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
        var workerOperations: Set<UUID>?
        /// Written at the deletion fence; a crash can lose the callback after state was saved.
        var retiringWorker: FleetWorkerClose?
        var workerRepo: String?
        var workerCompletedAt: Double?
        var workerRetained: Bool?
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
    var requestingRetirement: [UUID: FleetDispatchRecord] = [:]
    var retirementRetry: [UUID: WorkerBackoff] = [:]
    var retiring: [UUID: Inbound] = [:]
    /// Automatic background retirement stays off by default until all receipt, deletion,
    /// and wake-consumption integration gates are enabled together.
    var automaticWorkerRetirement = false
    var workerReceipts: [UUID: FleetDispatchRecord] = [:]
    var orchestratorReservations: [UUID: UUID] = [:]
    /// Server queue: a loop step this Mac placed changed (where it runs, how it ended, its report): its loop moves its cycle.
    var onLoopStep: ((FleetDispatchRecord) -> Void)?
    /// What each loop step's loop was last told (`loopStepSignature`), so each change is told once.
    var loopStepsTold: [UUID: String] = [:]

    let directory: URL
    var outbound: [UUID: FleetDispatchRecord] = [:]
    var inbound: [UUID: Inbound] = [:]
    enum InboundLedger { case fresh, ready, unreadable }
    private(set) var inboundLedger: InboundLedger = .fresh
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
    var workerRetries: [UUID: WorkerBackoff] = [:]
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
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent(Self.inboundFile))
            let saved = try JSONDecoder().decode([Inbound].self, from: data)
            inbound = Dictionary(saved.map { ($0.record.id, $0) }) { first, _ in first }
            workerReceipts = inbound.compactMapValues { $0.record.orchestratorWork == nil ? nil : $0.record }
            inboundLedger = .ready
        } catch CocoaError.fileReadNoSuchFile where inboundLedger == .fresh && inbound.isEmpty {
            // First use. A missing file is not an affirmative absence receipt.
        } catch {
            inboundLedger = .unreadable
            ShepherdLog.warning("Fleet cannot read the receiver ledger; keeping it for recovery")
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
        // A fix that ended before this host started is not news.
        fixesEnded = Set(outbound.values.filter { !$0.fixes.isEmpty && Self.fixEnded.contains($0.state) }.map(\.id))
        // Nor is a loop step's: its cycle was interrupted when this host stopped (`recoverLoopCycles`).
        loopStepsTold = Dictionary(outbound.values.filter { $0.kind == .loopStep }.map { ($0.id, Self.loopStepSignature($0)) }) { a, _ in a }
        var changed = false
        for (id, record) in outbound {
            // The desk's durable Stop can precede the ledger write by one queue hop.
            // Restore that intent before any status answer can resume a transfer.
            if let number = record.orchestratorWork, record.state.isLive, let parent = record.parentAgentID,
               let item = host.state().agents.first(where: { $0.id == parent })?.orchestrator?[number],
               let remote = item.placement?.remote, remote.dispatchID == id, remote.hostID == record.targetHostID,
               item.awaitsRemoteStop {
                cancel(id, save: false, workerOwner: parent)
                changed = true
                continue
            }
            let held = switch record.state {
            // Whoever asked for this placement went with the old process.
            case .placing: true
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
        // A deletion can commit to the workspace before its dispatch callback is saved.
        // A sleeping harness still has a thread; never infer deletion from process liveness.
        for (id, entry) in inbound where entry.record.orchestratorWork != nil && entry.record.state == .running {
            if entry.record.workerTurn != nil {
                if !tookOver {
                    // Never attribute subsequent conversation history to an interrupted operation.
                    inbound[id]?.record.state = .heldRestart
                    inbound[id]?.record.checkingDelivery = nil
                    inbound[id]?.expectsResult = false
                    inbound[id]?.unsent = true
                    changed = true
                    continue
                }
                if !entry.startedWorking {
                    // Accepted but never consumed across the handoff. The send may have
                    // been lost and the prompt text is unavailable for retry; hold for
                    // a person to verify rather than waiting on a run that never starts.
                    inbound[id]?.record.state = .heldRestart
                    inbound[id]?.record.checkingDelivery = nil
                    inbound[id]?.record.updatedAt = now
                    inbound[id]?.expectsResult = false
                    inbound[id]?.unsent = true
                    changed = true
                    continue
                }
            }
            guard let agent = entry.record.remoteAgentID, host.threadFacts(agent) == nil else { continue }
            inbound[id]?.record.state = .failed
            inbound[id]?.record.failure = FleetDispatchCode.peerGone
            inbound[id]?.record.failureDetail = "The remote thread is missing."
            inbound[id]?.record.updatedAt = now
            inbound[id]?.expectsResult = false
            inbound[id]?.unsent = true
            changed = true
        }
        // If the host crashed after writing the retirement fence but before state.json removed
        // the thread, the thread is still present on startup; clear the uncommitted fence so a
        // later manual deletion cannot fabricate a retirement receipt.
        let liveAgents = Set(host.state().agents.map(\.id))
        for (id, entry) in inbound where entry.retiringWorker != nil && entry.record.closeReport == nil {
            if let agent = entry.record.remoteAgentID, liveAgents.contains(agent) {
                inbound[id]?.retiringWorker = nil
                changed = true
            }
        }
        // A create that was still being made when the host went down has no thread to follow.
        for (id, entry) in inbound where entry.record.state == .preparing && !(entry.record.kind == .move && entry.record.move?.stage == .staged) {
            // A clone that was running has left a folder. One under Shepherd's own `repos` goes. One in `~/Developer` stays:
            // the person may have finished it, or put their own work there, while the host was down.
            if let folder = entry.cloneDirectory, FleetDispatch.isOwnClone(folder, in: directory) { FleetDispatch.discardClone(folder) }
            inbound[id]?.cloneDirectory = nil
            inbound[id]?.record.clone = nil
            inbound[id]?.record.state = .failed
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
    var writeLedger: (Data, URL) -> Bool = FleetStore.write

    // Last successful replacements, not the last attempted save. A sidecar failure
    // must neither publish a dependent change nor erase the previous receipt.
    private(set) var savedInbound: [UUID: Inbound] = [:]
    private var savedOutbound: [UUID: FleetDispatchRecord] = [:]
    private var savedPins: [UUID: FleetDispatchGit.Pin] = [:]
    private var savedCancels: [UUID: Set<UUID>] = [:]
    private var savedLeft: [UUID: UUID] = [:]

    static let writeRefusal = FleetDispatchRefusal(code: FleetDispatchCode.hostNotReady,
        message: "Cannot save the Fleet dispatch.")

    func save() { _ = commitLedger() }

    enum Receipt {
        case inbound(UUID), outbound(UUID)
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
        prune()
        stampWorkerReceipts()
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
        for (id, target) in savedLeft where owedCancels[id]?.contains(target) == true && savedCancels[id]?.contains(target) != true {
            stagedLeft[id] = target
        }
        if sidecar(stagedLeft, Self.leftFile) { savedLeft = stagedLeft }

        let taken = inbound.values.sorted { ($0.record.createdAt, $0.record.id.uuidString) < ($1.record.createdAt, $1.record.id.uuidString) }
        let received = inboundLedger != .unreadable && write(taken, Self.inboundFile)
        var publish = outbound
        var blocked = Set(outbound.keys.filter { id in
            // An obsolete pin left on disk cannot prevent a dispatch from ending.
            (pins[id] != nil && pins[id] != savedPins[id]) ||
                owedCancels[id] != savedCancels[id] || leftBehind[id] != savedLeft[id]
        })
        // A failed retry changes IDs. The removal and insertion are one
        // outbound replacement, dependent on both the new pin and old debt.
        if let previous, case .outbound(let next) = required {
            if owedCancels[previous] != savedCancels[previous] || leftBehind[previous] != savedLeft[previous] {
                blocked.insert(next)
            }
            if blocked.contains(next) { publish[previous] = savedOutbound[previous] }
        }
        for id in blocked { publish[id] = savedOutbound[id] }
        let sent = publish.values.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        let published = write(sent, Self.outboundFile)
        if received {
            inboundLedger = .ready
            savedInbound = inbound
            updateReserved()
        }
        if published {
            savedOutbound = publish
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

    private func prune() {
        // A clone is something a dispatch that is still preparing is doing.
        for (id, record) in outbound where record.clone != nil && record.state != .preparing { outbound[id]?.clone = nil }
        func trim<T>(_ items: inout [UUID: T], finished: (T) -> Bool, order: (T) -> Double) {
            let done = items.filter { finished($0.value) }.sorted { order($0.value) > order($1.value) }
            for (id, _) in done.dropFirst(Self.keptFinished) { items[id] = nil }
        }
        for id in workerRetries.keys {
            guard let record = outbound[id], record.cancelPending == true || [.preparing, .running].contains(record.state) else {
                workerRetries[id] = nil
                continue
            }
        }
        func awaitingRetirement(_ record: FleetDispatchRecord) -> Bool {
            record.workerResultRevision != nil && record.state == .done && record.closeReport == nil
        }
        // Keep the settlement until the desk has durably copied it to its W.
        if outbound.count > Self.keptFinished {
            var unprojected = Set<UUID>()
            for agent in host.state().agents {
                for item in agent.orchestrator?.work ?? [] {
                    guard let remote = item.placement?.remote else { continue }
                    if item.awaitsRemoteStop || outbound[remote.dispatchID].map(awaitingRetirement) == true {
                        unprojected.insert(remote.dispatchID)
                    }
                }
            }
            trim(&outbound, finished: { !$0.state.isLive && $0.cancelPending != true && !unprojected.contains($0.id) }, order: \.updatedAt)
        }
        trim(&inbound, finished: { !$0.record.state.isLive && !$0.unsent && !awaitingRetirement($0.record) }, order: { $0.record.updatedAt })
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
        record.state == .preparing ? roomWaits[record.id] ?? record : record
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
        if !sending.isEmpty || !transferring.isEmpty || !waiters.isEmpty || outbound.values.contains(where: { $0.state == .placing }) {
            return "sending a thread to another Mac"
        }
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
        takeUpEndedRuns()
        scheduleEvaluation()
        reconcile()
    }

    func stop() {
        stopped = true
        timer?.cancel()
        timer = nil
        // A clone that is running ends and takes its folder with it.
        for job in clones.values { job.cancel() }
    }

    /// The links changed or a sample came in: look at everything that waits.
    func linkChanged() {
        guard !stopped else { return }
        evaluate()
        reconcile()
        pushPending()
        retireWorkers()
    }

    private var hasWork: Bool {
        outbound.values.contains { [.waitingRoom, .waitingWake, .heldLimit, .waitingTurn, .delivering, .preparing, .running].contains($0.state) || $0.move?.cancelPending == true || $0.cancelPending == true }
            || !owedCancels.isEmpty || !roomPresses.isEmpty
            || inbound.values.contains { $0.unsent || $0.record.state == .delivering }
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
        for id in Array(roomPresses.keys) where !placing.contains(id) && !sending.contains(id) { takePress(id) }
        let waiting = outbound.values.sorted { $0.createdAt < $1.createdAt }
        for record in waiting {
            switch record.state {
            case .running where record.checkingDelivery == true || workerRetries[record.id] != nil,
                 .preparing where record.checkingDelivery == true || workerRetries[record.id] != nil:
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
        switch outcome {
        case .place(let target, let reasons):
            // A thread the person started (or a loop's step) that stays on this Mac isn't a dispatch: the app (the loop) starts it itself.
            if record.kind == .userThread || record.kind == .loopStep, target == hostID, firstPlacements.remove(id) != nil {
                outbound[id] = nil
                save()
                return completion?(.failure(.init(code: Self.keptHere, message: "It stays on this Mac."))) ?? ()
            }
            leave(&record, goingTo: target)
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
            leave(&record, goingTo: target)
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
            models: (local?.readiness ?? pressure.localReadiness)?.models))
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
                weight: weight(peer.hostID), inFlight: inFlight(peer.hostID), models: readiness?.models))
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
        case FleetDispatchCode.hostNotReady: "That Mac isn't ready: \(detail.map { $0 == "unknown" ? "it hasn't reported yet" : "\($0) isn't installed" } ?? "it can't run this work")."
        case FleetDispatchCode.commitUnreachable: "That Mac can't reach this commit from its origin."
        case FleetDispatchCode.fleetOff: "Fleet is off on that Mac, which runs an older Shepherd. Update it."
        default: detail.map { "\(code): \($0)" } ?? code
        }
        return FleetDispatchRefusal(code: code, message: message, detail: detail)
    }

    /// A branch as the form names it ("origin/x" for a remote one): its local name.
    static func localName(_ branch: String) -> String { branch.hasPrefix("origin/") ? String(branch.dropFirst("origin/".count)) : branch }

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
                case .success: self.sendCreate(id, completion: completion)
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
            outbound[id]?.state = .failed
            outbound[id]?.failure = Self.writeRefusal.code
            outbound[id]?.failureDetail = Self.writeRefusal.message
            releaseSnapshot(id: id)
            save()
        }
        completion?(.failure(Self.writeRefusal))
        return false
    }

    /// The create itself, with the snapshot's header when there is one. `sending` holds `id`.
    func sendCreate(_ id: UUID, completion: ((Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void)?) {
        guard let record = outbound[id], let target = record.targetHostID else { sending.remove(id); return }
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
            subdir: record.subdir, branch: record.branch ?? record.start?.branch.map { record.start?.place == .existingBranch ? Self.localName($0) : $0 },
            model: record.model, thinking: record.thinking,
            from: FleetDispatchSender(hostID: hostID, hostName: hostName(), agentID: record.parentAgentID, agentTitle: record.parentTitle, depth: record.parentDepth),
            snapshot: snapshots[id]?.header, repo: repo, start: record.start, move: record.kind == .move ? handoff(for: record) : nil,
            comparisonBranch: record.comparisonBranch, designReferences: record.designReferences, loopStep: record.loopStep)
        create.orchestratorWork = record.orchestratorWork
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
                guard !owed, commitLedger() else {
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
        guard record.state == .preparing || record.state == .waitingWake else {
            // The person stopped it, or the target already reported: nothing to add. A cancel that waited for this answer goes now.
            sendCancel(id)
            completion?(.success(record))
            takePress(id)
            return
        }
        switch result {
        case .success(let theirs):
            let receipt = workerReceipt(theirs, record, createReply: true)
            if receipt == .stale {
                // A newer push already established delivery. Don't reopen the probe.
                completion?(.success(record))
                return
            }
            guard receipt.canMerge else {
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
                             FleetDispatchCode.hostNotReady, FleetDispatchCode.snapshotTooLarge, FleetDispatchCode.snapshotMismatch,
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

    /// Takes what the target says into the sender's record. A finished sender record never moves back.
    func merge(_ theirs: FleetDispatchRecord, into record: inout FleetDispatchRecord) {
        let receipt = workerReceipt(theirs, record)
        guard receipt.canMerge else { return }
        if record.orchestratorWork != nil {
            // Never apply even a title or activity from a replay or a late report.
            guard record.workerRevision != theirs.workerRevision, record.state.isLive, record.state != .delivering else { return }
        } else {
            mergeTitle(theirs, into: &record)
            if record.checkingDelivery == true, [.running, .failed, .cancelled].contains(theirs.state) {
                record.checkingDelivery = nil
            }
        }
        guard record.state.isLive else { return }
        if record.kind == .move { return mergeMove(theirs, into: &record) }
        // A failed clone told a second time (the push and the answer to a status question both bring it) is the same attempt, already
        // answered: the repository is on its way, and a clone from it never says this.
        // (`clone_failed` is only ever said while preparing: once the thread runs it is stale.)
        if theirs.state == .failed, [FleetDispatchCode.cloneFailed, FleetDispatchCode.commitUnreachable].contains(theirs.failure ?? ""),
           record.state != .preparing || awaitingRepository.contains(record.id) { return }
        if record.orchestratorWork != nil {
            guard let hash = Self.receiptHash(theirs) else { return }
            record.pendingWorkerPrevious = nil
            record.workerReceiptHash = hash
            record.workerRevision = theirs.workerRevision
            record.workerStarted = theirs.workerStarted
            record.checkingDelivery = record.workerTurn == nil ? nil : theirs.checkingDelivery
            if record.workerTurn != nil, theirs.state == .heldRestart { record.state = .heldRestart }
            if receipt == .missingBranchFacts {
                // Acknowledge the exact incomplete report without publishing an unverified result.
                record.state = .failed
                record.failure = FleetDispatchCode.turnFailed
                record.failureDetail = "The worker finished without reporting its branch outcome."
                record.workerResultRevision = nil
                record.activity = nil
                record.updatedAt = now
                releaseSnapshot(id: record.id)
                return
            }
            if [.done, .delivering].contains(theirs.state), let text = theirs.resultText {
                record.workerResultRevision = theirs.workerResultRevision
                record.resultText = String(text.prefix(FleetDispatchProtocol.maxResultBytes))
                record.resultBranchFacts = theirs.resultBranchFacts
                record.state = .delivering
                record.activity = nil
                releaseSnapshot(id: record.id)
            }
        }
        record.remoteAgentID = theirs.remoteAgentID ?? record.remoteAgentID
        record.branch = theirs.branch ?? record.branch
        if record.orchestratorWork == nil {
            record.activity = theirs.activity ?? record.activity
        } else {
            record.activity = record.state == .delivering ? nil : theirs.activity
        }
        record.targetHostName = record.targetHostName ?? theirs.targetHostName
        // Where a clone on the target stands, while it is cloning.
        record.clone = theirs.state == .preparing ? theirs.clone : nil
        // The target has the repository and can't fetch the commit from its origin: the commits it lacks go as a bundle of their own,
        // once. Its word decides, not this Mac's remote-tracking refs: a branch GitHub deleted after a squash merge stays in them until
        // a prune, so a commit that looks pushed here can be one origin no longer serves.
        if theirs.state == .failed, theirs.failure == FleetDispatchCode.commitUnreachable, record.state == .preparing, canSendRepository(record),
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
        guard var record = outbound[theirs.id], speaks(peer, for: record), workerReceipt(theirs, record).canMerge else { return false }
        // The thread this sent work to moved on to another Mac: the work is that Mac's now, and so is its result.
        if let moved = theirs.movedOn, record.kind != .move, record.orchestratorWork == nil, record.checkingDelivery != true {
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
        let text = Self.resultMessage(record)
        let wake = host.wakeParent
        Task.detached { [weak self] in
            let delivered = await wake(parent, text, id)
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
        return AgentMessageFraming.framed(from: "\(record.title) on \(place)", body)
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

    /// Stop or delete on a thread cancels every live dispatch it owns: the records end `cancelled` and no
    /// result wakes the thread back up. The thread there is stopped when the target is reachable.
    func cancelDispatches(ownedBy agentID: AgentID) {
        var any = false
        for record in outbound.values where record.parentAgentID == agentID && record.state.isLive {
            cancel(record.id, save: false, workerOwner: agentID)
            any = true
        }
        if any { save() }
    }

    /// Cancels one dispatch the sender holds and stops its thread (best effort, now or when the Mac is reachable).
    func cancel(_ id: UUID, save shouldSave: Bool = true, workerOwner: AgentID? = nil) {
        guard var record = outbound[id], record.state.isLive else { return }
        if record.orchestratorWork != nil, workerOwner == nil || workerOwner != record.parentAgentID { return }
        if record.kind == .move { return cancelMove(id) }
        // A held one with a target may be running there: the answer to its create can have been lost before the restart.
        let unsent = record.orchestratorWork != nil && record.workerUnsent == true
        let sent = !unsent && record.targetHostID != nil && [.preparing, .running, .delivering, .waitingWake, .heldRestart].contains(record.state)
        record.checkingDelivery = nil
        record.state = .cancelled
        workerRetries[id] = nil // Stop never waits for a failed status probe.
        record.cancelPending = sent && record.targetHostID != hostID ? true : nil
        record.updatedAt = now
        outbound[id] = record
        releaseSnapshot(id: id)
        if let left = leftBehind.removeValue(forKey: id) { owe(id, to: left) }
        if shouldSave { save() }
        if owedCancels[id] != nil { sendCancel(id) }
        guard sent, let target = record.targetHostID else { return }
        if target == hostID {
            queue.async { [weak self] in self?.control(id, .cancel, from: self?.hostID ?? UUID()) { _ in } }
        } else {
            sendCancel(id)
            scheduleEvaluation()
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
        // A Mac that left the fleet can't be told.
        let worker = outbound[id].flatMap { $0.orchestratorWork == nil ? nil : $0 }
        guard peers().contains(where: { $0.hostID == target }) else {
            // Losing membership is not evidence that a worker stopped.
            if worker == nil { cancelSettled(id, on: target) }
            return
        }
        guard workerRetries[id]?.ready(at: now) != false else { return }
        if worker != nil, !supportsWorkerReceipts(target) { return }
        let cancel = FleetCancel(id: id, host: target)
        guard !cancelling.contains(cancel), let link = client(target) else { return }
        let command = worker?.resolveWorkerTurn(.stop) ?? .cancel
        cancelling.insert(cancel)
        Task { [weak self] in
            let answer: Result<FleetDispatchRecord, Error>
            do { answer = .success(try await link.fleetDispatchControl(id, command)) }
            catch { answer = .failure(error) }
            self?.queue.async {
                guard let self else { return }
                self.cancelling.remove(cancel)
                if worker != nil {
                    self.workerCancelAnswered(id, on: target, answer)
                } else {
                    switch answer {
                    case .success: self.cancelSettled(id, on: target)
                    case .failure(RemoteHostClientError.rejected(let code, _)) where !Self.transportCodes.contains(code):
                        self.cancelSettled(id, on: target)
                    default: break
                    }
                }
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

    func workerCancelAnswered(_ id: UUID, on target: UUID, _ answer: Result<FleetDispatchRecord, Error>) {
        guard pendingCancel(id) == target, let record = outbound[id], record.orchestratorWork != nil else { return }
        var settled = record
        let confirmed: Bool
        switch answer {
        case .success(let receipt):
            // A local Stop changes state but not the last accepted receiver revision.
            // Even an exact echo cannot acknowledge a new cancellation.
            if !receipt.state.isLive, let revision = receipt.workerRevision, revision > (record.workerRevision ?? 0),
               workerReceipt(receipt, record) == .accept, let hash = Self.receiptHash(receipt) {
                settled.workerRevision = revision
                settled.pendingWorkerPrevious = nil
                settled.workerReceiptHash = hash
                confirmed = true
            } else {
                confirmed = false
            }
        case .failure(RemoteHostClientError.rejected(let code, _)): confirmed = code == FleetDispatchProtocol.Code.cancelAbsent
        default: confirmed = false
        }
        if confirmed, supportsWorkerReceipts(target) {
            settled.cancelPending = nil
            outbound[id] = settled
            if commitLedger(.outbound(id)) { return }
            outbound[id] = record
        }
        workerRetries[id, default: WorkerBackoff()].failed(at: now)
        scheduleEvaluation()
    }

    private func cancelSettled(_ id: UUID, on target: UUID) {
        let pending = pendingCancel(id) == target
        guard pending || owedCancels[id]?.contains(target) == true else { return }
        if pending { outbound[id]?.cancelPending = nil }
        owedCancels[id]?.remove(target)
        if owedCancels[id]?.isEmpty == true { owedCancels[id] = nil }
        save()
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
            guard record.state.isLive else { return reply(.success(record)) }
            cancel(record.id)
            reply(.success(outbound[record.id] ?? record))
        case .closeWorker, .authorizeWorkerClose:
            reply(.failure(Self.workerOwnershipRefusal))
        case .close:
            closeRemoteThread(record, reply: reply)
        case .rename:
            renameRemoteThread(record, control: control, reply: reply)
        case .workerTurn:
            reply(.failure(Self.workerOwnershipRefusal))
        case .commit:
            reply(.failure(.init(code: FleetDispatchCode.invalid, message: "A thread's tools don't hand a move over.")))
        case .message(let text, let delivery):
            if record.state == .preparing { return reply(.failure(.init(code: "starting", message: "The dispatch is still being prepared."))) }
            guard record.closeReport == nil, let target = record.targetHostID,
                  [.running, .delivering, .done].contains(record.state) else {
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
                            mine.activity = theirs.activity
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
        guard record.state == .running, record.kind != .move, let target = record.targetHostID else {
            return reply(.success(record))
        }
        let id = record.id
        let finish: @Sendable (FleetDispatchRecord?) -> Void = { [weak self] theirs in
            self?.queue.async {
                guard let self else { return }
                var latest = self.outbound[id] ?? record
                if latest.state == .running, latest.targetHostID == target, let theirs, theirs.id == id, self.workerReceipt(theirs, latest).canMerge {
                    switch theirs.state {
                    case .running:
                        latest.activity = theirs.activity ?? latest.activity
                        latest.lastThreadEventAt = theirs.lastThreadEventAt
                    case .delivering, .done, .failed, .cancelled:
                        // A missed terminal update still has the usual result/delivery semantics.
                        self.reconciled(id, .success(theirs), from: target)
                        latest = self.outbound[id] ?? latest
                    default: break
                    }
                }
                reply(.success(latest))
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
            if record.checkingDelivery == true || record.orchestratorWork != nil { probeDelivery(record); continue }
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
              workerRetries[id]?.ready(at: now) != false, deliveryProbes.insert(id).inserted else { return }
        let command = record.resolveWorkerTurn(.check) ?? .status
        let sent = askThread(on: target, id, command) { [weak self] result in
            self?.queue.async {
                guard let self else { return }
                self.deliveryProbes.remove(id)
                guard !self.stopped, let current = self.outbound[id],
                      current.workerTurn == record.workerTurn, current.state == record.state, current.checkingDelivery == record.checkingDelivery,
                      current.workerRevision == record.workerRevision else { return }
                if record.orchestratorWork != nil {
                    self.noteWorkerProbe(result, for: current)
                } else if current.checkingDelivery != true { return }
                self.reconciled(id, result, from: target)
            }
        }
        if !sent { deliveryProbes.remove(id) }
    }

    func noteWorkerProbe(_ result: Result<FleetDispatchRecord, Error>, for current: FleetDispatchRecord) {
        if case .success(let receipt) = result, workerReceipt(receipt, current).canMerge {
            workerRetries[current.id] = nil
        } else {
            workerRetries[current.id, default: WorkerBackoff()].failed(at: now)
        }
    }

    func reconciled(_ id: UUID, _ result: Result<FleetDispatchRecord, Error>, from target: UUID) {
        guard let prior = outbound[id], prior.state == .preparing || prior.state == .running, speaks(target, for: prior) else { return }
        var record = prior
        if record.orchestratorWork != nil, record.state == .running {
            // unknown_dispatch also conceals another owner's entry. Neither it nor
            // an identity mismatch disproves the last accepted running receipt.
            let uncertain: Bool
            switch result {
            case .failure(RemoteHostClientError.rejected(let code, _)):
                uncertain = code == FleetDispatchProtocol.Code.unknownDispatch
            case .success(let receipt): uncertain = workerReceipt(receipt, record) == .reject
            default: uncertain = false
            }
            if uncertain {
                if record.checkingDelivery != true {
                    outbound[id]?.checkingDelivery = true
                    if !commitLedger() { outbound[id] = prior }
                }
                return
            }
        }
        switch result {
        case .success(let theirs):
            guard workerReceipt(theirs, record).canMerge else { return }
            let checking = record.checkingDelivery == true
            if checking {
                guard theirs.id == id, theirs.parentHostID == hostID, theirs.parentAgentID == record.parentAgentID,
                      theirs.targetHostID == target, theirs.commitSHA == record.commitSHA else { return }
                // A worker-turn status can itself be waiting for native consumption.
                if record.workerTurn == nil { record.checkingDelivery = nil }
            }
            merge(theirs, into: &record)
            outbound[id] = record
            if record.orchestratorWork != nil {
                guard commitLedger() else { outbound[id] = prior; return }
            } else {
                save()
            }
            // A result the Mac still holds for us comes now (it pushes it too).
            if record.orchestratorWork == nil, theirs.state == .delivering || theirs.state == .done, let text = theirs.resultText {
                _ = self.result(id, text: text, facts: theirs.resultBranchFacts, loopReport: theirs.loopReport, from: target)
            }
            if theirs.state == .preparing {
                if checking, snapshots[id] != nil { transfer(id) }
                else { resumeSending(id) }
            }
        case .failure(let error):
            guard case RemoteHostClientError.rejected(let code, _) = error, code == FleetDispatchProtocol.Code.unknownDispatch else { return }
            record.checkingDelivery = nil
            if record.state == .running, record.workerTurn == nil {
                record.state = .failed
                record.failure = FleetDispatchCode.peerGone
            } else {
                record.state = .heldRestart
            }
            record.updatedAt = now
            outbound[id] = record
            if record.orchestratorWork != nil {
                if !commitLedger() { outbound[id] = prior }
            } else {
                save()
            }
        }
    }
}

extension FleetDispatch {
    /// The target still waits for a snapshot nothing here is sending: the process that was sending it is gone. It goes again under the same
    /// id from the saved pin, and the target says where it stands; with nothing to make it from, the dispatch ends.
    private func resumeSending(_ id: UUID) {
        guard var record = outbound[id], record.state == .preparing, record.kind != .move, record.snapshotBytes != nil,
              snapshots[id] == nil, !sending.contains(id), !transferring.contains(id) else { return }
        if record.orchestratorWork != nil { return resumeWorkerBundle(record) }
        if pins[id] != nil, wantsSnapshot(record) { return send(id, completion: nil) }
        endSending(&record, FleetDispatchCode.snapshotFailed, "interrupted while sending")
    }
}

extension FleetDispatch.Inbound {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        record = try c.decode(FleetDispatchRecord.self, forKey: .record)
        expectsResult = try c.decode(Bool.self, forKey: .expectsResult)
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
        retiringWorker = try c.decodeIfPresent(FleetWorkerClose.self, forKey: .retiringWorker)
        workerRepo = try c.decodeIfPresent(String.self, forKey: .workerRepo)
        workerCompletedAt = try c.decodeIfPresent(Double.self, forKey: .workerCompletedAt)
        workerRetained = try c.decodeIfPresent(Bool.self, forKey: .workerRetained)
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
