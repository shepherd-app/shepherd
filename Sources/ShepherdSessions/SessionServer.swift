import Darwin
import Dispatch
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import os

public enum SessionServerError: Error, CustomStringConvertible {
    case socketPathTooLong(path: String)
    case system(call: String, errno: Int32)
    case noSuchSession(SessionID)
    /// A terminal-only operation (attach, screen, resize) on an RPC session.
    case noTerminal(SessionID)
    case noSuchSpace(SpaceID)
    case noSuchTab(TabID)
    case noSuchPane(PaneID)
    case noSuchAgent(AgentID)
    case noSuchAutomation(AutomationID)
    case noSuchDesign(DesignID)
    case conflict(String)
    case persistFailed(String)

    public var description: String {
        switch self {
        case .socketPathTooLong(let path):
            return "socket path exceeds sun_path capacity: \(path)"
        case .system(let call, let err):
            return "\(call) failed: \(String(cString: strerror(err))) (errno \(err))"
        case .noSuchSession(let id):
            return "unknown session \(id)"
        case .noTerminal(let id):
            return "session \(id) is an RPC session and has no terminal"
        case .noSuchSpace(let id):
            return "unknown space \(id)"
        case .noSuchTab(let id):
            return "unknown tab \(id)"
        case .noSuchPane(let id):
            return "unknown pane \(id)"
        case .noSuchAgent(let id):
            return "unknown agent \(id)"
        case .noSuchAutomation(let id):
            return "unknown automation \(id)"
        case .noSuchDesign(let id):
            return "unknown design \(id)"
        case .conflict(let message):
            return message
        case .persistFailed(let message):
            return "persist failed: \(message)"
        }
    }
}

/// The screen replay and output sequence captured by one atomic attach turn.
public struct AttachmentSnapshot: Sendable {
    public let replay: Data
    public let outputSequence: UInt64

    public var watermark: UInt64 { outputSequence }

    public init(replay: Data, outputSequence: UInt64) {
        self.replay = replay
        self.outputSequence = outputSequence
    }
}

/// The host process's authoritative owner of every PTY and RPC session and the persisted
/// ShepherdState. All state lives on one serial queue that each session's queue targets, so
/// session callbacks and server handlers are mutually exclusive; this is what makes attach-time
/// screen snapshots exact. Apps connect over host.sock or remote TCP, and extensions over the
/// extension socket (SHEPHERD_SOCKET): same-user, filesystem-confined IPC, not a security
/// boundary against another process running as the same macOS user.
public final class SessionServer: @unchecked Sendable {
    private static let maxQueuedReplyBytes = 2 * 1024 * 1024
    /// This Mac's own app reads behind its main thread, which a busy Mac can hold for seconds: it
    /// gets room for several whole-state frames (`NDJSON.localMaxPayloadBytes`) before it is
    /// dropped, and its terminals' PTYs wait for it (`localOutputHighWaterMark`) instead.
    static let maxQueuedLocalReplyBytes = 64 * 1024 * 1024
    /// A terminal stops being read while this Mac's app has this much unwritten (an in-process
    /// renderer pauses it the same way, `outputHighWaterMark`); it reads again below a quarter.
    static let localOutputHighWaterMark = 4 * 1024 * 1024
    /// Bounds bytes retained between the PTY and the renderer. The in-flight
    /// delivery is counted with the pending bytes, so the renderer cannot keep
    /// an unbounded backlog alive by stalling the main queue.
    static let outputHighWaterMark = 4 * 1024 * 1024
    static let outputLowWaterMark = 1 * 1024 * 1024
    static let maxOutputDeliveryBytes = 256 * 1024

    /// Design extension requests in flight, by token: their connection waits here (server queue)
    /// while the design store reads or writes.
    private var designRequestClients: [Int: ExtensionConnection] = [:]
    var activeDesignRequests: [Int: DesignID] = [:]
    private var nextDesignRequest = 0
    let referencePictureReader = ReferencePictureReader()

    // Server queue owns admission; a cancelled read keeps its slot until its syscall exits.
    private var activeDirectoryReads = 0
    static let directoryReadLimit = 2
    static let directoryReadTimeout: TimeInterval = 5
    /// What a remote directory read waits before it answers `timeout` (tests shorten it).
    var directoryReadBound = SessionServer.directoryReadTimeout
    var enumerateRemoteDirectory: @Sendable (String) throws -> [String] = {
        try FileManager.default.contentsOfDirectory(atPath: $0)
    }

    final class ExtensionConnection {
        let fd: Int32
        let projectMCPOwner = UUID()
        var projectMCPRequests: [Int: Task<Void, Never>] = [:]
        var directoryReads: [Int: (token: UUID, task: Task<Void, Never>)] = [:]
        /// True for a remote Shepherd client on the TCP listener; false for a
        /// pi extension on the Unix socket.
        let isRemote: Bool
        /// The process that opened a Unix-socket connection, as the kernel recorded it when it
        /// connected (`LOCAL_PEERPID`), read once when the connection is accepted: it can no longer
        /// be read once a peer that wrote and closed has gone. nil for a remote client, and when it
        /// could not be read (the connection then speaks for no agent).
        let peerPID: pid_t?
        /// When this connection was accepted: a short-lived one (a one-shot publisher that connects,
        /// sends one line and closes) is not logged, or the 256 KiB host log rotates within minutes.
        var connectedAt = ContinuousClock.now
        /// Whether this connection's disconnect is worth a host-log line: it lived long enough to be
        /// a connection, not a visit. Tests move `connectedAt` rather than wait.
        var shouldLogDisconnect: Bool { ContinuousClock.now - connectedAt >= Self.disconnectLogThreshold }
        static let disconnectLogThreshold: Duration = .seconds(30)
        /// A refusal was logged for this connection: the rest are not, so a process that keeps
        /// sending cannot fill the log.
        var loggedRefusal = false
        /// Remote connections must pass the token handshake before any other
        /// request is served. Extension connections never authenticate.
        var authenticated = false
        /// Set when a final reply (an auth error) should end the connection
        /// once the write queue drains.
        var closeAfterFlush = false
        /// Set by helloAgent: this connection belongs to that agent's panes
        /// extension and accepts unsolicited message pushes.
        var agentID: AgentID?
        /// Set by helloChildren: the children extension's control channel for that agent.
        var childrenAgentID: AgentID?
        var childLookups: [Int: ToolCallCancellation] = [:]
        /// Set by the first setAgentStatus: the status extension's connection for that agent, which hears `drainingForUpdate`.
        var statusAgentID: AgentID?
        var projectChildScopes = false
        /// Set by helloBrowser: the browser extension's channel for that agent. A browser request
        /// is served only on the connection registered as the agent it names.
        var browserAgentID: AgentID?
        /// A connection the host made for a Kestrel thread's own tool calls (`hostToolsConnection`): it speaks for that
        /// agent only while that session is its live process, and has no peer process to check.
        var hostTools: (agentID: AgentID, sessionID: SessionID)?
        /// What a remote client said it understands in its `hello`.
        var clientCapabilities: Set<String> = []
        /// The sidebar thumbnails last pushed to it (`iconRevision`); nil when it holds none it can reuse.
        var sentIconRevision: UUID?
        /// A client from before minimal, xhigh and max: it decodes only `ThinkingLevel.legacy`.
        var knowsLegacyThinkingOnly: Bool { !clientCapabilities.contains(RemoteProtocol.thinkingLevelsCapability) }
        var lineBuffer = LineBuffer()
        /// Requests read here and not answered yet, by their id: an update waits for their answers (`handoffBlocker`).
        var outstanding: [Int: ContinuousClock.Instant] = [:]
        var readSource: DispatchSourceRead?
        var writeSource: DispatchSourceWrite?
        struct PendingReply {
            var payload: Data
            var revocation: (() -> ExtensionReply?)?
            /// A pushed state: a newer one makes an unsent one worthless.
            var state = false
            /// The workspace the client holds once this has reached it; nil when it carries none, or the client reads no deltas.
            var holds: RemoteStateHeld?
        }
        var pendingReplies: [PendingReply] = []
        var pendingReplyOffset = 0
        var queuedReplyBytes = 0
        /// The workspace the frames written so far left the client with, for a client that reads deltas.
        private var writtenState: RemoteStateHeld?
        /// The one it holds once every frame a newer state can't replace has reached it: what the next delta starts from.
        var heldState: RemoteStateHeld? {
            for index in pendingReplies.indices.reversed() where !canDrop(index) {
                if let holds = pendingReplies[index].holds { return holds }
            }
            return writtenState
        }
        /// Whether the frame at `index` is a pushed state the client has not begun to read.
        func canDrop(_ index: Int) -> Bool { pendingReplies[index].state && (index > 0 || pendingReplyOffset == 0) }
        /// The first frame is written.
        func finishFirstReply() {
            if let holds = pendingReplies.removeFirst().holds { writtenState = holds }
            pendingReplyOffset = 0
        }
        var upload: RemoteFileUpload?
        /// A Claude Design ZIP this client is uploading to import (`design.import.v1`), and whether
        /// the app is importing it now.
        var designImport: RemoteDesignImportUpload?
        var designImporting = false
        /// The Browser tunnels this remote client has open (`RemoteProtocol.browserTunnelCapability`),
        /// made when it opens its first.
        var tunnels: BrowserTunnelSession?
        /// The designs this remote client shows (`RemoteDesignRequest.watch`): it is pushed
        /// `designChanged` for these.
        var watchedDesigns: Set<DesignID> = []
        var watchedExecutions: Set<ProjectExecutionKey> = []
        var watchedThreads: Set<AgentID> = []
        var revisedThreads: Set<AgentID> = []
        var threadHintScheduled = false
        /// The last page sent for each thread this client pulls (`RemoteRequest.nativeThreadPull`): its next answer is what
        /// changed since. An update's handoff doesn't carry them: a connection without one is sent a whole page.
        var threadPages = NativeThreadPages()
        var digestReads = 0
        var digestWindow = ContinuousClock.now
        var digestRequests = 0
        /// It reads pushed design changes and capability changes.
        var knowsDesigns: Bool { clientCapabilities.contains(RemoteProtocol.designsCapability) }

        /// Connected through the local socket (`host.sock`): the app itself, offered `local.v1`.
        var isLocal = false
        /// The Mac this connection authenticated as, with its fleet token (`FleetService`); nil for
        /// a device and the local app. Such a connection is sent no workspace state.
        var fleetPeerID: UUID?
        /// The client device this connection authenticated as, with its own token (`FleetDevices`): a
        /// client, offered no fleet capability (`FleetAccess`). nil for a peer and the local app.
        var fleetDeviceID: UUID?
        /// What a remote client called itself in `hello`.
        var clientName: String?
        /// Where a remote connection came from, as text (a peer Mac's address, for pairing).
        var peerHost: String?
        /// Fleet requests this connection sent before `hello`; the host closes it past a few.
        var unauthenticatedFleetRequests = 0
        /// Terminals whose PTY is not read until this local app catches up (`localOutputHighWaterMark`).
        var heldOutput: Set<SessionID> = []
        /// Terminals this local app's own parser cannot take more of (`RemoteRequest.terminalFlow`):
        /// not read until it says it can, or detaches, or is gone.
        var pausedByClient: Set<SessionID> = []
        /// Terminals a paired device fell behind on (`remoteOutputStaleBytes`): not streamed to it
        /// until it is replayed their screen.
        var staleOutput: Set<SessionID> = []
        var staleCatchUpQueued = false
        /// What this local app is writing for the person and has not closed (`changesWriteBegan`);
        /// the Changes engine closes them when the app's connection does.
        var personWrites: Set<UUID> = []

        init(fd: Int32, isRemote: Bool = false, peerPID: pid_t? = nil) {
            self.fd = fd
            self.isRemote = isRemote
            self.peerPID = peerPID
        }
    }

    private final class OutputDelivery {
        let data: Data
        let endSequence: UInt64
        private let lock = NSLock()
        private var cancelled = false

        init(data: Data, endSequence: UInt64) {
            self.data = data
            self.endSequence = endSequence
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private final class SessionOutputState {
        struct PendingChunk {
            var data: Data
            let sequence: UInt64
        }

        var pending: [PendingChunk] = []
        var pendingBytes = 0
        /// Every PTY read gets one sequence on the server queue, including
        /// output read while detached. The attach watermark samples this
        /// counter after the screen has consumed the same bytes.
        var outputSequence: UInt64 = 0
        /// The output that is news to a viewer who looked away: not a redraw after a resize.
        var news = TerminalNews()
        /// A delivery stays in flight until its parser-consumption callback completes.
        /// A cancelled delivery still occupies this slot until its callback
        /// runs, keeping the renderer from receiving overlapping output.
        var delivery: OutputDelivery?
        var readSuspended = false
        var exitPending = false
        var exitCode: Int32?

        var outstandingBytes: Int {
            pendingBytes + (delivery?.data.count ?? 0)
        }
    }

    /// What a server's Settings ▸ Skills reports beside its skills (`SkillsSnapshot.pi`).
    public enum PiSkillsSource {
        /// Its pi's own: none outside its home, since Shepherd's pi reads skills only from the
        /// home's `skills/`, which the page manages. Said, so a client never takes this host for
        /// one too old to report them.
        case ownHome
        /// Nothing at all (tests).
        case off
        /// This reader.
        case reader(SkillsStore.PiSkillsReader)
    }

    /// Shared instance the host process uses; tests construct their own with scratch
    /// paths.
    public static let shared = SessionServer(
        socketPath: ShepherdPaths.socketURL().path,
        stateURL: ShepherdPaths.stateURL(),
        refreshesModelCatalog: true
    )

    /// PTY output for an attached session. Delivered on the main actor.
    public var onOutput: ((SessionID, Data) -> Void)?
    /// PTY output with the server-queue sequence of the delivery's final
    /// source chunk. Coalesced deliveries retain that end sequence.
    public var onSequencedOutput: ((SessionID, Data, UInt64) -> Void)?
    /// Preferred renderer hook. Completion retires bytes after parser consumption (or detach).
    public var onOutputConsumed: ((SessionID, Data, UInt64, @escaping @Sendable () -> Void) -> Void)?
    /// A session's child process exited, and whether its agent stays (`SessionExit`). Delivered
    /// on the main actor.
    public var onSessionExited: ((SessionID, SessionExit) -> Void)?
    /// Fixed operation names and elapsed seconds only; delivered on main, never session contents.
    public var onDiagnosticDuration: ((String, Double) -> Void)?
    /// Fixed outcome names only; delivered on main, never errors, tool names or session contents.
    public var onDiagnosticActivity: ((String) -> Void)?
    /// Fixed, privacy-safe outcome labels; the string-only callback remains source-compatible.
    public var onDiagnosticActivityDetails: ((String, DiagnosticFailureDetails) -> Void)?
    /// State was persisted. Every mutation broadcasts, including mutations
    /// initiated by the GUI. Delivered on the main actor.
    public var onStateChanged: ((ShepherdState) -> Void)?
    /// The pi status extension reported a status. A `done` that ends a turn pi failed carries
    /// the failure; every other report carries nil. Delivered on the main actor.
    public var onAgentStatus: ((AgentID, AgentStatus, TurnFailure?) -> Void)?
    /// The exact turn whose `.done` was just recorded, with any quota notice already reduced to a Boolean. Delivered
    /// beside `onAgentStatus`; raw assistant text is never retained for a later lookup.
    var onOrchestratorTurnCompleted: ((AgentID, OrchestratorTurnCompletion) -> Void)?
    /// The subagents extension published an agent's live child-run projection
    /// (full replace). Display-only — never persisted, never validated against
    /// state; the GUI owns row lifecycle. Delivered on the main actor.
    public var onAgentChildren: ((AgentID, [ChildRun]) -> Void)?
    /// The notify extension's tool asked for a system notification.
    /// Fire-and-forget, delivered on the main actor.
    public var onNotify: ((AgentID, String, String) -> Void)?
    /// An agent's pi began serving its native thread: a snapshot request now gets its history
    /// instead of `native_starting`. Once per pi, when it serves and its agent's pane is bound
    /// to it (whichever comes last), after the state broadcast of that binding. Delivered on
    /// the main actor, so a local thread need not wait for its next poll.
    public var onNativeThreadServable: ((AgentID) -> Void)?
    /// A native client requested a restored thread whose process has not started yet.
    /// Delivered on main; hidden layout mounting is not demand.
    public var onNativeThreadDemand: ((AgentID) -> Void)?
    /// This Mac's app shows a thread (`focusThread`), or asks (`readCheckout`), or the host loaded
    /// its review or committed from it: its checkout is read again. Delivered on main.
    public var onThreadFocused: ((AgentID) -> Void)?
    /// A watched agent's native thread (`watchThreadRevisions`) moved to a new revision, or its
    /// pane was bound to a pi. For an app in this process; the Mac app is a `host.sock` client
    /// and hears `nativeThreadChanged` (`localRevisionHintDelay`). Delivered on the main actor, at most once per display frame
    /// (`revisionPushSpacing`): every agent revised while one delivery waits rides it, so a
    /// streaming turn costs a main hop per frame, and an agent no one watches costs none. A hint
    /// to pull, not state: it may land after callbacks the server queued later.
    public var onThreadRevision: ((AgentID) -> Void)?
    /// A watched design's files (`watchDesignRevisions`) moved to a new revision. Paced like
    /// `onThreadRevision`: on the main actor, at most once per display frame, every design revised
    /// while one delivery waits riding it. A hint to pull the design's snapshot, not state.
    public var onDesignRevision: ((DesignID) -> Void)?
    /// A design's Git state changed (a commit, a pull, the merge's phase): the app reads it
    /// again (`designGitState`). On the main actor.
    public var onDesignGitChanged: ((DesignID) -> Void)?
    /// An agent's pi finished a tool call (its name). The app reads the agent's checkout again
    /// after calls that may have changed files. Delivered on the main actor.
    public var onAgentToolFinished: ((AgentID, String) -> Void)?
    /// An agent's subagents published rows that may have changed files in its checkout (one
    /// wrote, or ended: `CheckoutMonitor.childrenTouchedFiles`). Delivered on the main actor.
    public var onAgentChildrenTouchedFiles: ((AgentID) -> Void)?
    /// A model request failed: the agent, pi's provider id and its error message (each failed
    /// attempt, retries included), for account rotation. Delivered on the main actor.
    public var onAgentProviderError: ((AgentID, String, String) -> Void)?
    /// The shortest time between two `onThreadRevision` deliveries: one display frame.
    public static let revisionPushSpacing: DispatchTimeInterval = .microseconds(16_667)
    /// How long a `nativeThreadChanged` hint waits, gathering later revisions: this Mac's app hears
    /// at the pace its thread store pulls, a paired device across the network far less often.
    static let localRevisionHintDelay: DispatchTimeInterval = .milliseconds(33)
    static let pairedRevisionHintDelay: DispatchTimeInterval = .milliseconds(250)
    /// A Shepherd agent asked to see, message, or spawn peer threads.
    /// Forwarded to the GUI like pane requests. Delivered on the main actor;
    /// the completion may be called from any thread.
    public var onAgentPeerRequest: ((AgentPeerRequest, @escaping (AgentPeerOutcome) -> Void) -> Void)?
    /// A pi session (the automation skill) asked to manage automations. The
    /// GUI owns the run lifecycle (space resolution, agent spawn/kill), so
    /// requests forward there like pane requests. Delivered on the main
    /// actor; the completion may be called from any thread.
    public var onAutomationRequest: ((AutomationRequest, @escaping (AutomationOutcome) -> Void) -> Void)?
    /// An agent asked to drive its own panes (the panes extension). Layout and
    /// pane→session binding live in the GUI, so the request is handed to it and
    /// the reply comes back through the completion. Delivered on the main
    /// actor; the completion may be called from any thread.
    public var onPaneRequest: ((PaneRequest, @escaping (PaneOutcome) -> Void) -> Void)?
    public var onProjectRequest: ((ProjectRequest, @escaping (ProjectOutcome) -> Void) -> Void)?
    /// An agent asked to open a native diff-review pane. The GUI owns the
    /// review layout and user interaction; the completion carries the result.
    public var onReviewRequest: ((ReviewRequest, @escaping (ReviewOutcome) -> Void) -> Void)?
    /// A send is keeping a design reference's copy: the app draws the pinned board (or boards) off screen (`DesignHost`) into the copy's
    /// folder under the support directory. Delivered on the main actor; the completion may be
    /// called from any thread. With no handler a send with references is refused
    /// (`render_unavailable`).
    public var onDesignReferenceCapture: ((DesignReferenceCaptureRequest,
                                           @escaping (Result<DesignReferenceCaptured, DesignReferenceError>) -> Void) -> Void)?
    /// A design agent's `board_render`: the app draws
    /// the board off screen, one at a time, from the files in the job (`DesignRenderJob`), and
    /// answers its picture, or why it couldn't. Delivered on the main actor; the completion may
    /// be called from any thread. With no handler the answer is `render_unavailable`; one that
    /// doesn't answer within `defaultDesignRenderDeadline` is answered `timeout`.
    public var onDesignRender: ((DesignRenderJob, @escaping (Result<DesignRendered, DesignRenderFailure>) -> Void) -> Void)?
    public var onDesignExport: ((DesignExportJob, @escaping (Result<Void, DesignRenderFailure>) -> Void) -> Void)?
    /// A thread left or the user removed a note on a design (`DesignThreadNote`): the canvas reads
    /// the design's notes again. Delivered on the main actor; a hint, not state.
    public var onDesignThreadNotesChanged: ((DesignID) -> Void)?
    /// An agent's browser extension asked for its thread's Browser page. The
    /// request is served only on the connection registered as that agent (`helloBrowser`) and only
    /// for a thread, never a design's agent. The app owns the page; delivered on the main actor,
    /// and the completion may be called from any thread. The server answers `timeout` itself if
    /// the completion has not come after `SessionServer.defaultBrowserDeadline`, and drops an
    /// answer whose connection has gone. With no handler the answer is `unavailable`.
    public var onBrowserRequest: ((AgentID, BrowserRequest, @escaping (BrowserOutcome) -> Void) -> Void)?
    /// Whether the process at the other end of an extension connection speaks for an agent, asked
    /// of every message that names one (`ExtensionMessage.speaksFor`): given the agent and the
    /// process id the kernel recorded when the peer connected (nil when it could not be read).
    /// Left `nil`, only the pi this server started for that agent speaks for it
    /// (`isPiProcess(_:ofAgent:)`), so a process the agent started (its bash tool) cannot act as
    /// another agent by naming it. Tests that speak as the extension from their own process set
    /// this to allow it. Read on the server queue.
    public var extensionPeerCheck: ((AgentID, pid_t?) -> Bool)?
    /// Tests only: awaited by a Goal loop's start after its stop fence is captured and before
    /// its cycle is created, so a test can Delete or Stop mid-launch deterministically.
    public var cycleStartGate: (() async -> Void)?
    /// Tests only: awaited after a claimed start snapshots the trigger epoch, before it queues cycle creation.
    public var cycleBeginGate: (() async -> Void)?
    /// Tests only: awaited at a triggered run's entry, before fence capture, so a test can
    /// Stop or Delete before the launch captures anything deterministically.
    public var triggeredStartGate: (() async -> Void)?
    /// Tests only: awaited by Delete after stopping the automation and before removing it,
    /// so a test can let a pending launch proceed mid-delete deterministically.
    public var deleteRemovalGate: (() async -> Void)?
    /// Tests only: awaited by Delete after its cycles stop pass and before stopping the
    /// automation, so a test can let a pending launch proceed at that exact gap.
    public var deleteStopGate: (() async -> Void)?
    /// The user sent a thread a message (its composer, on this Mac or a remote client: not a
    /// peer's `agent_send`, an automation's prompt or a design comment). The agent gets the browser
    /// back if the user had taken it over. Delivered on the main actor.
    public var onUserMessage: ((AgentID) -> Void)?
    /// An agent's browser connection closed while the app still had requests of it in flight (the
    /// user pressed Stop, or pi exited). The app stops the ones that have not started. Delivered
    /// on the main actor.
    public var onBrowserAbandoned: ((AgentID) -> Void)?
    /// A remote viewer claimed an agent's browser (`RemoteRequest.browserClaim`): the address the
    /// host's own page for that agent holds, for the viewer to open through its tunnel (nil when it
    /// has none; only `http` and `https` ever reach the viewer). The page is the app's, so the
    /// background host asks it (`relayWindowRequestsToApp`). Called on the server queue; the claim
    /// is answered with it.
    public var onBrowserPageURL: ((AgentID, @escaping (String?) -> Void) -> Void)?
    public var onRemotePaneRequest: ((PaneRequest, @escaping (PaneOutcome) -> Void) -> Void)?
    /// A remote client asked to create an agent. Spawning pi (extension
    /// flags, session-file seeding, pane binding) is the GUI's flow, so the
    /// request is handed to it like a pane request. Delivered on the main
    /// actor; the completion may be called from any thread. `nil` handler
    /// (headless server, tests) rejects the request.
    public var onRemoteCreateAgent: ((RemoteCreateAgentRequest, @escaping (Result<AgentID, RemoteCreateAgentError>) -> Void) -> Void)?
    /// A remote client's New design (`RemoteDesignRequest.create`): the app makes the design as
    /// its own New design does (the system installed, the agent started with the brief, nothing
    /// selected here) and answers the design and its agent (nil when the agent didn't start).
    public var onRemoteCreateDesign: ((RemoteDesignCreate, @escaping (Result<RemoteDesignCreated, RemoteCreateAgentError>) -> Void) -> Void)?

    public var onRemoteCreationOptions: ((SpaceID, String?, Bool?, @escaping (Result<RemoteCreationOptions, RemoteCreateAgentError>) -> Void) -> Void)?
    /// A client's agent query; the flag says it came over the local socket (this Mac's own app).
    /// This Mac's own app is connected over the local socket and shows the host's threads as its
    /// own (`localThreadsCapability`): it posts their turns' and questions' banners itself.
    @MainActor public private(set) var localAppConnected = false
    public var onRemoteAgentQuery: ((AgentID, RemoteAgentQuery, Bool, @escaping (Result<RemoteAgentResult, RemoteCreateAgentError>) -> Void) -> Void)?
    public var onRemoteAgentAction: ((AgentID, RemoteAgentAction, @escaping (Result<Void, RemoteCreateAgentError>) -> Void) -> Void)?
    let worktreeStorage = WorktreeStorage()
    @MainActor weak var storageQueries: WorktreeQueries?
    /// Throws when a worktree operation holds this folder (`WorktreeQueries.verifyCheckoutAvailable`),
    /// so Add space refuses it. Called on the main actor.
    public var verifyCheckoutAvailable: (@MainActor (String) throws -> Void)?
    /// A remote client reads or changes this host's settings (`RemoteRequest.hostSettings`): the
    /// GUI owns them, so a server without it (headless, tests) rejects the request. Called on the
    /// main actor.
    /// The background host drains when a newer app on the local socket asks (`RemoteRequest.drain`,
    /// `hostDrainCapability`). Set once before serving; called on the main actor.
    public var onDrainRequest: (() -> Void)?
    public var onRemoteHostUpdate: ((RemoteHostUpdateRequest, @escaping () async -> Bool, @escaping (HostUpdateStatus) -> Void) -> Void)?
    private var hostUpdateReserved = false
    /// This host becomes the next build in place (`HostHandoff`), so an update asks nothing of the agents and none has to be
    /// idle, stopped or saved for it. Set by the background host before it serves. A server in an app that quits to update keeps
    /// the gate below.
    public var keepsWorkThroughUpdate = false
    /// What the build before this one was running, until `adoptHandoff` takes it up. No agent launches meanwhile.
    private(set) var pendingAdoption: HostHandoff?
    /// This host took over from another build: nothing restarted.
    let tookOver: Bool
    /// The build last tried before becoming it (`HostHandoff.starts`).
    @MainActor private var checkedBuild: (build: String, starts: Bool, at: ContinuousClock.Instant)?
    /// Sessions a previous build launched: each still runs that build's engine (`refreshAdoptedEngines`).
    private var adoptedSessions: Set<SessionID> = []
    /// Approved MCP settings saved during a live thread turn, waiting for that exact session and Project assignment to reach a safe boundary.
    var pendingMCPRefreshes: [AgentID: PendingMCPRefresh] = [:]
    var mcpRefreshRetryScheduled = false
    /// Test seam for moving a Project assignment after refresh enqueue but before server-queue acceptance.
    var mcpRefreshAcceptanceGate: (@Sendable (AgentID, @escaping @Sendable () -> Void) -> Void)?
    /// The questions open as this build took its agents over, whose banners the build before posted. Written once by
    /// `adoptHandoff`, and read only after it returns.
    private(set) var adoptedQuestions: [AgentID: String] = [:]
    /// Each agent process's launch environment and marker, for the build an update hands it to.
    private var launchEnvironments: [SessionID: (environment: [String: String], marker: String?)] = [:]
    /// Who has an update request pending, and which: a client of this host, a Mac that called over its link, or this host's own job
    /// (`FleetUpdates`). One each, so a client can't pile requests up.
    enum HostUpdateRequester: Hashable { case client(Int32), peer(UUID), job }
    private var hostUpdateRequests: [HostUpdateRequester: UUID] = [:]
    /// Tests (and a host with no app of its own): starts this Mac's Shepherd app so Sparkle can run, true once it has been asked to.
    /// `relayWindowRequestsToApp` sets the app's own when none is set.
    public var openAppForUpdate: (@Sendable () async -> Bool)?
    /// How long a request that needs the app waits for it to connect after it was started; under the 10 s a request may take.
    var appConnectPatience: Duration = .seconds(6)
    var appLaunchedAt: Date?

    public func reserveHostUpdate() async -> Bool {
        if keepsWorkThroughUpdate { return true }
        return (try? await enqueue {
            guard !self.hostUpdateReserved, self.hostUpdateBlocker == nil,
                  self.checkpointHostUpdate() else { return false }
            self.hostUpdateReserved = true
            return true
        }) ?? false
    }

    public func releaseHostUpdate() {
        queue.async {
            self.hostUpdateReserved = false
            for session in self.sessions.values { session.thread?.drainIfReady() }
        }
    }

    /// The accepted install reply must leave our write queues before Sparkle may restart.
    /// Bounded, nonblocking and fail closed if a client stops reading.
    public func hostUpdateCanRestart() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let result = try? await enqueue { () -> Int in
                guard self.hostUpdateReserved || self.keepsWorkThroughUpdate, self.hostUpdateBlocker == nil else { return -1 }
                if !self.hostUpdateRequests.isEmpty
                    || self.clients.values.contains(where: { $0.isRemote && !$0.pendingReplies.isEmpty }) { return 0 }
                return self.keepsWorkThroughUpdate || self.checkpointHostUpdate() ? 1 : -1
            }
            if result == 1 { return true }
            if result == -1 || result == nil { return false }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return false
    }

    /// Deliberately replies on the server queue: AppKit's termination modal loop does not
    /// drain the main dispatch queue. The app returns this result through a common-mode source.
    public func checkHostUpdateTermination(_ completion: @escaping (Bool) -> Void) {
        queue.async {
            completion((self.hostUpdateReserved || self.keepsWorkThroughUpdate) && self.hostUpdateBlocker == nil
                && self.hostUpdateRequests.isEmpty
                && !self.clients.values.contains { $0.isRemote && !$0.pendingReplies.isEmpty }
                && (self.keepsWorkThroughUpdate || self.checkpointHostUpdate()))
        }
    }

    /// Threads working on this host now: the ones an install waits for when asked to wait (`RemoteHostUpdateRequest.installWhenIdle`), and
    /// the ones an install now checkpoints. Counts what the gate counts as busy, so zero is what `hostUpdateBlockReason` calls settled.
    public func hostUpdateBusyThreads() async -> Int {
        (try? await enqueue { self.busyThreadCount }) ?? 0
    }

    private var busyThreadCount: Int {
        // None is in an update's way, so an install asked to wait for them doesn't.
        if keepsWorkThroughUpdate { return 0 }
        return sessions.values.reduce(0) { count, session in
            guard let thread = session.thread else { return count }
            let busy = thread.piBusy || thread.retry != nil || thread.continuesAfterSettle || !thread.items.isEmpty || thread.goal?.isActive == true
            return busy ? count + 1 : count
        }
    }

    /// An install waiting for the threads that work here to settle (`RemoteHostUpdateRequest.installWhenIdle`): the updater holds the offer, and the
    /// host sends `install` once none is busy. Memory only: a restart of the host drops it, and nothing resumes it. Server queue.
    private var idleInstall: (offerID: UUID, since: Date, attempt: UUID)?
    /// The updater took the last install this host sent it (it answered downloading or installing): from there the app quits and relaunches, which is
    /// no sign that a person closed it (`HostUpdateStatus.installHandedOff`). A marker file, because this host may restart before anyone looks:
    /// the app quitting to install is what restarts it. Cleared by the next request that isn't a status. Server queue.
    private var installHandedOff: Bool {
        get { FileManager.default.fileExists(atPath: installHandoffMarker.path) }
        set {
            if newValue { FileManager.default.createFile(atPath: installHandoffMarker.path, contents: nil) }
            else { try? FileManager.default.removeItem(at: installHandoffMarker) }
        }
    }
    private var installHandoffMarker: URL { supportDirectory.appendingPathComponent("host-update-handoff") }
    /// Tests: answer as a host from before `installHandedOff` did, which says nothing of it.
    var omitsInstallHandoff = false
    /// Server queue: an install waits for the threads to settle.
    var isWaitingForIdleInstall: Bool { idleInstall != nil }
    /// How often the host looks at its threads while an install waits for them, and the longest it waits.
    var idleInstallInterval: TimeInterval = 2
    /// How long the host waits for the updater to answer before it replies with nothing (tests shorten it).
    var hostUpdateReplyBound = RemoteHostUpdateRequest.hostReplyDeadline
    static let idleInstallLimit: TimeInterval = 12 * 3600

    /// Serves `request` through the updater (`onRemoteHostUpdate`) for `requester`: a client of this host, a Mac that called over its link
    /// (`FleetService.onHostUpdate`) or this host's own job. `alive` says, on the server queue, whether the requester is still there and
    /// may be answered; the updater's authorization (`authorized`) is the same question, so an install never begins for one that left.
    /// `reply` is called once on the server queue, with nil when the updater didn't answer in time. Every answer carries how many threads
    /// work here (`HostUpdateStatus.busyThreads`) and whether an install waits for them. Server queue. Returns why nothing was started, if so.
    func serveHostUpdate(_ request: RemoteHostUpdateRequest, requester: HostUpdateRequester, alive: @escaping () -> Bool,
                         reply: @escaping (HostUpdateStatus?) -> Void) -> (code: String, message: String)? {
        guard offeredCapabilities.contains(RemoteProtocol.hostUpdateCapability), let handler = onRemoteHostUpdate else {
            return ("unsupported", "Remote updates are unavailable.")
        }
        switch request {
        case .installWhenIdle, .cancel:
            guard offeredCapabilities.contains(RemoteProtocol.fleetUpdateCapability) else {
                return ("unsupported", "This host can't wait for its threads to settle before it updates.")
            }
        case .status, .check, .install: break
        }
        guard hostUpdateRequests[requester] == nil else { return ("busy", "An update request is pending.") }
        let generation = UUID()
        hostUpdateRequests[requester] = generation
        // With nothing working there is nothing to wait for: it is an install. Otherwise the updater holds the offer, and this host sends
        // `install` when the threads have settled. Another install, a cancel or a new look ends the wait.
        var forwarded = request
        var waits: UUID?
        if request != .status { installHandedOff = false }
        switch request {
        case .installWhenIdle(let offerID, let consent):
            if consent, busyThreadCount == 0 { forwarded = .install(offerID: offerID, authorized: true) }
            else if consent { waits = offerID }
        case .install, .cancel, .check:
            idleInstall = nil
        case .status: break
        }
        let finish: (HostUpdateStatus?) -> Void = { [weak self] status in
            guard let self else { return }
            self.queue.async {
                guard self.hostUpdateRequests[requester] == generation else { return }
                self.hostUpdateRequests[requester] = nil
                guard alive() else { return }
                guard var status else { return reply(nil) }
                // The updater says it holds the offer: from here the host waits for the threads.
                if let waits, status.waitingForIdle, status.offerID == waits, self.idleInstall == nil {
                    self.idleInstall = (waits, Date(), UUID())
                    self.pollIdleInstall(waits, attempt: self.idleInstall?.attempt)
                }
                if case .install = forwarded, status.phase == .downloading || status.phase == .installing { self.installHandedOff = true }
                status.busyThreads = self.busyThreadCount
                status.waitingForIdle = self.idleInstall != nil && status.phase == .available
                status.installHandedOff = self.omitsInstallHandoff ? nil : self.installHandedOff
                reply(status)
            }
        }
        queue.asyncAfter(deadline: .now() + hostUpdateReplyBound) { finish(nil) }
        let toUpdater = forwarded
        hopToMain { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard alive(), self.hostUpdateRequests[requester] == generation else { return }
                let authorized: () async -> Bool = { [weak self] in
                    guard let self else { return false }
                    return (try? await self.enqueue { alive() && self.hostUpdateRequests[requester] == generation }) ?? false
                }
                self.hopToMain { handler(toUpdater, authorized) { finish($0) } }
            }
        }
        return nil
    }

    /// While an install waits for the threads: looks again after `idleInstallInterval`, and once none works here (or the wait ran out) acts. Server queue.
    private func pollIdleInstall(_ offerID: UUID, attempt: UUID?) {
        queue.asyncAfter(deadline: .now() + idleInstallInterval) { [weak self] in
            guard let self, let wait = self.idleInstall, wait.offerID == offerID, wait.attempt == attempt, let handler = self.onRemoteHostUpdate else { return }
            let next = { [weak self] in
                guard let self, let wait = self.idleInstall, wait.offerID == offerID, wait.attempt == attempt else { return }
                self.pollIdleInstall(offerID, attempt: attempt)
            }
            if Date().timeIntervalSince(wait.since) > Self.idleInstallLimit {
                // Gave up: the updater lets go of the offer.
                self.idleInstall = nil
                return self.hopToMain { handler(.cancel, { true }) { _ in } }
            }
            guard self.busyThreadCount == 0 else { return next() }
            // Idle: the held offer is installed, as an install asked for now would be. An answer that is still an offer (the host
            // refused to reserve: a question waits, a Project runs) leaves it held and the wait goes on; one that never comes is looked at again.
            let answered = OneShot()
            self.hopToMain {
                handler(.install(offerID: offerID, authorized: true), { true }) { status in
                    self.queue.async {
                        guard answered.first() else { return }
                        if status.phase == .downloading || status.phase == .installing { self.installHandedOff = true }
                        guard let wait = self.idleInstall, wait.offerID == offerID, wait.attempt == attempt else { return }
                        if status.phase == .available { next() } else { self.idleInstall = nil }
                    }
                }
            }
            self.queue.asyncAfter(deadline: .now() + 15) {
                guard answered.first() else { return }
                next()
            }
        }
    }

    public func hostUpdateIsIdle() async -> Bool {
        (try? await enqueue { self.hostUpdateBlocker == nil }) ?? false
    }

    public func hostUpdateBlockReason() async -> String? {
        do { return try await enqueue { self.hostUpdateBlocker } }
        catch { return "Host update readiness could not be checked. Reconnect and try again." }
    }

    /// Ordinary turns and queues already have durable, bounded recovery. Other owners must
    /// settle first: restarting them is not permission to replay tools or resume automation.
    private var hostUpdateBlocker: String? {
        if keepsWorkThroughUpdate { return nil }
        if !switchedTurnWaits.isEmpty { return "A turn is about to continue on another account." }
        // The paused flag survives restart; run admission does not. A dormant Project is not busy.
        if let project = store.state.projects.first(where: { project in
            (!project.paused && projectRunStarts[project.id] != nil) || project.interruptPending
                || project.tasks.contains { task in
                    task.phase.occupiesSlot || task.pendingAnswer.map { [.queued, .delivering, .unknown].contains($0.phase) } == true
                }
                || project.messages.contains { [.queued, .delivering, .unknown].contains($0.phase) }
        }) {
            return "Pause Project \"\(project.name)\" and resolve pending tasks or deliveries before updating. After an update, a Project only wakes its coordinator to review work the update cut off; nothing else resumes on its own."
        }
        if store.state.projectExecutions.contains(where: { $0.phase.active || $0.phase == .unknown }) {
            return "Stop active Project executions before updating. They cannot resume automatically after an update."
        }
        if !movingThreads.isEmpty || !peerDeliveries.isEmpty
            || !automationStarts.isEmpty || !projectLaunches.isEmpty || !projectPromptInFlight.isEmpty
            || !publicationPending.isEmpty || !publicationTransfers.isEmpty || !publicationTransferQueue.isEmpty
            || !executionPending.isEmpty || !executionSending.isEmpty || !executionInterrupts.isEmpty
            || projectRuntimeWriterBusy || projectFolderOperation || projectInputWriteCount > 0 {
            return "Wait for pending transfers, launches and Project changes to finish before updating."
        }
        for (id, session) in sessions {
            guard let thread = session.thread else {
                if session.isAlive {
                    return "Close open terminals before updating. Terminal processes cannot survive the host restart, even when the terminal looks idle."
                }
                continue
            }
            if thread.recoveryWaiting {
                return "Answer or stop agents waiting for input before updating. Pending tool questions cannot be restored safely."
            }
            if !thread.canCheckpointForHostUpdate {
                return "Wait for agent startup, message delivery and helper work to finish before updating."
            }
            if thread.recoveryAttempts >= AgentRecoveryStore.attemptLimit,
               thread.running || thread.retry != nil || (!thread.paused && !thread.items.isEmpty) {
                return "Finish or explicitly resume interrupted agent work before updating. Its automatic recovery limit has been reached."
            }
            let busy = thread.piBusy || thread.retry != nil || thread.continuesAfterSettle
                || !thread.items.isEmpty || thread.goal?.isActive == true
            if busy {
                guard let agent = recoveryAgentID(sessionID: id), allowsAgentRecovery(agent, thread: thread) else {
                    return "Stop active loop, design, goal and Project agents before updating. Only ordinary agent work has safe restart recovery."
                }
            }
        }
        // A goal a restart restored waits with nothing running, so an update loses none of it.
        let boundAgents = Set(sessions.keys.compactMap { recoveryAgentID(sessionID: $0) })
        let dormant = dormantGoalAgents
        if store.state.agents.contains(where: { $0.waitingOn != nil && !dormant.contains($0.id) }) {
            return "Answer or stop agents waiting for input before updating. Pending questions cannot be restored safely."
        }
        // A recorded active agent without a live thread cannot be checkpointed here.
        if store.state.agents.contains(where: { agent in
            (agent.status == .working || agent.status == .blocked) && !boundAgents.contains(agent.id) && !dormant.contains(agent.id)
        }) {
            return "Wait for active agents to reconnect or stop them before updating."
        }
        return nil
    }

    /// Server queue: agents whose goal waits on the person while no thread of theirs is here, as a restart restores them.
    var dormantGoalAgents: Set<AgentID> {
        let bound = Set(sessions.keys.compactMap { recoveryAgentID(sessionID: $0) })
        return Set(store.state.agents.filter { ($0.goalWaitingOn != nil || $0.keptQuestion != nil) && !bound.contains($0.id) }.map(\.id))
    }

    private func checkpointHostUpdate() -> Bool {
        for (id, session) in sessions {
            if let thread = session.thread, !checkpointAgentRecovery(sessionID: id, thread: thread, force: true) { return false }
        }
        return true
    }

    public var onRemoteHostSettings: ((RemoteHostSettingsRequest, @escaping (Result<HostSettings, RemoteCreateAgentError>) -> Void) -> Void)?
    /// The GUI answers a client's read of this host's MCP servers, subagent profiles or providers
    /// (`RemoteRequest.hostInventory`); nil on a headless host.
    public var onRemoteHostInventory: ((RemoteHostInventoryRequest, @escaping (Result<RemoteHostInventoryResult, RemoteCreateAgentError>) -> Void) -> Void)?
    /// The GUI changes this host's MCP servers, subagent profiles or sign-ins for a client
    /// (`RemoteRequest.hostConfig`), as its own Settings would; nil on a headless host.
    public var onRemoteHostConfig: ((RemoteHostConfigRequest, @escaping (Result<RemoteHostConfigResult, RemoteCreateAgentError>) -> Void) -> Void)?
    /// A remote client saved or restored this host's root instructions: the GUI's Settings page
    /// follows. Delivered on the main actor.
    public var onInstructionsChanged: ((InstructionsSnapshot) -> Void)?

    /// Host-owned project history and project-only files, shared by local and remote Settings.
    public let projects: ProjectSettingsStore
    /// Shepherd's root instructions for pi on this host (the support directory's
    /// `instructions/`): remote clients read and save them through the server, and the Mac's
    /// Settings page through this store directly.
    public let instructions: InstructionsStore
    /// Dictation's vocabulary, shared with every client of this host (`RemoteRequest.dictation`).
    public let dictationVocabulary: DictationVocabularyStore
    /// The prices the Usage page estimates with, set by the person (`RemoteUsageRequest.setPrice`).
    public let usagePrices: UsagePriceStore
    /// The models' list prices, as pi's catalog gives them (`PiModelCatalog.Entry.price`). Blocking; called off the server queue.
    /// Tests pass their own.
    var usageListPrices: @Sendable () -> [String: UsagePrice]
    /// Settings ▸ Experiments ▸ Suggested instructions on this host (`instructions/suggestions.json`):
    /// agents suggest through the extension socket, remote clients act through the server, and
    /// the Mac's Settings page through this store directly.
    public let suggestions: SuggestionsStore
    /// An agent suggested a line, or a remote client acted on the suggestions: the GUI's
    /// Experiments page follows. Delivered on the main actor.
    public var onSuggestionsChanged: ((SuggestionsSnapshot) -> Void)?
    /// The agent skills on this host (Settings ▸ Skills): its pi home's `skills/`, which pi reads, and
    /// what Shepherd keeps beside it in the support directory's `skills/`. Remote clients change
    /// them through the server, the Mac's Settings page through this store directly.
    public let skills: SkillsStore
    /// A remote client changed this host's skills: the GUI's Skills page follows. Delivered on
    /// the main actor.
    public var onSkillsChanged: ((SkillsSnapshot) -> Void)?
    /// The hooks on this host (Settings › Hooks): remote clients read and change them through the
    /// server (`hooks.v1`), the Mac's page through its own catalog. Tests point it at a scratch home.
    public var hooks: HookCatalog
    /// The apps Shepherd runs (Settings › Apps): background processes, each in its own group,
    /// stopped when the server stops. This Mac's app drives them over `apps.v2`.
    public let apps = AppProcesses()
    /// A remote client changed this host's hooks: the GUI's Hooks page reloads. Delivered on the main actor.
    public var onHooksChanged: (() -> Void)?
    /// A fleet sync wrote one of this Mac's MCP servers: whoever derives pi's file writes it again. Delivered on the main actor.
    public var onMCPServersSynced: (() -> Void)?
    /// The files of every design (the Design tool), in the support directory's `designs/`. Reads
    /// go to it directly; writes go through the server's design mutations, which commit and
    /// broadcast what they changed.
    public let designs: DesignStore
    /// The copies design references keep, per agent and message (the support directory's
    /// `design-refs/`).
    public let designReferencePayloads: DesignReferencePayloadStore
    /// Each design's @ picker rows as last derived.
    let designMentions = DesignMentionCache()
    /// Session files as last parsed for Project usage reads: a refresh reads only what grew.
    let projectUsageCache = ProjectUsageCache()
    /// When each thread left its recent notes back (ms), for `DesignThreadNote.rateLimit`.
    /// Queue-confined.
    private var noteTimes: [AgentID: [Double]] = [:]
    // Retain the marker after pi exits or retries: its former tools can still be alive.
    private var threadProcessMarkers: [AgentID: Set<String>] = [:]

    private var pendingBashSweeps: [AgentID: Set<UUID>] = [:]

    func enqueueBashSweep(_ agent: AgentID, scope: UUID) {
        guard threadProcessMarkers[agent] != nil else { return }
        if let pending = pendingBashSweeps[agent] {
            // ponytail: cap a burst per thread; excessive requests still have supervisor cleanup.
            if pending.count < 64 { pendingBashSweeps[agent]?.insert(scope) }
            return
        }
        pendingBashSweeps[agent] = [scope]
        scheduleBashSweep(agent)
    }

    private func scheduleBashSweep(_ agent: AgentID) {
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self else { return }
            guard let scopes = self.pendingBashSweeps[agent], !scopes.isEmpty,
                  let markers = self.threadProcessMarkers[agent] else {
                self.pendingBashSweeps.removeValue(forKey: agent)
                return
            }
            // At most one scoped sweep per thread at a time. Batch requests received in the meantime.
            self.pendingBashSweeps[agent] = []
            let sweep = ThreadProcessSweep(markers: markers, bashScopes: scopes)
            Task.detached { [weak self] in
                _ = await sweep.run()
                self?.queue.async { [weak self] in self?.scheduleBashSweep(agent) }
            }
        }
    }

    private func sweepThreadProcesses(_ agent: AgentID, tracked: Set<OwnedProcessTree.Birth> = [],
                                      forget: Bool = false) -> Task<ThreadProcessSweep.Report, Never>? {
        guard let markers = forget ? threadProcessMarkers.removeValue(forKey: agent) : threadProcessMarkers[agent] else { return nil }
        let sweep = ThreadProcessSweep(markers: markers, tracked: tracked)
        return Task.detached { await sweep.run() }
    }
    /// Every design system this host keeps (the support directory's `design-systems/`, plus the
    /// built-ins the app registers). Reads go to it directly; writes, installs and re-syncs go
    /// through the server.
    public let designSystems: DesignSystemStore
    /// A design system was written or re-synced. Delivered on the main actor; a hint to list the
    /// systems again, not state.
    public var onDesignSystemsChanged: (() -> Void)?
    /// A remote client opens a design with no agent here (`RemoteDesignRequest.ensureAgent`): the
    /// app starts one as its own Open does, selecting nothing, and answers it. Main actor; a
    /// server without it (headless, tests) refuses.
    public var onRemoteEnsureDesignAgent: ((DesignID, @escaping (Result<AgentID, RemoteCreateAgentError>) -> Void) -> Void)?
    /// A remote client's "Build one from a repo" (`RemoteDesignRequest.buildSystem`): the app starts
    /// a system build reading the space (or answers the one it has), selecting nothing. Main
    /// actor; a server without it refuses.
    public var onRemoteBuildDesignSystem: ((SpaceID, @escaping (Result<RemoteDesignCreated, RemoteCreateAgentError>) -> Void) -> Void)?
    /// A remote client's uploaded Claude Design ZIP (`RemoteDesignRequest.importFinish`): the app
    /// imports it as its own Import does (a project already in Designs as a copy, unreadable boards
    /// refused), starts its agent, and answers the design. Main actor; the file goes after.
    public var onRemoteImportDesign: ((URL, @escaping (Result<RemoteDesignCreated, RemoteDesignImportFailure>) -> Void) -> Void)?
    /// This Mac's own Import, confirmed in its app (`RemoteDesignRequest.importConfirm`): the staged
    /// project becomes a design and its agent starts on the import's brief. Main actor.
    var onLocalFinishImport: ((DesignImportPreview, String?, Bool, @escaping (Result<RemoteDesignCreated, Error>) -> Void) -> Void)?
    /// How long a deleted design can be restored (`DesignDeletion.undoWindow`). Tests shorten it
    /// before they delete.
    public var designUndoWindow: TimeInterval = DesignDeletion.undoWindow
    /// A design deleted within its undo window, as the workspace held it. Server queue.
    private struct PendingDesignDeletion {
        /// A value and where it stood in its list.
        struct Kept<Value> {
            let index: Int
            let value: Value
        }

        let design: Kept<Design>
        let agents: [Kept<Agent>]
        let tabs: [Kept<Tab>]
        /// The processes its deletion stopped.
        let sessions: Set<SessionID>
        /// Which deletion this is: a design deleted, restored and deleted again closes its
        /// window only once.
        let token: UUID
    }
    private var pendingDesignDeletions: [DesignID: PendingDesignDeletion] = [:]
    /// Deletions and Undos part-way through: the folder is set aside and `pendingDesignDeletions` doesn't say so.
    private var designFoldersMoving = 0
    /// Server queue: a design deleted here whose Undo is still open.
    func isDeletingDesign(_ id: DesignID) -> Bool { pendingDesignDeletions[id] != nil }
    /// Git sharing (SessionServer+DesignGit): git runs here, never on the server's queue.
    let designGitQueue = DispatchQueue(label: "shepherd.designs.git", qos: .userInitiated)
    /// Each design's pull that needs a merge, while it is handled. Server queue; never persisted
    /// (a restart never resumes a merge: its copy is dropped at launch).
    var designGitMerges: [DesignID: DesignGitMergeRun] = [:]
    /// Each design's last failed push, until the next push or commit. Server queue.
    var designGitPushFailures: [DesignID: String] = [:]
    /// The merge turn's time limit (`DesignGitMergeLimits.turnTimeout`; tests lower it).
    var designGitMergeTimeout: TimeInterval = DesignGitMergeLimits.turnTimeout
    /// Skills requests that fetch from git run here, one at a time, never on the server's
    /// queue. The others run on `skillsFilesQueue`, so a slow fetch never holds them up.
    private let skillsQueue = DispatchQueue(label: "shepherd.skills", qos: .userInitiated)
    private let skillsFilesQueue = DispatchQueue(label: "shepherd.skills.files", qos: .userInitiated)
    /// Hooks requests read and write files, one at a time, never on the server's queue; a test runs
    /// concurrently (it may take its whole time limit).
    private let hooksQueue = DispatchQueue(label: "shepherd.hooks", qos: .userInitiated)

    let queue = DispatchQueue(label: "shepherd.sessions")
    lazy var pushNotifications: PushNotifications = {
        let pushes = PushNotifications(file: store.url.deletingLastPathComponent().appendingPathComponent("push-registrations.json"), queue: queue)
        pushes.muted = { [weak self] id in self?.store.state.agents.first { $0.id == id }?.pushMuted == true }
        pushes.watch = { [weak self] id, topic in
            let seen = self?.store.state.agents.first { $0.id == id }?.seenCompletedAt
            return { [weak self] in
                guard let self, let agent = self.store.state.agents.first(where: { $0.id == id }) else { return false }
                // A stopped goal goes as `.error` under Questions: the topic says what still waits.
                if topic == .questions { return agent.waitingOn != nil }
                // Not after a new run, or once the completion was opened on some device.
                return self.rpcThread(forAgent: id)?.pushRunArmed != true
                    && (agent.seenCompletedAt == seen || agent.completionSeen != true)
            }
        }
        pushes.pickWaits = { [weak self] id in
            let asking = (try? self?.loopStore.cycles(id).last)?.id
            return { [weak self] in
                guard let last = try? self?.loopStore.cycles(id).last else { return false }
                return last.id == asking && last.phase == .picking
            }
        }
        pushes.canDeliverToDevice = { [weak self] id in self?.fleet?.isDeviceActive(id) == true }
        pushes.isDeviceRevoked = { [weak self] id in self?.fleet?.isDeviceRevoked(id) == true }
        return pushes
    }()
    let logicalProjectFiles = DispatchQueue(label: "shepherd.logical-project-files", qos: .utility)
    /// Recovery checkpoints gate a thread's published output (`RPCThreadState.commit`), so they
    /// never wait behind project file reads or state staging on `logicalProjectFiles` (#449).
    let recoveryFiles = DispatchQueue(label: "shepherd.recovery-files", qos: .userInitiated)
    var stateWriteQueue: [() -> Void] = []
    var pendingMetadata: [MetadataMutation] = []
    var failureIntents: [AgentID: (value: String?, token: UUID)] = [:]
    var recoveryWritesInFlight = 0
    var recoveryWriteBytes = 0
    var stateWritesInFlight: Int { stateWriteQueue.count }
    /// Test gate after capturing a candidate/version, before staging it on the file queue.
    var stateWritePrepared: (() -> Void)?
    let projectHistoryReads = DispatchQueue(label: "shepherd.project-history-reads", qos: .utility)
    var logicalProjectCreates: Set<ProjectID> = []
    var logicalProjectEpoch: UInt64 = 0
    var projectsEnabled = false
    /// Settings ▸ Experiments ▸ Thread groups: `agent_group` is refused while it is off (`setThreadGroupsEnabled`).
    var threadGroupsEnabled = false
    /// Settings ▸ Harnesses: which are on, and their models (`setHarnesses`, `offeredModels`).
    let harnessOffer: HarnessOffer
    /// The harnesses besides pi that can run a thread, by id (`AgentHarness`). Set before the server starts; tests name
    /// a built engine and a scratch folder.
    public var harnesses: [AgentEngine: any AgentHarness] = [.kestrel: KestrelHarness()] {
        didSet { if let codex = harnesses[.codex] as? CodexHarness { harnessOffer.codex = codex.discovery } }
    }
    var projectsGeneration: UInt64 = 0
    var projectReadAuthority: [ProjectID: UUID] = [:]
    // Current visible executor routes only. Removal/replacement rotates that Space's grant, not its peers'.
    var executionSpaceAuthority: [SpaceID: UUID] = [:]
    var nativeRecoveryAuthority: [AgentID: UUID] = [:]
    var automationStarts = Set<AutomationID>()
    /// Main actor: who hosts automations (`serveAutomations`), and the unscoped runs starting
    /// now and those Stop cancelled while starting.
    @MainActor var automationHosting: AutomationHosting?
    /// Main actor: each thread's pull request link (`servePullRequestLinks`); nil until served.
    @MainActor public internal(set) var pullRequestLinks: PullRequestLinks?
    /// Server queue: the links and notes last pushed to this Mac's app (`RemoteReply.pullRequestLinks`),
    /// for an app that connects later.
    var pullRequestLinksPush: RemoteReply?
    @MainActor var startingAutomationRuns = Set<AutomationID>()
    /// Main actor: the shell `startTerminal` is starting now in each terminal pane, which a second
    /// request for the same pane waits for.
    @MainActor var startingTerminals: [PaneID: Task<SessionID, Error>] = [:]
    /// Main actor: agents whose pi `spawnAgent` is starting now (a draining host waits for them).
    @MainActor var spawningAgents = 0
    /// Server queue: the host drains for an update (`HostDrain`), so each agent that reaches a clean boundary parks there
    /// (`parkForUpdate`) until the host stops it and the next build resumes the turn.
    private(set) var drainingForUpdate = false
    /// Server queue: the agents holding at that boundary, by the extension connection that holds them and the park's request id
    /// (answering it lets the agent go on: `releaseParksWhileDrainHeldOpen`).
    private var parkedForUpdate: [AgentID: (fd: Int32, id: Int)] = [:]
    /// Main actor: `parkedForUpdate`'s agents, which a draining host counts as quiet (`quietForDrain`).
    @MainActor var parkedAgents = Set<AgentID>()
    /// Main actor: new agents `startNewAgent` is still starting, whose pi is its to spawn and bind (a
    /// client's first poll of the thread must not start a second one: `respawnAgent`).
    @MainActor var creatingAgents = Set<AgentID>()
    /// Server queue: children connections refused as a second process for a thread (agent:pid), so each is logged once.
    private var refusedChildrenPeers = Set<String>()
    /// The process on the agent's children connection, if one is registered. Tests.
    func childrenConnectionPID(of agentID: AgentID) async -> pid_t? {
        await enqueueValue { self.clients.values.first { $0.childrenAgentID == agentID }?.peerPID }
    }
    /// Main actor: agents `respawnAgent` is spawning and binding now, which a second respawn leaves alone.
    @MainActor var respawningAgents = Set<AgentID>()
    @MainActor var peerCheckoutScan: Task<[String: PeerCheckouts.Observation], Never>?
    /// Designs whose agent is starting, and spaces whose system build is, by this Mac or for a client.
    @MainActor public var startingDesignAgents = Set<DesignID>()
    @MainActor public var startingSystemBuilds = Set<SpaceID>()
    @MainActor var cancelledAutomationRuns = Set<AutomationID>()
    /// Server-queue owner adapter. Must use the ProjectTask reservation/activation ledger,
    /// launch idle, fence native delivery, and retain occupancy for unknown outcomes.
    /// Admits one Project automation run as a Project task: (Project, revision, automation, title, prompt).
    public var onProjectAutomationRun: (@Sendable (ProjectID, UInt64, AutomationID, String, String, @escaping @Sendable (Result<ProjectTaskID, Error>) -> Void) -> Void)?
    var logicalProjectSaveCount = 0
    var logicalProjectReadCount = 0
    var projectInputWriteCount = 0
    public var onProjectRuntimeLaunch: (@Sendable (ProjectRuntimeLaunch, @escaping @Sendable (Result<AgentID, Error>) -> Void) -> Void)?
    var projectLaunches: Set<AgentID> = []
    var projectInterrupts: Set<AgentID> = []
    var projectInterruptAcknowledged: Set<AgentID> = []
    var projectPromptInFlight: [AgentID: UUID] = [:]
    /// Task activations whose result each Project's coordinator has already read (`project_result`), this run only: their
    /// queued settled events need no turn of their own (`projectEventIsSpent`). Losing it on a restart only costs a turn.
    var projectResultsRead: [ProjectID: Set<UUID>] = [:]
    var projectStartedPrompts: Set<AgentID> = []
    var publicationPending: Set<UUID> = []
    var publicationTransfers: Set<UUID> = []
    var publicationTransferQueue: [ProjectArtifactReceipt] = []
    var publicationTransferDuration = ProjectArtifactReceipt.transferSeconds
    #if DEBUG
    /// An isolated file backlog for publication preflight; other file work must still be able to drain.
    let publicationFileBacklog = OSAllocatedUnfairLock<(queue: DispatchQueue, didEnqueue: @Sendable () -> Void)?>(initialState: nil)
    #endif
    /// Test barrier after preparation, outside both state and file queues.
    var publicationBeforeCommit: (@Sendable () async -> Void)?
    /// Test barrier (queue-owned, like publicationBeforeCommit): awaited before an outcome read's pre-I/O and final route checks.
    var historyReadBoundary: (@Sendable (String) async -> Void)?
    var projectToolResponseBoundary: (@Sendable () async -> Void)?
    var projectReplyWriteHeld: (() -> Bool)?
    var currentProjectChildScope: [AgentID: ProjectChildScope] = [:]
    var projectChildAdmitted: Set<ProjectChildScope> = []
    var projectChildClosed: Set<ProjectChildScope> = []
    var projectChildRecentClosed: [ProjectChildScope] = []
    var projectChildDrained: Set<ProjectChildScope> = []
    var projectChildStopped: Set<ProjectChildScope> = []
    var projectChildTakenOver: Set<ProjectChildScope> = []
    var projectChildDraining: Set<ProjectChildScope> = []
    public var onProjectRuntimeRequest: (@Sendable (ProjectRuntimeTransport, @escaping @Sendable (Result<ProjectRuntimeResult, Error>) -> Void) -> Void)?
    /// The owner's currently connected, configured destinations; never populated by a viewer.
    public var projectEligibleHosts: [ProjectHostReference] = [.local]
    /// Owner-relative connected, execution-capable destinations. Never a path mapping.
    var projectExecutionSpaces: [ProjectHostReference: [Space]] = [:]
    /// The paired Macs this Mac's own app reaches, for a host's Projects (`applyProjectExecutors`).
    var appExecutors: [ProjectHostOption] = []
    /// Placement on another Mac goes through this Mac's app (a background host's).
    var projectPlacementThroughApp = false
    // Only current directory routes retain tokens. Removed/restored routes get a new authority.
    var projectExecutionSpaceAuthority: [ProjectHostReference: [SpaceID: UUID]] = [:]
    public var onProjectDefaultModel: (@Sendable () async -> String?)?
    public var onProjectPlacement: (@Sendable (ProjectHostReference, ProjectExecutionRequest, @escaping @Sendable (Result<ProjectExecutionResult, Error>) -> Void) -> Void)?
    var projectPlacementReads: Set<ProjectExecutionKey> = []
    var projectPlacementAgain: Set<ProjectExecutionKey> = []
    /// Placements whose execute is reserved or on its way. A read now could answer that no receipt exists
    /// and refuse them, so their snapshots wait for the execute's reply, which reads again.
    var projectPlacementExecutes: Set<ProjectExecutionKey> = []
    /// First transport failure for a placement whose outcome never arrived, keyed by execution.
    /// When the bound passes with still no receipt, the reservation becomes a definite refusal
    /// instead of occupying the task forever (a task this Mac restarted has no receipt either).
    var projectPlacementUnavailableSince: [ProjectExecutionKey: Date] = [:]
    var projectPlacementOutcomeBound: TimeInterval = 300
    var projectAnswersInFlight: Set<ProjectTaskID> = []
    var projectRuntimeWriterBusy = false
    var projectRuntimeWriters: [CheckedContinuation<Void, Error>] = []
    var projectPersistenceFailed: Set<ProjectID> = []
    var projectPumps: Set<ProjectID> = []
    var projectPumpAgain: Set<ProjectID> = []
    var projectRunStarts: [ProjectID: Date] = [:]
    /// Running Projects whose local worker turn the last restart cut off; `wakeProjectsInterruptedByRestart` wakes them once.
    var projectRestartWakes: Set<ProjectID> = []
    /// The one deadline armed for the earliest due Project reminder (`armProjectReminders`); the reminders themselves are saved.
    var projectReminderAlarm: (dueAt: Double, id: UUID)?
    public var onProjectExecutionLaunch: (@Sendable (ProjectExecutionAssignment, @escaping @Sendable (Result<AgentID, Error>) -> Void) -> Void)?
    var executionPending: Set<ProjectExecutionKey> = []
    var executionWorkers: Set<AgentID> = []
    var executionCancelled: Set<ProjectExecutionKey> = []
    var executionSending: Set<ProjectExecutionKey> = []
    var executionLaunched: Set<ProjectExecutionKey> = []
    var executionInvoked: Set<ProjectExecutionKey> = []
    var executionInterrupts: Set<ProjectExecutionKey> = []
    var executionUnconfirmedStops: Set<ProjectExecutionKey> = []
    var executionConsumed: [AgentID: UUID] = [:]
    var executionSaves: [() -> Void] = []
    /// A placed task's wall-clock bound. None, as a local task has none: the worker thread's stall watchdog
    /// (`RPCThreadState.stallBound`) ends a run that stops making progress, and the owner can pause or cancel it.
    /// Tests set one to exercise expiry.
    var executionDuration: TimeInterval?
    var executionCapacity = ProjectExecutionReceipt.maximumCount
    let socketPath: String
    /// The support folder the extension socket is in: where the local socket and token go.
    public var supportDirectory: URL { URL(fileURLWithPath: socketPath).deletingLastPathComponent() }
    let store: StateStore
    /// Whether this host keeps the legacy logical Projects retired (`LegacyProjectFreeze`): their records
    /// are held out of the workspace at load and written back untouched, and nothing of them runs, is
    /// offered or accepts a request. Fixed at init; see `retiresLogicalProjectsByDefault`.
    public let retiresLogicalProjects: Bool
    // ponytail: serialize workspace writes during explicit folder IO; per-project reservations
    // can replace this if concurrent large transfers become necessary.
    var projectFolderOperation = false
    private var projectDirectoryRequests = 0
    let modelCatalog: ModelCatalog
    /// `modelCatalog` for a picker, which is given pi's last list rather than wait for pi (`HarnessOffer.piListing`).
    private let pickerModelCatalog: ModelCatalog
    private let refreshesModelCatalog: Bool
    /// Which pi this server's agents run, and its home (`PiSetup`).
    public let pi: PiSetup
    /// Where each delivered message came from, per pi session (support directory). Internal for tests.
    let originStore: ThreadOriginStore
    private let agentRecovery: AgentRecoveryStore
    /// How each automation's runs went (support directory), for remote clients.
    let runLog: AutomationRunLog
    /// Goal loops' cycles, journals, readings, inboxes and the digests (`<support>/loops`).
    let loopStore: LoopStore
    /// The cycle runtime's memory between events (server queue).
    var loopRuntime = LoopRuntime()
    /// Agents waiting on their helpers, each with the token of its latest change (`SessionServer+Helpers.swift`).
    let helperHolds = OSAllocatedUnfairLock<[AgentID: UUID]>(initialState: [:])
    /// The harness pages' settings as they are now, for what reads them outside a launch.
    let harnessOptions = OSAllocatedUnfairLock<HarnessSettings.Values>(initialState: [:])
    /// Threads whose latest launch asks first: a thread one starts asks too, even once the switch is off again.
    let askingThreads = OSAllocatedUnfairLock<Set<AgentID>>(initialState: [])
    var helperGrace: DispatchTimeInterval = .seconds(10)
    /// The clock behind loop step budgets and the wait after a merge.
    @MainActor var loopClock: Task<Void, Never>?
    /// Fires triggered automations (schedules, GitHub). `serveAutomations` installs its host.
    public let automationTriggers: AutomationTriggers
    /// The Changes pane's engine: scopes, diffs, the base picker, and each agent's turns with
    /// their Undo. The app calls it directly; remote clients through
    /// `RemoteAgentQuery.changes*`.
    public let changes: ChangesService
    /// Issues & PRs: GitHub through the user's gh (`forge(_:)`, `RemoteRequest.forge`).
    public let forge: ForgeService
    /// How queues go for agents with no choice of their own (Settings ▸ Agents).
    private var defaultQueueMode: NativeQueueMode = .all
    /// Settings ▸ Models ▸ Suggested prompts and Short text (`setPromptSuggestions`).
    var promptSuggestions = (on: false, model: "")
    /// Replaces the model's reply to a suggestion's prompt in tests.
    var promptSuggester: ((String) async -> String?)?
    /// The names Settings ▸ Pi ▸ Slash commands turned off, left out of every thread's `/` menu.
    private var hiddenSlashCommands: Set<String> = []
    private var goalsEnabled = false
    /// The setting was applied and is off, so a launch keeps no goal mark.
    private var goalsSetOff = false
    /// Settings ▸ Experiments ▸ Goals, as this server serves it (queue).
    var goalsServed: Bool { goalsEnabled }
    /// Every command pi has listed on this host since the app started (a name once, the last listing
    /// winning), by name: what the Slash commands page lists. Written on the server queue and read
    /// from any thread through `slashCommandCatalog`.
    private let slashCatalogLock = NSLock()
    private var slashCatalog: [NativeCommand] = []
    private var listenFD: Int32 = -1
    private var ownershipFD: Int32 = -1
    private var isStarted = false
    let reportFiles = DispatchQueue(label: "shepherd.review-reports", qos: .utility)
    /// Server queue: a worker cannot be retired while its final replies are being saved.
    var pendingReports: [AgentID: Int] = [:]
    /// Main actor: what runs every Orchestrator's dispatched work (`serveOrchestrators`); nil until served.
    @MainActor var orchestratorDesk: OrchestratorDesk?
    /// Server queue: Settings ▸ Experiments ▸ Orchestrators; nil before `configureOrchestrators`.
    var orchestratorsEnabled: Bool?
    var orchestratorsAvailable: Bool { isStarted && orchestratorsEnabled == true }
    // start/stop also visit independent stores off the server queue.
    private let lifecycleLock = NSLock()
    private var acceptSource: DispatchSourceRead?
    private var remoteListenFD: Int32 = -1
    private var remoteAcceptSource: DispatchSourceRead?
    /// Marks when the remote listener's descriptor is really closed: until then its port is still taken.
    /// `Closed` belongs to the listener that is open, `Closing` to one that was stopped, kept until its descriptor closes.
    private var remoteListenerClosed: ListenerClose?
    var remoteListenerClosing: ListenerClose?
    /// How long `stop` waits for that close before it gives up and exits anyway (tests shorten it).
    var remoteListenerExitDeadline: DispatchTimeInterval = .seconds(5)
    /// How long a remote connection has to say `hello`. Pairing sends two requests on a connection that never does, each
    /// with its own 10 s timeout, so this leaves room for a slow link (tests shorten it). Server queue.
    var remoteHelloDeadline: DispatchTimeInterval = .seconds(30)
    /// How many remote connections may be waiting to say `hello` at once; one more is closed. Not per address: devices
    /// behind one VPN or NAT address share it. Server queue.
    var unauthenticatedRemoteLimit = 64
    private var loggedUnauthenticatedLimit = false
    /// How long accepting stops after the process ran out of descriptors. Server queue.
    var remoteAcceptBackoff: DispatchTimeInterval = .seconds(1)
    private(set) var remoteAcceptPaused = false
    /// Changes `setRemoteListener` was asked for and has not finished, and whether one is running.
    private var listenerChanges: [(port: UInt16?, completion: @Sendable (Result<UInt16?, Error>) -> Void)] = []
    private var changingListener = false
    /// The local socket (`host.sock`) the app connects to a background host through.
    private var localAcceptSource: DispatchSourceRead?
    private var localSocketPath: String?
    /// This host's fleet (`FleetService`), present from `startFleet` on. Server queue.
    var fleet: FleetService?
    /// Told, once the fleet is started and then on each change, whether this host needs its listener for the fleet: a Mac or a
    /// device is paired, or a code window is open (`FleetService.needsListener`). The host opens or closes the listener to match,
    /// keeping it open while Serve this Mac is on. Called on the server queue.
    /// Set before `startFleet`.
    public func onFleetListenerNeed(_ handler: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in fleetListenerNeed = handler }
    }
    private var fleetListenerNeed: (@Sendable (Bool) -> Void)?
    /// Tests: the port the remote listener is bound to now, nil while it is closed.
    var remoteListenerPort: UInt16? { queue.sync { remoteListenPort } }
    /// The port the remote listener is bound to, nil while it isn't open. Server queue.
    private var remoteListenPort: UInt16?
    /// This host's build, said in `helloOk` (nil: none to say, as in tests).
    public var hostBuild: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    /// Which remote clients (by fd) stream each session's output. Registered
    /// in the same queue turn as the attach snapshot, so replay + live output
    /// are exact — the same guarantee the GUI attach path has.
    private var remoteAttachments: [SessionID: Set<Int32>] = [:]
    /// Each remote viewer's reported grid per session (tmux semantics:
    /// the smallest attached viewport wins). The host GUI's own surface size
    /// participates via `reportLocalViewport`. Cleared on detach/disconnect;
    /// with no reports left the PTY keeps its last-known size.
    private var remoteViewports: [SessionID: [Int32: (cols: Int, rows: Int)]] = [:]
    /// The host GUI's own surface grid per session (fd -1 in the min).
    private var localViewports: [SessionID: (cols: Int, rows: Int)] = [:]
    /// The pane with this Mac's app's keyboard (`focusThread`): `terminal_list`'s focused one.
    var localFocusedPane: PaneID?
    /// The grid this Mac's app's terminals last reported: a new terminal starts at it, not 80×24.
    var lastLocalGrid: (cols: Int, rows: Int)?
    private var clients: [Int32: ExtensionConnection] = [:]
    private var projectMCPDisconnectGrace: DispatchTimeInterval = .seconds(60)
    private var projectMCPDisconnects: [UUID: DispatchWorkItem] = [:]

    func setProjectMCPDisconnectGraceForTests(_ grace: DispatchTimeInterval) {
        queue.sync { projectMCPDisconnectGrace = grace }
    }
    private struct PendingAgentRequest {
        let caller: ExtensionConnection
        let target: ExtensionConnection?
        let targetAgentID: AgentID
        let id: Int
        let timer: DispatchWorkItem
        var deletionConfirmed = false
    }
    private var agentRequests: [String: PendingAgentRequest] = [:]
    /// A pending request's token lapsed: cancellation, disconnection or timeout.
    public var onAgentPeerCancellation: ((String) -> Void)?

    private var agentMessagePolicy: AgentMessagePolicy = .default

    private final class LiveRename {
        let session: SessionID
        let generation: String
        let name: String
        let finish: (Result<(oldName: String, newName: String), ProjectFileError>) -> Void
        var observed = false

        init(session: SessionID, generation: String, name: String,
             finish: @escaping (Result<(oldName: String, newName: String), ProjectFileError>) -> Void) {
            self.session = session
            self.generation = generation
            self.name = name
            self.finish = finish
        }
    }
    private var liveRenames: [AgentID: LiveRename] = [:]

    private var nextChildCommandID = 0
    /// RPC sessions retired this run, with their exit codes (nil: a signal). A pane still bound
    /// to one ran a pi that is gone, unlike a binding left from the previous run, which the app
    /// is respawning.
    private var retiredRPCSessions: [SessionID: Int32?] = [:]
    /// Each RPC session's start (`PiStartRecord`), from its spawn until it exits.
    private var startRecords: [SessionID: PiStartRecord] = [:]
    /// RPC sessions whose exit kept their agent (any exit of an agent's pi while the agent
    /// exists), until another session is bound to their pane: their thread answers with why,
    /// instead of pi.
    private var keptStarts: [SessionID: KeptStart] = [:]
    /// Why a thread didn't start when its pane couldn't be saved to keep that (a full or read-only disk), by agent, until
    /// Retry or an engine is bound to the pane. Kept in memory only.
    private var unboundStarts: [AgentID: NativeStartProblem] = [:]
    /// Server queue: the threads moving to another harness (`SessionServer+HarnessSwitch`), by agent.
    var harnessSwitches: [AgentID: HarnessSwitchPending] = [:]
    /// Server queue: a stopped card's staged model pick, by agent: on the agent record without
    /// moving or sending, until the explicit authorized Retry starts it. Bound to the hold it
    /// reviewed; a changed hold drops it. Carried across in-place updates (`HostHandoff`).
    var stagedModelPicks: [AgentID: StagedModelPick] = [:]
    /// How long a hand-off waits for the engine it started to serve the thread.
    var handOffStartLimit = Duration.seconds(120)
    /// The most conversation a move hands over as text, by the model's window.
    var handoverLimit: @Sendable (Int?) -> Int = { HarnessHistory.handoverLimit(window: $0) }
    /// Server queue: the newest look due at a move an idle thread's helpers hold (`recheckHeldMove`).
    var heldMoveChecks: [AgentID: UUID] = [:]
    /// Server queue: a hand-off's answer by its operation, so the same request asked again answers the same.
    var harnessSwitchResults: [(id: UUID, result: NativeThreadResult)] = []
    /// Server queue: agents a hand-off is restoring on their new harness: the person asked for it, so their turn and queue
    /// continue there whatever kind of thread they are (`allowsAgentRecovery`).
    var handingOff = Set<AgentID>()
    /// Server queue: Kestrel engines started with an API key since replaced or removed, by agent, restarted when that loses
    /// nothing (`restartForReplacedKey`).
    var staleKeyEngines: [AgentID: SessionID] = [:]
    /// Server queue: one of them is due to be asked again.
    var retryingReplacedKeyRestarts = false
    /// Main actor: those agents until their next engine starts (`holdsReplacedKey`).
    @MainActor var replacedKeyAgents = Set<AgentID>()
    /// Main actor: agents whose harness changes now, by the change's operation; only the hand-off starts their engine (`respawnAgent`).
    @MainActor var switchingHarness: [AgentID: UUID] = [:]
    /// Main actor: another harness's conversation for an agent's next start (`AgentHarnessLaunch.seedHistory`).
    @MainActor var pendingSeeds: [AgentID: URL] = [:]
    /// Any thread: the remote MCP servers the host signs each Kestrel thread in to (`KestrelMCPCredentials`).
    let kestrelSignIns = KestrelMCPCredentials.Registry()
    /// Main actor: what the host starts threads with (`serveThreads`), for the engine a hand-off starts.
    @MainActor var harnessSwitchHosting: ThreadHosting?
    /// Messages a person sent to a thread before its pi existed, by agent: they go to the pi bound to its pane next
    /// (`updatePaneSession`). Kept in memory only, for the moments between a thread being opened and its pi being spawned.
    var waitingForPi: [AgentID: [RPCThreadState.QueueItem]] = [:]
    /// When each agent with no pi yet was first asked for (`stallMarked`); cleared once a pi exists for it.
    private var askedWithoutPi: [AgentID: ContinuousClock.Instant] = [:]
    /// When a start counts as stuck (`StartProgress`); tests shorten them.
    var startStallLimits = StartProgress.Limits()
    private struct KeptStart {
        /// nil for a stop Shepherd asked for.
        var problem: NativeStartProblem?
        /// The held messages its pi never read (a new agent's opening prompt, sends while pi started): they go to the pi Retry starts.
        var revision = UUID()
        var openingPrompts: [RPCThreadState.QueueItem] = [] {
            didSet { revision = UUID() }
        }
        /// Retry is starting pi again: the thread is starting until the new pi is bound.
        var retrying = false
    }
    /// `generation` of the snapshot a kept start answers with.
    static let startProblemGeneration = HeldOpening.cardGeneration
    /// RPC sessions whose thread serves but that no agent's pane is bound to yet
    /// (`onNativeThreadServable` waits for the binding).
    private var unannouncedServable: Set<SessionID> = []
    private enum NativeOutcome {
        case result(NativeThreadResult)
        case failure(code: String, message: String)
    }

    /// childCommand frames awaiting their childCommandResult, by correlation id.
    private var childCommandPending: [Int: (client: ExtensionConnection, completion: (String?) -> Void)] = [:]

    /// Browser requests handed to the app and not answered yet, by token: the connection that
    /// asked. The answer, the deadline and a closing connection each take the entry, so a request
    /// is answered at most once and never on a connection that is gone.
    private var browserPending: [Int: ExtensionConnection] = [:]
    private var nextBrowserToken = 0
    /// How long the app has to answer a browser request (server queue).
    private var browserDeadline: TimeInterval = SessionServer.defaultBrowserDeadline
    public static let defaultBrowserDeadline: TimeInterval = 120
    /// Which remote viewer (by connection) owns each agent's browser. Server queue.
    private var browserOwners = BrowserDriveOwners<Int32>()
    /// Browser requests handed to an owning viewer and not answered yet, by token. The viewer's
    /// answer, the deadline, the viewer leaving and the asking connection closing each take the
    /// entry, so a request is answered at most once.
    private var driveRequests: [Int: DriveRequest] = [:]
    private var nextDriveToken = 0
    /// Designs handed to the app to draw (`relayDesign`), by token: the connection it went to, the
    /// job's file, the code a failure carries and who waits for the answer. Server queue.
    var designRelays: [Int: (fd: Int32, file: URL, code: String, answer: (DesignRelayResult) -> Void)] = [:]
    var nextDesignRelayToken = 0
    /// Jobs handed to the app's window (`relayToApp`), by token.
    private var appRelays: [Int: (fd: Int32, answer: (AppRelayResult?) -> Void)] = [:]
    private var nextAppRelayToken = 0
    private struct PendingMCPSetup: Sendable {
        var fd: Int32
        var requestID: Int
        var agentID: AgentID
        var ownerSpaceID: SpaceID
        var destinationSpaceID: SpaceID?
        var sessionID: SessionID?
        var refreshAssignment: MCPRefreshAssignmentFence
    }
    /// MCP setup proposals awaiting a decision, by proposal ID. Server queue only.
    private var pendingMCPSetups: [UUID: PendingMCPSetup] = [:]
    private var cancellingMCPSetups = Set<UUID>()
    /// How long a relay waits for the app to connect (or reconnect) before it fails.
    var designRelayReconnectWait: TimeInterval = 5
    /// How long a run may hear nothing from pi while it waits on the model (`RPCThreadState+Stall`).
    var threadStallBound = RPCThreadState.defaultStallBound
    /// The clock that silence is counted on, which stops while the Mac sleeps; tests set their own.
    var threadAwakeClock: @Sendable () -> SuspendingClock.Instant = { .now }
    /// How long a helper the host runs may write nothing before it is stopped (`HostChildren.stallBound`); tests shorten it.
    var childStallBound: TimeInterval?
    /// How long a Project helper drain waits for the children extension's answer before asking again (tests shorten it).
    /// Past a helper's own stall bound (`CHILD_STALL_MS`, shepherd-children.ts), so a stuck helper ends inside one wait.
    var projectChildDrainBound: TimeInterval = 615
    /// How long a Project helper Stop waits for the children extension's answer (tests shorten it).
    var projectChildStopBound: TimeInterval = 15
    /// How long a live agent-to-agent request waits for its target before it fails `timeout` (tests shorten it).
    var agentRequestBound: TimeInterval = 5
    static let projectChildAckTimedOut = "Project helper acknowledgement timed out; outcome is unknown."
    /// Agents whose account switched while their turn ran (`continueAfterAccountSwitch`).
    var continueOnSwitchedAccount: Set<AgentID> = []
    /// How long a switched turn waits for the checkpoint it continues from.
    var switchedCheckpointDelay: Duration = .seconds(30)
    /// Switched turns still waited for: only this process knows of them, so an update waits too.
    var switchedTurnWaits: Set<UUID> = []

    private struct DriveRequest {
        let asker: ExtensionConnection
        let requestID: Int
        let agentID: AgentID
        let ownerFD: Int32
        /// The address the app's own page opens for a host with none (no viewer owns it): its
        /// viewers hear of it once it loads, as they did when the app ran the host.
        var opened: String? = nil
    }

    /// One child process per session, on a PTY (terminal panes) or on
    /// pipes (`pi --mode rpc`). Terminal-only paths take `pty` and treat nil as
    /// "no terminal"; liveness, exit, and kill are shared.
    private enum ServerSession {
        case pty(PTYSession)
        case rpc(RPCSession, RPCThreadState)

        var pty: PTYSession? {
            if case .pty(let session) = self { return session }
            return nil
        }

        var thread: RPCThreadState? {
            if case .rpc(_, let state) = self { return state }
            return nil
        }

        var isAlive: Bool {
            switch self {
            case .pty(let s): return s.isAlive
            case .rpc(let s, _): return s.isAlive
            }
        }

        /// nil while alive or after a signal.
        var exitCode: Int32? {
            switch self {
            case .pty(let s): return s.exitCode
            case .rpc(let s, _): return s.exitCode
            }
        }

        var info: SessionInfo {
            switch self {
            case .pty(let s): return s.info
            case .rpc(let s, _): return s.info
            }
        }

        func signalProcessGroup(_ sig: Int32) {
            switch self {
            case .pty(let s): s.signalProcessGroup(sig)
            case .rpc(let s, _): s.signalProcessGroup(sig)
            }
        }

        func shutdown(reapDeadline: DispatchTime = .now() + .seconds(2)) {
            switch self {
            case .pty(let s): s.shutdown(reapDeadline: reapDeadline)
            case .rpc(let s, let thread):
                thread.cancelPreparingPrompts()
                thread.hostTools?.end()
                s.shutdown(reapDeadline: reapDeadline)
            }
        }
    }

    /// Watched keys (agents' threads, designs) that revised since the last main-queue delivery:
    /// filled on the server queue, drained on the main queue, which also sets what is watched.
    final class RevisionPacer<Key: Hashable>: @unchecked Sendable {
        private let lock = NSLock()
        private var order: [Key] = []
        private var members: Set<Key> = []
        private var watched: Set<Key> = []
        private var lastDelivery: DispatchTime?

        func watch(_ keys: Set<Key>) {
            lock.lock()
            defer { lock.unlock() }
            watched = keys
        }

        /// When to deliver, for the first watched key since the last drain: a frame after the
        /// last delivery, or now. Nil when the key is not watched or a delivery is scheduled.
        func insert(_ key: Key) -> DispatchTime? {
            lock.lock()
            defer { lock.unlock() }
            guard watched.contains(key), members.insert(key).inserted else { return nil }
            order.append(key)
            guard order.count == 1 else { return nil }
            let now = DispatchTime.now()
            guard let lastDelivery else { return now }
            return max(now, lastDelivery + SessionServer.revisionPushSpacing)
        }

        /// The keys to tell the app about now, those still watched.
        func drain() -> [Key] {
            lock.lock()
            defer { lock.unlock() }
            lastDelivery = .now()
            let drained = order.filter(watched.contains)
            order.removeAll()
            members.removeAll()
            return drained
        }
    }

    private let revisedThreads = RevisionPacer<AgentID>()
    private let revisedDesigns = RevisionPacer<DesignID>()
    /// Tests only: handed to every RPC session this server creates afterwards, to run on the
    /// decode queue before each record it decodes off the server queue.
    var beforeOffQueueDecode: (() -> Void)?
    /// Tests only: handed to every RPC session this server creates afterwards (`RPCSession.dropsSignal`).
    var dropsSignal: ((pid_t, Int32) -> Bool)?
    /// Tests only: what this host tells a remote client it can do, to stand in for an older host.
    /// Set before a client connects.
    var advertisedCapabilities = RemoteProtocol.capabilities
    /// The host's Design tool experiment is on: it serves `designs.v1`. Server queue.
    private var designsServed = false
    /// Browser tunnels: the limits and the count across every client.
    private let tunnelHost = BrowserTunnelHost()
    /// Tests only: this Mac's app's unwritten bytes and the terminals waiting on it, the most of any.
    var localAppBacklog: (bytes: Int, heldTerminals: Int) {
        queue.sync {
            let local = clients.values.filter(\.isLocal)
            return (local.map(\.queuedReplyBytes).max() ?? 0, local.map(\.heldOutput.count).max() ?? 0)
        }
    }
    /// Tests only: the unwritten bytes of the paired client that has the most.
    var remoteClientBacklog: Int { queue.sync { clients.values.filter(\.isRemote).map(\.queuedReplyBytes).max() ?? 0 } }
    /// Tests only: the terminals this Mac's app asked the host to stop reading (`terminalFlow`), the most of any.
    var localAppPausedTerminals: Int {
        queue.sync { clients.values.filter(\.isLocal).map(\.pausedByClient.count).max() ?? 0 }
    }
    /// Tests only: the tunnel limits (per client and per host, idle and connect times, the backlog
    /// that pauses reads). Set before a client connects.
    var browserTunnelLimits: BrowserTunnelHost.Limits {
        get { queue.sync { tunnelHost.limits } }
        set { queue.sync { tunnelHost.limits = newValue } }
    }
    /// Tunnels open across every client (tests).
    var browserTunnelCount: Int { queue.sync { tunnelHost.count } }

    /// What this host tells a remote client it can do now: `designs.v1` (and Pencil markup and
    /// Delete with it) only while it serves designs. Server queue.
    private var offeredCapabilities: [String] {
        let designs = advertisedCapabilities.contains(RemoteProtocol.designsCapability)
        let offered = advertisedCapabilities.filter {
            (isStarted || ($0 != RemoteProtocol.logicalProjectsCapability && $0 != RemoteProtocol.logicalProjectAutomationsCapability && $0 != RemoteProtocol.logicalProjectArchiveCapability && $0 != RemoteProtocol.logicalProjectFilesCapability
                                && $0 != RemoteProtocol.projectConversationThinkingCapability))
                && (!([RemoteProtocol.logicalProjectRuntimeCapability, RemoteProtocol.projectWorkerCapability, RemoteProtocol.projectMessageImagesCapability, RemoteProtocol.projectUsageCapability].contains($0)) || (isStarted && onProjectRuntimeRequest != nil && onProjectRuntimeLaunch != nil))
                && (isStarted && (onProjectExecutionLaunch != nil || onProjectRuntimeRequest != nil && onProjectRuntimeLaunch != nil) || $0 != RemoteProtocol.projectResultCapability)
                && (isStarted && onProjectExecutionLaunch != nil || ($0 != RemoteProtocol.projectExecutionCapability && $0 != RemoteProtocol.projectWorktreesCapability))
                && ($0 != RemoteProtocol.projectPublicationsCapability || (isStarted && (onProjectPlacement != nil || onProjectExecutionLaunch != nil || onProjectRuntimeLaunch != nil)))
                && ($0 != RemoteProtocol.projectPlacementCapability || (isStarted && (onProjectPlacement != nil || onProjectExecutionLaunch != nil)))
                && ($0 != RemoteProtocol.hostUpdateCapability || onRemoteHostUpdate != nil)
                && (![RemoteProtocol.fleetUpdateCapability, RemoteProtocol.fleetUpdateViewCapability].contains($0) || onRemoteHostUpdate != nil)
                && (designsServed && designs || !RemoteProtocol.designCapabilities.contains($0))
                && (!RemoteProtocol.fleetServiceCapabilities.contains($0) || fleet != nil)
                && ($0 != RemoteProtocol.threadGroupsCapability || threadGroupsEnabled)
                && ($0 != RemoteProtocol.orchestratorsExperimentCapability || orchestratorsEnabled != nil)
                && ($0 != RemoteProtocol.orchestratorsCapability || orchestratorsAvailable)
                && ($0 != RemoteProtocol.orchestratorClearPastWorkCapability || orchestratorsAvailable)
        }
        // A retired host offers no logical Project capability at all (a separate step, not another term of the filter above).
        return retiresLogicalProjects ? offered.filter { !Self.logicalProjectCapabilities.contains($0) } : offered
    }

    /// What the host offers `client`: `files.v1` only to a client that listed it in `hello`. Server queue.
    private func offeredCapabilities(to client: ExtensionConnection) -> [String] {
        offeredCapabilities.filter { $0 != RemoteProtocol.filesCapability || client.clientCapabilities.contains($0) }
            .filter { client.fleetDeviceID == nil || FleetAccess.device.isOffered($0) }
            .filter { $0 != RemoteProtocol.pushNotificationsCapability || client.isLocal || client.fleetDeviceID != nil }
            + (client.isLocal ? [RemoteProtocol.localCapability, RemoteProtocol.changesWritesCapability] : [])
            + (client.isLocal && client.clientCapabilities.contains(RemoteProtocol.terminalFlowCapability) ? [RemoteProtocol.terminalFlowCapability] : [])
            + (client.isLocal && onDrainRequest != nil ? [RemoteProtocol.hostDrainCapability] : [])
    }

    /// Which agent's own pane runs each session, for the store version it was built from.
    private var sessionAgents: (version: UInt64, agents: [SessionID: AgentID])?
    /// `allowsAgentRecovery` per agent, valid for one committed state: `commit()` asks on every
    /// streamed delta, and the answer scans projects, executions and automations.
    private var recoveryAllowance: (version: UInt64, allowed: [AgentID: Bool])?
    private var recoveryAgentIndices: (version: UInt64, indices: [AgentID: Int])?
    private(set) var recoveryAgentIndexBuildCount = 0
    private var projectDeliveries: (version: UInt64, byAgent: [AgentID: UUID?])?
    /// Whole-state frames encoded for remote clients, at most one per view per broadcast. Written on the
    /// server queue; a test reads it from anywhere.
    private let encodedStateFramesLock = NSLock()
    private var encodedStateFramesCount = 0
    var encodedStateFrames: Int { encodedStateFramesLock.withLock { encodedStateFramesCount } }
    /// Who is owed the workspace as it now stands, because a commit changed it since the last push
    /// (`scheduleRemoteState`). Server queue.
    private var remoteStateOwed = false

    // MARK: Sidebar icons (server queue, except `iconResolver`: `iconQueue` only)
    /// Holds an idle-sleep assertion while any thread is working on AC power. Server queue only.
    let sleepAssertion = SleepAssertion()
    private var iconScan: DispatchSourceTimer?
    private var iconScanBusy = false
    private let iconQueue = DispatchQueue(label: "shepherd.sidebar-icons", qos: .utility)
    private let iconResolver = SidebarIconResolver()
    private var sidebarIcons: [String: Data]?
    private var chosenSpaceIcons: Set<String>?
    /// Names what `sidebarIcons` holds now, so a push can refer to thumbnails a client already has.
    private var iconRevision = UUID()

    // Scan only while someone can see the result. A serial worker owns the file cache;
    // no filesystem or image work runs on the session queue.
    private func startIconScan() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(5), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.scanIcons() }
        iconScan = timer
        timer.resume()
    }

    private func scanIcons() {
        guard iconScan != nil, !iconScanBusy,
              clients.values.contains(where: { $0.isRemote && $0.authenticated && $0.fleetPeerID == nil }) else { return }
        let spaces = store.state.spaces
        iconScanBusy = true
        iconQueue.async { [weak self, iconResolver] in
            let icons = iconResolver.icons(for: spaces), chosen = iconResolver.chosen
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.iconScanBusy = false
                guard self.iconScan != nil else { return }
                let folders = Self.iconFolders(self.store.state.spaces)
                let choice = chosen.isEmpty ? nil : chosen
                let rechosen = self.chosenSpaceIcons != choice
                self.chosenSpaceIcons = choice
                if self.setSidebarIcons(Self.icons(icons, from: spaces, stillIn: folders)) || rechosen { self.scheduleRemoteState() }
                // A space added or moved while the scan ran waits for no timer.
                if folders != Self.iconFolders(spaces) { self.scanIcons() }
            }
        }
    }

    /// The folder each space's icon is read from.
    private static func iconFolders(_ spaces: [Space]) -> [String: String] {
        Dictionary(spaces.lazy.filter { !$0.hidden }.map { ($0.id.rawValue, $0.path) }, uniquingKeysWith: { first, _ in first })
    }

    /// `icons`, read for `spaces`, less any whose space is gone or now names another folder. A rename
    /// or a reorder keeps them, so no row blinks back to its initials.
    private static func icons(_ icons: [String: Data], from spaces: [Space], stillIn folders: [String: String]) -> [String: Data] {
        let read = iconFolders(spaces)
        return icons.filter { folders[$0.key] != nil && folders[$0.key] == read[$0.key] }
    }

    /// Choose Image… and Use Project's Icon: writes or removes the shown space's `.shepherd/icon.png`, then reads the icons again.
    func setSpaceIcon(_ png: Data?, on spaceID: SpaceID) async throws {
        let path = await enqueueValue { self.store.state.spaces.first { $0.id == spaceID && !$0.hidden }?.path }
        guard let path else { throw ProjectFileError("no_such_space", "That space isn't on this host.") }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            iconQueue.async { [weak self, iconResolver] in
                let result = Result { try SpaceIconFile.set(png, in: path) }
                iconResolver.recheck()
                // After a pass under way: its answer was queued before this one.
                self?.queue.async { self?.scanIcons() }
                done.resume(with: result)
            }
        }
    }

    private func setSidebarIcons(_ icons: [String: Data]) -> Bool {
        let next = icons.isEmpty ? nil : icons
        guard next != sidebarIcons else { return false }
        sidebarIcons = next
        iconRevision = UUID()
        return true
    }

    private var remoteStateFlushQueued = false
    /// Owed only what a header draws of a checkout (`scheduleCheckoutState`): this Mac's app at
    /// the end of the turn, paired devices once `pairedCheckoutDelay` has passed. Server queue.
    private var localCheckoutOwed = false
    private var pairedCheckoutOwed = false
    private var pairedCheckoutArmed = false
    /// How late a paired device may learn a changed-file count. Server queue; a test sets it.
    var pairedCheckoutDelay: DispatchTimeInterval = .seconds(5)

    /// Server queue: the subagent rows each thread last published, for `.children` queries and the clients pushed them.
    private var publishedChildren = ChildRuns()
    /// Sweeps a quiet publisher's live rows; runs only while there are rows.
    private var childSweepTimer: DispatchSourceTimer?
    private var sessions: [SessionID: ServerSession] = [:]
    private var attachedSessions: Set<SessionID> = []
    private var diagnosticStops: [SessionID: ContinuousClock.Instant] = [:]
    /// Output waiting for the GUI, plus the one delivery currently executing
    /// on the main queue, tracked independently for each session.
    private var outputStates: [SessionID: SessionOutputState] = [:]

    // MARK: - Host settings

    private func remoteHostSettings(_ input: RouteInput) {
        let send = input.send
        // The reply closure holds the server weakly. Keep it alive through each queued reply.
        switch input.request {
        case .hostSettings(let id, let request):
            // Another process may have installed or removed codex or agy, so a read of the settings looks again.
            refreshCodex()
            refreshAntigravity()
            if case .change(let change) = request, let capability = change.capability,
               !input.offeredCapabilities().contains(capability) {
                send(.error(id: id, code: "unsupported", message: "The host does not take this request."))
                return
            }
            guard let handler = onRemoteHostSettings else {
                send(.error(id: id, code: "unavailable", message: "This host has no settings to share."))
                return
            }
            hopToMain { [weak self] in
                handler(request) { result in
                    guard let self else { return }
                    self.queue.async {
                        switch result {
                        case .success(var settings):
                            // Turning it off keeps the threads and their work list; only starting new ones goes.
                            if self.orchestratorsEnabled != nil, self.orchestratorsEnabled != settings.orchestratorsEnabled {
                                self.orchestratorsEnabled = settings.orchestratorsEnabled
                                self.announceExperimentCapabilities()
                            }
                            if self.retiresLogicalProjects { settings.projectsEnabled = false }
                            settings.orchestratorsEnabled = self.orchestratorsAvailable
                            send(.hostSettings(id: id, settings: settings))
                        case .failure(let error): send(.error(id: id, code: "settings_failed", message: error.message))
                        }
                    }
                }
            }
        case .hostInventory(let id, let request):
            // Read-only, and only the GUI knows: hops as hostSettings does.
            guard let handler = onRemoteHostInventory else {
                send(.error(id: id, code: "unavailable", message: "This host has no inventory to share."))
                return
            }
            hopToMain { [weak self] in
                handler(request) { result in
                    guard let self else { return }
                    self.queue.async {
                        defer { withExtendedLifetime(self) {} }
                        switch result {
                        case .success(let value): send(.hostInventory(id: id, result: value))
                        case .failure(let error): send(.error(id: id, code: "inventory_failed", message: error.message))
                        }
                    }
                }
            }
        case .hostConfig(let id, let request):
            guard let handler = onRemoteHostConfig else {
                send(.error(id: id, code: "unavailable", message: "This host's configuration can't be changed from here."))
                return
            }
            hopToMain { [weak self] in
                handler(request) { result in
                    guard let self else { return }
                    self.queue.async {
                        defer { withExtendedLifetime(self) {} }
                        switch result {
                        case .success(let value): send(.hostConfig(id: id, result: value))
                        case .failure(let error): send(.error(id: id, code: "config_failed", message: error.message))
                        }
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: - Model catalog

    /// The models a remote client's `listModels` gets, and the default among them. It blocks
    /// (asking pi shells out), so the server calls it off its queue.
    public typealias ModelCatalog = @Sendable () -> ModelListing

    /// pi's composed model catalog over RPC, else models.json, and settings.json's default, all
    /// as "provider/id".
    public static func piModelCatalog(_ pi: PiSetup) -> ModelCatalog {
        { pi.catalog.listing() }
    }

    /// This Mac's models as a remote client's `listModels` gets them, for the local New Agent
    /// sheet. Blocking (asking pi shells out): call it off the main thread and the server queue.
    public func modelListing() -> ModelListing { modelCatalog() }

    public func invalidateHarnessModels(_ id: AgentEngine) { harnessOffer.invalidate(id) }

    public func harnessInstallationChanged() {
        if harnessOffer.runtimes != nil {
            pi.catalog.invalidate()
            invalidateHarnessModels(.kestrel)
        }
        invalidateHarnessModels(.muse)
        invalidateHarnessModels(.claude)
        invalidateHarnessModels(.codex)
        invalidateHarnessModels(.antigravity)
        settingsChanged(.harnessAccounts)
        startThreadsAwaitingHarness()
        // Each says so again once the new one has been verified.
        refreshCodex()
        refreshAntigravity()
    }

    /// pi's models, as every picker but New thread's offers them, with what New thread's offers where a harness beside
    /// pi is on or pi is off (`ModelListing.newThreadModels`): the models of each harness that is on. Blocking, as
    /// `modelListing` is. `refreshing` is a picker's read: it gets each one's last answer, saved ones too, while the harness is
    /// asked again (`HarnessOffer.offer`). `retryFailed` asks the harnesses whose last ask failed again (`HarnessOffer.retryFailed`).
    func offeredModels(retryFailed: Bool = false, refreshing: Bool = false) -> ModelListing {
        var listing = offeredWithoutProblems(retryFailed: retryFailed, refreshing: refreshing)
        listing.harnessProblems = harnessProblems(listing)
        return listing
    }

    private func offeredWithoutProblems(retryFailed: Bool, refreshing: Bool) -> ModelListing {
        var listing = refreshing && !retryFailed ? pickerModelCatalog() : modelCatalog()
        defer { harnessOffer.remember(names: listing.names) }
        let others = AgentEngine.byDefault(harnesses.values.sorted { $0.name < $1.name }, engine: { $0.id }).filter { harnessOffer.isOn($0.id) }
        let piOn = harnessOffer.isOn(.pi)
        guard !others.isEmpty || !piOn else { return listing }
        listing.enabledHarnesses = (piOn ? [AgentEngine.pi.rawValue] : []) + others.map { $0.id.rawValue }
        listing.newThreadModels = piOn ? listing.models : []
        if retryFailed { harnessOffer.retryFailed(others) }
        // Each may start a process, so they are asked at once: the wait is the slowest one's, not all of theirs together.
        let answers = OSAllocatedUnfairLock(initialState: [AgentEngine: (listing: ModelListing, failed: Bool)]())
        let offer = harnessOffer
        DispatchQueue.concurrentPerform(iterations: others.count) { index in
            let answer = offer.offer(of: others[index], refreshing: refreshing)
            answers.withLock { $0[others[index].id] = answer }
        }
        let offers = answers.withLock { $0 }
        for harness in others {
            guard let (offered, failed) = offers[harness.id] else { continue }
            listing.add(offered, of: harness.id)
            if failed { listing.failedHarnesses = (listing.failedHarnesses ?? []) + [harness.id.rawValue] }
            // One on beside another harness never stands in for it: that one may only be signed out.
            if harnessOffer.runtimes != nil, listing.defaultModel == nil, harness.id != .antigravity || listing.enabledHarnesses?.count == 1 {
                listing.defaultModel = (offered.defaultModel ?? offered.models.first).map(harness.id.qualified)
            }
        }
        return listing
    }

    private func remoteListModels(_ input: RouteInput) {
        switch input.request {
        case .listModels(let id, let retryFailed):
            let send = input.send
            // Asking pi shells out (~0.5s cold); never block the server
            // queue. Reply from the queue once the catalog returns.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let listing = self?.offeredModels(retryFailed: retryFailed == true, refreshing: true) else { return }
                self?.queue.async {
                    send(.models(id: id, models: listing.models, defaultModel: listing.defaultModel,
                                 withoutThinking: listing.withoutThinking, thinkingLevels: listing.thinkingLevels,
                                 serviceTiers: listing.serviceTiers, contexts: listing.contexts, withoutImages: listing.withoutImages,
                                 newThreadModels: listing.newThreadModels, enabledHarnesses: listing.enabledHarnesses,
                                 failedHarnesses: listing.failedHarnesses, names: listing.names, museEmptyReason: listing.museEmptyReason, harnessProblems: listing.harnessProblems))
                }
            }
        default:
            preconditionFailure("Mismatched listModels route")
        }
    }

    // MARK: - Initialization

    /// `pi` is which pi the agents run and where it keeps its state (the app's, `PiSetup.app`,
    /// unless a test passes its own). `modelCatalog` answers remote model listings, `pi`'s own
    /// when nil; tests pass a stand-in so nothing runs pi. `skillsDirectory` is where this host's
    /// skills live: the `skills/` of `pi`'s home, the only folder its pi reads skills from, unless
    /// a test passes its own; `piSkills` stands in for an older host's outside skills.
    /// `trash` is where an Undo moves the files a turn created, and a skill update the folder it
    /// replaces when that was edited; tests pass their own.
    /// `refreshesModelCatalog` refreshes `pi`'s pi.dev catalog overlay from `start()` and daily
    /// (`PiModelCatalog.refreshDaily`); only the app's own server, so no test reaches the network.
    public init(socketPath: String, stateURL: URL, pi: PiSetup = .app, modelCatalog: ModelCatalog? = nil,
                refreshesModelCatalog: Bool = false,
                skillsDirectory: URL? = nil, piSkills: PiSkillsSource = .ownHome,
                trash: @escaping ChangesService.Trash = ChangesService.systemTrash,
                triggerSource: AutomationTriggers.Source? = nil, forgeRunner: ForgeService.Runner? = nil,
                retiresLogicalProjects: Bool = SessionServer.retiresLogicalProjectsByDefault, adopting: HostHandoff? = HostHandoff.received) {
        self.socketPath = socketPath
        self.pendingAdoption = adopting
        self.tookOver = adopting != nil
        self.retiresLogicalProjects = retiresLogicalProjects
        self.store = StateStore(url: stateURL, readOnly: true, retiresLogicalProjects: retiresLogicalProjects)
        self.pi = pi
        self.hooks = HookCatalog(home: HookCatalog.home(fallback: pi.userHome), support: pi.home.deletingLastPathComponent())
        self.projects = ProjectSettingsStore(historyURL: stateURL.deletingLastPathComponent().appendingPathComponent("projects.json"),
                                             home: URL(fileURLWithPath: pi.userHome, isDirectory: true), sessions: pi.sessionsRoot,
                                             systems: stateURL.deletingLastPathComponent().appendingPathComponent("design-systems"),
                                             globalDirectories: { [pi.home] }, pi: pi)
        let offer = HarnessOffer(pi: pi, saved: stateURL.deletingLastPathComponent().appendingPathComponent("harness-models", isDirectory: true))
        self.harnessOffer = offer
        harnesses[.claude] = ClaudeHarness(support: pi.home.deletingLastPathComponent())
        #if SHEPHERD_MANAGED_ENGINES
        if let root = pi.engine.managedRoot {
            let home = root.deletingLastPathComponent().appendingPathComponent("kestrel", isDirectory: true)
            harnesses[.kestrel] = KestrelHarness(.managed(home: home))
        }
        #endif
        harnesses[.muse] = MuseHarness(home: MuseSessionFile.home(beside: pi.home))
        harnesses[.codex] = CodexHarness(home: CodexSessionFile.home(beside: pi.home), discovery: offer.codex)
        harnesses[.antigravity] = AntigravityHarness(home: AntigravityHarness.home(beside: pi.home), discovery: offer.antigravity)
        let catalog = modelCatalog ?? SessionServer.piModelCatalog(pi)
        let asked: ModelCatalog = {
            if offer.runtimes != nil, !offer.isOn(.pi) { return ModelListing(models: [], defaultModel: nil, withoutImages: []) }
            return catalog()
        }
        self.modelCatalog = asked
        if modelCatalog == nil {
            let own = pi.catalog
            let picker: ModelCatalog = {
                // Off pi lists none, which is no reason to forget what it had.
                if offer.runtimes != nil, !offer.isOn(.pi) { return asked() }
                return offer.piListing(current: { own.isKept }, ask: asked)
            }
            self.pickerModelCatalog = picker
        } else {
            // One passed in answers for itself.
            self.pickerModelCatalog = asked
        }
        self.refreshesModelCatalog = refreshesModelCatalog
        self.originStore = ThreadOriginStore(directory: stateURL.deletingLastPathComponent().appendingPathComponent("thread-origins", isDirectory: true))
        self.agentRecovery = AgentRecoveryStore(directory: stateURL.deletingLastPathComponent().appendingPathComponent("agent-recovery", isDirectory: true))
        self.runLog = AutomationRunLog(url: stateURL.deletingLastPathComponent().appendingPathComponent("automation-runs.json"))
        self.loopStore = LoopStore(directory: stateURL.deletingLastPathComponent().appendingPathComponent("loops", isDirectory: true))
        // A Goal loop's MCP metric and sources go through pi's MCP runtime in this server's home.
        var triggers = triggerSource ?? .gh()
        if triggerSource == nil { triggers.callMCP = LoopMCP.bridge(pi) }
        self.automationTriggers = AutomationTriggers(url: stateURL.deletingLastPathComponent().appendingPathComponent("automation-triggers.json"),
                                                     source: triggers)
        let instructions = InstructionsStore(directory: stateURL.deletingLastPathComponent().appendingPathComponent("instructions", isDirectory: true))
        self.instructions = instructions
        self.dictationVocabulary = DictationVocabularyStore(url: stateURL.deletingLastPathComponent().appendingPathComponent("dictation-vocabulary.json"))
        self.usagePrices = UsagePriceStore(url: stateURL.deletingLastPathComponent().appendingPathComponent("usage-prices.json"))
        let piCatalog = pi.catalog
        self.usageListPrices = {
            Dictionary(piCatalog.entries().compactMap { entry in entry.price.map { (entry.id, $0) } }, uniquingKeysWith: { first, _ in first })
        }
        self.suggestions = SuggestionsStore(url: instructions.directory.appendingPathComponent("suggestions.json"), instructions: instructions)
        let skillsState = stateURL.deletingLastPathComponent().appendingPathComponent("skills", isDirectory: true)
        let imports = YourPiImport(home: pi.files, userHome: pi.userHome,
                                   offSkills: skillsState.appendingPathComponent("off", isDirectory: true))
        if skillsDirectory == nil {
            do {
                let stayed = try pi.files.moveSkillsToShepherd()
                if !stayed.isEmpty { ShepherdLog.warning("Left \(stayed.count) skills in pi's home: Shepherd's skills have the same names") }
                let profiles = try pi.files.moveSubagentsToShepherd()
                if !profiles.isEmpty { ShepherdLog.warning("Left \(profiles.count) subagent profiles in pi's home: Shepherd's have the same names") }
            } catch { ShepherdLog.warning("Couldn't move skills or subagent profiles out of pi's home: \(error)") }
        }
        self.skills = SkillsStore(directory: skillsDirectory ?? pi.files.sharedSkills,
                                  stateDirectory: skillsState,
                                  piSkills: { () -> SkillsStore.PiSkillsReader? in
                                      switch piSkills {
                                      case .ownHome:
                                          let home = (pi.home.path as NSString).abbreviatingWithTildeInPath
                                          return { _ in PiSkills(agentDirectory: home) }
                                      case .off: return nil
                                      case .reader(let reader): return reader
                                      }
                                  }(),
                                  copiedFrom: { imports.copiedSkills() },
                                  trash: trash)
        let changes = ChangesService(directory: stateURL.deletingLastPathComponent().appendingPathComponent("changes", isDirectory: true),
                                     trash: trash, continuing: adopting != nil)
        if let adopting { changes.adopt(adopting.writers) }
        self.changes = changes
        self.designs = DesignStore(directory: stateURL.deletingLastPathComponent().appendingPathComponent("designs", isDirectory: true))
        self.forge = ForgeService(pinsURL: stateURL.deletingLastPathComponent().appendingPathComponent("forge-pins.json"),
                                  runner: forgeRunner ?? ForgeService.gh)
        self.designReferencePayloads = DesignReferencePayloadStore(
            directory: stateURL.deletingLastPathComponent().appendingPathComponent("design-refs", isDirectory: true))
        self.designSystems = DesignSystemStore(directory: stateURL.deletingLastPathComponent()
            .appendingPathComponent("design-systems", isDirectory: true))
        installChanges()
        // A client that read the settings before the first look has a row that says nothing of codex yet.
        offer.codexChanged = { [weak self] in self?.settingsChanged(.harnessAccounts) }
        offer.modelsChanged = { [weak self] in self?.settingsChanged(.harnessAccounts) }
        // This Mac's app follows every app's run (Settings › Apps, the header, the output tab).
        apps.onChange = { [weak self] states in
            let processes = AppTools.processes(states)
            self?.queue.async { self?.sendToLocalApps(.appsChanged(processes: processes), listing: RemoteProtocol.appsV2Capability) }
        }
        let skills = self.skills
        projects.installSkills = { repo, paths, commit, destination in
            try skills.installCopies(repo: repo, paths: paths, commit: commit, into: destination)
        }
    }

    /// Serves the Design tool to remote clients (`designs.v1`) while `served` (Settings ▸
    /// Experiments ▸ Design tool). Connected clients that read it are told what the host offers
    /// now; a design request while it is off is refused.
    public func setDesignsServed(_ served: Bool) {
        queue.async {
            guard self.designsServed != served else { return }
            self.designsServed = served
            let readers = self.clients.values.filter { $0.isRemote && $0.authenticated && $0.knowsDesigns }
            if !served { for client in readers { client.watchedDesigns.removeAll() } }
            self.announceCapabilities(to: readers)
            // What they are sent of the workspace changed with it: its designs and their agents.
            if !self.store.state.designs.isEmpty { self.broadcastRemoteState(self.store.state, to: readers) }
        }
    }

    // MARK: - Fleet (server queue)

    /// What this host calls itself in a fleet (nil: the Mac's own name) and whether it advertises
    /// over Bonjour. Tests name their hosts and keep them off the network. Server queue.
    private var fleetOptions: (name: String?, advertises: Bool) = (nil, true)
    /// Tests: how the next fleet takes its samples and reads the time (nil: the system's).
    private var fleetPressureMaker: (@Sendable (DispatchQueue, @escaping @Sendable () -> FleetLocalFacts) -> FleetPressure)?
    private var fleetClock: (@Sendable () -> Date)?
    /// Tests: how the next fleet finds Macs through iCloud (`FleetRendezvous`). Without it a host that advertises uses the real
    /// CloudKit store (or none, in a build without the entitlement); one that doesn't advertise (a test) uses none.
    private var fleetRendezvousSetup: (store: FleetRendezvousStore, routes: (@Sendable (UInt16) -> [FleetRoute])?,
                                       joinLifetime: TimeInterval?, lookupInterval: TimeInterval?)?

    /// The app's settings as a fleet syncs them (`FleetHostSettingsSource`); nil until the app says how to apply one.
    private var fleetHostSettings: FleetHostSettingsSource?

    /// Lets the host settings sync across a fleet: `apply` changes one the way the Mac's own Settings
    /// would (called from any thread). The app then reports the settings with `fleetHostSettingsChanged`.
    public func setFleetHostSettings(apply: @escaping @Sendable (HostSettingChange) -> Void) {
        queue.async { [self] in
            let source = FleetHostSettingsSource(apply: apply)
            fleetHostSettings = source
            fleet?.syncEngine.add(source)
        }
    }

    /// The host settings as the app has them now: a change here becomes an op, and a synced
    /// value the app was told to apply shows up here when it has.
    public func fleetHostSettingsChanged(_ settings: HostSettings) {
        queue.async { [self] in
            fleetHostSettings?.update(settings)
            fleetSettings = settings
            // A space's changes to what stays home reach its index.
            fleet?.index.reconcile()
            fleet?.syncEngine.localChanged()
            // A cap raised or work switched on frees what was held.
            fleet?.dispatch.evaluate()
        }
    }

    /// The host settings as the app last reported them: the fleet's policy (Threads can send work, the cap, the
    /// weights) is read from here. Server queue (tests read it there, off the main actor).
    private(set) var fleetSettings: HostSettings?
    /// Tests: the host settings the app last reported (`fleetHostSettingsChanged`), read synchronously.
    var fleetSettingsForTests: HostSettings? { queue.sync { fleetSettings } }
    /// Places promised to dispatches that haven't started (`FleetPressureSample.reserved`), for any thread.
    private let fleetReserved = FleetCounter()
    /// Tests: overrides Kestrel's ChatGPT `account.json` location for Fleet sync so tests stay in scratch directories.
    var fleetKestrelOpenAIFile: URL?
    /// Scratch hosts can stage a credential write at the synchronization boundary without pairing.
    var afterCredentialFenceForTests: (@Sendable () -> Void)?
    /// Tests: the latest design-creation serve task, for cancellation.
    var designServeTaskForTests: Task<Void, Never>?
    /// Tests: overrides Shepherd's Keychain API key store for Fleet sync so tests never touch the macOS Keychain.
    var fleetHarnessKeyStore: (any FleetHarnessKeyStore)?
    /// Tests: overrides `/usr/bin/security` Keychain sync (Claude subscription, Antigravity) so tests never touch the macOS Keychain.
    var fleetSecurityKeychain: (any FleetSecurityKeychain)?
    /// The agents whose pi is running a shell command now (`FleetPressureSample.commandAgents`), for any thread.
    private let fleetCommandAgents = FleetAgentSet()

    /// Server queue: a skill was written by the fleet's sync. One push covers the files a pass wrote.
    private var skillsSyncPushPending = false
    private func skillsSyncWrote() {
        guard !skillsSyncPushPending else { return }
        skillsSyncPushPending = true
        queue.async { [self] in
            skillsSyncPushPending = false
            pushSettingsChanged(.skills)
        }
    }

    func harnessAuthSyncWrote(_ engine: AgentEngine) {
        invalidateHarnessModels(engine)
        queue.async { [self] in
            if engine == .muse {
                MuseUsage.clear(home: MuseSessionFile.home(beside: pi.home))
            }
            pushSettingsChanged(.harnessAccounts)
        }
    }

    private func harnessSecurityAuthSyncWrote(_ entry: FleetSecurityKeychainEntry) {
        invalidateHarnessModels(entry.engine)
        queue.async { [self] in
            switch entry.engine {
            case .claude:
                ClaudeHarness.invalidateModels()
                try? ClaudeUsage.clear(home: supportDirectory.appendingPathComponent("ClaudeCode", isDirectory: true))
            case .antigravity:
                AntigravityModelCache.shared.clear()
                AntigravityUsage(home: AntigravityHarness.home(beside: pi.home)).clear()
            default:
                break
            }
            pushSettingsChanged(.harnessAccounts)
        }
    }

    private func harnessKeySyncWrote(_ entry: FleetHarnessKeyEntry) {
        invalidateHarnessModels(entry.engine)
        queue.async { [self] in
            switch entry.engine {
            case .claude:
                ClaudeHarness.invalidateModels()
            case .muse:
                MuseUsage.clear(home: MuseSessionFile.home(beside: pi.home))
            case .kestrel:
                Task { @MainActor [weak self] in self?.kestrelKeyChanged(provider: entry.provider) }
            default:
                break
            }
            pushSettingsChanged(.harnessAccounts)
        }
    }

    /// Before an agent's pi starts: reads this Mac's sign-ins and the newest of every Mac it is connected to, so
    /// pi never starts with an OAuth token another Mac has already rotated away (`FleetSync.catchUpCredentials`).
    /// Returns at once with Fleet off or no peer connected, and after a few seconds at most. Any actor.
    func fleetCredentialFence() async {
        let engine = await withCheckedContinuation { (continuation: CheckedContinuation<FleetSync?, Never>) in
            queue.async { [self] in continuation.resume(returning: fleet?.isActive == true ? fleet?.syncEngine : nil) }
        }
        await engine?.catchUpCredentials()
        afterCredentialFenceForTests?()
    }

    /// Tests: the saved versions of a unit in this host's fleet store, newest first, and what decides it now.
    func fleetSyncHistory(_ unit: String) -> [FleetHistoryEntry] { queue.sync { fleet?.syncEngine.store.history(of: unit) ?? [] } }
    func fleetSyncWinner(_ unit: String) -> FleetOp? { queue.sync { fleet?.syncEngine.store.winner(of: unit) } }
    func fleetSyncUnits() -> [String] { queue.sync { fleet?.syncEngine.store.units ?? [] } }
    var fleetStoreDirectory: URL? { queue.sync { fleet?.syncEngine.store.directory } }
    /// Tests: the vector this host's fleet store has folded into its snapshot, and a compaction as of a later day.
    func fleetSyncBase() -> FleetVersionVector { queue.sync { fleet?.syncEngine.store.base ?? FleetVersionVector() } }
    func fleetCompactSyncStore(asOf: Date) { queue.sync { fleet?.syncEngine.compactNow(asOf: asOf) } }

    /// Sets `fleetOptions` for the next `startFleet()`.
    public func configureFleet(name: String?, advertises: Bool) {
        queue.sync { fleetOptions = (name, advertises) }
    }

    /// Tests: sets the clock and how the next fleet's pressure is made (`FleetPressure`'s
    /// providers get this host's facts), for `startFleet()`.
    func configureFleet(clock: (@Sendable () -> Date)?,
                        pressure: (@Sendable (DispatchQueue, @escaping @Sendable () -> FleetLocalFacts) -> FleetPressure)?) {
        queue.sync {
            fleetClock = clock
            fleetPressureMaker = pressure
        }
    }

    /// Tests: how the next fleet reaches its peers and learns its own addresses (`FleetService`'s `network`, `dialer` and timings).
    struct FleetLinkOptions {
        var network: FleetNetwork?
        var dialer: FleetService.Dialer?
        var drainGrace: Duration?
        var recheckInterval: Duration?
        var networkSettle: DispatchTimeInterval?
        var predatesLinks = false
    }
    var fleetLinkOptions: FleetLinkOptions {
        get { queue.sync { storedFleetLinkOptions } }
        set { queue.sync { storedFleetLinkOptions = newValue } }
    }
    private var storedFleetLinkOptions = FleetLinkOptions()
    private var loopbackNetworkingForTests = false

    /// Scratch fixtures only; set before starting Fleet or either path into the TCP listener.
    func useLoopbackNetworkingForTests() async throws {
        try await enqueue {
            guard self.fleet == nil, self.remoteListenFD < 0, self.remoteListenerClosing == nil, !self.changingListener else {
                throw SessionServerError.conflict("configure loopback before starting Fleet or the remote listener")
            }
            self.loopbackNetworkingForTests = true
        }
    }

    /// Tests: stands `store` in for iCloud for the next `startFleet()`, with the routes this host says it has, how long a
    /// join code lasts and how often a peer's presence is looked up.
    func configureFleetRendezvous(store: FleetRendezvousStore, routes: (@Sendable (UInt16) -> [FleetRoute])? = nil,
                                  joinLifetime: TimeInterval? = nil, lookupInterval: TimeInterval? = nil) {
        queue.sync { fleetRendezvousSetup = (store, routes, joinLifetime, lookupInterval) }
    }

    /// The finder the running fleet uses, readable from any thread (readiness is made off the queue).
    private let fleetRepoFinder = FleetRepoFinderBox()

    /// What this host tells a fleet about itself: threads working, the projects it has folders
    /// for and pi's MCP file (readiness). Any thread.
    var fleetLocalFacts: @Sendable () -> FleetLocalFacts {
        { [weak self] in
            guard let self else { return FleetLocalFacts() }
            let state = self.store.committed
            let spaces = state.spaces.filter { !$0.hidden }
            let working = state.agents.filter { $0.status == .working }
            let commands = self.fleetCommandAgents.members
            return FleetLocalFacts(activeAgents: working.count, commandAgents: working.filter { commands.contains($0.id) }.count,
                                   spaces: spaces.map { (name: $0.name, path: $0.path) },
                                   mcpConfig: self.pi.files.mcpConfig,
                                   // The repositories this Mac can serve: its spaces', and every other checkout it already has that a
                                   // dispatch would bind to (`FleetRepoFinder`, from what it last saw: no look at the disk here).
                                   repoKeys: Array(Set(spaces.filter { FleetDispatch.folderExists($0.path) }.compactMap(\.repoKey))
                                       .union(self.fleetRepoFinder.value?.knownKeys() ?? [])).sorted(),
                                   reserved: self.fleetReserved.value,
                                   build: self.hostBuild, modelsKey: self.fleetModelsKey)
        }
    }

    /// Changes when `fleetModels` may have. Read with every sample, so no harness is asked for its models here.
    private var fleetModelsKey: String {
        ([pi.catalog.changeKey, String(harnessOffer.invalidations)] + enabledHarnesses.map(\.rawValue)).joined(separator: "\u{5}")
    }

    /// The models the other Macs may give a thread here: what this Mac's own New thread and `listModels` offer, another
    /// harness's led by its id (`kestrel:anthropic/…`), so a thread on any harness that is on here can be sent or moved here.
    /// Blocking, as `offeredModels` is.
    func fleetModels() -> [String] {
        let listing = offeredModels(refreshing: true)
        var seen = Set<String>()
        return (listing.models + (listing.newThreadModels ?? [])).filter { seen.insert($0).inserted }
    }

    /// Tests: a token a test's client can present to this host's listener, which takes only a device's or a Mac's own, treated as a
    /// device's. It lives in memory (no device is made, listed or saved) and the fleet is started, without Bonjour or iCloud, if it
    /// isn't running.
    public func clientTokenForTests() -> String {
        let token = FleetProtocol.makeToken()
        queue.sync { if fleet == nil { fleetOptions.advertises = false } }
        startFleet()
        queue.sync { fleet?.addTestClient(tokenHash: FleetProtocol.hash(token)) }
        return token
    }

    /// Tests: a token a test's client can present as a Mac of this host's fleet (a fleet peer), held in memory like `clientTokenForTests`'s.
    func peerTokenForTests() -> String {
        let token = FleetProtocol.makeToken()
        queue.sync { if fleet == nil { fleetOptions.advertises = false } }
        startFleet()
        queue.sync { fleet?.addTestPeer(tokenHash: FleetProtocol.hash(token)) }
        return token
    }

    /// Starts this host's fleet (`FleetService`): its identity, its links to the Macs it is paired with, its Bonjour advertisement,
    /// the pairing of Macs and devices and the fleet requests. There is no off state. It opens no port by itself: it says when it
    /// needs the listener (`onFleetListenerNeed`). `name` is what other Macs call this one (the Mac's own name unless a test names it).
    public func startFleet() {
        queue.async { [self] in
            guard fleet == nil else { return }
            do {
                let clock = fleetClock ?? Date.init
                let facts = fleetLocalFacts
                let providers = FleetCheckProviders(pi: pi, support: supportDirectory)
                let pressure = fleetPressureMaker?(queue, facts)
                    ?? FleetPressure(queue: queue, clock: clock, localFacts: facts, check: .system(providers: { await providers.answers() }),
                                     models: { [weak self] in self?.fleetModels() ?? [] })
                // iCloud is where a Mac that Bonjour can't reach is found; a build without the entitlement gets a store that says
                // unavailable, so everything else works as it does without it.
                let advertises = fleetOptions.advertises && !loopbackNetworkingForTests
                let rendezvousSetup = loopbackNetworkingForTests ? nil : fleetRendezvousSetup
                let rendezvous: FleetRendezvousStore? = rendezvousSetup?.store ?? (advertises ? FleetCloudKitStore.forThisBuild : nil)
                let service = try FleetService(queue: queue, directory: supportDirectory.appendingPathComponent("fleet", isDirectory: true),
                                               name: fleetOptions.name ?? (loopbackNetworkingForTests ? "Scratch host" : nil) ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
                                               build: hostBuild, advertises: advertises, clock: clock, pressure: pressure,
                                               network: storedFleetLinkOptions.network ?? (loopbackNetworkingForTests ? .silent : .system),
                                               rendezvous: rendezvous.map { FleetRendezvous(store: $0) })
                // Keep explicit fixture routing (e.g. LinkRouting maps its synthetic routes to loopback).
                if let dialer = storedFleetLinkOptions.dialer { service.dialer = dialer }
                else if loopbackNetworkingForTests {
                    let dial = service.dialer
                    service.dialer = { client, route, token, peer, name in
                        guard route.host == "127.0.0.1" else { throw SessionServerError.conflict("not a loopback peer route") }
                        try await dial(client, route, token, peer, name)
                    }
                }
                if let grace = storedFleetLinkOptions.drainGrace { service.drainGrace = grace }
                if let interval = storedFleetLinkOptions.recheckInterval { service.recheckInterval = interval }
                if let settle = storedFleetLinkOptions.networkSettle { service.networkSettle = settle }
                service.predatesLinks = storedFleetLinkOptions.predatesLinks
                if let setup = rendezvousSetup {
                    if let routes = setup.routes { service.routes = routes }
                    if let lifetime = setup.joinLifetime { service.joinLifetime = lifetime }
                    if let interval = setup.lookupInterval { service.presenceLookupInterval = interval }
                } else {
                    service.watchesNetwork = advertises
                }
                service.onChange = { [weak self] in self?.pushSettingsChanged(.fleet) }
                service.onViewChange = { [weak self] in self?.pushFleetViewChanged() }
                // A Mac that can't be dialed sends its requests over the connection it opened (`fleet.link.v1`).
                service.onPeerCall = { [weak self] connection, id, request in
                    guard let self, let client = self.clients[connection], client.fleetPeerID != nil else { return }
                    self.send(.fleetPeerCall(id: id, request: request), to: client)
                }
                // A Mac of the fleet asks this one to update itself, over a connection either opened; so may this host's own job and its app.
                service.onHostUpdate = { [weak self] request, peer, alive, reply in
                    self?.serveHostUpdate(request, requester: .peer(peer), alive: alive, reply: reply)
                }
                service.localHostUpdate = { [weak self] request in
                    guard let self else { return nil }
                    return await withCheckedContinuation { continuation in
                        self.queue.async {
                            let refusal = self.serveHostUpdate(request, requester: .job, alive: { true }) { continuation.resume(returning: $0) }
                            if refusal != nil { continuation.resume(returning: nil) }
                        }
                    }
                }
                service.appName = ShepherdEdition.current.displayName
                service.onCloseConnection = { [weak self] connection, reason in
                    guard let self, let client = self.clients[connection] else { return }
                    self.disconnect(client, reason: reason)
                }
                pressure.onChange = { [weak self] in self?.pushSettingsChanged(.fleetPressure) }
                service.onPeerRemoved = { [weak self] hostID in
                    guard let self else { return }
                    for client in Array(self.clients.values) where client.fleetPeerID == hostID { self.disconnect(client, reason: "removed from the fleet") }
                }
                service.onDeviceRevoked = { [weak self] deviceID in
                    guard let self else { return }
                    self.pushNotifications.pruneRevokedDevices()
                    for client in Array(self.clients.values) where client.fleetDeviceID == deviceID { self.disconnect(client, reason: "device revoked") }
                    Task { await self.projects.cancelMCP(owner: deviceID) }
                }
                fleet = service
                fleetRepoFinder.value = service.dispatch.finder
                if fleetDeveloperFolderSet { service.dispatch.developerFolder = fleetDeveloperFolder }
                wireFleetDispatch(service)
                // What syncs: the root instructions, pi's own preferences, and (once the app reports
                // them) the host settings. Each is read and written through the code that owns it.
                instructions.onChange = { [weak self] _ in self?.queue.async { self?.fleet?.syncEngine.localChanged() } }
                service.syncEngine.add(FleetInstructionsSource(instructions) { [weak self] in
                    guard let self else { return }
                    self.announceInstructions(self.instructions.snapshot())
                })
                service.syncEngine.add(FleetPiSettingsSource(settings: pi.files.settings))
                if let source = fleetHostSettings { service.syncEngine.add(source) }
                addFleetContentSources(to: service)
                // Skills and extensions: content, a file at a time, through the stores that own them.
                service.syncEngine.add(FleetSkillsSource(skills) { [weak self] in self?.skillsSyncWrote() })
                service.syncEngine.add(FleetExtensionsSource(pi.importedState()))
                // Sign-ins: pi's `auth.json` and `mcp-auth.json`, a provider or a server at a time, under pi's lock.
                let kept = supportDirectory.appendingPathComponent("fleet/credentials-excluded.json")
                for (file, kind) in [("auth.json", FleetCredentialsSource.Kind.providers), ("mcp-auth.json", .mcpServers)] {
                    service.syncEngine.add(FleetCredentialsSource(file: pi.files.directory.appendingPathComponent(file), kind: kind, exclusions: kept))
                }
                // File-backed non-Pi harness sign-ins (Codex `auth.json`, Muse `auth.json`, Kestrel ChatGPT `account.json`).
                let codexAuth = CodexSessionFile.home(beside: pi.home).appendingPathComponent("auth.json")
                service.syncEngine.add(FleetHarnessAuthSource(file: codexAuth, kind: .codex, exclusions: kept) { [weak self] in
                    self?.harnessAuthSyncWrote(.codex)
                })
                let museAuth = MuseSessionFile.home(beside: pi.home).appendingPathComponent("config/muse/auth.json")
                service.syncEngine.add(FleetHarnessAuthSource(file: museAuth, kind: .muse, exclusions: kept,
                                                              privateRoot: MuseSessionFile.home(beside: pi.home)) { [weak self] in
                    self?.harnessAuthSyncWrote(.muse)
                })
                let kestrelLocation: (file: URL, privateRoot: URL)? = fleetKestrelOpenAIFile.map { ($0, $0.deletingLastPathComponent()) }
                    ?? FleetHarnessAuthSource.kestrelOpenAILocation(kestrelHome: (harnesses[.kestrel] as? KestrelHarness)?.engine.home)
                if let kestrelLocation {
                    service.syncEngine.add(FleetHarnessAuthSource(file: kestrelLocation.file, kind: .kestrelOpenAI,
                                                                  exclusions: kept, privateRoot: kestrelLocation.privateRoot) { [weak self] in
                        self?.harnessAuthSyncWrote(.kestrel)
                    })
                }
                // Shepherd-owned Keychain API keys for Claude Code, Muse Code, and Kestrel.
                let keyStore: (any FleetHarnessKeyStore)? = fleetHarnessKeyStore
                    ?? ShepherdHarnessKeychainStore.forHost(supportDirectory: supportDirectory,
                                                            kestrelHome: (harnesses[.kestrel] as? KestrelHarness)?.engine.home)
                if let keyStore {
                    service.syncEngine.add(FleetHarnessKeysSource(store: keyStore, exclusions: kept) { [weak self] entry in
                        self?.harnessKeySyncWrote(entry)
                    })
                }
                // CLI-owned `/usr/bin/security` Keychain sign-ins (Claude Code subscription & Antigravity).
                let securityKeychain: (any FleetSecurityKeychain)? = fleetSecurityKeychain ?? SecurityCLIKeychain.forHost()
                if let securityKeychain {
                    let entries = FleetSecurityKeychainEntry.defaults(supportDirectory: supportDirectory)
                    service.syncEngine.add(FleetSecurityKeychainSource(keychain: securityKeychain, exclusions: kept,
                                                                       entries: entries, offer: harnessOffer) { [weak self] entry in
                        self?.harnessSecurityAuthSyncWrote(entry)
                    })
                }
                service.listenerChanged(remoteListenPort)
                // Which checkouts the content index reads: the spaces' (`fleet.snapshot.v1`).
                service.index.host = FleetIndexService.Host(
                    spaces: { [weak self] in self?.store.state.spaces ?? [] },
                    overrides: { [weak self] space in
                        let excludes = self?.fleetSettings?.fleetSnapshotExcludes[FleetSnapshotExcludes.settingKey(spaceID: space.rawValue)] ?? FleetSnapshotExcludes()
                        return FleetExclusions.Overrides(excluded: excludes.excluded, included: excludes.included)
                    },
                    worktrees: { [weak self] in self?.store.state.agents.compactMap { agent in agent.worktreePath.map { (agent.spaceID, $0) } } ?? [] })
                service.onActive = { [weak self] in self?.fleetSpacesChanged() }
                service.tookOver = tookOver
                service.onListenerNeed = { [weak self] need in self?.fleetListenerNeed?(need) }
                let begin = { [self] in
                    StartTimeline.mark("fleet.start-begin")
                    service.start()
                    announceFleetCapabilities()
                    StartTimeline.mark("fleet.start-end")
                }
                // The host's first scan of everything the fleet syncs runs on this queue for as long as it takes, and the app's
                // way in waits behind it: its start is the local listener's to follow (`holdFleetStartUntilListening`).
                if holdsFleetStart, localAcceptSource == nil { pendingFleetStart = begin } else { begin() }
            } catch {
                ShepherdLog.error("fleet could not start: \(error)")
            }
        }
    }

    /// For the host's start-up, before `startFleet`: the fleet's own start (its first scan of what it syncs, its links and its
    /// dispatch, which run on the server queue for as long as they take) waits until the local socket is open, so the app
    /// finds `host.sock` when the host is ready to serve and not when the fleet has read this Mac. `releaseFleetStart` lets it
    /// go when the socket will not open.
    public func holdFleetStartUntilListening() {
        queue.async { [self] in holdsFleetStart = true }
    }

    /// Lets a held fleet start go now (a no-op when none is held).
    public func releaseFleetStart() {
        queue.async { [self] in runPendingFleetStartOnQueue() }
    }

    /// Does, off every queue, what the first thread start would wait for (`PiSetup.warmUp`).
    public func warmThreadStart() {
        let pi = pi
        Task.detached(priority: .utility) { pi.warmUp() }
    }

    /// Tests: whether a fleet start is waiting for the local socket.
    var fleetStartIsHeld: Bool { queue.sync { pendingFleetStart != nil } }

    private func runPendingFleetStartOnQueue() {
        holdsFleetStart = false
        guard let begin = pendingFleetStart else { return }
        pendingFleetStart = nil
        begin()
    }

    private var holdsFleetStart = false
    private var pendingFleetStart: (() -> Void)?

    /// Where this Mac's shared MCP servers are (`~/.config/mcp/mcp.json`). Tests point it at a scratch file.
    public var mcpConfigFile = MCPConfigFile(url: ShepherdPaths.mcpConfigURL())
    /// Tests: the subagent definitions a fleet writes through, where pi's engine is not the app's.
    var fleetSubagentStore: SubagentDefinitionsStore?
    private var fleetRepoKeys: FleetRepoKeys?
    private var repoKeysRefreshing = false

    /// The content a fleet syncs beside the settings and instructions: MCP servers, hooks, subagent
    /// profiles, spaces and the Usage page's prices. Each is read and written through the code that owns it, and each announces
    /// a synced write the way the person's own save would.
    private func addFleetContentSources(to service: FleetService) {
        let directory = supportDirectory.appendingPathComponent("fleet", isDirectory: true)
        let sync = service.syncEngine
        sync.add(FleetMCPSource(file: { [weak self] in self?.mcpConfigFile ?? MCPConfigFile(url: ShepherdPaths.mcpConfigURL()) }) { [weak self] in
            self?.queue.async {
                guard let self else { return }
                self.pushSettingsChanged(.mcp)
                if let handler = self.onMCPServersSynced { self.hopToMain { handler() } }
            }
        })
        sync.add(FleetHooksSource(catalog: { [weak self] in self?.hooks ?? HookCatalog(support: directory) }) { [weak self] in
            self?.queue.async {
                guard let self else { return }
                self.pushSettingsChanged(.hooks)
                if let handler = self.onHooksChanged { self.hopToMain { handler() } }
            }
        })
        let subagents = SubagentDefinitionsStore(pi: pi, parserSource: ChildrenExtension.configSource)
        sync.add(FleetSubagentsSource(store: { [weak self] in self?.fleetSubagentStore ?? subagents }) { [weak self] in
            self?.queue.async {
                self?.pushSettingsChanged(.subagents)
                self?.fleet?.syncEngine.localChanged()
            }
        })
        let keys = FleetRepoKeys(directory: directory)
        fleetRepoKeys = keys
        let host = FleetSpacesSource.Host(
            spaces: { [weak self] in self?.store.state.spaces ?? [] },
            hasThreads: { [weak self] id in self?.store.state.agents.contains { $0.spaceID == id } ?? false },
            mutate: { [weak self] change in try self?.mutateState { change(&$0.spaces) } },
            locate: { [weak service] key in service?.dispatch.finder.locate(key)?.path })
        let spaces = FleetSpacesSource(host: host, directory: directory)
        fleetSpacesSource = spaces
        sync.add(spaces)
        // The prices the Usage page estimates with, a model at a time.
        sync.add(FleetUsagePricesSource(usagePrices))
        // Designs and design systems: the same on every Mac of the fleet (`fleet.designs.v2`), unless this host stands in for an older one.
        if advertisedCapabilities.contains(RemoteProtocol.fleetDesignsCapability) { sync.add(fleetDesignsSource()) }
        sync.beforeScan = { [weak self] in self?.refreshRepoKeys() }
        refreshRepoKeys()
    }

    private var fleetSpacesSource: FleetSpacesSource?

    /// Gives the dispatch engine what it needs of this server: the workspace and settings, the thread it
    /// starts and stops and messages, and the parent's own queue for results. Server queue.
    private func wireFleetDispatch(_ service: FleetService) {
        service.dispatch.reservedSink = fleetReserved
        // A loop's step another Mac runs: its report and its end move the loop's cycle here.
        service.dispatch.onLoopStep = { [weak self] record in self?.loopStepDispatchChanged(record) }
        service.dispatch.tookOver = tookOver
        service.dispatch.host = FleetDispatchHost(
            state: { [weak self] in self?.store.state ?? ShepherdState() },
            settings: { [weak self] in self?.fleetSettings },
            wakeParent: { [weak self] agentID, text, dispatchID in
                await self?.pushMessage(toAgent: agentID, text: text, delivery: .task, fleetResultID: dispatchID) ?? false
            },
            defaultModel: { [home = pi.home] in PiConfig.defaultModel(in: home) },
            createThread: { [weak self] request in
                await withCheckedContinuation { continuation in
                    self?.queue.async {
                        guard let self, let handler = self.onRemoteCreateAgent else {
                            return continuation.resume(returning: .failure(RemoteCreateAgentError("This Mac can't start threads right now.")))
                        }
                        self.hopToMain { handler(request) { continuation.resume(returning: $0) } }
                    } ?? continuation.resume(returning: .failure(RemoteCreateAgentError("host is shutting down")))
                }
            },
            sendDesignReferences: { [weak self] agentID, text, references in
                guard let self else { throw RemoteCreateAgentError("host is shutting down") }
                try await self.sendFleetDesignReferences(references, text: text, to: agentID)
            },
            stopThread: { [weak self] agentID in self?.rpcThread(forAgent: agentID)?.stop { _ in } },
            terminateThread: { [weak self] agentID in self?.terminateFleetThread(agentID) },
            closeThread: { [weak self] agent, dispatch in
                guard let self else { throw FleetDispatchRefusal(code: "unreachable", message: "The receiving host is shutting down.") }
                let (sessions, sweep) = try await self.deleteAgent(agent, closingDispatch: dispatch)
                let deadline = ContinuousClock.now + .seconds(4)
                let processes = await sweep?.value
                repeat {
                    if await self.enqueueValue({ sessions.allSatisfy { self.sessions[$0]?.isAlive != true } }) {
                        return FleetCloseProcesses(sessionsStopped: true, sweep: processes)
                    }
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                return FleetCloseProcesses(sessionsStopped: false, sweep: processes)
            },
            messageThread: { [weak self] agentID, text, delivery in
                await withCheckedContinuation { continuation in
                    self?.queue.async {
                        guard let self, let thread = self.rpcThread(forAgent: agentID) else {
                            return continuation.resume(returning: .refused)
                        }
                        guard thread.isServable else {
                            return continuation.resume(returning: thread.session.isAlive && thread.bootstrapFailure == nil ? .starting : .refused)
                        }
                        thread.lastInputFromPerson = false
                        thread.send(id: UUID(), text: text, delivery: delivery, images: [], alone: true, fromPerson: false) { result in
                            if case .accepted = result { continuation.resume(returning: .accepted) } else { continuation.resume(returning: .refused) }
                        }
                    } ?? continuation.resume(returning: .refused)
                }
            },
            renameThread: { [weak self] agentID, name, completion in
                guard let self else { return completion(.failure(.init(code: "unreachable", message: "The receiving host is shutting down."))) }
                self.renameLiveThread(agentID, to: name) { result in
                    completion(result.map(\.newName).mapError { .init(code: $0.code, message: $0.description) })
                }
            },
            threadFacts: { [weak self] agentID in
                guard let self, let agent = self.store.state.agents.first(where: { $0.id == agentID }) else { return nil }
                let thread = self.rpcThread(forAgent: agentID)
                let sessionID = thread?.session.id ?? agent.paneID.flatMap { pane in
                    self.store.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: pane)?.sessionID
                }
                return FleetThreadFacts(status: agent.status, waitingOn: agent.waitingOn, lastThreadEventAt: thread?.lastTurnEventAt,
                                        completedAt: agent.completedAt, worktree: agent.worktreePath, failure: thread?.turnFailure,
                                        stopProblem: sessionID.flatMap { self.keptStarts[$0]?.problem } ?? self.unboundStarts[agentID], served: thread?.isServable == true,
                                        waitingOnHelpers: self.isWaitingOnHelpers(agentID))
            },
            threadResult: { [weak self] agentID in
                guard let thread = self?.rpcThread(forAgent: agentID) else { return nil }
                let assistant = thread.live.last(where: { $0.value.role == "assistant" })?.value
                    ?? thread.history.last(where: { $0.role == "assistant" })
                return assistant?.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
            },
            repoPlaces: { [weak self] in self?.fleetRepoPlaces() ?? [] },
            bindSpace: { [weak self] binding in self?.bindFleetCheckout(binding) },
            unattended: { [weak self] in self.map { Self.unattendedAgentIDs(in: $0.store.state) } ?? [] },
            moveSource: { [weak self] agentID in self?.fleetMoveSource(agentID) },
            queuedMessages: { [weak self] agentID in self?.fleetQueuedMessages(agentID) ?? FleetQueuedMessages() },
            stopPiForMove: { [weak self] agentID in await self?.stopPiForMove(agentID) },
            tombstone: { [weak self] agentID, moved in self?.fleetTombstone(agentID, moved) ?? false },
            untombstone: { [weak self] agentID, moveID in self?.fleetUntombstone(agentID, moveID: moveID) ?? false })
    }

    /// An agent's `fleet_*` tool. Refused unless Fleet is on and the thread may send work at all (`fleet_scope`:
    /// a project worker, a coordinator, a design's agent or an automation run never does); the settings, the depth
    /// limit and the per-thread cap are the engine's. Server queue.
    private func serveFleetTool(_ message: ExtensionMessage, from client: ExtensionConnection) {
        let id: Int, agentID: AgentID
        switch message {
        case .fleetListHosts(let value, let agent), .fleetDispatch(let value, let agent, _, _, _, _, _, _), .fleetDispatchStatus(let value, let agent, _),
             .fleetDispatchMessage(let value, let agent, _, _, _), .fleetDispatchCancel(let value, let agent, _), .fleetDispatchClose(let value, let agent, _),
             .fleetDispatchRename(let value, let agent, _, _), .fleetListDispatches(let value, let agent):
            (id, agentID) = (value, agent)
        default: return
        }
        guard let fleet else {
            return reply(.error(id: id, code: FleetDispatchCode.fleetOff, message: "Fleet isn't running on this Mac."), to: client)
        }
        if let refusal = FleetDispatch.scopeProblem(for: agentID, in: store.state, unattended: Self.unattendedAgentIDs(in: store.state)) {
            return reply(.error(id: id, code: refusal.code, message: refusal.message), to: client)
        }
        // The engine answers on this queue, now or later.
        let answer: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void = { [weak self, weak client] result in
            guard let self, let client, self.clients[client.fd] === client else { return }
            switch result {
            case .success(let record): self.reply(.fleetDispatch(id: id, info: FleetDispatchInfo(record)), to: client)
            case .failure(let refusal): self.reply(.error(id: id, code: refusal.code, message: refusal.message), to: client)
            }
        }
        switch message {
        case .fleetListHosts:
            reply(.fleetHosts(id: id, hosts: fleet.dispatch.hosts(for: agentID)), to: client)
        case .fleetListDispatches:
            let list = fleet.dispatch.listRows(for: agentID)
            reply(.fleetDispatches(id: id, dispatches: list.rows, omitted: list.omitted), to: client)
        case .fleetDispatch(_, _, let key, let task, let title, let host, let model, let thinking):
            fleet.dispatch.dispatch(from: agentID, key: key, task: task, title: title, host: host, model: model, thinking: thinking, reply: answer)
        case .fleetDispatchStatus(_, _, let key):
            fleet.dispatch.agentControl(from: agentID, key: key, .status, reply: answer)
        case .fleetDispatchMessage(_, _, let key, let text, let delivery):
            fleet.dispatch.agentControl(from: agentID, key: key, .message(text: text, delivery: delivery), reply: answer)
        case .fleetDispatchCancel(_, _, let key):
            fleet.dispatch.agentControl(from: agentID, key: key, .cancel, reply: answer)
        case .fleetDispatchClose(_, _, let key):
            fleet.dispatch.agentControl(from: agentID, key: key, .close, reply: answer)
        case .fleetDispatchRename(_, _, let key, let name):
            fleet.dispatch.agentControl(from: agentID, key: key, .rename(name: name), reply: answer)
        default: break
        }
    }

    /// Server queue: the folders this Mac already knows that may hold a checkout of a repository (`FleetRepoFinder`): the folders of its
    /// spaces, the main checkout of each thread's worktree, what the content index reads and where fleet spaces were bound. It never
    /// looks anywhere else.
    func fleetRepoPlaces() -> [FleetRepoFinder.Place] {
        let state = store.state
        var places = state.spaces.filter { !$0.hidden && !$0.holdsDesigns && !$0.holdsProjects && !$0.holdsThreads }
            .map { FleetRepoFinder.Place(path: ($0.path as NSString).expandingTildeInPath, isSpace: true) }
        places += state.agents.compactMap(\.worktreePath).map { FleetRepoFinder.Place(path: ($0 as NSString).expandingTildeInPath, isSpace: false) }
        places += (fleet?.index.indexes() ?? []).map { FleetRepoFinder.Place(path: $0.root, isSpace: false) }
        places += (fleetSpacesSource?.boundPaths ?? []).map { FleetRepoFinder.Place(path: ($0 as NSString).expandingTildeInPath, isSpace: false) }
        return places
    }

    /// Server queue: puts a checkout in the workspace as a space for a dispatch (`FleetDispatchHost.bindSpace`). A space already at that
    /// folder is the one (it takes the repository's key when it has none); otherwise a new space is added, with the fleet's id for it
    /// when this Mac has no space by that id.
    private func bindFleetCheckout(_ binding: FleetSpaceBinding) -> Space? {
        let canonical = PiHome.canonical(binding.path)
        if let existing = store.state.spaces.first(where: { !$0.hidden && PiHome.canonical($0.path) == canonical }) {
            guard existing.repoKey == nil else { return existing }
            try? mutateState { state in
                if let index = state.spaces.firstIndex(where: { $0.id == existing.id }) { state.spaces[index].repoKey = binding.repoKey }
            }
            return store.state.spaces.first { $0.id == existing.id }
        }
        var id = binding.id ?? SpaceID()
        if store.state.spaces.contains(where: { $0.id == id }) { id = SpaceID() }
        let space = Space(id: id, name: binding.name, path: binding.path, worktreeBase: binding.worktreeBase, repoKey: binding.repoKey)
        do { try mutateState { $0.spaces.append(space) } } catch { return nil }
        fleetSpacesSource?.bind(id, to: binding.path)
        return space
    }

    /// Tests: where a clone goes first, instead of `~/Developer`.
    func configureFleetClones(developerFolder: URL?) {
        queue.sync { fleet?.dispatch.developerFolder = developerFolder; fleetDeveloperFolder = developerFolder; fleetDeveloperFolderSet = true }
    }
    private var fleetDeveloperFolder: URL?
    private var fleetDeveloperFolderSet = false

    /// Tests, and a person locating a folder: this Mac's folder for a space the fleet synced.
    func bindFleetSpace(_ id: SpaceID, to path: String) {
        queue.sync { fleetSpacesSource?.bind(id, to: path) }
        queue.async { [self] in fleet?.syncEngine.localChanged() }
    }

    /// Server queue: the spaces changed, so their repo keys may have, and the fleet may have something to say.
    func fleetSpacesChanged() {
        guard let fleet, fleet.isActive else { return }
        refreshRepoKeys()
        fleet.index.reconcile()
        fleet.syncEngine.localChanged()
    }

    /// Server queue: looks at the checkout of each space whose git config changed (off the queue, since it
    /// runs git) and records the new `repoKey`s through the usual state mutation.
    private func refreshRepoKeys() {
        refreshRepoCandidates()
        guard let keys = fleetRepoKeys, !repoKeysRefreshing, fleet?.isActive == true else { return }
        let spaces = store.state.spaces.filter(FleetSpacesSource.syncs).map { (id: $0.id, path: $0.path, key: $0.repoKey) }
        guard !spaces.isEmpty else { return }
        repoKeysRefreshing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let changes = keys.changes(for: spaces)
            self?.queue.async {
                guard let self else { return }
                self.repoKeysRefreshing = false
                guard !changes.isEmpty else { return }
                try? self.mutateState { state in
                    for index in state.spaces.indices {
                        if let key = changes[state.spaces[index].id] { state.spaces[index].repoKey = key }
                    }
                }
            }
        }
    }

    private var repoCandidatesRefreshing = false
    private var repoCandidatesAgain = false

    /// Server queue: looks at the folders this Mac knows (`fleetRepoPlaces`) for checkouts and their origins, off the queue, so a synced
    /// space with no folder here binds to a checkout this Mac already has. Says so to the sync when what can be found changed. A place
    /// that appears while a look is under way is looked at when it ends.
    private func refreshRepoCandidates() {
        guard let finder = fleet?.dispatch.finder, fleet?.isActive == true else { return }
        guard !repoCandidatesRefreshing else { repoCandidatesAgain = true; return }
        let places = fleetRepoPlaces()
        guard !places.isEmpty else { return }
        repoCandidatesRefreshing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let changed = finder.refresh(places)
            self?.queue.async {
                guard let self else { return }
                self.repoCandidatesRefreshing = false
                if changed {
                    self.fleet?.syncEngine.localChanged()
                    self.fleet?.pressure.factsChanged()
                }
                if self.repoCandidatesAgain {
                    self.repoCandidatesAgain = false
                    self.refreshRepoCandidates()
                }
            }
        }
    }

    /// Fleet went on or off: remote clients (a phone drawing or hiding its Fleet screen) are told what the host offers now.
    private func announceFleetCapabilities() {
        announceCapabilities(to: clients.values.filter { $0.isRemote && !$0.isLocal && $0.authenticated && $0.fleetPeerID == nil })
    }

    /// Tells each of `readers` what the host offers it now. Server queue.
    private func announceCapabilities(to readers: [ExtensionConnection]) {
        for client in readers {
            guard let payload = try? NDJSON.encode(RemoteReply.capabilitiesChanged(capabilities: offeredCapabilities(to: client))) else { continue }
            enqueuePayload(payload, to: client)
        }
    }

    /// Hands a fleet request to `FleetService`.
    private func serveFleet(_ request: RemoteRequest, from client: ExtensionConnection) {
        let id: Int
        switch request {
        case .fleetIdentify(let value), .fleetPair(let value, _, _), .fleetIntroduce(let value, _),
             .fleetRevoke(let value, _, _), .fleetRead(let value), .fleetAction(let value, _), .fleetSync(let value, _),
             .fleetPressure(let value, _), .fleetReadiness(let value, _), .fleetPressureNow(let value), .fleetCheck(let value, _), .fleetCheckNow(let value), .fleetRepoManifest(let value, _),
             .fleetSnapshotPart(let value, _, _), .fleetBlobPush(let value, _, _),
             .fleetDispatchCreate(let value, _), .fleetDispatchControl(let value, _, _), .fleetDispatchChanged(let value, _),
             .fleetDispatchResult(let value, _, _, _, _), .fleetRoutes(let value, _),
             .fleetPairDevice(let value, _, _), .fleetSyncDevices(let value, _):
            id = value
        default: return
        }
        guard let fleet else {
            // Before the fleet is started the app still reads an empty one.
            if case .fleetRead = request, client.isLocal {
                send(.fleetResult(id: id, result: FleetResult(snapshot: FleetSnapshot())), to: client)
            } else {
                send(.error(id: id, code: FleetProtocol.Code.off, message: "This Mac's fleet isn't running yet."), to: client)
            }
            return
        }
        let caller = FleetCaller(connection: client.fd, isLocal: client.isLocal, authenticated: client.authenticated,
                                 peerHostID: client.fleetPeerID, observedHost: client.peerHost, deviceID: client.fleetDeviceID,
                                 clientName: client.clientName, readsMoves: client.clientCapabilities.contains(RemoteProtocol.fleetMoveViewCapability))
        let connection = ChangesUnchecked(value: client)
        fleet.serve(request, from: caller) { [weak self] reply in
            self?.queue.async { self?.send(reply, to: connection.value) }
        }
    }

    /// Every slash command a pi on this host has listed since the app started, whether or not it is
    /// hidden from the menu: the Slash commands page lists these, so a hidden one can come back. A
    /// name appears once; commands of threads that have since stopped stay listed.
    public var slashCommandCatalog: [NativeCommand] {
        slashCatalogLock.withLock { slashCatalog }
    }

    /// Told on the main queue when `slashCommandCatalog` changes: a new command, or a changed
    /// description, source or argument hint.
    public var onSlashCommandCatalogChanged: (([NativeCommand]) -> Void)?

    /// Leaves `names` out of every thread's `/` menu on this host, in every client, and puts back
    /// the rest. A thread's snapshot moves at once. Typing a hidden command still runs it.
    public func setHiddenSlashCommands(_ names: Set<String>) {
        queue.async {
            guard self.hiddenSlashCommands != names else { return }
            self.hiddenSlashCommands = names
            for session in self.sessions.values { session.thread?.hiddenCommands = names }
        }
    }

    /// Settings ▸ Experiments ▸ Goals applies to live controllers without restarting pi.
    /// Settings ▸ Experiments ▸ Thread groups, from the app: `threadGroups.v1` is offered while it is on, and connected clients are told as it
    /// switches; off, `agent_group` is refused. The threads keep their groups either way.
    /// The harness threads started from now on run on, from the app's settings. A thread keeps the engine it started on,
    /// so switching changes none that exist.
    public func setHarnesses(_ switched: [String: Bool]) {
        if harnessOffer.set(switched) {
            settingsChanged(.harnessAccounts)
            refreshCodex()
            refreshAntigravity()
        }
    }

    /// Looks at the installed codex again, off every queue a client waits on. What a look finds changed is told by
    /// `HarnessOffer.codexChanged`.
    public func refreshCodex() {
        guard let harness = harnesses[.codex] as? CodexHarness else { return }
        let discovery = harness.discovery
        DispatchQueue.global(qos: .utility).async { discovery.refresh() }
    }

    /// Looks at the installed agy again, off every queue a client waits on, and says so when what it finds has changed.
    public func refreshAntigravity() {
        guard let harness = harnesses[.antigravity] as? AntigravityHarness else { return }
        let discovery = harness.discovery
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard discovery.look() else { return }
            self?.invalidateHarnessModels(.antigravity)
            self?.settingsChanged(.harnessAccounts)
        }
    }

    public func setThreadGroupsEnabled(_ enabled: Bool) {
        queue.async {
            guard self.threadGroupsEnabled != enabled else { return }
            self.threadGroupsEnabled = enabled
            self.announceExperimentCapabilities()
        }
    }

    private func announceExperimentCapabilities() {
        announceCapabilities(to: clients.values.filter { $0.isRemote && $0.authenticated && $0.knowsDesigns })
    }

    /// A harness page changed. What a running thread rereads is written here (Claude Code from the next message, Pi's answer
    /// style from the next request, a Pi thread's adapter helpers from the next one), and running Kestrel threads take Kestrel's Compact at from their next run. The rest
    /// waits for the thread's next start.
    public func setHarnessOptions(_ values: HarnessSettings.Values) {
        let old = harnessOptions.withLock { current in
            defer { current = values }
            return current
        }
        let claude = harnesses[.claude] as? ClaudeHarness, pi = pi
        queue.async {
            do {
                try claude?.writeOptions(values)
                try AnswerStyleExtension.write(values, in: pi.files)
                try ChildLauncher.writeOptions(values, in: pi.files)
            } catch {
                ShepherdLog.warning("harness settings not written: \(error)")
            }
            let option = HarnessSettings.Option.compactAt
            let percent = Int(HarnessSettings.value("kestrel", option, in: values))
            guard percent != Int(HarnessSettings.value("kestrel", option, in: old)) else { return }
            for session in self.sessions.values {
                guard let features = session.thread?.kestrelFeatures,
                      (features.environment["SHEPHERD_HARNESS_ENGINE"] ?? "kestrel") == AgentEngine.kestrel.rawValue else { continue }
                features.compactAt(percent)
            }
        }
    }

    /// Whether `id`'s latest launch asks first, which the threads it starts then do too.
    func noteAsking(_ id: AgentID, _ asks: Bool) {
        askingThreads.withLock { if asks { $0.insert(id) } else { $0.remove(id) } }
    }

    /// Whether a thread `sender` starts asks before acting: what already asks, and a thread the switch makes ask.
    func startsAskingThreads(_ sender: Agent, in state: ShepherdState) -> Bool {
        Self.asksFirst(sender, in: state) || askingThreads.withLock { $0.contains(sender.id) }
            || HarnessSettings.asksFirst((sender.engine ?? .pi).rawValue, in: harnessOptions.withLock { $0 })
    }

    /// A thread that asks only because the threads that started it do, none of which is unwatched work: Ask before acting
    /// made them ask, so it asks a person as they do.
    static func askedByStarter(_ agent: Agent, in state: ShepherdState) -> Bool {
        guard agent.startedBy?.asksFirst == true else { return false }
        var current = agent, seen: Set<AgentID> = []
        while let starter = current.startedBy, starter.asksFirst == true {
            var unwatched = current
            unwatched.startedBy = nil
            guard MuseHarness.fullAccess(for: unwatched), seen.insert(current.id).inserted else { return false }
            guard let parent = state.agents.first(where: { $0.id == starter.agentID }) else { return true }
            current = parent
        }
        return MuseHarness.fullAccess(for: current)
    }

    public func setGoalsEnabled(_ enabled: Bool) {
        queue.async {
            self.goalsSetOff = !enabled
            if self.goalsEnabled != enabled {
                self.goalsEnabled = enabled
                for session in self.sessions.values { session.thread?.setGoalsEnabled(enabled) }
            }
            // Threads nobody has opened since a launch have no controller to say their goal is gone.
            guard !enabled, self.store.state.agents.contains(where: { $0.goalState != nil }) else { return }
            // A goal a restart restored has no thread to clear its wait, or one still starting that has not reported it.
            for agent in self.store.state.agents { self.endRestoredGoalWait(agent.id) }
            self.store.updateLive { state in
                for index in state.agents.indices {
                    state.agents[index].goalState = nil
                    state.agents[index].goalWaitingOn = nil
                }
            }
            self.scheduleRemoteState()
            let state = self.store.state
            self.hopToMain { [weak self] in self?.onStateChanged?(state) }
        }
    }

    /// What the host keeps of a Kestrel thread between its launches (`KestrelFeatures`).
    var kestrelStateDirectory: URL {
        (harnesses[.kestrel] as? KestrelHarness)?.engine.home
            ?? ShepherdPaths.supportDirectory().appendingPathComponent("kestrel", isDirectory: true)
    }

    /// Merges a thread's listing into the catalog (server queue).
    func mergeSlashCommands(_ listed: [NativeCommand]) {
        let next: [NativeCommand]? = slashCatalogLock.withLock {
            var byName = Dictionary(slashCatalog.map { ($0.name, $0) }, uniquingKeysWith: { _, new in new })
            for command in listed { byName[command.name] = command }
            let merged = byName.values.sorted { $0.name < $1.name }
            guard merged != slashCatalog else { return nil }
            slashCatalog = merged
            return merged
        }
        guard let next else { return }
        pushSettingsChanged(.slashCommands)
        DispatchQueue.main.async { [weak self] in self?.onSlashCommandCatalogChanged?(next) }
    }

    /// Settings ▸ Models ▸ Suggested prompts, and Short text's model that writes them. Off, a suggestion that shows goes.
    public func setPromptSuggestions(_ on: Bool, model: String) {
        queue.async {
            self.promptSuggestions = (on, model)
            for session in self.sessions.values {
                guard let thread = session.thread else { continue }
                thread.suggests = on && thread.takesSuggestions
            }
        }
    }

    /// The queue mode of every agent that has not chosen its own (`NativeQueueAction.setMode`).
    public func setDefaultQueueMode(_ mode: NativeQueueMode) {
        queue.async {
            self.defaultQueueMode = mode
            for session in self.sessions.values { session.thread?.defaultQueueMode = mode }
        }
    }

    /// Settings ▸ Pi ▸ Agent-to-agent messages, enforced without approval dialogs.
    public func setAgentMessagePolicy(_ policy: AgentMessagePolicy) {
        queue.async { self.agentMessagePolicy = policy }
    }

    /// The last committed state, from any thread and without waiting for the server queue: a
    /// mutation still running (or queued) is not in it, and one that has returned always is.
    public var state: ShepherdState {
        store.committed
    }

    /// Bind the extension socket and clear stale persisted state from the
    /// previous run (sessions died with the app; agent statuses no longer
    /// mean anything until pi reports fresh ones).
    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if queue.sync(execute: { isStarted }) { return }
        do {
            let (repair, recovered) = try queue.sync {
                try acquireOwnershipOnQueue()
                try bindOnQueue()
                // A loop's change reaches this Mac's app and the remote clients that read it.
                loopStore.changed = { [weak self] id, cycleID in self?.pushLoopChanged(id, cycleID: cycleID) }
                store.load()
                let repair = store.recoveryError != nil, recovered = store.didRecover
                if !repair && !recovered {
                    projects.migrateExistingProjectConfiguration(in: store.state)
                    projects.remember(store.state)
                }
                if !repair {
                    runLog.reload()
                    loopStore.reload()
                }
                return (repair, recovered)
            }
            if !repair { try finishStart(recovered: recovered) }
            queue.sync {
                isStarted = true
                sleepAssertion.start(queue: queue)
                updateSleepAssertion()
                if !repair && !recovered { startIconScan() }
                pushNotifications.load()
                if !repair { changes.startSweepingIndexes() }
                acceptOnQueue()
                if !repair && !recovered { recoverCommittedProjectPublications() }
            }
            if !repair && refreshesModelCatalog { pi.catalog.refreshDaily() }
            // Read ahead: the first read waits on a login shell, and a turn's first prompt waits on its snapshot.
            DispatchQueue.global(qos: .utility).async { _ = LoginShell.path }
            refreshCodex()
            refreshAntigravity()
        } catch {
            queue.sync {
                stopOnQueue()
                releaseOwnershipOnQueue()
            }
            throw error
        }
    }

    private func finishStart(recovered: Bool) throws {
        // Which designs lost their folders is read on the store's queue, not the server's.
        let missingDesigns = designs.missingDesigns(among: store.committed.designs.map(\.id))
        // Do not prune files on the strength of a partially recovered workspace.
        if !recovered {
            designs.removeLeftovers()
            // An agent an update left running may still be working in one.
            if pendingAdoption == nil { DesignGit.dropLeftoverMergeCopies(in: designs.directory) }
        }
        try queue.sync { try startOnQueue(missingDesigns: missingDesigns) }
        countDesignBoards()
        guard !recovered else { return }
        // Copies of design references whose agent or grant is gone (a send the app quit during).
        var kept: [AgentID: Set<UUID>] = [:]
        for agent in store.committed.agents { kept[agent.id] = Set(agent.designGrants.compactMap(\.payload)) }
        for (agent, payloads) in queue.sync(execute: { retiredDesignPayloads }) { kept[agent] = payloads }
        designReferencePayloads.prune(keeping: kept)
    }

    /// Kill every session and close the extension socket. Called when the app
    /// terminates: sessions must not outlive the app. A design deleted within its undo window is
    /// deleted for good. `awaitingRemoteListener` false is for a process that exits right after (the host): its exit closes the
    /// port, so waiting for the descriptor to close (up to `remoteListenerExitDeadline`) only delays the next host.
    public func stop(awaitingRemoteListener: Bool = true) {
        apps.stopAll()
        Task { await projects.stopMCP() }
        Task { @MainActor in orchestratorDesk = nil }
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let owned = queue.sync {
            let owned = isStarted && store.recoveryError == nil && !store.didRecover
            stopOnQueue()
            return owned
        }
        // Keep ownership until cleanup is over; a rejected instance cleans up nothing.
        if owned { designs.removeLeftovers() }
        queue.sync { releaseOwnershipOnQueue() }
        if awaitingRemoteListener { awaitRemoteListenerClosed(within: remoteListenerExitDeadline) }
    }

    // MARK: - Lifecycle (server queue)

    /// Tabs from before shells were removed: global shells (no space) and space shell
    /// workspaces (a space's layout no agent owns). Utility terminals are purged separately.
    static func shellTabIDs(in state: ShepherdState) -> Set<TabID> {
        let agentTabs = Set(state.agents.map(\.tabID))
        return Set(state.tabs.filter { $0.inspectorFor == nil && ($0.spaceID == nil || !agentTabs.contains($0.id)) }.map(\.id))
    }

    /// The pane an agent's own pi runs in, for a layout that holds its thread: the agent's
    /// recorded pane, else the layout's leaf that names the agent.
    private static func threadPane(of tab: Tab, in state: ShepherdState) -> PaneID? {
        let agent = state.agents.first { $0.tabID == tab.id }
        if let paneID = agent?.paneID, tab.layout.contains(paneID) { return paneID }
        return tab.layout.leaves.first { $0.agentID != nil }?.id
    }

    /// Whether a saved layout still has a tab of several terminals, split beside its thread, as
    /// builds from before terminals were tabs only made with Split right and Split down.
    static func hasSplitTerminals(in state: ShepherdState) -> Bool {
        state.tabs.contains { tab in
            tab.inspectorFor == nil && threadPane(of: tab, in: state)
                .map { tab.layout.hasSplitTerminals(besideThread: $0) } == true
        }
    }

    /// Flattens every such layout into one tab per terminal, oldest first, each keeping its
    /// session, folder and title, and the thread first (`PaneNode.flatteningTerminals`).
    static func flattenSplitTerminals(_ state: inout ShepherdState) {
        for index in state.tabs.indices {
            let tab = state.tabs[index]
            guard tab.inspectorFor == nil, let thread = threadPane(of: tab, in: state) else { continue }
            state.tabs[index].layout = tab.layout.flatteningTerminals(besideThread: thread)
        }
    }

    /// Automation run agents from the previous app run: every agent in the reserved hidden
    /// space (runs only ever live there) plus any agent an automation still points at. Runs are
    /// ephemeral; enabled automations start fresh ones after adoption. Keeping the old agents
    /// relaunched their pi on every start and piled up one per launch.
    static func automationRunAgentIDs(in state: ShepherdState) -> Set<AgentID> {
        // The designs space is hidden too, but its agents last (`settleDesignAgents`).
        // A triggered run's thread (`automationOrigin`) is an ordinary thread and outlives a relaunch.
        let hiddenSpaces = Set(state.spaces.filter(\.holdsAutomations).map(\.id))
        return Set(state.agents.filter { hiddenSpaces.contains($0.spaceID) && $0.automationOrigin == nil }.map(\.id))
            .union(state.automations.compactMap(\.agentID))
    }

    /// Agents working without a person: automation runs, including triggered run threads that
    /// outlive a relaunch. They get the unattended message policy and never auto-recover.
    static func unattendedAgentIDs(in state: ShepherdState) -> Set<AgentID> {
        automationRunAgentIDs(in: state).union(state.agents.filter { $0.automationOrigin != nil }.map(\.id))
    }

    /// Whether startup must forget designs whose folders are gone, or clear references between
    /// designs and agents that no longer exist (`removedAgents`: those startup drops anyway).
    static func designsNeedReconciling(in state: ShepherdState, missing: Set<DesignID>, removedAgents: Set<AgentID>) -> Bool {
        let designs = Set(state.designs.map(\.id)).subtracting(missing)
        let agents = Set(state.agents.map(\.id)).subtracting(removedAgents)
        return !missing.isEmpty
            || state.agents.contains { $0.designID.map { !designs.contains($0) } == true }
            || state.designs.contains { $0.agentID.map { !agents.contains($0) } == true }
            || state.hasStaleDesignGrants
    }

    /// Forgets designs whose folders are gone, with the agents that drew them (a design's chat
    /// never becomes a thread), and clears a design's agent that no longer exists: opening such a
    /// design starts a fresh agent.
    static func reconcileDesigns(_ state: inout ShepherdState, missing: Set<DesignID>) {
        state.designs.removeAll { missing.contains($0.id) }
        let designs = Set(state.designs.map(\.id))
        let drawers = Set(state.agents.filter { $0.designID.map { !designs.contains($0) } == true }.map(\.id))
        if !drawers.isEmpty {
            let tabs = Set(state.agents.filter { drawers.contains($0.id) }.map(\.tabID))
            state.agents.removeAll { drawers.contains($0.id) }
            state.tabs.removeAll { tabs.contains($0.id) || $0.inspectorFor.map(drawers.contains) == true }
        }
        let agents = Set(state.agents.map(\.id))
        for i in state.designs.indices where state.designs[i].agentID.map({ !agents.contains($0) }) == true {
            state.designs[i].agentID = nil
        }
        // A design agent's grants, and grants from before copies were kept, go; a thread's copy
        // of a design that is gone stays with the message that sent it.
        state.dropStaleDesignGrants()
    }

    /// Whether startup must move design agents into the reserved designs space, or drop agents
    /// that space holds for designs that are gone (after `reconcileDesigns`).
    static func designAgentsNeedSettling(in state: ShepherdState, missing: Set<DesignID>) -> Bool {
        var reconciled = state
        reconcileDesigns(&reconciled, missing: missing)
        var settled = reconciled
        settleDesignAgents(&settled)
        return settled != reconciled
    }

    /// Designs stand alone (the user's decision, 2026-09-26): every design's agent lives in the
    /// reserved designs space, made when first needed. A design agent an older state.json kept in
    /// a user space moves there with its layout, keeping its working directory (its pi session is
    /// filed under it). An agent the designs space holds for no design is dropped with its
    /// layout: it has nothing to draw and no row to reach it by. Design agents otherwise last
    /// across launches, unlike automation runs.
    static func settleDesignAgents(_ state: inout ShepherdState) {
        let designs = Set(state.designs.map(\.id))
        let designSpace = state.designsSpace?.id
        let misplaced = state.agents.filter { agent in
            agent.designID.map(designs.contains) == true && agent.spaceID != designSpace
        }
        let orphans = Set(state.agents.filter { agent in
            agent.spaceID == designSpace && agent.designID.map(designs.contains) != true
        }.map(\.id))
        guard !misplaced.isEmpty || !orphans.isEmpty else { return }
        if !orphans.isEmpty {
            let orphanTabs = Set(state.agents.filter { orphans.contains($0.id) }.map(\.tabID))
            state.agents.removeAll { orphans.contains($0.id) }
            state.tabs.removeAll { orphanTabs.contains($0.id) || $0.inspectorFor.map(orphans.contains) == true }
            for i in state.designs.indices where state.designs[i].agentID.map(orphans.contains) == true {
                state.designs[i].agentID = nil
            }
            for i in state.automations.indices where state.automations[i].agentID.map(orphans.contains) == true {
                state.automations[i].agentID = nil
            }
        }
        guard !misplaced.isEmpty else { return }
        let space: SpaceID
        if let designSpace {
            space = designSpace
        } else {
            let made = Space.designs()
            state.spaces.append(made)
            space = made.id
        }
        let moved = Set(misplaced.map(\.id))
        let movedTabs = Set(misplaced.map(\.tabID))
        for i in state.agents.indices where moved.contains(state.agents[i].id) {
            state.agents[i].spaceID = space
        }
        for i in state.tabs.indices where movedTabs.contains(state.tabs[i].id) || state.tabs[i].inspectorFor.map(moved.contains) == true {
            state.tabs[i].spaceID = space
        }
    }

    private func startOnQueue(missingDesigns: Set<DesignID> = []) throws {
        // What was running still is: nothing died with the last build, so nothing is settled, closed or interrupted here.
        guard pendingAdoption == nil else { return }
        // No turn outlives the host that ran it; a finished one stays done (the sidebar's Done).
        let stale = store.state.agents.filter { $0.status == .working || $0.status == .blocked }.map(\.id)
        let deadInspectors = store.state.tabs.contains { $0.inspectorFor != nil }
        let deadReviews = store.state.tabs.contains { tab in
            tab.layout.leaves.contains { $0.isReview == true }
        }
        let staleRuns = store.state.automations.contains { $0.agentID != nil }
        let splitTerminals = Self.hasSplitTerminals(in: store.state)
        let shellTabs = Self.shellTabIDs(in: store.state)
        let runAgents = Self.automationRunAgentIDs(in: store.state)
        let staleDesigns = Self.designsNeedReconciling(in: store.state, missing: missingDesigns, removedAgents: runAgents)
            || Self.designAgentsNeedSettling(in: store.state, missing: missingDesigns)
        // A restart pauses a working goal (the harness does, when its thread next starts), so the mark says so now.
        let goalsOff = goalsSetOff
        func restored(_ goal: String?) -> String? {
            if goalsOff { return nil }
            return goal == NativeGoalState.working.rawValue || goal == NativeGoalState.checking.rawValue ? NativeGoalState.paused.rawValue : goal
        }
        // A goal that waited on the person still does: it reads Needs you before its thread is opened.
        func waits(_ agent: Agent) -> Bool { restored(agent.goalState) == NativeGoalState.needsYou.rawValue && agent.movedTo == nil }
        // So does a question its harness still holds (`Agent.keptQuestion`).
        func asks(_ agent: Agent) -> Bool { agent.keptQuestion != nil && agent.engine == .muse && agent.movedTo == nil }
        let staleGoals = store.state.agents.contains { restored($0.goalState) != $0.goalState || waits($0) || asks($0) }
        let staleReviews = store.state.agents.contains { agent in
            agent.orchestrator?.work.contains {
                $0.reviewMark?.action == .readyToMerge || $0.reviewSending != nil || $0.reviewWrite != nil || $0.reviewOperations != nil
            } == true
        }
        if staleReviews || staleGoals || !stale.isEmpty || deadInspectors || deadReviews || splitTerminals || staleRuns || !shellTabs.isEmpty
            || !runAgents.isEmpty || staleDesigns || !store.state.projects.isEmpty || !store.state.projectExecutions.isEmpty
            || store.state.agents.contains(where: { $0.coordinatorFor != nil }) {
            var restartWakes = Set<ProjectID>()
            do {
                try store.reconcileStartup { state in
                    for id in stale {
                        if let i = state.agents.firstIndex(where: { $0.id == id }) {
                            state.agents[i].status = .idle
                        }
                    }
                    for i in state.agents.indices {
                        if staleReviews, var lead = state.agents[i].orchestrator {
                            lead.recoverInterruptedReviews(at: Date(), existingThreads: Set(state.agents.map(\.id)))
                            for item in lead.work where item.reviewMark?.action == .readyToMerge {
                                if let thread = item.threadID { lead.lookupUnavailable(thread) }
                            }
                            state.agents[i].orchestrator = lead
                        }
                        state.agents[i].goalState = restored(state.agents[i].goalState)
                        if asks(state.agents[i]) {
                            state.agents[i].status = .blocked
                            state.agents[i].waitingOn = state.agents[i].keptQuestion
                        }
                        guard waits(state.agents[i]) else { state.agents[i].goalWaitingOn = nil; continue }
                        state.agents[i].status = .blocked
                        state.agents[i].waitingOn = state.agents[i].goalWaitingOn
                            ?? NativeGoal(id: "", text: "", state: .needsYou).metaLabel
                    }
                    // Inspector tabs are session-scoped UI: their viewer
                    // processes died with the previous run, so restoring
                    // them would show empty shells.
                    state.tabs.removeAll { $0.inspectorFor != nil }
                    // Global shells and space shell workspaces were removed from Shepherd;
                    // their layouts (and the sessions they would respawn) go.
                    state.tabs.removeAll { shellTabs.contains($0.id) }
                    // Review panes are session-scoped UI: their native viewer
                    // died with the previous run, so remove them from each
                    // layout. A lone review leaf keeps the tab usable.
                    for i in state.tabs.indices {
                        var layout = state.tabs[i].layout
                        let reviewIDs = layout.leaves.filter { $0.isReview == true }.map(\.id)
                        for paneID in reviewIDs {
                            if let closed = layout.closing(pane: paneID) {
                                layout = closed
                            } else {
                                layout = layout.updatingLeaf(paneID) { $0.isReview = nil }
                            }
                        }
                        state.tabs[i].layout = layout
                    }
                    // Terminals are tabs only: a layout that split them beside the thread
                    // becomes one tab each, keeping every terminal's folder and title.
                    Self.flattenSplitTerminals(&state)
                    // Automation runs died with the previous app run; enabled
                    // ones restart through the GUI after adoption. Their agents and layouts go.
                    let runTabs = Set(state.agents.filter { runAgents.contains($0.id) }.map(\.tabID))
                    state.agents.removeAll { runAgents.contains($0.id) }
                    state.tabs.removeAll { runTabs.contains($0.id) || $0.inspectorFor.map(runAgents.contains) == true }
                    for i in state.automations.indices {
                        state.automations[i].agentID = nil
                    }
                    Self.reconcileDesigns(&state, missing: missingDesigns)
                    Self.settleDesignAgents(&state)
                    let orphanCoordinators = state.agents.filter { agent in
                        agent.coordinatorFor.map { id in !state.projects.contains { $0.id == id } } == true
                    }
                    let orphanIDs = Set(orphanCoordinators.map(\.id)), orphanTabs = Set(orphanCoordinators.map(\.tabID))
                    state.agents.removeAll { orphanIDs.contains($0.id) }
                    state.tabs.removeAll { orphanTabs.contains($0.id) || $0.inspectorFor.map(orphanIDs.contains) == true }
                    for i in state.projectExecutions.indices where state.projectExecutions[i].phase.active {
                        state.projectExecutions[i].phase = .unknown
                        state.projectExecutions[i].revision += 1
                        state.projectExecutions[i].outcome = "Executor restarted; no work was resumed or replayed."
                    }
                    for i in state.projects.indices {
                        var counted = Set<ProjectTaskID>(), requeued = false
                        let staleCoordinator = state.projects[i].coordinatorAgentID.map { id in
                            !state.agents.contains { $0.id == id }
                        } ?? false
                        // A restart never pauses a Project, and a Project the person paused stays paused. It resumes no work on
                        // its own except one thing: a running Project whose local worker turn, or whose coordinator's review of a
                        // worker event, the restart cut off wakes its coordinator with that event (`wakeProjectsInterruptedByRestart`).
                        if staleCoordinator || state.projects[i].interruptPending
                            || state.projects[i].tasks.contains(where: { $0.phase.occupiesSlot || $0.pendingAnswer?.phase == .queued || $0.pendingAnswer?.phase == .delivering })
                            || state.projects[i].messages.contains(where: { $0.phase == .delivering }) {
                            if staleCoordinator { state.projects[i].coordinatorAgentID = nil }
                            state.projects[i].revision += 1
                        }
                        state.projects[i].interruptPending = false
                        for t in state.projects[i].tasks.indices where state.projects[i].tasks[t].phase.occupiesSlot {
                            // A local thread's pi died with the app, so it is not running: it settles as interrupted, frees its
                            // slot, and can be followed up. Another host's thread may still run there; its receipt reconciles it.
                            if state.projects[i].tasks[t].executionAssignment == nil {
                                state.projects[i].tasks[t].phase = .settled
                                state.projects[i].tasks[t].settledAt = Date().timeIntervalSince1970 * 1000
                                state.projects[i].tasks[t].question = nil
                                state.projects[i].tasks[t].error = "Interrupted when Shepherd quit. Its conversation is as it was; follow up to continue."
                                let count = (state.projects[i].tasks[t].restartInterruptions ?? 0) + 1
                                state.projects[i].tasks[t].restartInterruptions = count
                                counted.insert(state.projects[i].tasks[t].id)
                                state.projects[i].tasks[t].revision += 1
                                // The coordinator hears of it like any other stop: a durable, once-only worker event.
                                let task = state.projects[i].tasks[t]
                                Self.appendProjectEvent(&state.projects[i], source: .init(kind: .settled, taskID: task.id, operationID: task.operationID,
                                    workerAgentID: task.workerAgentID, sessionID: task.workerSessionID),
                                    data: "{\"hostEvent\":\"turn interrupted by a Shepherd restart; its conversation is intact\",\"consecutiveInterruptions\":\(count)}")
                                if !state.projects[i].paused, count <= ProjectTask.restartWakeLimit { restartWakes.insert(state.projects[i].id) }
                                continue
                            } else {
                                state.projects[i].tasks[t].phase = .unknown
                            }
                            state.projects[i].tasks[t].revision += 1
                        }
                        for t in state.projects[i].tasks.indices where state.projects[i].tasks[t].pendingAnswer?.phase == .queued || state.projects[i].tasks[t].pendingAnswer?.phase == .delivering {
                            state.projects[i].tasks[t].pendingAnswer?.phase = .unknown
                        }
                        for m in state.projects[i].messages.indices {
                            let message = state.projects[i].messages[m]
                            // A worker event whose coordinator turn the restart cut off (in flight, of unknown outcome, or started and
                            // unsettled) goes back in the queue under a fresh native delivery, so the coordinator reviews it once more.
                            // The cut-off delivery stays hidden from the conversation; an event already acted on is spent without a
                            // turn when it comes up (`projectEventIsSpent`). A person's message is never resent.
                            guard message.isWakeup, message.phase == .delivering || message.phase == .unknown
                                    || message.phase == .delivered && message.coordinatorTurnOpen == true else {
                                if message.phase == .delivering { state.projects[i].messages[m].phase = .unknown }
                                continue
                            }
                            if let old = message.nativeDeliveryID { state.projects[i].retiredWakeups.append(old) }
                            state.projects[i].messages[m].phase = .queued
                            state.projects[i].messages[m].nativeDeliveryID = UUID()
                            state.projects[i].messages[m].coordinatorTurnOpen = nil
                            state.projects[i].messages[m].failureDetail = nil
                            requeued = true
                            // A reminder whose delivery the restart cut off wakes the coordinator once more, like an event.
                            guard let source = message.source else {
                                if !state.projects[i].paused, !Self.projectEventIsSpent(message, in: state.projects[i]) { restartWakes.insert(state.projects[i].id) }
                                continue
                            }
                            guard !Self.projectEventIsSpent(message, in: state.projects[i]),
                                  let t = state.projects[i].tasks.firstIndex(where: { $0.id == source.taskID }) else { continue }
                            if counted.insert(source.taskID).inserted {
                                state.projects[i].tasks[t].restartInterruptions = (state.projects[i].tasks[t].restartInterruptions ?? 0) + 1
                                state.projects[i].tasks[t].revision += 1
                            }
                            if !state.projects[i].paused, (state.projects[i].tasks[t].restartInterruptions ?? 0) <= ProjectTask.restartWakeLimit {
                                restartWakes.insert(state.projects[i].id)
                            }
                        }
                        if requeued {
                            state.projects[i].revision += 1
                            let excess = state.projects[i].retiredWakeups.count - 128
                            if excess > 0 { state.projects[i].retiredWakeups.removeFirst(excess) }
                        }
                    }
                }
            } catch {
                throw SessionServerError.persistFailed(String(describing: error))
            }
            projectRestartWakes = restartWakes
        }
        guard !store.didRecover else { return }
        // Runs still open died with the previous launch, their agents with them.
        // Retired Project agents and those a recovery set aside are not in the active state, but their run, recovery and
        // change history is theirs to keep.
        let inactive = retiredAgentIDs.union(store.setAsideAgentIDs())
        runLog.closeOpenRuns(keeping: Set(store.state.agents.filter { $0.automationOrigin != nil }.map(\.id)).union(inactive))
        do { try agentRecovery.prune(keeping: Set(store.state.agents.map(\.id)).union(inactive)) }
        catch { ShepherdLog.warning("Could not prune agent recovery checkpoints") }
        changes.pruneTurns(keeping: Set(store.state.agents.map(\.id)).union(inactive))
    }

    private func acceptOnQueue() {
        let fd = listenFD
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        source.setCancelHandler { close(fd) }
        acceptSource = source
        source.activate()
        ShepherdLog.info("extension socket listening on \(socketPath)")
    }

    private func acquireOwnershipOnQueue() throws {
        // The lock is still this process's: it was never let go.
        if let pendingAdoption { ownershipFD = pendingAdoption.ownership; return }
        let directory = store.url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent("server.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SessionServerError.system(call: "open ownership lock", errno: errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SessionServerError.system(call: "bind", errno: EADDRINUSE)
        }
        // Never unlink this file: contenders must lock the same inode across restarts.
        ownershipFD = fd
    }

    private func bindOnQueue() throws {
        let fm = FileManager.default
        let supportDirectory = (socketPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: supportDirectory, withIntermediateDirectories: true)
        guard chmod(supportDirectory, 0o700) == 0 else {
            throw SessionServerError.system(call: "chmod", errno: errno)
        }

        if fm.fileExists(atPath: socketPath) {
            if probeLiveSocket() {
                throw SessionServerError.system(call: "bind", errno: EADDRINUSE)
            }
            ShepherdLog.info("removing stale socket at \(socketPath)")
            unlink(socketPath)
        }

        var addr = try Self.socketAddress(for: socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SessionServerError.system(call: "socket", errno: errno) }

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            close(fd)
            throw SessionServerError.system(call: "bind", errno: err)
        }
        guard chmod(socketPath, 0o600) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw SessionServerError.system(call: "chmod", errno: err)
        }
        // At launch every pi's extensions dial in while the queue may be busy decoding
        // histories; a short backlog refused them. The kernel caps SOMAXCONN.
        guard listen(fd, SOMAXCONN) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw SessionServerError.system(call: "listen", errno: err)
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        listenFD = fd
    }

    private func stopOnQueue() {
        sleepAssertion.stop()
        iconScan?.cancel()
        iconScan = nil
        chosenSpaceIcons = nil
        sidebarIcons = nil
        // Statuses and completions are kept live only (`updateLive`): write them for the next host.
        // A deleted message's design references wait out Undo on its thread: no later host would take their grants back.
        if isStarted {
            var deleted: Set<UUID> = []
            for case .rpc(_, let thread) in sessions.values { deleted.formUnion(thread.deleted.flatMap(\.item.designPayloads)) }
            try? store.update { state in
                for index in state.agents.indices {
                    state.agents[index].designGrants.removeAll { $0.payload.map(deleted.contains) == true }
                }
            }
        }
        // A stopped host holds no links and watches no files: its fleet ends with it.
        fleet?.stop()
        fleet = nil
        pendingFleetStart = nil
        fleetRepoFinder.value = nil
        instructions.onChange = nil
        isStarted = false
        for work in projectMCPDisconnects.values { work.cancel() }
        projectMCPDisconnects.removeAll()
        pushNotifications.stop()
        logicalProjectEpoch &+= 1
        automationStarts.removeAll()
        executionPending.removeAll()
        executionWorkers.removeAll()
        executionCancelled.removeAll()
        executionSending.removeAll()
        executionLaunched.removeAll()
        executionInvoked.removeAll()
        executionInterrupts.removeAll()
        executionUnconfirmedStops.removeAll()
        executionConsumed.removeAll()
        projectPlacementReads.removeAll(); projectPlacementAgain.removeAll(); projectPlacementUnavailableSince.removeAll()
        projectPlacementExecutes.removeAll()
        projectRunStarts.removeAll(); projectRestartWakes.removeAll(); projectReminderAlarm = nil
        // A drain for an update belongs to the run that began it; the host that starts next is not draining.
        drainingForUpdate = false
        projectPumps.removeAll(); projectPumpAgain.removeAll(); projectPersistenceFailed.removeAll()
        projectInterrupts.removeAll()
        projectInterruptAcknowledged.removeAll()
        projectAnswersInFlight.removeAll()
        projectPromptInFlight.removeAll()
        projectStartedPrompts.removeAll()
        currentProjectChildScope.removeAll(); projectChildAdmitted.removeAll(); projectChildClosed.removeAll(); projectChildRecentClosed.removeAll()
        projectChildDrained.removeAll(); projectChildDraining.removeAll(); projectChildStopped.removeAll(); projectChildTakenOver.removeAll()
        pendingDesignDeletions.removeAll()
        // Every child is signalled before any is waited for, and all share one reap deadline:
        // the quit path blocks the main thread, so it must never pay 2 s per slow child.
        for session in sessions.values where session.isAlive {
            session.signalProcessGroup(SIGHUP)
            if session.pty == nil { session.signalProcessGroup(SIGKILL) }
        }
        // One short wait shared by every terminal, so shells can save their history first.
        let terminals = sessions.values.compactMap(\.pty).filter(\.isAlive)
        let grace = DispatchTime.now() + .milliseconds(300)
        while DispatchTime.now() < grace, !terminals.allSatisfy(\.childHasExited) {
            // A child cannot finish exiting while its terminal's last output is unread.
            for terminal in terminals { terminal.discardPendingOutput() }
            usleep(5_000)
        }
        for terminal in terminals { terminal.signalProcessGroup(SIGKILL) }
        let reapDeadline = DispatchTime.now() + .seconds(2)
        for session in sessions.values {
            session.thread?.startup?.finish(.cancelled)
            session.shutdown(reapDeadline: reapDeadline)
        }
        for output in outputStates.values {
            output.delivery?.cancel()
        }
        sessions.removeAll()
        diagnosticStops.removeAll()
        peerDeliveries.removeAll()
        unannouncedServable.removeAll()
        attachedSessions.removeAll()
        outputStates.removeAll()
        for client in Array(clients.values) {
            disconnect(client, reason: "server stopped")
        }
        for token in Array(agentRequests.keys) {
            finishAgentRequest(token, result: .init(text: "server stopped", code: "disconnected"))
        }
        if let acceptSource {
            acceptSource.cancel()
        } else if listenFD >= 0 {
            close(listenFD)
        }
        acceptSource = nil
        if listenFD >= 0 {
            unlink(socketPath)
            listenFD = -1
        }
        stopRemoteListenerOnQueue()
        stopLocalListenerOnQueue()
        // Where delivered messages came from is written off the queue; a relaunch reads it.
        originStore.flush()
        runLog.flush()
        loopStore.flush()
        changes.turnStore.writeThrough()
        changes.stopSweepingIndexes()
    }

    private func releaseOwnershipOnQueue() {
        if ownershipFD >= 0 {
            // A concurrent fork may still hold this open-file description until its C child
            // closes inherited descriptors. close alone leaves our flock alive in that child.
            _ = flock(ownershipFD, LOCK_UN)
            close(ownershipFD)
            ownershipFD = -1
        }
    }

    // MARK: - Native thread

    /// Answered from the agent's `RPCThreadState`, without TCP or authentication.
    /// Transport failures match RemoteHostClient.nativeThread: rejected or outcomeUnknown.
    /// Pi-level failures remain NativeThreadResult.failure. Cancellation does not undo
    /// dispatch; as with TCP, callers must ignore stale responses and never auto-retry.
    public func nativeThread(agentID: AgentID, request: NativeThreadRequest) async throws -> NativeThreadResult {
        guard let sent = request.designReferences, !sent.isEmpty else {
            return try await dispatchNativeThread(agentID: agentID, request: request)
        }
        // Design references: resolved at the version each pins and kept with the message, fenced
        // from what the host read, never from what was sent; the agent may read those copies once
        // they go.
        let references = try sent.map { record -> DesignReference in
            guard let reference = record.reference else {
                throw RemoteHostClientError.rejected(code: "invalid_reference", message: DesignReferenceError.invalid(record.ref).message)
            }
            return reference
        }
        let kept: [SentDesignReference]
        do {
            kept = try await captureDesignReferences(references, for: agentID)
        } catch let error as DesignReferenceError {
            throw RemoteHostClientError.rejected(code: error.code, message: error.message)
        }
        do {
            try await grantDesignReferences(kept.map(\.grant), to: agentID, withholding: true)
        } catch {
            await releaseSendingDesignPayloads(kept.map(\.payload.id), of: agentID)
            await designReferencePayloads.remove(agentID: agentID, payloads: kept.map(\.payload.id))
            if let error = error as? DesignReferenceError { throw RemoteHostClientError.rejected(code: error.code, message: error.message) }
            throw error
        }
        let payloads = kept.map(\.payload.id)
        do {
            let result = try await dispatchNativeThread(agentID: agentID, request: request.withDesignReferences(kept.map(\.record)))
            await releaseSendingDesignPayloads(payloads, of: agentID)
            if case .failure = result { await withdrawDesignReferences(payloads, from: agentID) }
            return result
        } catch {
            await releaseSendingDesignPayloads(payloads, of: agentID)
            await withdrawDesignReferences(payloads, from: agentID)
            throw error
        }
    }

    /// An internal model switch whose owner must still be authorized when the server queue admits it and when the
    /// RPC thread starts the setting request. Orchestrator fallback moves use this path so a queued Stop cannot race it.
    func nativeThreadAuthorized(agentID: AgentID, request: NativeThreadRequest,
                                expectedTurnSequence: Int? = nil,
                                authorization: @escaping @Sendable () -> Bool) async throws -> NativeThreadResult {
        try await dispatchNativeThread(agentID: agentID, request: request,
                                       expectedTurnSequence: expectedTurnSequence,
                                       transportAuthorization: authorization)
    }

    /// A send's copies are past the thread's `send` (or never got there): nothing on their way
    /// withholds them any more; a queued message still does.
    private func releaseSendingDesignPayloads(_ payloads: [UUID], of agentID: AgentID) async {
        await enqueueValue { self.rpcThread(forAgent: agentID)?.sendingDesignPayloads.subtract(payloads) }
    }

    /// Server queue: `agent` as design_get and design_note may read it: without the grants of
    /// copies its thread holds back (a send on its way, or a message waiting in the queue).
    private func readableGrants(_ agent: Agent) -> Agent {
        guard let withheld = rpcThread(forAgent: agent.id)?.withheldDesignPayloads, !withheld.isEmpty else { return agent }
        var agent = agent
        agent.designGrants.removeAll { $0.payload.map(withheld.contains) == true }
        return agent
    }

    private func dispatchNativeThread(agentID: AgentID, request: NativeThreadRequest,
                                      expectedTurnSequence: Int? = nil,
                                      transportAuthorization: @escaping @Sendable () -> Bool = { true }) async throws -> NativeThreadResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                // Include the same envelope budget as TCP, excluding NDJSON's newline. A snapshot
                // request carries no user payload, and streaming clients poll it often.
                let bytes: Int
                if case .snapshot = request {
                    bytes = 0
                } else {
                    bytes = (try? NDJSON.encode(RemoteRequest.nativeThread(id: 0, agentID: agentID, request: request)).count - 1) ?? Int.max
                }
                self.dispatchNativeThread(agentID: agentID, request: request, requestBytes: bytes,
                                           expectedTurnSequence: expectedTurnSequence,
                                           transportAuthorization: transportAuthorization) { outcome in
                    self.hopToMain {
                        switch outcome {
                        case .result(let result): continuation.resume(returning: result)
                        case .failure("outcome_unknown", let message):
                            continuation.resume(throwing: RemoteHostClientError.outcomeUnknown(message: message))
                        case .failure(let code, let message):
                            continuation.resume(throwing: RemoteHostClientError.rejected(code: code, message: message))
                        }
                    }
                }
            }
        }
    }

    /// Server queue: `outcome` with `native_starting` turned into `native_stalled` when the agent's pi is stuck rather than slow
    /// (`StartProgress`): its pi uses no CPU, or no pi has come for it for a while.
    private func stallMarked(_ outcome: NativeOutcome, agentID: AgentID) -> NativeOutcome {
        let message: String
        switch outcome {
        case .failure(let code, let text) where code == NativeThreadCode.starting: message = text
        case .result(.failure(let code, let text)) where code == NativeThreadCode.starting: message = text
        default: return outcome
        }
        let stalled: Bool
        let agent = store.state.agents.first { $0.id == agentID }
        let leaf = agent.flatMap { agent in
            agent.paneID.flatMap { paneID in store.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: paneID) }
        }
        if let sessionID = leaf?.sessionID, let session = sessions[sessionID], session.isAlive {
            askedWithoutPi[agentID] = nil
            if case .rpc(let rpc, let thread) = session {
                stalled = thread.startStalled(pid: rpc.processIdentifier, limits: startStallLimits)
            } else {
                stalled = false
            }
        } else {
            let since = askedWithoutPi[agentID] ?? .now
            askedWithoutPi[agentID] = since
            stalled = StartProgress.stalledWithoutPi(since: since, now: .now, limits: startStallLimits)
        }
        guard stalled else { return outcome }
        if case .failure = outcome { return .failure(code: NativeThreadCode.stalled, message: message) }
        return .result(.failure(code: NativeThreadCode.stalled, message: message))
    }

    /// Queue-owned dispatch shared by local and authenticated TCP callers. The thread state
    /// checks pi's current session/generation; persisted agent session IDs may lag /resume.
    ///
    /// An agent whose pane has no pi yet is starting, not gone: the app binds a freshly spawned
    /// pi only after the agent is in state (and respawns a restored agent's pi when its pane
    /// mounts), and clients poll from the moment the agent appears.
    ///
    /// `olderClient`: a remote client whose `hello` did not say it reads the host's queue.
    private func dispatchNativeThread(
        agentID: AgentID,
        request: NativeThreadRequest,
        requestBytes: Int,
        olderClient: Bool = false,
        startupDialogs: Bool = true,
        previews: Bool = false,
        previewLevel: Bool = true,
        stalls: Bool = false,
        readsGoalReady: Bool = true,
        expectedTurnSequence: Int? = nil,
        transportAuthorization: @escaping () -> Bool = { true },
        completion reply: @escaping (NativeOutcome) -> Void
    ) {
        // A client that can't decode a Ready goal gets none in its snapshots.
        let answer: (NativeOutcome) -> Void = readsGoalReady ? reply : { outcome in
            guard case .result(.snapshot(var snapshot)) = outcome, snapshot.goal?.state == .ready else { return reply(outcome) }
            snapshot.goal = nil
            reply(.result(.snapshot(value: snapshot)))
        }
        // A client that reads `native_stalled` hears it in place of `native_starting` for a pi that is stuck.
        let completion: (NativeOutcome) -> Void = stalls ? { [weak self] outcome in
            answer(self?.stallMarked(outcome, agentID: agentID) ?? outcome)
        } : answer
        let unavailable = { (message: String) in completion(.failure(code: NativeThreadCode.unavailable, message: message)) }
        let authorized: @Sendable () -> Bool = { [weak self] in
            guard transportAuthorization(), let self else { return false }
            guard let expectedTurnSequence else { return true }
            return self.rpcThread(forAgent: agentID)?.turnSequence == expectedTurnSequence
        }
        guard authorized() else {
            completion(.result(.failure(code: "send_cancelled", message: "The work changed before the thread could switch models.")))
            return
        }
        if hostUpdateReserved {
            switch request {
            case .snapshot, .transcriptSnapshot, .image, .questionPreview, .subagentTranscript, .backgroundOutput, .abort: break
            default:
                completion(.result(.failure(code: "host_updating", message: "Host update in progress. Try again after reconnecting.")))
                return
            }
        }
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else {
            unavailable("The agent no longer exists.")
            return
        }
        guard !movingThreads.contains(agentID) else {
            completion(.failure(code: "thread_moving", message: "This thread is moving to another space. Try again when it finishes."))
            return
        }
        // A model on another harness moves the thread there (`SessionServer+HarnessSwitch`).
        guard let request = routeHarnessChange(request, agent: agent, authorization: authorized,
                                               reply: { completion(.result($0)) }) else { return }
        if queuePausedExecutionAnswer(agentID: agentID, request: request, completion: { completion(.result($0)) }) { return }
        if queuePausedProjectAnswer(agentID: agentID, request: request, completion: { completion(.result($0)) }) { return }
        // Stop on the coordinator ends its current turn only; the Project keeps running (only Pause pauses it).
        if agent.coordinatorFor != nil {
            switch request {
            case .send, .retry, .compact, .subagentCommand, .goal, .queue:
                completion(.failure(code: "project_control", message: "Use the revision-checked Project controls for coordinated messages."))
                return
            default: break
            }
        }
        guard let tab = store.state.tabs.first(where: { $0.id == agent.tabID }),
              let paneID = agent.paneID, let leaf = tab.layout.leaf(withID: paneID) else {
            unavailable("The agent has no thread.")
            return
        }
        // A stale preview must never start an idle agent.
        if case .questionPreview = request, leaf.sessionID.flatMap({ sessions[$0] })?.isAlive != true {
            unavailable("The question is no longer open.")
            return
        }
        if case .transcriptSnapshot(let expectedSessionID, let beforeEntryID) = request {
            serveTranscriptSnapshot(agent: agent, leaf: leaf, expectedSessionID: expectedSessionID,
                                    beforeEntryID: beforeEntryID, authorized: authorized, completion: completion)
            return
        }
        // Why it didn't start couldn't be saved on its pane: it says so all the same, and holds nothing sent to it.
        if let problem = unboundStarts[agentID], leaf.sessionID.flatMap({ sessions[$0] })?.isAlive != true {
            if case .snapshot = request {
                if previews {
                    servePreviewSnapshot(agent: agent, cwd: leaf.cwd, startProblem: problem, findsLevel: previewLevel, completion: completion)
                } else {
                    completion(.result(.snapshot(value: Self.startProblemSnapshot(problem, piSessionID: agent.effectivePiSessionID))))
                }
            } else {
                unavailable("The agent stopped before it started.")
            }
            return
        }
        // A pi that stopped, before it served or on its own after: its agent waits, and says why (or
        // that Retry is starting it again).
        if let sessionID = leaf.sessionID, let kept = keptStarts[sessionID], sessions[sessionID]?.isAlive != true {
            if !kept.retrying, var problem = kept.problem {
                // The card reviews what Retry would send: its identity goes back with the Retry.
                problem.heldOpening = heldIdentity(sessionID)
                // A message to a thread that resumes on one starts it again, and waits for it as one sent to a
                // thread not yet started does.
                if problem.resumesOnSend == true, onNativeThreadDemand != nil, agent.movedTo == nil,
                   fleet?.dispatch.isMoving(agentID) != true, store.state.isOrdinaryThread(agent), authorized(),
                   case .send(_, _, let operationID, _, _, _, _, _, _) = request,
                   let item = RPCThreadState.heldItem(for: request, alone: olderClient) {
                    keptStarts[sessionID]?.retrying = true
                    startProblemCleared(kept, sessionID: sessionID)
                    waitingForPi[agentID, default: []].append(item)
                    hopToMain { [weak self] in self?.onNativeThreadDemand?(agentID) }
                    completion(.result(.accepted(operationID: operationID)))
                } else if case .snapshot = request {
                    if previews {
                        // A viewer that reads session files gets the conversation under the problem, so a
                        // fresh store does not draw an empty thread.
                        servePreviewSnapshot(agent: agent, cwd: leaf.cwd, startProblem: problem, findsLevel: previewLevel,
                                               completion: completion)
                    } else {
                        completion(.result(.snapshot(value: Self.startProblemSnapshot(problem, piSessionID: agent.effectivePiSessionID))))
                    }
                } else {
                    unavailable(problem.kind == .stopped ? "The agent stopped. Retry to start it again." : "The agent stopped before it started.")
                }
            } else {
                completion(.failure(code: NativeThreadCode.starting, message: "The agent is starting."))
            }
            return
        }
        guard let sessionID = leaf.sessionID, let session = sessions[sessionID] else {
            if let sessionID = leaf.sessionID, let code = retiredRPCSessions[sessionID] {
                unavailable(Self.exitMessage(code))
            } else if previews, case .snapshot = request {
                // A client reading many threads at once (a Home screen) must not start a pi per
                // idle agent: it gets what the session file holds, and starts pi by acting.
                servePreviewSnapshot(agent: agent, cwd: leaf.cwd, findsLevel: previewLevel, completion: completion)
            } else {
                // Project admission owns coordinator launches. A snapshot during Resume must not
                // race that launch with an ordinary pane start and pause the Project on binding failure.
                if agent.coordinatorFor == nil {
                    hopToMain { [weak self] in self?.onNativeThreadDemand?(agentID) }
                }
                // A person's message to a thread whose pi has not started yet (a saved thread opened, a new one before its pi
                // is bound) waits here and goes to the thread's pi as it is bound (`updatePaneSession`).
                if agent.coordinatorFor == nil, store.state.isOrdinaryThread(agent), authorized(),
                   case .send(_, _, let operationID, _, _, _, _, _, _) = request,
                   let item = RPCThreadState.heldItem(for: request, alone: olderClient) {
                    // Nothing would carry it: the move starts no pi here, and the other Mac never hears what waits in memory.
                    guard agent.movedTo == nil, fleet?.dispatch.isMoving(agentID) != true else {
                        completion(.failure(code: "thread_moving", message: "This thread is moving to another Mac."))
                        return
                    }
                    if !waitingForPi[agentID, default: []].contains(where: { $0.entry.id == operationID }) {
                        waitingForPi[agentID, default: []].append(item)
                    }
                    completion(.result(.accepted(operationID: operationID)))
                    return
                }
                completion(.failure(code: NativeThreadCode.starting, message: "The agent is starting."))
            }
            return
        }
        guard let thread = session.thread else {
            unavailable("The agent is not running a thread.")
            return
        }
        if !thread.turnChangesSet { thread.setTurnChanges(changes.turns(agentID: agentID)) }
        // Stop before its harness is ready: there is no turn to end, so the start ends, and its message waits for Retry.
        if case .abort(_, _, let operationID) = request, session.isAlive, thread.startup != nil, !thread.isServable, authorized() {
            startRecords[sessionID]?.requestStop(.byPerson)
            thread.startup?.finish(.cancelled)
            if case .rpc(let rpc, _) = session { rpc.kill() }
            completion(.result(.accepted(operationID: operationID)))
            return
        }
        guard session.isAlive else {
            unavailable(Self.exitMessage(session.exitCode))
            return
        }
        // Keep the image payload safeguard; ordinary text is bounded by the transport's
        // frame/input queue capacity, not a separate native-thread message limit.
        guard request.images.isEmpty || requestBytes < 12 * 1024 * 1024 else {
            completion(.failure(code: "native_limit", message: "Native request limit exceeded."))
            return
        }
        // The user's send hands a browser they took over back once the thread accepts it (a stale
        // or refused send changes nothing).
        let isSend: Bool = { if case .send = request { return true } else { return false } }()
        // Resume starts a run with no send, so it arms that run's push as a send does.
        let resumesGoal: Bool = { if case .goal(_, _, _, .resume, _, _, _) = request { return true } else { return false } }()
        refreshExecutionSpaceAuthority(before: store.state.spaces)
        let spaceAuthority = executionSpaceAuthority[agent.spaceID]
        // Standalone storage is not a Project execution destination. Bind its recovery to the
        // exact backing space instead. Recovery runs in the thread's own folder (its worktree or
        // its pane's), as a send does: a thread started in a subfolder or another checkout
        // continues where it runs, not only at its Space's root.
        let recoverySpace = store.state.spaces.first { $0.id == agent.spaceID }
        let standalone = recoverySpace?.holdsThreads == true
        let recoveryCwd: String? = agent.worktreePath ?? leaf.cwd
        let recoveryAuthority = nativeRecoveryAuthority[agentID] ?? UUID()
        if case .retry = request { nativeRecoveryAuthority[agentID] = recoveryAuthority }
        let recoveryAuthorization = { [weak self, weak thread] in
            guard let self, let thread, authorized(), spaceAuthority != nil || standalone,
                  self.nativeRecoveryAuthority[agentID] == recoveryAuthority,
                  self.executionSpaceAuthority[agent.spaceID] == spaceAuthority,
                  !standalone || self.store.state.spaces.first(where: { $0.id == agent.spaceID }) == recoverySpace,
                  let current = self.store.state.agents.first(where: { $0.id == agentID }),
                  self.store.state.isOrdinaryThread(current),
                  (!self.isProjectWorker(agentID) || self.projectChildTakenOver.contains { scope in
                      scope.workerAgentID == agentID && self.projectScopeWasTakenOver(scope)
                  }),
                  current.spaceID == agent.spaceID, current.tabID == agent.tabID, current.paneID == agent.paneID,
                  current.worktreePath == agent.worktreePath, let recoveryCwd,
                  URL(fileURLWithPath: thread.session.cwd).standardizedFileURL.path ==
                    URL(fileURLWithPath: recoveryCwd).standardizedFileURL.path,
                  !self.movingThreads.contains(agentID), self.rpcThread(forAgent: agentID) === thread,
                  self.sessions[sessionID]?.isAlive == true else { return false }
            if case .retry(_, _, _, let entryID, _) = request,
               (try? self.isResolvedProjectRecovery(agentID, entryID: entryID, thread: thread)) != false { return false }
            return true
        }
        if case .retry(_, _, _, let entryID, _) = request {
            do {
                if try isResolvedProjectRecovery(agentID, entryID: entryID, thread: thread) {
                    completion(.result(.failure(code: "task_resolved", message: "This Project assignment is resolved. Its original input cannot be recovered."))); return
                }
            } catch { completion(.result(.failure(code: "history_storage", message: "Project recovery authority could not be checked."))); return }
        }
        if case .retry(_, _, _, let entryID, _) = request, thread.isGitMergeRetry(entryID: entryID) {
            completion(.result(.failure(code: "git_merge", message: "Use Try again with agent to retry the merge."))); return
        }
        if case .retry = request, !recoveryAuthorization() {
            completion(.result(.failure(code: "recovery_scope", message: "This reply can't be continued here. Send a message to pick up where it stopped."))); return
        }
        if case .snapshot = request { logRunDisagreement(agentID: agentID, status: agent.status, thread: thread) }
        // Arm before dispatch: pi can exit before acknowledging a prompt.
        let previousPush = (thread.pushRunArmed, thread.pushAwaitingStart)
        if isSend || resumesGoal {
            thread.pushRunArmed = true
            thread.pushAwaitingStart = !thread.running
        }
        // Same-harness native picks also belong to the Project. Internal preference replay bypasses this entry point.
        let projectPick: ProjectModelPick?
        if case .setModel(_, _, _, let model) = request { projectPick = projectModelPick(agentID, model: (agent.engine ?? .pi).qualified(model)) }
        else { projectPick = nil }
        // A person's send while pi starts is held by the thread and goes once pi serves (`RPCThreadState.holdSend`).
        thread.handle(request, olderClient: olderClient, startupDialogs: startupDialogs, holdsSendsWhileStarting: true,
                      recoveryBinding: CheckpointRecoveryBinding(agentID: agentID, spaceID: agent.spaceID, tabID: agent.tabID, paneID: paneID),
                      recoveryAuthorization: recoveryAuthorization, inputAuthorization: { [weak self, weak thread] in
                          guard let self, let thread, authorized(), self.isStarted,
                                self.rpcThread(forAgent: agentID) === thread,
                                !self.movingThreads.contains(agentID), self.sessions[sessionID]?.isAlive == true,
                                let current = self.store.state.agents.first(where: { $0.id == agentID }) else { return false }
                          if case .questionPreview(let query) = request,
                             let raw = thread.dialogs.first?.pictures?.first(where: { $0.previewToken == query.token })?.design {
                              let id = DesignID(rawValue: raw)
                              let ownsDesign = current.designID == id
                              guard self.store.state.designs.contains(where: { $0.id == id && (ownsDesign || !$0.buildsSystem) }),
                                    ownsDesign || (self.designsServed && self.isOrdinaryDesignToolUser(current)) else { return false }
                          }
                          return current.spaceID == agent.spaceID && current.tabID == agent.tabID && current.paneID == paneID
                              && current.worktreePath == agent.worktreePath
                              && self.executionSpaceAuthority[agent.spaceID] == spaceAuthority
                              && self.store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID)?.cwd == leaf.cwd
                      }) { [weak self] result in
            if isSend || resumesGoal, case .failure = result, self?.sessions[sessionID]?.isAlive == true {
                thread.pushRunArmed = previousPush.0
                thread.pushAwaitingStart = previousPush.1
            }
            if isSend, case .accepted = result {
                self?.noteAgentSend(agentID)
                self?.hopToMain { [weak self] in self?.onUserMessage?(agentID) }
                self?.pushToBrowserOwner(agentID, .handBack(agentID: agentID))
            }
            if case .retry = request, case .accepted = result { self?.noteAgentSend(agentID) }
            if let self, let projectPick, case .accepted = result {
                Task {
                    do {
                        try await self.saveProjectModelPick(projectPick)
                        self.queue.async { completion(.result(result)) }
                    } catch {
                        self.queue.async { completion(.result(.failure(code: "project_model", message: "Could not save the Project's model: \(error)"))) }
                    }
                }
                return
            }
            completion(.result(result))
            if case .queue = request, case .accepted = result { self?.projectRuntimeReady(agentID: agentID) }
        }
    }

    /// A copy reads the saved branch, not the engine's compacted context. Resolve the source on
    /// the server queue and keep file I/O off it, as for a preview.
    private func serveTranscriptSnapshot(agent: Agent, leaf: LeafPane, expectedSessionID: String?, beforeEntryID: String?,
                                         authorized: @escaping () -> Bool, completion: @escaping (NativeOutcome) -> Void) {
        let thread = leaf.sessionID.flatMap { sessions[$0] }.flatMap { $0.isAlive ? $0.thread : nil }
        if thread?.isServable == false {
            completion(.result(.failure(code: NativeThreadCode.starting, message: "The thread is still loading. Try copying it again when it’s ready.")))
            return
        }
        let sessionID = thread?.piSessionID ?? agent.effectivePiSessionID
        let stale = NativeOutcome.result(.failure(code: "stale_session", message: "The transcript changed. Nothing was copied."))
        guard expectedSessionID == nil || expectedSessionID == sessionID else { completion(stale); return }
        let root = pi.sessionsRoot, origins = originStore
        let harness = agent.engine.flatMap { harnesses[$0] }
        DispatchQueue.global(qos: .userInitiated).async {
            // The recorded folder, gone or not: the conversation is kept under its name.
            let cwd = (leaf.cwd as NSString).expandingTildeInPath
            let result = if let harness {
                KestrelSessionFile.transcriptSnapshot(transcript: harness.transcript(sessionID: sessionID, cwd: cwd),
                                                      sessionID: sessionID, beforeEntryID: beforeEntryID, origins: origins)
            } else {
                PiSessionFile.transcriptSnapshot(file: PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root),
                                                 sessionID: sessionID, beforeEntryID: beforeEntryID, origins: origins)
            }
            self.queue.async {
                guard authorized(), !self.movingThreads.contains(agent.id),
                      let current = self.store.state.agents.first(where: { $0.id == agent.id }),
                      current.tabID == agent.tabID, current.paneID == agent.paneID,
                      let paneID = current.paneID,
                      self.store.state.tabs.first(where: { $0.id == current.tabID })?.layout.leaf(withID: paneID) == leaf,
                      (leaf.sessionID.flatMap { self.sessions[$0] }.flatMap { $0.isAlive ? $0.thread?.piSessionID : nil }
                        ?? current.effectivePiSessionID) == sessionID else {
                    completion(stale)
                    return
                }
                completion(.result(result))
            }
        }
    }

    /// Server queue: answers a snapshot for an agent whose pi is not running from pi's session file
    /// (`PiSessionPreview`), read off the queue; an agent with no file yet gets an empty thread.
    /// Marked `preview` with no actions: nothing a client can do with it reaches pi (`RemoteProtocol.nativeThreadPreviewCapability`).
    /// `startProblem`: why pi is not running, for an agent whose pi stopped (`keptStarts`); the client shows it under the history.
    /// `findsLevel`: false for a reader that draws no thinking level (`PiSessionPreview.snapshot`).
    private func servePreviewSnapshot(agent: Agent, cwd: String, startProblem: NativeStartProblem? = nil, findsLevel: Bool = true,
                                      completion: @escaping (NativeOutcome) -> Void) {
        let sessionID = agent.effectivePiSessionID
        let root = pi.sessionsRoot
        let origins = originStore
        let model = agent.model, thinking = agent.thinkingLevel?.rawValue
        // Another harness's thread is read from its own files (`KestrelSessionFile`).
        let harness = agent.engine.flatMap { harnesses[$0] }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let saved = if let harness {
                KestrelSessionFile.preview(transcript: harness.transcript(sessionID: sessionID, cwd: AgentLaunch.resolvedCwd(cwd)),
                                           sessionID: sessionID, model: model, thinking: thinking, originStore: origins)
            } else {
                PiSessionPreview.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                    .flatMap { PiSessionPreview.snapshot(file: $0, sessionID: sessionID, originStore: origins, findsLevel: findsLevel) }
            }
            var snapshot = saved ?? PiSessionPreview.empty(sessionID: sessionID, model: model, thinking: thinking)
            snapshot.preview = true
            snapshot.supportedActions = []
            snapshot.startProblem = startProblem
            self?.queue.async { completion(.result(.snapshot(value: snapshot))) }
        }
    }

    /// What a kept start answers a snapshot with for a client that does not read previews: the
    /// problem alone, with no history and no actions, so an older client (which ignores the
    /// problem) shows a thread it cannot send to.
    static func startProblemSnapshot(_ problem: NativeStartProblem, piSessionID: String) -> NativeThreadSnapshot {
        NativeThreadSnapshot(piSessionID: piSessionID, generation: startProblemGeneration, revision: 0, running: false,
                             supportedActions: [], dialogsSupported: false, dialogs: [], messages: [], provisional: [],
                             clipped: false, runtime: "rpc", startProblem: problem)
    }

    private static func exitMessage(_ code: Int32?) -> String {
        "The agent exited (\(code.map { "code \($0)" } ?? "signal"))."
    }

    /// Membership outlives a task's active turn, including manual takeover and settlement.
    /// Executor receipts retain the assignment even when the owning host is disconnected.
    private func isResolvedProjectRecovery(_ agentID: AgentID, entryID: String, thread: RPCThreadState) throws -> Bool {
        guard !store.state.projects.isEmpty else { return false }
        let history = try ProjectHistoryStore(beside: store.url)
        for project in store.state.projects {
            guard let task = try history.taskForWorker(project, worker: agentID), task.phase == .resolved else { continue }
            // Missing historical input provenance is not permission to revive a resolved assignment.
            guard let input = thread.operationsByEntry[entryID] else { return true }
            if input == (task.nativeDeliveryID ?? task.operationID) { return true }
        }
        return false
    }

    private func isProjectWorker(_ agentID: AgentID) -> Bool { store.state.isProjectWorker(agentID) }

    /// Server queue. Writes a childCommand to the agent's children-extension connection and
    /// answers with the extension's error text (nil on success). A resume can take a few
    /// seconds while pi boots, hence the 15s ceiling.
    private func sendChildCommand(
        agentID: AgentID, runID: String, action: NativeSubagentAction, text: String?, mode: NativeThreadDelivery?,
        completion: @escaping (String?) -> Void
    ) {
        guard action == .cancel || !store.state.isProjectCoordinator(agentID) else {
            completion("A Project coordinator has no helpers; it delegates through Project threads.")
            return
        }
        guard let client = clients.values.first(where: { $0.childrenAgentID == agentID }) else {
            // A thread whose harness has no child runtime of its own: the host runs its helpers.
            if let runtime = HostChildren.runtime(for: agentID.rawValue) {
                Thread.detachNewThread { [weak self] in
                    var failure: String?
                    do { try runtime.appCommand(runID: runID, action: action, text: text, mode: mode) }
                    catch { failure = HostChildren.clip(String(describing: error), 500) }
                    self?.queue.async { completion(failure) }
                }
                return
            }
            completion("Native subagents are unavailable for this agent (children extension not connected).")
            return
        }
        nextChildCommandID += 1
        let correlation = nextChildCommandID
        childCommandPending[correlation] = (client, completion)
        let childAction: ChildCommandAction = switch action {
        case .message: .message
        case .cancel: .cancel
        case .resume: .resume
        case .pause: .pause
        case .continue: .continue
        }
        // A child has steer and follow-up; stopping it is its own action (cancel).
        reply(.childCommand(id: correlation, runID: runID, action: childAction, text: text, mode: mode == .interrupt ? .steer : mode), to: client)
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.childCommandPending.removeValue(forKey: correlation)?.completion("Subagent command timed out. Refresh before acting; do not automatically retry.")
        }
    }

    /// Starts through the parent's authenticated child connection, without a parent RPC prompt.
    private func startQueueChild(agentID: AgentID, requestID: UUID, text: String, images: [NativeImage],
                                 completion: @escaping (String?) -> Void) {
        guard !store.state.isProjectCoordinator(agentID) else {
            completion("A Project coordinator has no helpers; it delegates through Project threads.")
            return
        }
        guard let client = clients.values.first(where: { $0.childrenAgentID == agentID }) else {
            if let runtime = HostChildren.runtime(for: agentID.rawValue) {
                Thread.detachNewThread { [weak self] in
                    var failure: String?
                    do { try runtime.queueStart(requestID: requestID.uuidString, text: text, images: images) }
                    catch { failure = HostChildren.clip(String(describing: error), 500) }
                    self?.queue.async { completion(failure) }
                }
                return
            }
            completion("Native subagents are unavailable for this agent (children extension not connected).")
            return
        }
        nextChildCommandID += 1
        let id = nextChildCommandID
        childCommandPending[id] = (client, completion)
        reply(.childStart(id: id, requestID: requestID.uuidString, text: text, images: images), to: client)
        queue.asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.childCommandPending.removeValue(forKey: id)?.completion("Subagent startup timed out; outcome is unknown. Retry Run in subagent to check the same launch, or inspect the tray before deleting the message.")
        }
    }

    struct ProjectChildRefusal: Error { var code: String; var message: String }

    /// Server queue. The Project activation a helper `agentID` starts in the turn of `userTimestamp` belongs to (nil outside
    /// one), with the controller's deadline; or why none may start. For pi's children extension (`childScope`) and the
    /// host's own runtime (`HostChildren`).
    func admitProjectChild(agentID: AgentID, sessionID: String, userTimestamp: Double?)
        -> Result<(scope: ProjectChildScope?, deadline: Double?), ProjectChildRefusal> {
        guard let thread = rpcThread(forAgent: agentID), thread.piSessionID == sessionID else {
            return .failure(.init(code: "child_scope", message: "Native worker session changed."))
        }
        guard (thread.live.last(where: { $0.kind == .user })?.value.timestamp
                ?? thread.history.last(where: { $0.role == "user" })?.timestamp) == userTimestamp else {
            return .failure(.init(code: "child_scope", message: "Native user turn changed or is not yet observed. Retry from the current turn."))
        }
        // A Project worker's helpers belong to its current activation: its task settles only once they finish, and
        // pause, cancel, a deadline or a manual takeover stops them. Outside an activation (any other thread, or a
        // person's own turn in a worker's thread) helpers are the thread's own, unscoped.
        guard let scope = currentProjectChildScope[agentID] else { return .success((nil, nil)) }
        guard projectsEnabled, !projectChildClosed.contains(scope), !executionCancelled.contains(scope.key),
              store.state.projects.first(where: { $0.id == scope.key.projectID })?.paused != true else {
            return .failure(.init(code: "project_scope", message: "This Project activation is paused, cancelled or finished; it starts no more helpers."))
        }
        projectChildAdmitted.insert(scope)
        projectChildDrained.remove(scope)
        // A bounded executor assignment's controller stops the helpers at the same deadline if the host can't.
        let deadline = executionDuration.flatMap { duration in
            store.state.projectExecutions.first(where: { $0.key == scope.key }).map {
                (($0.childScopeResumedAt ?? $0.admittedAt) + duration) * 1000
            }
        }
        return .success((scope, deadline))
    }

    /// One authenticated controller connection per parent; no helper opens a new host channel.
    func commandProjectChildren(_ scope: ProjectChildScope, action: ProjectChildAction, sweepChildren: Bool? = nil, completion: @escaping (String?) -> Void) {
        if action == .stop { projectChildClosed.insert(scope) }
        let finish: (String?) -> Void = { error in
            if action == .stop, error == nil { self.projectChildStopped.insert(scope) }
            completion(error)
            self.pruneProjectChildScopes()
        }
        guard let client = clients.values.first(where: { $0.childrenAgentID == scope.workerAgentID }) else {
            // A worker whose harness has no child runtime of its own: the host's stops or waits for its helpers.
            if let runtime = HostChildren.runtime(for: scope.workerAgentID.rawValue) {
                Thread.detachNewThread { [weak self] in
                    var failure: String?
                    do { try runtime.projectChildren(scope: scope, action: action, sweep: sweepChildren == true) }
                    catch { failure = HostChildren.clip(String(describing: error), 500) }
                    self?.queue.async { finish(failure) }
                }
                return
            }
            finish(projectChildAdmitted.contains(scope) ? "Children extension disconnected; helper outcome is unknown." : nil)
            return
        }
        guard client.projectChildScopes else { completion("Children extension cannot acknowledge scoped cancellation. Restart the worker with the current extension."); return }
        nextChildCommandID += 1
        let id = nextChildCommandID
        childCommandPending[id] = (client, finish)
        reply(.projectChildren(id: id, scope: scope, action: action, sweepChildren: sweepChildren), to: client)
        queue.asyncAfter(deadline: .now() + (action == .stop ? projectChildStopBound : projectChildDrainBound)) { [weak self] in
            self?.childCommandPending.removeValue(forKey: id)?.completion(Self.projectChildAckTimedOut)
        }
    }

    // MARK: - Remote listener (server queue)

    /// Whoever waits for a stopped remote listener's descriptor to close. Touched only on the server queue.
    final class ListenerClose {
        var waiters: [() -> Void] = []
        func markClosed() {
            let pending = waiters
            waiters = []
            pending.forEach { $0() }
        }
    }

    /// Bind the TCP listener for remote Shepherd clients. Pass port 0 to bind
    /// an ephemeral port; the bound port is returned either way. A client
    /// gets in only with a token of its own (a device's, or a Mac's of the fleet)
    /// after pairing with a code; there is no token shared by every client. The
    /// listener binds all interfaces — the user's VPN is the reachability and
    /// security boundary; the tokens keep other devices on that network honest.
    /// Blocks on the server queue: for setup and tests, never the main actor (`setRemoteListener`).
    public func startRemoteListener(port: UInt16) throws -> UInt16 {
        try queue.sync { try startRemoteListenerOnQueue(port: port) }
    }

    /// Close the TCP listener and every remote client connection. Extension
    /// connections and sessions are unaffected. Blocks like `startRemoteListener`, until the port is really closed.
    public func stopRemoteListener() {
        queue.sync { stopRemoteListenerOnQueue() }
        awaitRemoteListenerClosed(within: nil)
    }

    /// Makes the remote listener `port` (0 for an ephemeral one) or, with nil, closed, without blocking the caller. Changes run one
    /// at a time in the order asked, each closing the listener and waiting for its port to be free before it binds, so the last
    /// one asked is the state that stays. `completion` runs on the main queue with the bound port (nil when closed), or why the
    /// bind failed.
    public func setRemoteListener(port: UInt16?, completion: @escaping @Sendable (Result<UInt16?, Error>) -> Void) {
        queue.async {
            self.listenerChanges.append((port, completion))
            self.runListenerChangeOnQueue()
        }
    }

    private func runListenerChangeOnQueue() {
        guard !changingListener, !listenerChanges.isEmpty else { return }
        changingListener = true
        let (port, completion) = listenerChanges.removeFirst()
        stopRemoteListenerOnQueue()
        whenRemoteListenerClosedOnQueue {
            let result = Result { try port.map { try self.startRemoteListenerOnQueue(port: $0) } }
            DispatchQueue.main.async { completion(result) }
            self.changingListener = false
            self.runListenerChangeOnQueue()
        }
    }

    /// A cancelled dispatch source closes its descriptor later, on the queue, so a port is free again only
    /// once that has happened: a stop is not finished (a relisten on the same port would find it busy) before it.
    /// Calls `body` on the queue once the stopped listener's descriptor is closed (at once when none is pending).
    /// Every caller waiting on the same listener is called.
    func whenRemoteListenerClosedOnQueue(_ body: @escaping () -> Void) {
        if let closing = remoteListenerClosing { closing.waiters.append(body) } else { body() }
    }

    /// The blocking wait for the same, for `stop` and `stopRemoteListener` (never the main thread). `within` nil waits
    /// for the close however long it takes; `stop` gives up after its deadline so a host can still exit. Whether it closed.
    @discardableResult
    func awaitRemoteListenerClosed(within limit: DispatchTimeInterval?) -> Bool {
        let closed = DispatchSemaphore(value: 0)
        queue.sync { whenRemoteListenerClosedOnQueue { closed.signal() } }
        guard let limit else { closed.wait(); return true }
        return closed.wait(timeout: .now() + limit) == .success
    }

    private func startRemoteListenerOnQueue(port: UInt16) throws -> UInt16 {
        try requireStarted()
        guard remoteListenFD < 0 else {
            throw SessionServerError.conflict("remote listener already running")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SessionServerError.system(call: "socket", errno: errno) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: loopbackNetworkingForTests ? INADDR_LOOPBACK.bigEndian : INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            close(fd)
            throw SessionServerError.system(call: "bind", errno: err)
        }
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        guard named == 0 else {
            let err = errno
            close(fd)
            throw SessionServerError.system(call: "getsockname", errno: err)
        }
        let boundPort = UInt16(bigEndian: boundAddr.sin_port)
        if loopbackNetworkingForTests {
            guard boundLen == socklen_t(MemoryLayout<sockaddr_in>.size), boundAddr.sin_family == AF_INET,
                  UInt32(bigEndian: boundAddr.sin_addr.s_addr) == INADDR_LOOPBACK,
                  boundPort != 0, port == 0 || port == boundPort else {
                close(fd)
                throw SessionServerError.conflict("remote listener did not bind the requested IPv4 loopback endpoint")
            }
        }
        guard listen(fd, SOMAXCONN) == 0 else {
            let err = errno
            close(fd)
            throw SessionServerError.system(call: "listen", errno: err)
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        remoteListenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptRemotePending(on: fd) }
        let closed = ListenerClose()
        source.setCancelHandler { [weak self] in
            close(fd)
            if self?.remoteListenerClosing === closed { self?.remoteListenerClosing = nil }
            closed.markClosed()
        }
        remoteAcceptSource = source
        remoteListenerClosed = closed
        source.activate()
        ShepherdLog.info("remote listener on port \(boundPort)")
        remoteListenPort = boundPort
        fleet?.listenerChanged(boundPort)
        return boundPort
    }

    func stopRemoteListenerOnQueue() {
        for client in Array(clients.values) where client.isRemote && !client.isLocal {
            disconnect(client, reason: "remote listener stopped")
        }
        // A suspended source never runs its cancel handler, which closes the listener.
        resumeRemoteAccept()
        remoteAcceptSource?.cancel()
        remoteAcceptSource = nil
        if let closed = remoteListenerClosed { remoteListenerClosing = closed }
        remoteListenerClosed = nil
        remoteListenFD = -1
        remoteListenPort = nil
        fleet?.listenerChanged(nil)
    }

    // MARK: - Local socket (server queue)

    /// Bind the local socket (`<support>/host.sock`, 0600) the app uses as a background host's
    /// client: the remote protocol over a unix socket, offered `local.v1`. Only this user's
    /// processes running this app's own code get past accept (`LocalPeer`), and that is all the proof
    /// they give: the `hello` token is not looked at. Off unless the host entry starts it.
    /// Blocks on the server queue: for tests, never the main actor (`listenLocal`).
    public func startLocalListener(path: String) throws {
        try queue.sync { try startLocalListenerOnQueue(path: path) }
    }

    /// `startLocalListener` that suspends instead of waiting: the host's start-up runs on the main actor, and the server
    /// queue may still hold the remote listener's bind.
    public func listenLocal(path: String) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { done.resume(with: Result { try self.startLocalListenerOnQueue(path: path) }) }
        }
    }

    private func startLocalListenerOnQueue(path: String) throws {
        try requireStarted()
        guard localAcceptSource == nil else { throw SessionServerError.conflict("local listener already running") }
        // This Mac's app reads the run log again after each change (`automationsChanged`).
        runLog.changed = { [weak self] in self?.sendToLocalApps(.automationsChanged()) }
        var addr = try Self.socketAddress(for: path)
        // Only the workspace's owner binds here, and this server holds the ownership lock: any
        // socket file left is a dead host's.
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SessionServerError.system(call: "socket", errno: errno) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, SOMAXCONN) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw SessionServerError.system(call: "bind", errno: err)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptLocalPending(on: fd) }
        source.setCancelHandler { close(fd) }
        localAcceptSource = source
        localSocketPath = path
        source.activate()
        ShepherdLog.info("local listener on \(path)")
        // Behind whoever is already waiting to be accepted.
        if pendingFleetStart != nil { queue.async { [self] in runPendingFleetStartOnQueue() } }
    }

    /// Drops the app's connections over `host.sock` and keeps listening, as a broken link does
    /// (tests).
    func dropLocalClients() {
        queue.sync { for client in Array(clients.values) where client.isLocal { disconnect(client, reason: "dropped") } }
    }

    /// Stops listening on `host.sock` and drops the app's connections, as a host that is going away does (tests).
    func stopLocalListener() {
        queue.sync { stopLocalListenerOnQueue() }
    }

    private func stopLocalListenerOnQueue() {
        for client in Array(clients.values) where client.isLocal { disconnect(client, reason: "local listener stopped") }
        localAcceptSource?.cancel()
        localAcceptSource = nil
        if let localSocketPath { unlink(localSocketPath) }
        localSocketPath = nil
    }

    private func acceptLocalPending(on listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { ShepherdLog.error("local accept failed: errno \(errno)") }
                return
            }
            guard LocalPeer.isTrusted(fd) else {
                ShepherdLog.warning("local client refused: not this app's code")
                close(fd)
                continue
            }
            Self.configureAccepted(fd)
            let client = ExtensionConnection(fd: fd, isRemote: true)
            client.isLocal = true
            startReading(client)
            ShepherdLog.info("local client connected (fd \(fd))")
        }
    }

    private func acceptRemotePending(on listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                remoteAcceptFailed(errno)
                return
            }
            let waiting = clients.values.count { $0.isRemote && !$0.isLocal && !$0.authenticated }
            guard waiting < unauthenticatedRemoteLimit else {
                // Said once until there is room again, so a flood cannot rotate the log.
                if !loggedUnauthenticatedLimit {
                    loggedUnauthenticatedLimit = true
                    ShepherdLog.warning("remote clients refused: \(waiting) are already waiting to say hello")
                }
                close(fd)
                continue
            }
            loggedUnauthenticatedLimit = false
            Self.configureAccepted(fd)

            let client = ExtensionConnection(fd: fd, isRemote: true)
            client.peerHost = FleetAddresses.peerHost(of: fd)
            startReading(client)
            ShepherdLog.info("remote client connected (fd \(fd))")
            // By identity: the descriptor's number is reused once this connection closes.
            queue.asyncAfter(deadline: .now() + remoteHelloDeadline) { [weak self, weak client] in
                guard let self, let client, !client.authenticated else { return }
                self.disconnect(client, reason: "no hello in time")
            }
        }
    }

    /// Server queue. Out of descriptors, the waiting connection stays in the backlog and the listener stays readable, so
    /// the accept source would fire again at once: it is suspended for `remoteAcceptBackoff`.
    func remoteAcceptFailed(_ code: Int32) {
        ShepherdLog.error("remote accept failed: errno \(code)")
        guard code == EMFILE || code == ENFILE, !remoteAcceptPaused, let source = remoteAcceptSource else { return }
        remoteAcceptPaused = true
        source.suspend()
        queue.asyncAfter(deadline: .now() + remoteAcceptBackoff) { [weak self] in self?.resumeRemoteAccept() }
    }

    private func resumeRemoteAccept() {
        guard remoteAcceptPaused else { return }
        remoteAcceptPaused = false
        remoteAcceptSource?.resume()
    }

    /// What `authorize` decides for one frame of a remote client.
    private enum RemoteAuthorization {
        /// Close the connection: a frame that cannot be answered.
        case close(reason: String)
        /// Answer with a refusal; `final` closes the connection after it.
        case refuse(RemoteReply, final: Bool)
        /// One of the fleet requests answered before `hello`, within its per-connection limit.
        case serveFleet(RemoteRequest)
        /// A `hello` of the right protocol version: its token decides.
        case authenticate(id: Int, token: String, clientName: String, capabilities: [String]?)
        /// Authorized: the route serves it.
        case route(RemoteRequest)
    }

    private func handleRemoteLine(_ line: Data, from client: ExtensionConnection) {
        switch authorize(line, from: client) {
        case .close(let reason): disconnect(client, reason: reason)
        case .refuse(let reply, let final): if final { sendFinal(reply, to: client) } else { send(reply, to: client) }
        case .serveFleet(let request): serveFleet(request, from: client)
        case .authenticate(let id, let token, let clientName, let capabilities):
            authenticate(id: id, token: token, clientName: clientName, capabilities: capabilities, client: client)
        case .route(let request): route(request, line: line, from: client)
        }
    }

    /// The one authorization step in front of every remote route: pre-hello rules, then what the
    /// request's `MessageSpec` row asks (local socket only, a Mac of the fleet, a capability offered
    /// and negotiated). Checks that read the payload stay in the route. Nothing but the pre-hello
    /// fleet counter changes here.
    private func authorize(_ line: Data, from client: ExtensionConnection) -> RemoteAuthorization {
        let request: RemoteRequest
        do {
            request = try NDJSON.decode(RemoteRequest.self, from: line)
        } catch {
            // Decode errors can contain credential values; never log remote payloads.
            ShepherdLog.warning("undecodable remote request on fd \(client.fd)")
            // A request this host does not know (a kind or an action a client from another
            // version sends) is refused like any unsupported one once the client has said hello.
            // A frame without an id has no reply to take, so it still closes the connection.
            if client.authenticated, let id = (try? NDJSON.decode(RemoteRequestID.self, from: line))?.id {
                return .refuse(.error(id: id, code: "unsupported", message: "The host does not take this request."), final: false)
            }
            return .close(reason: "undecodable request before hello")
        }
        // A kind with no row is never routed: refused `unsupported` like an unknown kind (`unauthenticated` before hello).
        guard let spec = MessageSpec.spec(for: request.kind) else {
            ShepherdLog.warning("remote request kind without a MessageSpec row on fd \(client.fd)")
            if client.authenticated, let id = (try? NDJSON.decode(RemoteRequestID.self, from: line))?.id {
                return .refuse(.error(id: id, code: "unsupported", message: "The host does not take this request."), final: false)
            }
            return .refuse(.error(id: 0, code: "unauthenticated", message: "hello required"), final: true)
        }

        guard client.authenticated else {
            switch (spec.access, request) {
            // The fleet requests answered before `hello`: who is there, and pairing with a code.
            case (.beforeHello, .fleetIdentify(let id)), (.beforeHello, .fleetPair(let id, _, _)), (.beforeHello, .fleetPairDevice(let id, _, _)):
                client.unauthenticatedFleetRequests += 1
                guard client.unauthenticatedFleetRequests <= FleetService.unauthenticatedRequestLimit else {
                    return .refuse(.error(id: id, code: FleetProtocol.Code.busy, message: "Too many requests."), final: true)
                }
                return .serveFleet(request)
            case (.hello, .hello(let id, let token, let clientName, let protocolVersion, let capabilities)):
                guard protocolVersion == RemoteProtocol.version else {
                    return .refuse(.error(
                        id: id,
                        code: RemoteProtocol.versionMismatchCode,
                        message: "host speaks protocol \(RemoteProtocol.version)"
                    ), final: true)
                }
                return .authenticate(id: id, token: token, clientName: clientName, capabilities: capabilities)
            default:
                ShepherdLog.warning("remote request before hello on fd \(client.fd)")
                return .refuse(.error(id: 0, code: "unauthenticated", message: "hello required"), final: true)
            }
        }

        // A request that got this far decoded with its `id`.
        func refuse(_ code: String, _ message: String) -> RemoteAuthorization {
            .refuse(.error(id: (try? NDJSON.decode(RemoteRequestID.self, from: line))?.id ?? 0, code: code, message: message), final: false)
        }
        switch spec.access {
        case .localOnly(let refusal) where !client.isLocal:
            return refuse("unsupported", refusal)
        case .fleetPeer(let refusal) where client.fleetPeerID == nil:
            return refuse(FleetProtocol.Code.forbidden, refusal)
        case .notFleetPeer(let refusal) where client.fleetPeerID != nil:
            return refuse(FleetProtocol.Code.forbidden, refusal)
        default: break
        }
        if let need = spec.requires {
            let capability = need.capability.rawValue
            if !offeredCapabilities(to: client).contains(capability) || need.negotiated && !client.clientCapabilities.contains(capability) {
                return refuse("unsupported", need.message)
            }
        }
        return .route(request)
    }

    /// Checks a `hello`'s token and opens the connection to its requests.
    private func authenticate(id: Int, token: String, clientName: String, capabilities: [String]?, client: ExtensionConnection) {
        // This Mac's app (past `LocalPeer` at accept), a paired Mac's own token (a fleet peer) or a client
        // device's own; the last two never on the local socket. There is no token shared by every client: one
        // that isn't either is an old client's shared token, or a revoked device's.
        let peer = client.isLocal ? nil : fleet?.authenticate(token: token)
        let device = client.isLocal || peer != nil ? nil : fleet?.authenticateDevice(token: token)
        // The client chose the name, and one long line rotates the host log.
        let loggedName = FleetService.cleaned(clientName)
        guard client.isLocal || peer != nil || device != nil else {
            ShepherdLog.warning("remote client '\(loggedName)' rejected: no token of its own (fd \(client.fd))")
            sendFinal(.error(id: id, code: RemoteProtocol.sharedTokenRetiredCode, message: RemoteProtocol.sharedTokenRetiredMessage), to: client)
            return
        }
        // What the other clients are owed goes out first: the new one reads its state from its fetch.
        flushRemoteState()
        client.fleetPeerID = peer
        client.fleetDeviceID = device
        client.clientName = clientName
        if let peer { fleet?.peerAuthenticated(peer, from: client.peerHost, name: clientName) }
        if let device {
            projectMCPDisconnects.removeValue(forKey: device)?.cancel()
            fleet?.deviceAuthenticated(device, connection: client.fd)
        }
        client.authenticated = true
        client.clientCapabilities = Set(capabilities ?? [])
        if client.isLocal { localAppsChanged() }
        send(.helloOk(
            id: id,
            protocolVersion: RemoteProtocol.version,
            capabilities: offeredCapabilities(to: client),
            hostBuild: hostBuild,
            hostID: fleet?.hostID
        ), to: client)
        sendStartProblems(to: client)
        sendAppProcesses(to: client)
        sendAllChildren(to: client)
        if let links = pullRequestLinksPush, client.isLocal, client.clientCapabilities.contains(RemoteProtocol.localThreadsCapability) {
            send(links, to: client)
        }
        if let peer { fleet?.peerConnected(peer, connection: client.fd, capabilities: client.clientCapabilities) }
        ShepherdLog.info("remote client '\(loggedName)' authenticated (fd \(client.fd))")
    }

    // MARK: - Routed requests (server queue)

    struct RouteInput {
        let request: RemoteRequest
        let line: Data
        let fd: Int32

        // Call on the server queue. The send path checks that the original connection is still current.
        let send: (RemoteReply) -> Void
        let offeredCapabilities: () -> [String]
        let remoteInstructions: (_ id: Int, _ request: RemoteInstructionsRequest) -> Void
        let remoteSuggestions: (_ id: Int, _ request: RemoteSuggestionsRequest) -> Void
        let remoteSkills: (_ id: Int, _ request: RemoteSkillsRequest) -> Void
        let remoteHooks: (_ id: Int, _ request: RemoteHooksRequest) -> Void
        let remoteApps: (_ id: Int, _ request: RemoteAppsRequest) -> Void

        fileprivate init(request: RemoteRequest, line: Data, fd: Int32, send: @escaping (RemoteReply) -> Void,
                         offeredCapabilities: @escaping () -> [String],
                         remoteInstructions: @escaping (Int, RemoteInstructionsRequest) -> Void,
                         remoteSuggestions: @escaping (Int, RemoteSuggestionsRequest) -> Void,
                         remoteSkills: @escaping (Int, RemoteSkillsRequest) -> Void,
                         remoteHooks: @escaping (Int, RemoteHooksRequest) -> Void,
                         remoteApps: @escaping (Int, RemoteAppsRequest) -> Void) {
            self.request = request
            self.line = line
            self.fd = fd
            self.send = send
            self.offeredCapabilities = offeredCapabilities
            self.remoteInstructions = remoteInstructions
            self.remoteSuggestions = remoteSuggestions
            self.remoteSkills = remoteSkills
            self.remoteHooks = remoteHooks
            self.remoteApps = remoteApps
        }
    }

    typealias Route = @Sendable (SessionServer, RouteInput) -> Void

    // Group by family, one kind per line. Add kinds only under their family anchor here and in the switch.
    // A duplicate kind traps on first use. Put each family handler beside its code; switch on input.request.
    // Use a one-line adapter for an existing (id:request:client:) handler instead of rewriting it.
    static let remoteRoutes: [RemoteRequest.Kind: Route] = [
        // Host settings
        .hostSettings: { $0.remoteHostSettings($1) },
        .hostInventory: { $0.remoteHostSettings($1) },
        .hostConfig: { $0.remoteHostSettings($1) },
        // Model catalog
        .listModels: { $0.remoteListModels($1) },
        // Push registration
        // Settings catalogs
        .instructions: { _, input in switch input.request { case .instructions(let id, let request): input.remoteInstructions(id, request); default: break } },
        .suggestions: { _, input in switch input.request { case .suggestions(let id, let request): input.remoteSuggestions(id, request); default: break } },
        .skills: { _, input in switch input.request { case .skills(let id, let request): input.remoteSkills(id, request); default: break } },
        .hooks: { _, input in switch input.request { case .hooks(let id, let request): input.remoteHooks(id, request); default: break } },
        .apps: { _, input in switch input.request { case .apps(let id, let request): input.remoteApps(id, request); default: break } },
        .dictation: { $0.remoteDictation($1) },
        .usage: { $0.remoteUsage($1) },
        // Add new families above this line.
    ]

    private func route(_ request: RemoteRequest, line: Data, from client: ExtensionConnection) {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(queue))
        #endif
        if let handler = Self.remoteRoutes[request.kind] {
            let input = RouteInput(request: request, line: line, fd: client.fd,
                                   send: { [weak self] in self?.send($0, to: client) },
                                   offeredCapabilities: { [weak self] in self?.offeredCapabilities(to: client) ?? [] },
                                   remoteInstructions: { [weak self] in self?.remoteInstructions(id: $0, request: $1, client: client) },
                                   remoteSuggestions: { [weak self] in self?.remoteSuggestions(id: $0, request: $1, client: client) },
                                   remoteSkills: { [weak self] in self?.remoteSkills(id: $0, request: $1, client: client) },
                                   remoteHooks: { [weak self] in self?.remoteHooks(id: $0, request: $1, client: client) },
                                   remoteApps: { [weak self] in self?.remoteApps(id: $0, request: $1, client: client) })
            handler(self, input)
            return
        }
        func missingRoute() -> Never { preconditionFailure("Missing route for \(request.kind)") }
        switch request {
        // Route-table kinds share this case. Use leading commas after the first kind.
        case
            // Host settings
            .hostSettings
            , .hostInventory
            , .hostConfig
            // Model catalog
            , .listModels
            // Push registration
            // Settings catalogs
            , .instructions
            , .suggestions
            , .skills
            , .hooks
            , .apps
            , .dictation
            , .usage
            // Add new families above this line.
            : missingRoute()
        case .fleetIdentify, .fleetPair, .fleetIntroduce, .fleetRevoke, .fleetRead, .fleetAction, .fleetSync,
             .fleetPressure, .fleetReadiness, .fleetPressureNow, .fleetCheck, .fleetCheckNow, .fleetRepoManifest, .fleetSnapshotPart, .fleetBlobPush,
             .fleetDispatchCreate, .fleetDispatchControl, .fleetDispatchChanged, .fleetDispatchResult, .fleetRoutes,
             .fleetPairDevice, .fleetSyncDevices:
            serveFleet(request, from: client)
        case .fleetPeerAnswer(let id, let reply):
            // The answer of a Mac to a call this host sent over the connection it opened: `authorize` took it from that Mac only.
            fleet?.peerAnswered(connection: client.fd, id: id, reply: reply)
        case .pushRegistration(let id, let registration):
            do {
                try pushNotifications.register(registration, deviceID: client.fleetDeviceID)
                send(.ok(id: id), to: client)
            } catch {
                send(.error(id: id, code: "push_registration",
                            message: (error as? PushNotifications.Failure)?.errorDescription ?? "Could not save push registration."), to: client)
            }
        case .pushUnregister(let id, let registrationID):
            do {
                try pushNotifications.unregister(registrationID, deviceID: client.fleetDeviceID)
                send(.ok(id: id), to: client)
            } catch {
                send(.error(id: id, code: "push_registration",
                            message: (error as? PushNotifications.Failure)?.errorDescription ?? "Could not remove push registration."), to: client)
            }
        case .nativeThreadSubscribe(let id, let agentIDs):
            let visible = Set(remoteState(store.state, for: client).agents.map(\.id))
            guard agentIDs.count <= 64,
                  agentIDs.allSatisfy({ visible.contains($0) && !store.state.isProjectCoordinator($0) }) else {
                send(.error(id: id, code: "unsupported", message: "Watch at most 64 ordinary threads."), to: client); return
            }
            client.watchedThreads = Set(agentIDs)
            client.revisedThreads.formIntersection(client.watchedThreads)
            client.threadPages.release { !client.watchedThreads.contains($0) }
            send(.ok(id: id), to: client)
        case .fleetDigest(let id, let agentID, let session, let revision):
            guard remoteState(store.state, for: client).agents.contains(where: { $0.id == agentID }), !store.state.isProjectCoordinator(agentID) else {
                send(.error(id: id, code: "unsupported", message: "Fleet digests require an ordinary thread."), to: client); return
            }
            if ContinuousClock.now - client.digestWindow >= .seconds(1) {
                client.digestWindow = .now
                client.digestRequests = 0
            }
            guard client.digestReads < 4, client.digestRequests < 64 else {
                send(.error(id: id, code: "busy", message: "Too many fleet reads."), to: client); return
            }
            client.digestReads += 1
            client.digestRequests += 1
            // Only live RPC revisions cover all snapshot metadata. Preview/start-problem revision
            // zero is not a content identity: always re-read and return its digest, even for a match.
            let live = rpcThread(forAgent: agentID)
            let matchesLive = live?.isServable == true && live?.piSessionID == session?.piSessionID
                && live?.generation == session?.generation
            let request = NativeThreadRequest.snapshot(afterRevision: matchesLive ? revision : nil)
            dispatchNativeThread(agentID: agentID, request: request, requestBytes: line.count,
                                 olderClient: false, startupDialogs: true, previews: true, previewLevel: false) { [weak self, weak client] outcome in
                guard let self, let client else { return }
                client.digestReads -= 1
                guard self.clients[client.fd] === client else { return }
                switch outcome {
                case .result(.snapshot(let snapshot)):
                    let digest = FleetDigest(snapshot)
                    let reply = RemoteReply.fleetDigest(id: id, result: .digest(digest))
                    guard let encoded = try? NDJSON.encode(reply), encoded.count <= 32 * 1024 else {
                        // Never truncate answer choices/identities: the caller may fall back to its ordinary snapshot.
                        self.send(.error(id: id, code: "too_large", message: "Use a thread snapshot for this digest."), to: client); return
                    }
                    self.send(reply, to: client)
                case .result(.unchanged(let piSessionID, let generation, let currentRevision)):
                    guard session == NativeThreadSession(piSessionID: piSessionID, generation: generation), currentRevision == revision else {
                        self.send(.error(id: id, code: "stale_session", message: "Refresh thread metadata."), to: client); return
                    }
                    self.send(.fleetDigest(id: id, result: .unchanged(piSessionID: piSessionID, generation: generation, revision: currentRevision)), to: client)
                case .failure(let code, let message): self.send(.error(id: id, code: code, message: message), to: client)
                default: self.send(.error(id: id, code: "not_ready", message: "Thread metadata is not ready."), to: client)
                }
            }
        case .nativeThread(let id, let agentID, let request):
            if case .send = request, store.state.agents.first(where: { $0.id == agentID })?.orchestrator?.stopped == true {
                Task { @MainActor in self.orchestratorDesk?.personWrote(to: agentID) }
            }
            if store.state.isProjectCoordinator(agentID), !client.clientCapabilities.contains(RemoteProtocol.logicalProjectRuntimeCapability) {
                send(.error(id: id, code: "project_scope", message: "Use a Project-capable client."), to: client); return
            }
            guard !line.contains(13) else { disconnect(client, reason: "CR in a native thread request"); return }
            // Design references: a client's are refused rather
            // than dropped, unless this host serves references to its own designs
            // (`design.references.v1`); then the host resolves and fences each one itself, as for
            // its own sends, and refuses one naming any other Mac's design.
            if let references = request.designReferences, !references.isEmpty {
                guard offeredCapabilities.contains(RemoteProtocol.designReferencesCapability), case .send = request else {
                    send(.error(id: id, code: "design_references_local",
                                message: "Design references go only into a thread on the Mac that runs it, for now."), to: client)
                    return
                }
                remoteReferenceSend(id: id, agentID: agentID, request: request, client: client)
                return
            }
            if case .retry = request, !client.clientCapabilities.contains(RemoteProtocol.checkpointRecoveryCapability) {
                send(.nativeThread(id: id, result: .failure(code: "recovery_unsupported",
                    message: "Update the client to use message-free checkpoint recovery. Nothing was resent.")), to: client)
                return
            }
            if case .questionPreview = request, !offeredCapabilities.contains(RemoteProtocol.nativeQuestionPreviewCapability) {
                send(.error(id: id, code: "unsupported", message: "Question previews are unavailable."), to: client)
                return
            }
            if case .transcriptSnapshot = request, !offeredCapabilities.contains(RemoteProtocol.nativeThreadTranscriptCapability) {
                send(.error(id: id, code: "unsupported", message: "Update Shepherd on the host to copy the transcript."), to: client)
                return
            }
            answerNativeThread(agentID: agentID, request: request, requestBytes: line.count, client: client) { [weak self] outcome, client in
                switch outcome {
                case .result(let result): self?.send(.nativeThread(id: id, result: result), to: client)
                case .failure(let code, let message): self?.send(.error(id: id, code: code, message: message), to: client)
                }
            }
        case .nativeThreadPull(let id, let agentID, let pull):
            if store.state.isProjectCoordinator(agentID), !client.clientCapabilities.contains(RemoteProtocol.logicalProjectRuntimeCapability) {
                send(.error(id: id, code: "project_scope", message: "Use a Project-capable client."), to: client); return
            }
            guard !line.contains(13) else { disconnect(client, reason: "CR in a native thread request"); return }
            answerNativeThread(agentID: agentID, request: .snapshot(expectedSessionID: pull.piSessionID, afterRevision: pull.revision),
                               requestBytes: line.count, client: client) { [weak self] outcome, client in
                self?.answerPull(pull, id: id, agentID: agentID, outcome: outcome, client: client)
            }
        case .hello(let id, _, _, _, _):
            send(.error(id: id, code: "protocol", message: "already authenticated"), to: client)
        case .upload(let id, let action):
            do {
                switch action {
                case .begin(let sessionID, let name, let size):
                    guard sessions[sessionID]?.isAlive == true else { throw RemoteCreateAgentError("Session is not running") }
                    guard client.upload == nil else { throw RemoteCreateAgentError("An upload is already in progress") }
                    let upload = try RemoteFileUpload(directory: store.url.deletingLastPathComponent().appendingPathComponent("remote-drops"), sessionID: sessionID, name: name, size: size)
                    client.upload = upload
                    send(.uploadResult(id: id, result: .ready(uploadID: upload.id)), to: client)
                case .chunk(let uploadID, let data):
                    guard let upload = client.upload, upload.id == uploadID else { throw RemoteCreateAgentError("Unknown upload") }
                    try upload.append(data)
                    send(.ok(id: id), to: client)
                case .finish(let uploadID):
                    guard let upload = client.upload, upload.id == uploadID else { throw RemoteCreateAgentError("Unknown upload") }
                    guard sessions[upload.sessionID]?.isAlive == true else { throw RemoteCreateAgentError("Session stopped before upload completed") }
                    let path = try upload.finish()
                    client.upload = nil
                    send(.uploadResult(id: id, result: .complete(path: path)), to: client)
                case .cancel(let uploadID):
                    if client.upload?.id == uploadID { client.upload = nil }
                    send(.ok(id: id), to: client)
                }
            } catch {
                switch action {
                case .chunk(let uploadID, _), .finish(let uploadID):
                    if client.upload?.id == uploadID { client.upload = nil }
                case .begin, .cancel: break
                }
                send(.error(id: id, code: "upload_failed", message: String(describing: error)), to: client)
            }
        case .creationOptions(let id, let spaceID, let cwd, let fetchFirst):
            // An empty space is No space (`createAgentNoSpaceCapability`): the host's defaults, no worktree base.
            guard spaceID.rawValue.isEmpty || store.state.spaces.contains(where: { $0.id == spaceID }),
                  let handler = onRemoteCreationOptions else {
                send(.error(id: id, code: "unavailable", message: "Host creation options unavailable"), to: client)
                return
            }
            hopToMain { [weak self] in
                handler(spaceID, cwd, fetchFirst) { result in
                    guard let self else { return }
                    self.queue.async {
                        guard self.clients[client.fd] === client else { return }
                        switch result {
                        case .success(var options):
                            if client.knowsLegacyThinkingOnly { options.thinking = options.thinking.clamped(to: ThinkingLevel.legacy) }
                            self.send(.creationOptions(id: id, options: options), to: client)
                        case .failure(let error): self.send(.error(id: id, code: "options_failed", message: error.message), to: client)
                        }
                    }
                }
            }
        case .creationBranches(let id, let spaceID):
            // A new worktree's base, before any agent: the space's branches, as the Mac's picker reads them.
            guard let space = store.state.spaces.first(where: { $0.id == spaceID }) else {
                send(.error(id: id, code: "no_such_space", message: "That repo is no longer on the host."), to: client)
                return
            }
            let changes = changes
            let connection = ChangesUnchecked(value: client)
            let cwd = (space.path as NSString).expandingTildeInPath
            Task.detached { [weak self] in
                let result: Result<ChangesBranches, ChangesError>
                do { result = .success(try await changes.branches(agentID: nil, cwd: cwd)) } catch let error as ChangesError {
                    result = .failure(error)
                } catch { result = .failure(ChangesError(ChangesError.gitFailed, String(describing: error))) }
                self?.queue.async {
                    let client = connection.value
                    guard let self, self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let branches): self.send(.agentResult(id: id, result: .changesBranches(branches)), to: client)
                    case .failure(let error): self.send(.error(id: id, code: error.code, message: error.message), to: client)
                    }
                }
            }
        case .agentQuery(let id, let agentID, .terminals):
            // The server owns the sessions: answered here, without the GUI.
            guard let terminals = terminalActivity(of: agentID) else {
                send(.error(id: id, code: "no_such_agent", message: "Agent no longer exists on the host."), to: client)
                return
            }
            send(.agentResult(id: id, result: .terminals(terminals)), to: client)
        case .tunnel(let frame):
            remoteTunnel(frame, client: client)
        case .browserClaim(let id, let agentID):
            remoteBrowserClaim(id: id, agentID: agentID, client: client)
        case .browserRelease(let agentID):
            remoteBrowserRelease(agentID, client: client)
        case .browserAnswer(let token, let outcome):
            remoteBrowserAnswer(token: token, outcome: outcome, client: client)
        case .designRelayAnswer(let token, let result):
            guard designRelays[token]?.fd == client.fd else { return }
            endDesignRelay(token, result)
        case .appRelayAnswer(let token, let result):
            guard appRelays[token]?.fd == client.fd else { return }
            appRelays.removeValue(forKey: token)?.answer(result)
        case .agentQuery(let id, let agentID, .devServers):
            remoteDevServers(id: id, agentID: agentID, client: client)
        case .agentQuery(let id, let agentID, .setWorktree(let branch, let base)):
            // The server owns the record: answered here, without the GUI, off the queue.
            let connection = ChangesUnchecked(value: client)
            Task { [weak self] in
                guard let self else { return }
                let failure: String?
                do { try await self.setAgentWorktree(agentID, branch: branch, base: base); failure = nil }
                catch { failure = String(describing: error) }
                self.queue.async {
                    let client = connection.value
                    guard self.clients[client.fd] === client else { return }
                    if let failure { self.send(.error(id: id, code: "worktree_record", message: failure), to: client) }
                    else { self.send(.agentResult(id: id, result: .ok), to: client) }
                }
            }
        case .agentQuery(let id, _, .changesWriteEnded(let span)):
            guard client.isLocal else {
                send(.error(id: id, code: "unsupported", message: "Only Shepherd on this Mac reports what it writes."), to: client)
                return
            }
            if client.personWrites.remove(span) != nil { changes.endWrite(span) }
            send(.agentResult(id: id, result: .ok), to: client)
        case .agentQuery(let id, let agentID, let query) where query.isFiles:
            remoteFiles(id: id, agentID: agentID, query: query, client: client)
        case .agentQuery(let id, let agentID, let query) where query.isChanges:
            // The server owns the engine: answered here, without the GUI, off the queue.
            guard store.state.agents.contains(where: { $0.id == agentID }) else {
                send(.error(id: id, code: "no_such_agent", message: "Agent no longer exists on the host."), to: client)
                return
            }
            guard !query.isPersonWrite || client.isLocal else {
                send(.error(id: id, code: "unsupported", message: "Only Shepherd on this Mac reports what it writes."), to: client)
                return
            }
            // A named folder is the agent's own or the one its `review_diff` asked for, never any path.
            if let cwd = query.changesCwd.map(Self.reviewPath),
               cwd != store.state.agents.first(where: { $0.id == agentID })?.reviewTarget,
               cwd != Self.changesContext(store.state, agentID).map({ Self.reviewPath($0.cwd) }) {
                send(.error(id: id, code: ChangesError.invalid, message: "The agent didn't ask to review that folder."), to: client)
                return
            }
            let changes = changes
            // Noted before the engine opens it, so an end that overtakes the open still finds it.
            if case .changesWriteBegan(let span, _) = query { client.personWrites.insert(span) }
            // The connection is only touched back on the server queue.
            let connection = ChangesUnchecked(value: client)
            Task.detached { [weak self] in
                let result: Result<RemoteAgentResult, ChangesError>
                do { result = .success(try await changes.answer(query, agentID: agentID)) } catch let error as ChangesError {
                    result = .failure(error)
                } catch { result = .failure(ChangesError(ChangesError.gitFailed, String(describing: error))) }
                self?.queue.async {
                    let client = connection.value
                    guard let self else { return }
                    // The header's branch chip follows what a review loaded or changed.
                    switch (query, result) {
                    case (.changesList(_, _, nil), .success), (.changesRevertFile, .success), (.changesUndoTurn, .success),
                         (.changesRedoTurn, .success):
                        self.hopToMain { [weak self] in self?.onThreadFocused?(agentID) }
                    case (.changesWriteBegan(let span, _), .success):
                        // The app already ended it, or is gone, before the engine opened it: it closes now.
                        if !client.personWrites.contains(span) { self.changes.endWrite(span) }
                    case (.changesWriteBegan(let span, _), .failure):
                        client.personWrites.remove(span)
                    default: break
                    }
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let value): self.send(.agentResult(id: id, result: value), to: client)
                    case .failure(let error): self.send(.error(id: id, code: error.code, message: error.message), to: client)
                    }
                }
            }
        case .agentQuery(let id, let agentID, let query):
            guard let handler = onRemoteAgentQuery else {
                send(.error(id: id, code: "unavailable", message: "Agent inspection is unavailable on the host."), to: client)
                return
            }
            let local = client.isLocal
            hopToMain { [weak self] in
                handler(agentID, query, local) { result in
                    guard let self else { return }
                    self.queue.async {
                        guard self.clients[client.fd] === client else { return }
                        switch result {
                        case .success(let value):
                            let reply = RemoteReply.agentResult(id: id, result: value)
                            guard let encoded = try? NDJSON.encode(reply), encoded.count < 1024 * 1024 else {
                                self.send(.error(id: id, code: "too_large", message: "Agent result exceeds the remote payload limit."), to: client)
                                return
                            }
                            self.send(reply, to: client)
                        case .failure(let error): self.send(.error(id: id, code: "query_failed", message: error.message), to: client)
                        }
                    }
                }
            }
        case .agentAction(let id, let agentID, let action):
            guard store.state.agents.contains(where: { $0.id == agentID }) else {
                send(.error(id: id, code: "no_such_agent", message: "Agent no longer exists on the host."), to: client)
                return
            }
            // An action of a capability this host does not offer (an older host would not know it).
            if [RemoteProtocol.browserTunnelCapability, RemoteProtocol.terminalStartCapability, RemoteProtocol.checkoutReadCapability,
                RemoteProtocol.sideChatCapability].contains(action.capability), !offeredCapabilities.contains(action.capability) {
                send(.error(id: id, code: "unsupported", message: "This host does not take this action."), to: client)
                return
            }
            guard let handler = onRemoteAgentAction else {
                send(.error(id: id, code: "unsupported", message: "Host cannot perform agent actions without a GUI."), to: client)
                return
            }
            hopToMain { [weak self] in
                handler(agentID, action) { result in
                    guard let self else { return }
                    self.queue.async {
                        guard self.clients[client.fd] === client else { return }
                        switch result {
                        case .success: self.send(.ok(id: id), to: client)
                        case .failure(let error):
                            self.send(.error(id: id, code: "action_failed", message: error.message), to: client)
                        }
                    }
                }
            }
        case .automation(let id, let automationID, let request):
            remoteAutomation(id: id, automationID: automationID, request: request, client: client)
        case .design(let id, let request):
            remoteDesign(id: id, request: request, client: client)
        case .forge(let id, let request):
            remoteForge(id: id, request: request, client: client)
        case .logicalProjectRuntime(let id, let request):
            guard !request.requiresResults || offeredCapabilities.contains(RemoteProtocol.projectResultCapability) && client.clientCapabilities.contains(RemoteProtocol.projectResultCapability) else {
                send(.error(id: id, code: "unsupported_result", message: "Durable result reads require compatible owner and viewer."), to: client); return
            }
            guard projectsEnabled else {
                send(.error(id: id, code: "unsupported", message: Self.projectsDisabledMessage), to: client); return
            }
            if let references = request.nativeRequest?.designReferences, !references.isEmpty {
                send(.error(id: id, code: "design_references_local",
                            message: "Design references go only into a thread on the Mac that runs it, for now."), to: client)
                return
            }
            if case .worker = request,
               !offeredCapabilities.contains(RemoteProtocol.projectWorkerCapability) || !client.clientCapabilities.contains(RemoteProtocol.projectWorkerCapability) {
                send(.error(id: id, code: "unsupported", message: "Project worker access requires a compatible owner and viewer."), to: client); return
            }
            guard request.messageImages.isEmpty || offeredCapabilities.contains(RemoteProtocol.projectMessageImagesCapability) else {
                send(.error(id: id, code: "unsupported", message: "Update the Project owner before sending images."), to: client)
                return
            }
            guard offeredCapabilities.contains(RemoteProtocol.logicalProjectRuntimeCapability),
                  client.clientCapabilities.contains(RemoteProtocol.logicalProjectRuntimeCapability), let perform = onProjectRuntimeRequest else {
                send(.error(id: id, code: "unsupported", message: "Project runtime is unavailable on this owner."), to: client); return
            }
            let generation = projectsGeneration
            let finish: @Sendable (Result<ProjectRuntimeResult, Error>) -> Void = { result in
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let value): self.send(.logicalProjectRuntime(id: id, result: value), to: client)
                    // A thread's own refusal (its pi `native_starting`) keeps its code, as the thread's own request does.
                    case .failure(RemoteHostClientError.rejected(let code, let message)): self.send(.error(id: id, code: code, message: message), to: client)
                    case .failure(let error): self.send(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_failed", message: String(describing: error)), to: client)
                    }
                }
            }
            // Mutations stay on the owner service, including the admission generation. A
            // queued GUI callback must not turn an old request into a fresh post-toggle run.
            switch request {
            case .action(let project, let revision, let action):
                Task {
                    do { finish(.success(.project(try await self.performProjectRuntime(project, expectedRevision: revision,
                        request: action, coordinator: nil, expectedGeneration: generation)))) }
                    catch { finish(.failure(error)) }
                }
            case .answer(let project, let revision, let task, let answer):
                Task {
                    do { finish(.success(.native(try await self.answerProjectQuestion(project, expectedRevision: revision, taskID: task,
                        request: answer, admission: { _ in
                            guard self.projectsGeneration == generation else { throw LogicalProjectsError("project_paused", "Project admission was revoked.") }
                        })))) }
                    catch { finish(.failure(error)) }
                }
            default: hopToMain { perform(request, finish) }
            }
        case .projectExecution(let id, let request):
            let needsResultCapability: Bool
            switch request { case .result, .worker: needsResultCapability = true; default: needsResultCapability = false }
            if needsResultCapability, !offeredCapabilities.contains(RemoteProtocol.projectResultCapability) || !client.clientCapabilities.contains(RemoteProtocol.projectResultCapability) {
                send(.error(id: id, code: "unsupported_result", message: "Exact result reads require a compatible executor and owner."), to: client); return
            }
            guard !request.requiresPublications || (offeredCapabilities.contains(RemoteProtocol.projectPublicationsCapability)
                && client.clientCapabilities.contains(RemoteProtocol.projectPublicationsCapability)) else {
                send(.error(id: id, code: "unsupported", message: "Update both owner and executor to publish Project artifacts."), to: client); return
            }
            guard !request.requiresPlacement || (offeredCapabilities.contains(RemoteProtocol.projectPlacementCapability)
                && client.clientCapabilities.contains(RemoteProtocol.projectPlacementCapability)) else {
                send(.error(id: id, code: "unsupported", message: "Project question controls require placement support."), to: client); return
            }
            guard offeredCapabilities.contains(RemoteProtocol.projectExecutionCapability),
                  client.clientCapabilities.contains(RemoteProtocol.projectExecutionCapability) else {
                send(.error(id: id, code: "unsupported", message: "Project execution requires an eligible executor and client."), to: client); return
            }
            if case .snapshot(let key, let watch) = request {
                guard !watch || client.watchedExecutions.contains(key) || client.watchedExecutions.count < 128 else {
                    send(.error(id: id, code: "execution_capacity", message: "Too many receipt subscriptions."), to: client); return
                }
                if watch { client.watchedExecutions.insert(key) } else { client.watchedExecutions.remove(key) }
            }
            projectExecutionOnQueue(request, replyID: id) { result in
                guard self.clients[client.fd] === client else { return }
                switch result {
                case .success(let value): self.send(.projectExecution(id: id, result: value), to: client)
                case .failure(let error):
                    let refusal = error as? LogicalProjectsError
                    self.send(.error(id: id, code: refusal?.code ?? "execution_failed", message: String(describing: error)), to: client)
                }
            }
        case .logicalProjects(let id, let request):
            guard !request.requiresProjectAutomations || offeredCapabilities.contains(RemoteProtocol.logicalProjectAutomationsCapability) else {
                send(.error(id: id, code: "unsupported", message: "Project loops are unavailable on this host."), to: client)
                return
            }
            guard !request.requiresProjectArchive || offeredCapabilities.contains(RemoteProtocol.logicalProjectArchiveCapability) else {
                send(.error(id: id, code: "unsupported", message: "Archiving Projects is unavailable on this host."), to: client)
                return
            }
            guard !request.requiresProjectFiles || offeredCapabilities.contains(RemoteProtocol.logicalProjectFilesCapability) else {
                send(.error(id: id, code: "unsupported", message: "Update Shepherd on the host to preview Project artifacts."), to: client)
                return
            }
            logicalProjectsOnQueue(request) { result in
                guard self.clients[client.fd] === client else { return }
                switch result {
                case .success(let value): self.send(.logicalProjects(id: id, result: value), to: client)
                case .failure(let error):
                    self.send(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_failed",
                                     message: String(describing: error)), to: client)
                }
            }
        case .orchestrators(let id, let request):
            // Authorized by `MessageSpec` (offered only while `orchestratorsAvailable`).
            switch request {
            case .start(let start):
                guard NativeImage.fitOneSend(start.images) else {
                    send(.error(id: id, code: "invalid", message: "A new thread takes up to \(NativeImage.maxPerSend) images of \(NativeImage.maxBytes / 1024 / 1024) MiB each."), to: client)
                    return
                }
                if let chosen = start.agentID, store.state.agents.contains(where: { $0.id == chosen }) {
                    send(.error(id: id, code: "invalid", message: "A thread with that id already exists."), to: client)
                    return
                }
                var made = RemoteCreateAgentRequest(spaceID: start.spaceID, cwd: nil, model: start.model, thinking: start.thinking,
                                                    initialPrompt: start.prompt, initialImages: start.images)
                made.agentID = start.agentID
                made.orchestrator = true
                remoteCreateAgent(id: id, request: made, client: client)
            case .stop(let agentID), .resume(let agentID), .clearPastWork(let agentID):
                let stopping = if case .stop = request { true } else { false }
                let clearing = if case .clearPastWork = request { true } else { false }
                let connection = ChangesUnchecked(value: client)
                Task { @MainActor in
                    let reply: RemoteReply
                    do {
                        if stopping { try await self.stopOrchestrator(agentID) }
                        else if clearing { try await self.clearOrchestratorPastWork(agentID) }
                        else { try await self.resumeOrchestrator(agentID) }
                        reply = .ok(id: id)
                    } catch { reply = .error(id: id, code: "orchestrator_failed", message: String(describing: error)) }
                    self.queue.async {
                        guard self.clients[connection.value.fd] === connection.value else { return }
                        self.send(reply, to: connection.value)
                    }
                }
            }
        case .projects(let id, let request):
            guard client.clientCapabilities.contains(RemoteProtocol.projectsV2Capability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on this client to edit this host's project configuration."), to: client)
                return
            }
            guard offeredCapabilities.contains(RemoteProtocol.projectsV2Capability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on the host to edit its projects from here."), to: client)
                return
            }
            guard !request.requiresDetails || offeredCapabilities.contains(RemoteProtocol.projectDetailsCapability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on the host to read project context and open its editor."), to: client)
                return
            }
            guard !request.requiresResources || offeredCapabilities.contains(RemoteProtocol.projectResourcesCapability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on the host to manage space resources."), to: client)
                return
            }
            guard !request.requiresInheritance || offeredCapabilities.contains(RemoteProtocol.projectInheritanceCapability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on the host to turn off inherited servers and skills."), to: client)
                return
            }
            guard !request.requiresParent || offeredCapabilities.contains(RemoteProtocol.projectParentCapability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on the host to choose a parent space."), to: client)
                return
            }
            if case .organize(let spaceID, let name, let parentID) = request {
                remoteOrganizeSpace(id: id, spaceID: spaceID, name: name, parentID: parentID, client: client)
                return
            }
            guard !request.requiresProjectTrust || offeredCapabilities.contains(RemoteProtocol.projectTrustCapability) else {
                send(.error(id: id, code: "update_required", message: "Project approval is unavailable on this host."), to: client)
                return
            }
            guard !request.requiresMCP || offeredCapabilities.contains(RemoteProtocol.projectMCPCapability) else {
                send(.error(id: id, code: "update_required", message: "Update Shepherd on the host to sign in to project MCP servers."), to: client)
                return
            }
            guard !request.requiresMCP || client.fleetPeerID == nil else {
                send(.error(id: id, code: FleetProtocol.Code.forbidden, message: "Use a paired device to manage space MCP sign-in."), to: client)
                return
            }
            guard !request.requiresMCP || client.projectMCPRequests.count < 16 else {
                send(.error(id: id, code: "busy", message: "Too many MCP requests are pending."), to: client)
                return
            }
            let state = store.state, projects = projects
            let owner = client.fleetDeviceID ?? client.projectMCPOwner
            let task = Task { [weak self] in
                let result: Result<RemoteProjectsResult, Error>
                do { result = .success(try await projects.request(request, state: state, owner: owner)) }
                catch { result = .failure(error) }
                self?.queue.async { [weak self] in
                    guard let self, self.clients[client.fd] === client else { return }
                    client.projectMCPRequests[id] = nil
                    switch result {
                    case .success(let value): self.send(.projects(id: id, result: value), to: client)
                    case .failure(let error):
                        self.send(.error(id: id, code: (error as? ProjectFileError)?.code ?? "project_failed", message: String(describing: error)), to: client)
                    }
                }
            }
            if request.requiresMCP { client.projectMCPRequests[id] = task }
        case .hostUpdate(let id, let request):
            let refusal = serveHostUpdate(request, requester: .client(client.fd), alive: { [weak self, weak client] in
                guard let self, let client else { return false }
                return self.clients[client.fd] === client && client.authenticated
            }, reply: { [weak self, weak client] status in
                guard let self, let client else { return }
                if let status { self.send(.hostUpdate(id: id, status: status), to: client) }
                else { self.send(.error(id: id, code: "timeout", message: "Update handler timed out."), to: client) }
            })
            if let refusal { send(.error(id: id, code: refusal.code, message: refusal.message), to: client) }
        case .stateFetch(let id):
            if store.recoveryError != nil {
                send(.error(id: id, code: RemoteProtocol.workspaceRepairRequiredCode, message: "Workspace state.json on this Mac needs repair. Workspace writes are disabled."), to: client)
                return
            }
            var state = remoteState(store.state, for: client)
            state.sidebarIcons = sidebarIcons
            state.chosenSpaceIcons = chosenSpaceIcons
            // The first reader need not wait for the timer.
            if sidebarIcons == nil { scanIcons() }
            send(.state(id: id, state: client.knowsLegacyThinkingOnly ? state.legacyThinkingLevels() : state), to: client)
        case .attach(let id, let sessionID, let cols, let rows, let viewportGeneration):
            remoteAttach(
                id: id,
                sessionID: sessionID,
                cols: cols,
                rows: rows,
                viewportGeneration: viewportGeneration,
                client: client
            )
        case .detach(let sessionID):
            remoteAttachments[sessionID]?.remove(client.fd)
            client.staleOutput.remove(sessionID)
            remoteViewports[sessionID]?.removeValue(forKey: client.fd)
            // Remaining viewers get their space back immediately.
            applyMinViewport(sessionID: sessionID)
            // A viewer that left no longer holds the terminal.
            if client.pausedByClient.remove(sessionID) != nil { resumeTerminalIfUnheld(sessionID) }
        case .terminalFlow(let sessionID, let paused):
            // The spec refuses a client that is not this Mac's app, or did not list the capability.
            if paused {
                // Only a viewer holds a terminal; a pause that follows its detach is stale.
                guard remoteAttachments[sessionID]?.contains(client.fd) == true,
                      let pty = sessions[sessionID]?.pty else { return }
                client.pausedByClient.insert(sessionID)
                pty.suspendOutputReading()
            } else if client.pausedByClient.remove(sessionID) != nil {
                resumeTerminalIfUnheld(sessionID)
            }
        case .input(let sessionID, let data):
            if let session = sessions[sessionID]?.pty, session.isAlive {
                session.writeInput(data)
            }
        case .resize(let sessionID, let cols, let rows, _):
            guard remoteAttachments[sessionID]?.contains(client.fd) == true else { return }
            recordRemoteViewport(sessionID: sessionID, fd: client.fd, cols: cols, rows: rows)
        case .paste(let id, let sessionID, let text, let submit):
            remotePaste(id: id, sessionID: sessionID, text: text, submit: submit, client: client)
        case .openPane(let id, let agentID, let axis, let relativeTo):
            remotePaneRequest(
                id: id,
                request: .open(agentID: agentID, axis: axis, cwd: nil, relativeTo: relativeTo, command: nil),
                client: client
            )
        case .closePane(let id, let agentID, let paneID):
            remotePaneRequest(id: id, request: .close(agentID: agentID, paneID: paneID), client: client)
        case .resizePaneSplit(let id, _, _, _):
            // Only a client from before terminals were tabs only sends this, for a divider its own
            // view drew. Terminals have no splits; the request is answered like any this host does
            // not serve, and the connection stays.
            send(.error(id: id, code: "unsupported", message: "Terminals are tabs and have no splits to resize."), to: client)
        case .listDir(let id, let path):
            remoteListDir(id: id, path: path, client: client)
        case .drain(let id):
            guard let handler = onDrainRequest else {
                send(.error(id: id, code: "unsupported", message: "This host doesn't drain on request."), to: client)
                return
            }
            send(.ok(id: id), to: client)
            hopToMain { handler() }
        case .hostUpdateGate(let id, let step):
            Task { [weak self, weak client] in
                guard let self else { return }
                let refusal: String? = switch step {
                case .reserve: await reserveHostUpdate() ? nil
                    : await hostUpdateBlockReason() ?? "Could not reserve the host or save agent recovery checkpoints."
                case .release: { releaseHostUpdate(); return nil }()
                case .canRestart: await hostUpdateCanRestart() ? nil : "The host isn't ready to restart."
                case .blockReason: await hostUpdateBlockReason()
                case .canTerminate: await withCheckedContinuation { done in
                    checkHostUpdateTermination { done.resume(returning: $0 ? nil : "The host isn't ready to restart.") }
                }
                }
                queue.async {
                    guard let client, self.clients[client.fd] === client else { return }
                    self.send(refusal.map { .error(id: id, code: "refused", message: $0) } ?? .ok(id: id), to: client)
                }
            }
        case .addSpace(let id, let path):
            remoteAddSpace(id: id, path: path, client: client)
        case .focusThread(let id, let agentID, let paneID):
            pushNotifications.focused = agentID
            localFocusedPane = paneID
            if let agentID { hopToMain { [weak self] in self?.onThreadFocused?(agentID) } }
            send(.ok(id: id), to: client)
        case .projectExecutors(let id, let update):
            applyProjectExecutors(update)
            send(.ok(id: id), to: client)
        case .startThread(let id, let thread):
            var request = RemoteCreateAgentRequest(
                spaceID: thread.spaceID ?? SpaceID(rawValue: ""), cwd: thread.cwd, model: thread.model, thinking: thread.thinking,
                initialPrompt: thread.initialPrompt, worktreeBranch: thread.worktreeBranch, worktreeBase: thread.worktreeBase,
                initialImages: thread.initialImages ?? [], serviceTier: thread.serviceTier)
            request.name = thread.name
            request.piSessionID = thread.piSessionID
            request.agentID = thread.agentID
            request.worktreePath = thread.worktreePath
            request.worktreeBranchExists = thread.worktreeBranchExists == true
            request.thinkingPicked = thread.thinkingPicked == true
            request.standalone = thread.spaceID == nil
            guard !request.standalone || thread.agentID != nil else {
                send(.error(id: id, code: "invalid", message: "A standalone thread needs its id."), to: client)
                return
            }
            remoteCreateAgent(id: id, request: request, client: client)
        case .spaceAction(let id, let spaceID, let action):
            let connection = ChangesUnchecked(value: client)
            Task { [weak self] in
                guard let self else { return }
                var failure: String?
                do { try await self.performSpaceAction(action, on: spaceID) } catch { failure = String(describing: error) }
                self.queue.async {
                    let client = connection.value
                    guard self.clients[client.fd] === client else { return }
                    if let failure { self.send(.error(id: id, code: "space_action", message: failure), to: client) }
                    else { self.send(.ok(id: id), to: client) }
                }
            }
        case .spaceLifecycle(let id, let spaceID, let action):
            let connection = ChangesUnchecked(value: client)
            Task { [weak self] in
                guard let self else { return }
                let reply: RemoteReply
                do {
                    try await self.performSpaceLifecycle(action, on: spaceID)
                    reply = .ok(id: id)
                } catch let error as ProjectFileError {
                    reply = .error(id: id, code: error.code, message: error.description)
                } catch {
                    reply = .error(id: id, code: "space_action", message: String(describing: error))
                }
                self.queue.async { self.send(reply, to: connection.value) }
            }
        case .spaceIcon(let id, let spaceID, let png):
            let connection = ChangesUnchecked(value: client)
            Task { [weak self] in
                guard let self else { return }
                let reply: RemoteReply
                do {
                    try await self.setSpaceIcon(png, on: spaceID)
                    reply = .ok(id: id)
                } catch let error as ProjectFileError {
                    reply = .error(id: id, code: error.code, message: error.description)
                } catch {
                    reply = .error(id: id, code: "space_icon", message: String(describing: error))
                }
                self.queue.async { self.send(reply, to: connection.value) }
            }
        case .projectRequest(let id, let request):
            let connection = ChangesUnchecked(value: client)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reply: RemoteReply
                do {
                    let space: Space
                    switch request {
                    case .register(let path, let name): space = try await self.registerProject(path: path, name: name).space
                    case .edit(let spaceID, let edit): space = try await self.editProject(spaceID, edit: edit)
                    case .child(let parentPath, let path, let name, let create):
                        space = try await self.addChildProject(parentPath: parentPath, path: path, name: name, create: create).space
                    }
                    reply = .spaceAdded(id: id, spaceID: space.id)
                } catch let error as ProjectFileError {
                    reply = .error(id: id, code: error.code, message: error.description)
                } catch {
                    reply = .error(id: id, code: "failed", message: String(describing: error))
                }
                self.queue.async { self.send(reply, to: connection.value) }
            }
        case .createAgent(let id, let spaceID, let cwd, let model, let thinking, let initialPrompt, let worktreeBranch, let worktreeBase, let worktreeFetchFirst, let initialImages, let serviceTier, let chosenID, let thinkingPicked):
            let images = initialImages ?? []
            // A client's chosen id names a new thread only (`createAgentIDCapability`).
            if let chosenID, store.state.agents.contains(where: { $0.id == chosenID }) {
                send(.error(id: id, code: "invalid", message: "A thread with that id already exists."), to: client)
                return
            }
            // Refused before anything is made: pi would refuse them once the agent exists.
            guard images.isEmpty || initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  NativeImage.fitOneSend(images) else {
                send(.error(id: id, code: "invalid", message: "A new thread takes up to \(NativeImage.maxPerSend) images of \(NativeImage.maxBytes / 1024 / 1024) MiB each, with a prompt."), to: client)
                return
            }
            var request = RemoteCreateAgentRequest(
                spaceID: spaceID,
                cwd: cwd,
                model: model,
                thinking: thinking,
                initialPrompt: initialPrompt,
                worktreeBranch: worktreeBranch,
                worktreeBase: worktreeBase,
                worktreeFetchFirst: worktreeFetchFirst,
                initialImages: images,
                serviceTier: serviceTier
            )
            request.thinkingPicked = thinkingPicked == true
            // An empty space is No space (`createAgentNoSpaceCapability`): a folder of its own, no checkout to branch.
            if spaceID.rawValue.isEmpty {
                guard worktreeBranch == nil else {
                    send(.error(id: id, code: "invalid", message: "A thread with no space has no repository for a worktree."), to: client)
                    return
                }
                (request.standalone, request.agentID, request.cwd) = (true, chosenID ?? AgentID(), nil)
            } else {
                request.agentID = chosenID
            }
            remoteCreateAgent(id: id, request: request, client: client)
        }
    }

    // MARK: - Browser tunnels (server queue)

    /// One frame of a tunnel from a remote client. A client that did not say it reads tunnel
    /// replies, or a host that has them off, refuses the open and ignores the rest.
    private func remoteTunnel(_ frame: BrowserTunnelFrame, client: ExtensionConnection) {
        guard offeredCapabilities.contains(RemoteProtocol.browserTunnelCapability),
              client.clientCapabilities.contains(RemoteProtocol.browserTunnelCapability) else {
            if case .open(let id, _, _) = frame {
                send(.tunnel(.close(tunnel: id, code: BrowserTunnelCode.unsupported)), to: client)
            }
            return
        }
        let session: BrowserTunnelSession
        if let existing = client.tunnels {
            session = existing
        } else {
            session = BrowserTunnelSession(host: tunnelHost, queue: queue, emit: { [weak self, weak client] frame in
                guard let self, let client else { return }
                self.send(.tunnel(frame), to: client)
            }, backlog: { [weak client] in client?.queuedReplyBytes ?? 0 })
            client.tunnels = session
        }
        session.handle(frame) { [weak self, weak client] agentID in
            guard let self, let client else { return false }
            return self.tunnelMayServe(agentID, client: client)
        }
    }

    /// Whether a tunnel may be opened for `agentID` by this client: the agent exists here, and is
    /// one the client is shown (a design's agent only to a client that sees designs).
    private func tunnelMayServe(_ agentID: AgentID, client: ExtensionConnection) -> Bool {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else { return false }
        return agent.designID == nil || seesDesigns(client)
    }

    /// The dev servers the agent's folder offers (`RemoteAgentQuery.devServers`), read off the
    /// server's queue.
    private func remoteDevServers(id: Int, agentID: AgentID, client: ExtensionConnection) {
        guard offeredCapabilities.contains(RemoteProtocol.browserTunnelCapability) else {
            send(.error(id: id, code: "unsupported", message: "This host does not carry Browser tunnels."), to: client)
            return
        }
        guard tunnelMayServe(agentID, client: client), let agent = store.state.agents.first(where: { $0.id == agentID }) else {
            send(.error(id: id, code: "no_such_agent", message: "Agent no longer exists on the host."), to: client)
            return
        }
        // The folder the thread runs in, as the app reads it (`agentCwd`): its layout's first pane.
        let folder = ((store.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.cwd
                        ?? store.state.spaces.first { $0.id == agent.spaceID }?.path ?? NSHomeDirectory()) as NSString)
            .expandingTildeInPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let servers = DevServerDiscovery.find(in: URL(fileURLWithPath: folder, isDirectory: true))
            self?.queue.async { self?.send(.agentResult(id: id, result: .devServers(servers)), to: client) }
        }
    }

    /// A thread's folder (`RemoteAgentQuery.files`, `.fileRead`, `files.v1`; `.fileWrite`, `files.write.v1`; `.fileCreate`,
    /// `files.create.v1`): only for
    /// a client that listed `files.v1` and is sent the agent (`remoteState`), inside the folder the thread runs in, off
    /// the server's queue. A save writes only over the text the client edited from.
    private func remoteFiles(id: Int, agentID: AgentID, query: RemoteAgentQuery, client: ExtensionConnection) {
        guard offeredCapabilities(to: client).contains(RemoteProtocol.filesCapability) else {
            send(.error(id: id, code: "unsupported", message: "Files needs a newer Shepherd on this device."), to: client)
            return
        }
        let shown = remoteState(store.state, for: client)
        guard let agent = shown.agents.first(where: { $0.id == agentID }),
              let folder = shown.tabs.first(where: { $0.id == agent.tabID })?.layout.firstLeaf.cwd
                ?? shown.spaces.first(where: { $0.id == agent.spaceID })?.path else {
            send(.error(id: id, code: "no_such_agent", message: "Agent no longer exists on the host."), to: client)
            return
        }
        let root = (folder as NSString).expandingTildeInPath
        let changes = changes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply: RemoteReply
            switch query {
            case .files(let path, let showHidden):
                switch ThreadFileSystem.listing(path, in: root, showHidden: showHidden) {
                case .success(let listing): reply = .agentResult(id: id, result: .files(listing))
                case .failure(let error): reply = .error(id: id, code: error.code, message: error.localizedDescription)
                }
            case .fileRead(let path):
                switch ThreadFileSystem.text(path, in: root) {
                case .success(let data): reply = .agentResult(id: id, result: .fileData(data))
                case .failure(let error): reply = .error(id: id, code: error.code, message: error.localizedDescription)
                }
            case .fileWrite(let path, let text, let expected):
                // The person's Save is not a running turn's: the engine knows the file while it is written.
                let span = (try? ThreadFileSystem.resolve(path, in: root).get()).map { changes.beginWrite(absolute: [$0]) }
                defer { if let span { changes.endWrite(span) } }
                reply = .agentResult(id: id, result: .fileWrite(ThreadFileSystem.save(path, in: root, text: text, expected: expected)))
            case .fileCreate(let path, let text):
                let span = (try? ThreadFileSystem.resolve((path as NSString).deletingLastPathComponent, in: root).get())
                    .map { changes.beginWrite(absolute: [($0 as NSString).appendingPathComponent((path as NSString).lastPathComponent)]) }
                defer { if let span { changes.endWrite(span) } }
                reply = .agentResult(id: id, result: .fileWrite(ThreadFileSystem.create(path, in: root, text: text)))
            default: return
            }
            self?.queue.async { self?.send(reply, to: client) }
        }
    }

    private func remotePaneRequest(id: Int, request: PaneRequest, client: ExtensionConnection) {
        guard let handler = onRemotePaneRequest else {
            send(.error(id: id, code: "unsupported", message: "host cannot mutate terminals"), to: client)
            return
        }
        hopToMain { [weak self] in
            handler(request) { outcome in
                guard let self else { return }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch outcome {
                    case .ok:
                        self.send(.ok(id: id), to: client)
                    case .opened(let pane):
                        self.send(.paneOpened(id: id, paneID: pane.id), to: client)
                    case .failed(let code, let message):
                        self.send(.error(id: id, code: code, message: message), to: client)
                    case .panes, .content:
                        self.send(.error(id: id, code: "protocol", message: "unexpected terminal reply"), to: client)
                    }
                }
            }
        }
    }

    /// Complete directory listings, including hidden directories and links to directories.
    /// Empty path starts at home. No filesystem work runs on the server queue.
    private func remoteListDir(id: Int, path: String, client: ExtensionConnection) {
        client.directoryReads.removeValue(forKey: id)?.task.cancel()
        guard activeDirectoryReads < Self.directoryReadLimit else {
            send(.error(id: id, code: "busy", message: "Directory reads are busy; try again."), to: client)
            return
        }
        activeDirectoryReads += 1
        let token = UUID()
        let timeout = directoryReadBound
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let enumerate = enumerateRemoteDirectory
        let task = Task.detached(executorPreference: BlockingTaskExecutor.shared, priority: .userInitiated) { [weak self] in
            let reply: RemoteReply
            do {
                reply = try Self.directoryListing(id: id, path: path, deadline: deadline, enumerate: enumerate)
            } catch {
                reply = .error(id: id, code: "timeout", message: "The directory read timed out; try again.")
            }
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.activeDirectoryReads -= 1
                guard self.clients[client.fd] === client, client.directoryReads[id]?.token == token else { return }
                client.directoryReads[id] = nil
                self.send(reply, to: client)
            }
        }
        client.directoryReads[id] = (token, task)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.clients[client.fd] === client, client.directoryReads[id]?.token == token else { return }
            client.directoryReads.removeValue(forKey: id)?.task.cancel()
            self.send(.error(id: id, code: "timeout", message: "The directory read timed out; try again."), to: client)
        }
    }

    private static func directoryListing(id: Int, path: String, deadline: ContinuousClock.Instant,
                                         enumerate: @Sendable (String) throws -> [String]) throws -> RemoteReply {
        func check() throws {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { throw CancellationError() }
        }
        try check()
        let fm = FileManager.default
        let resolved = path.isEmpty ? fm.homeDirectoryForCurrentUser.path : (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else {
            try check()
            return .error(id: id, code: "no_such_directory", message: "\(resolved) is not a directory on the host")
        }
        try check()
        let entries = (try? enumerate(resolved)) ?? []
        var names: [String] = []
        for name in entries {
            try check()
            var sub: ObjCBool = false
            if fm.fileExists(atPath: (resolved as NSString).appendingPathComponent(name), isDirectory: &sub), sub.boolValue {
                names.append(name)
            }
        }
        try check()
        names.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        try check()
        let parent = resolved == "/" ? nil : (resolved as NSString).deletingLastPathComponent
        return .dirListing(id: id, path: resolved, parent: parent, dirs: names)
    }

    static let unnamedLoopID = "A loop's id must be a plain name, not a path."

    /// A remote client managing an automation. Everything but reading its runs goes through
    /// `onAutomationRequest`, the handler an agent's `automation_*` tools reach, so a remote
    /// change follows the same rules as a local one.
    private func remoteAutomation(id: Int, automationID: AutomationID, request incoming: RemoteAutomationRequest, client: ExtensionConnection) {
        let scope: AutomationDeliveryScope? = if case .reviewed(let value) = incoming { value } else { nil }
        let request = scope?.request ?? incoming
        let exists = store.state.automations.contains { $0.id == automationID }
        func fail(_ code: String, _ message: String) {
            send(.error(id: id, code: code, message: message), to: client)
        }
        if case .create = request {
            guard !exists else { return fail("conflict", "automation \(automationID) already exists") }
        } else if !exists {
            return fail("no_such_automation", "The loop no longer exists on the host.")
        }
        let reads: Bool = switch request {
        case .runs, .status, .markRead, .setRunPullRequest, .cycles, .cycle, .journal, .readings, .digest: true
        default: false
        }
        if !reads, store.state.automations.contains(where: { $0.id == automationID && $0.projectID != nil }) {
            return fail(Self.projectAutomationScopeError.code, Self.projectAutomationScopeError.description)
        }
        switch request {
        case .run, .runEvent, .retryStep:
            do { try checkDelivery(automationID, request: request, scope: scope) }
            catch { return fail(RemoteAutomationRequest.staleRevisionCode, String(describing: error)) }
        default: break
        }
        let routed: AutomationRequest
        let automation = store.state.automations.first { $0.id == automationID }
        let triggers = automationTriggers
        /// Engine requests answer off the queue, then reply on it.
        func answer(_ work: @escaping @Sendable () async throws -> RemoteAutomationResult) {
            Task { [weak self] in
                let result: Result<RemoteAutomationResult, Error>
                do { result = .success(try await work()) } catch { result = .failure(error) }
                self?.queue.async {
                    guard let self, self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let value): self.send(.automationResult(id: id, result: value), to: client)
                    case .failure(let error):
                        let message = "\(error)"
                        let code = message == AutomationDeliveryReview.changed ? RemoteAutomationRequest.staleRevisionCode : "failed"
                        self.send(.error(id: id, code: code, message: message), to: client)
                    }
                }
            }
        }
        switch request {
        case .reviewed: return fail("unsupported", "Invalid delivery guard.")
        case .runs:
            // A history that can't be read is an error, never an empty list: the page says why.
            if let problem = runLog.recheck() { return fail(RemoteAutomationRequest.runHistoryDamagedCode, problem) }
            send(.automationResult(id: id, result: .runs(runLog.runs(for: automationID, in: store.state))), to: client)
            return
        case .markRead(let runID):
            runLog.markRead(runID: runID)
            send(.automationResult(id: id, result: .ok), to: client)
            return
        case .setRunPullRequest(let agentID, let url):
            // This Mac's app reads it with its gh; no paired device sets one.
            guard client.isLocal else { return fail("unsupported", "Only Shepherd on this Mac records a run's pull request.") }
            guard url.hasPrefix("https://") else { return fail("invalid_url", "A pull request's address starts with https://.") }
            runLog.setPullRequest(agentID: agentID, url: url)
            send(.automationResult(id: id, result: .ok), to: client)
            return
        case .status:
            guard let automation else { return fail("no_such_automation", "The loop no longer exists on the host.") }
            return answer { .status(await triggers.status(of: automation)) }
        case .pause:
            return answer { try await self.pauseAutomationTriggers(automationID); return .ok }
        case .resume:
            return answer { try await triggers.resume(automationID); await triggers.tick(); return .ok }
        case .dismissEvent(let eventID):
            return answer { try await triggers.dismiss(automationID, eventID: eventID); return .ok }
        case .runEvent(let eventID):
            guard let automation else { return fail("no_such_automation", "The loop no longer exists on the host.") }
            return answer { try await triggers.runPending(automation, eventID: eventID, scope: scope); return .ok }
        case .setAllPaused(let paused):
            if paused {
                for item in store.state.automations where item.projectID == nil && item.isTriggered {
                    stopPendingAutomationWork(item.id)
                }
            }
            return answer { try await triggers.setAllPaused(paused); return .ok }
        case .readNow:
            // A Goal loop's metric, read now (a fresh reading is reused) and recorded like any other.
            guard let automation, automation.loop != nil else { return fail("not_a_loop", "Only a goal loop has a metric.") }
            return answer { .readings((try await triggers.readNow(automation)).map { [$0] } ?? []) }
        case .cycles, .cycle, .pick, .explore, .dismiss, .retryStep, .stopCycle, .journal, .addNote, .pinEntry, .deleteEntry,
             .readings, .digest, .addSignal:
            return remoteLoop(id: id, automationID: automationID, request: request, scope: scope, client: client)
        case .setEnabled(let enabled):
            routed = .update(automationID: automationID, name: nil, prompt: nil, cwd: nil, enabled: enabled)
        case .run:
            if let scope {
                guard onAutomationRequest != nil else { return fail("unsupported", "Host cannot manage loops without a GUI.") }
                return answer { try await self.startAutomation(automationID, scope: scope); return .ok }
            }
            routed = .start(automationID: automationID)
        case .stop:
            routed = .stop(automationID: automationID)
        case .delete:
            routed = .delete(automationID: automationID)
        case .create(let draft), .update(let draft):
            let fields: (name: String, prompt: String, cwd: String)
            switch Self.validatedAutomation(draft) {
            case .success(let valid): fields = valid
            case .failure(let error): return fail(error.code, error.message)
            }
            if case .create = request {
                guard LoopStore.isFolderID(automationID) else { return fail("invalid_automation", Self.unnamedLoopID) }
                var automation = Automation(id: automationID, name: fields.name, prompt: fields.prompt, cwd: fields.cwd,
                                            enabled: draft.enabled)
                if let settings = draft.appliedSettings {
                    do { try settings.apply(to: &automation) } catch { return fail("invalid_automation", error.message) }
                }
                routed = .create(automation: automation, start: false)
            } else {
                routed = .update(automationID: automationID, name: fields.name, prompt: fields.prompt, cwd: fields.cwd,
                                 enabled: draft.enabled, settings: draft.appliedSettings)
            }
        }
        guard let handler = onAutomationRequest else {
            return fail("unsupported", "Host cannot manage loops without a GUI.")
        }
        hopToMain { [weak self] in
            handler(routed) { outcome in
                guard let self else { return }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch outcome {
                    case .failed(let code, let message): self.send(.error(id: id, code: code, message: message), to: client)
                    case .ok, .automations: self.send(.automationResult(id: id, result: .ok), to: client)
                    }
                }
            }
        }
    }

    /// A Goal loop's cycles, journal, readings and digest (`RemoteProtocol.loopsCapability`), served
    /// from `loopStore` on the queue. Cycle controls are fenced by the cycle's revision; the cycle
    /// runtime that acts on them isn't here yet, so a control that passes the fence is refused.
    private func remoteLoop(id: Int, automationID: AutomationID, request: RemoteAutomationRequest,
                            scope: AutomationDeliveryScope? = nil, client: ExtensionConnection) {
        func fail(_ code: String, _ message: String) { send(.error(id: id, code: code, message: message), to: client) }
        func reply(_ result: RemoteAutomationResult) { send(.automationResult(id: id, result: result), to: client) }
        let loops = loopStore
        do {
            switch request {
            case .cycles(let limit):
                return reply(.cycles(Array(try loops.cycles(automationID).suffix(max(1, min(limit, LoopStore.cycleLimit))))))
            case .cycle(let cycleID):
                guard let cycle = try loops.cycle(automationID, cycleID: cycleID) else { return fail("no_such_cycle", "The cycle no longer exists on the host.") }
                return reply(.cycle(cycle))
            case .journal(let before, let limit, let kind, let beforeID):
                return reply(.journal(loops.journal(automationID, before: before, beforeID: beforeID, limit: limit, kind: kind)))
            case .readings(let since):
                return reply(.readings(loops.readings(automationID, since: since)))
            case .digest(let day):
                let today = LoopStore.day(Date(), calendar: .current)
                return reply(.digest(loops.digest(day: day) ?? LoopDigest(day: day ?? today, builtAt: 0)))
            default: break
            }
            // The rest change a loop: only a Goal loop has one.
            guard self.store.state.automations.first(where: { $0.id == automationID })?.loop != nil else {
                return fail("not_a_loop", "Only a goal loop keeps cycles and a journal.")
            }
            switch request {
            case .pick(let cycleID, let revision, _, _), .explore(let cycleID, let revision, _), .dismiss(let cycleID, let revision, _, _),
                 .retryStep(let cycleID, let revision, _), .stopCycle(let cycleID, let revision):
                guard let cycle = try loops.cycle(automationID, cycleID: cycleID) else { return fail("no_such_cycle", "The cycle no longer exists on the host.") }
                guard cycle.revision == revision else {
                    return fail(RemoteAutomationRequest.staleRevisionCode, "The cycle changed since you looked; read it again.")
                }
                let event: LoopCycles.Event = switch request {
                case .pick(_, _, let optionID, let text): .pick(optionID: optionID, text: text, by: .person)
                case .explore(_, _, let suggestionID): .explore(suggestionID: suggestionID)
                case .dismiss(_, _, let suggestionID, let reason): .dismiss(suggestionID: suggestionID, reason: reason)
                case .retryStep(_, _, let step): .retry(step)
                default: .stop
                }
                do { try loopControl(automationID, cycleID: cycleID, revision: revision, event, scope: scope) } catch {
                    return fail(error.code, error.message)
                }
                return reply(.ok)
            case .addNote(let text):
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return fail("invalid_note", "A note needs some text.") }
                // Such a loop, kept by an older state file, has no journal to write to.
                guard LoopStore.isFolderID(automationID) else { return fail("invalid_automation", Self.unnamedLoopID) }
                loops.append(automationID, LoopJournalEntry(at: Date().timeIntervalSince1970, kind: .note,
                                                            text: AutomationRunText.bounded(text, bytes: 4 * 1024)))
                return reply(.ok)
            case .pinEntry(let entryID, let pinned):
                guard try loops.setPinned(automationID, entryID: entryID, pinned: pinned) else { return fail("no_such_entry", "The journal entry no longer exists.") }
                return reply(.ok)
            case .deleteEntry(let entryID):
                guard try loops.deleteEntry(automationID, entryID: entryID) else { return fail("no_such_entry", "The journal entry no longer exists.") }
                return reply(.ok)
            case .addSignal(let name, let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fail("invalid_signal", "A signal needs some text.") }
                try loops.addSignal(automationID, name: name, text: text)
                return reply(.ok)
            default:
                return fail("unsupported", "Not a loop request.")
            }
        } catch let damaged as LoopStore.Damaged {
            fail(RemoteAutomationRequest.loopDamagedCode, damaged.description)
        } catch {
            fail("failed", "\(error)")
        }
    }

    struct AutomationDraftError: Error, Equatable {
        let code: String
        let message: String
    }

    /// A remote client reading or saving this host's root instructions. They are two small
    /// files behind the store's lock, so the server answers here, with or without a GUI; a save
    /// or a restore tells the GUI, whose Settings page follows.
    private func remoteInstructions(id: Int, request: RemoteInstructionsRequest, client: ExtensionConnection) {
        do {
            let snapshot: InstructionsSnapshot
            switch request {
            case .fetch:
                snapshot = instructions.snapshot()
            case .save(let file, let content, let origin, let sync):
                // An empty origin is this Mac's own app, as the store's nil.
                snapshot = try instructions.save(file, content: content, origin: origin.isEmpty ? nil : origin, sync: sync)
                announceInstructions(snapshot)
            case .restore(let revisionID, let origin):
                snapshot = try instructions.restore(revisionID: revisionID, origin: origin.isEmpty ? nil : origin)
                announceInstructions(snapshot)
            }
            send(.instructions(id: id, snapshot: snapshot), to: client)
        } catch InstructionsStore.StoreError.noSuchRevision {
            send(.error(id: id, code: "no_such_revision", message: InstructionsStore.StoreError.noSuchRevision.description), to: client)
        } catch {
            send(.error(id: id, code: "write_failed", message: String(describing: error)), to: client)
        }
    }

    /// Dictation's vocabulary: read it, or replace it and tell this Mac's apps (each reads it again; other clients read it
    /// when they next look).
    private func remoteDictation(_ input: RouteInput) {
        guard case .dictation(let id, let request) = input.request else { return }
        switch request {
        case .fetch:
            input.send(.dictation(id: id, vocabulary: dictationVocabulary.vocabulary()))
        case .setWords(let words):
            do {
                let before = dictationVocabulary.vocabulary().revision
                let vocabulary = try dictationVocabulary.setWords(words)
                if vocabulary.revision != before { pushSettingsChanged(.dictation) }
                input.send(.dictation(id: id, vocabulary: vocabulary))
            } catch {
                input.send(.error(id: id, code: "write_failed", message: "Couldn't save dictation's vocabulary: \(error.localizedDescription)"))
            }
        }
    }

    private func announceInstructions(_ snapshot: InstructionsSnapshot) {
        pushSettingsChanged(.instructions)
        guard let handler = onInstructionsChanged else { return }
        hopToMain { handler(snapshot) }
    }

    private func remoteSuggestions(id: Int, request: RemoteSuggestionsRequest, client: ExtensionConnection) {
        do {
            let snapshot: SuggestionsSnapshot
            switch request {
            case .fetch:
                snapshot = try suggestions.snapshot()
            case .configure(let settings):
                snapshot = try suggestions.configure(settings)
            case .add(let suggestionID, let line, let file):
                if let line, let problem = InstructionsText.suggestionProblem(line) {
                    send(.error(id: id, code: "invalid", message: problem), to: client)
                    return
                }
                snapshot = try suggestions.add(suggestionID, line: line, file: file)
                announceInstructions(instructions.snapshot())
            case .addAll:
                snapshot = try suggestions.addAll()
                announceInstructions(instructions.snapshot())
            case .dismiss(let suggestionID):
                snapshot = try suggestions.dismiss(suggestionID)
            case .undo(let addedID):
                snapshot = try suggestions.undo(addedID)
                announceInstructions(instructions.snapshot())
            }
            if request != .fetch { announceSuggestions(snapshot) }
            send(.suggestions(id: id, snapshot: snapshot), to: client)
        } catch SuggestionsStore.StoreError.damaged(let url) {
            send(.error(id: id, code: "suggestions_unavailable", message: SuggestionsStore.StoreError.damaged(url).description), to: client)
        } catch SuggestionsStore.StoreError.noSuchSuggestion {
            send(.error(id: id, code: "no_such_suggestion", message: SuggestionsStore.StoreError.noSuchSuggestion.description), to: client)
        } catch {
            send(.error(id: id, code: "write_failed", message: String(describing: error)), to: client)
        }
    }

    /// An agent's `suggest_instruction`: taken only while the experiment is on for its kind of
    /// agent and the file, and answered with what became of the line.
    private func suggestInstruction(id: Int, agentID: AgentID, line: String, reason: String, file: InstructionFile?,
                                    client: ExtensionConnection) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
            return
        }
        let kind: SuggestionSource.Kind = Self.unattendedAgentIDs(in: store.state).contains(agentID) ? .automation : .thread
        let file = file ?? .agents
        do {
            guard file == .agents || agent.runsOnPi,
                  try suggestions.snapshot().settings.files(for: kind).contains(file) else {
                reply(.error(id: id, code: "suggestions_off",
                             message: "The user hasn't turned on suggestions for \(file.fileName) from this agent."), to: client)
                return
            }
            if let problem = InstructionsText.suggestionProblem(line) {
                reply(.error(id: id, code: "invalid", message: problem), to: client)
                return
            }
            let result = try suggestions.suggest(line: line, reason: String(reason.prefix(600)), file: file,
                                                 source: SuggestionSource(kind: kind, name: agent.name))
            if result.outcome == .waiting { announceSuggestions(result.snapshot) }
            reply(.suggestion(id: id, outcome: result.outcome), to: client)
        } catch {
            reply(.error(id: id, code: "write_failed", message: "Suggested instructions are unavailable. Tell the user to open Settings › Experiments."), to: client)
        }
    }

    /// An agent's `mcp_setup`: validates bounded fields, resolves its owning space, and waits for the app's add flow.
    private func mcpSetup(id: Int, agentID: AgentID, request: MCPSetupDraft, client: ExtensionConnection) {
        func refuse(_ code: String, _ message: String) { reply(.error(id: id, code: code, message: message), to: client) }
        // Pi's extension requests use a short-lived socket, so `client.agentID` is not set. The
        // caller identity was checked from this socket's peer PID in `handleLine`.
        let isBoundPi = client.hostTools == nil && connection(client, speaksFor: agentID)
        let isBoundHostTool = client.hostTools.map { binding in
            binding.agentID == agentID && hostToolsBindingLive(agentID: binding.agentID, sessionID: binding.sessionID)
        } ?? false
        guard isBoundPi || isBoundHostTool else {
            refuse("not_requester", "MCP setup can only be requested by the bound interactive thread.")
            return
        }
        guard !pendingMCPSetups.values.contains(where: { $0.agentID == agentID && $0.requestID == id }) else {
            refuse("duplicate_request", "This MCP setup request is already waiting for a user decision.")
            return
        }
        let state = store.state
        guard let agent = state.agents.first(where: { $0.id == agentID }) else {
            refuse("no_such_agent", "The requesting thread is no longer available.")
            return
        }
        guard !state.isDesignAgent(agent), agent.designID == nil, agent.coordinatorFor == nil,
              agent.startedBy == nil, agent.dispatchedFrom == nil, agent.automationOrigin == nil,
              !Self.unattendedAgentIDs(in: state).contains(agentID) else {
            refuse("not_interactive", "MCP setup proposals are available from an interactive thread.")
            return
        }
        let sessionID = client.hostTools?.sessionID ?? mcpSetupBoundSessionID(agentID, state: state)
        if let binding = client.hostTools, (binding.agentID != agentID || binding.sessionID != sessionID
                                             || !hostToolsBindingLive(agentID: agentID, sessionID: binding.sessionID)) {
            refuse("stale_request", "The requesting thread's live session changed. Submit the proposal again.")
            return
        }
        if client.hostTools == nil, mcpSetupBoundSessionID(agentID, state: state) != sessionID {
            refuse("stale_request", "The requesting thread's live session changed. Submit the proposal again.")
            return
        }
        let nameScalars = request.name.unicodeScalars
        let nameCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard (1...64).contains(request.name.utf8.count), nameScalars.allSatisfy(nameCharacters.contains) else {
            refuse("invalid_name", "Use a server name with letters, digits, hyphens or underscores, up to 64 bytes.")
            return
        }
        let remote = request.url != nil
        let local = request.command != nil
        guard remote != local else {
            refuse("invalid_server", "Provide either a remote URL or a local command and arguments.")
            return
        }
        if let urlText = request.url {
            guard urlText == urlText.trimmingCharacters(in: .whitespacesAndNewlines), urlText.utf8.count <= 2048,
                  let url = URL(string: urlText), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  request.command == nil, request.args.isEmpty else {
                refuse("invalid_url", "Use an HTTP or HTTPS URL without embedded credentials, query or fragment.")
                return
            }
        } else if let command = request.command {
            let argumentBytes = request.args.reduce(0) { $0 + $1.utf8.count }
            let hasControls = command.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
                || request.args.contains { value in value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
            let credentialValues = [command] + request.args
            let credentialFlags: Set<String> = ["--header", "--headers", "--http-header", "--env", "--env-file", "-e",
                                                "--api-key", "--apikey", "--api_key", "--key", "--private-key", "--token",
                                                "--access-token", "--auth-token", "--secret", "--password", "--passwd",
                                                "--credential", "--credentials", "--authorization", "--client-secret"]
            let credentialWords: Set<String> = ["token", "secret", "password", "passwd", "credential", "credentials",
                                                "authorization", "apikey", "bearer", "basic", "accesskey", "clientsecret"]
            let credentialArgument = credentialValues.contains { value in
                let argument = value.lowercased()
                if argument.contains("${") || argument.contains("keychain:") || argument.contains("bearer ") || argument.contains("basic ") {
                    return true
                }
                let flag = String(argument.split(separator: "=", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
                if value == "-H" || credentialFlags.contains(flag) { return true }
                if argument.range(of: #"^[A-Z_][A-Z0-9_]{0,63}=.+$"#, options: .caseInsensitive) != nil { return true }
                let words = argument.split { !$0.isLetter && !$0.isNumber }.map(String.init)
                return words.contains(where: credentialWords.contains)
            }
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, command.utf8.count <= 1024,
                  request.args.count <= 64, argumentBytes <= 8192, !hasControls, !credentialArgument else {
                refuse("invalid_command", credentialArgument
                       ? "Credential flags and values are not accepted in MCP setup arguments; add credentials in the user-reviewed fields."
                       : "Use a local command up to 1,024 bytes and at most 64 plain arguments.")
                return
            }
        }

        let scope: MCPSetupScope
        let spaceID: SpaceID?
        switch request.destination {
        case .global:
            scope = .global
            spaceID = nil
        case .owningSpace:
            guard let space = state.spaces.first(where: { $0.id == agent.spaceID && !$0.hidden }) else {
                refuse("no_owning_space", "This thread has no editable owning space. Choose global MCP servers.")
                return
            }
            scope = .space(space.id, name: space.name)
            spaceID = space.id
        }

        let proposal = MCPSetupProposal(agentID: agentID, ownerSpaceID: agent.spaceID, sessionID: sessionID, scope: scope, draft: request,
                                        expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970 * 1000)
        pendingMCPSetups[proposal.id] = PendingMCPSetup(fd: client.fd, requestID: id, agentID: agentID,
                                                        ownerSpaceID: agent.spaceID, destinationSpaceID: spaceID,
                                                        sessionID: sessionID,
                                                        refreshAssignment: mcpRefreshAssignment(for: agentID, in: state))
        relayToApp(.mcpSetup(proposal: proposal)) { [weak self, weak client] result in
            guard let self, let pending = self.pendingMCPSetups[proposal.id],
                  pending.fd == client?.fd, pending.requestID == id,
                  let client, self.clients[client.fd] === client else { return }
            let currentState = self.store.state
            guard let current = currentState.agents.first(where: { $0.id == agentID }) else {
                self.pendingMCPSetups.removeValue(forKey: proposal.id)
                self.cancellingMCPSetups.remove(proposal.id)
                self.reply(.error(id: id, code: "stale_request", message: "The requesting thread is no longer available."), to: client)
                return
            }
            let stillOwnsScope = current.spaceID == pending.ownerSpaceID && (pending.destinationSpaceID.map { targetID in
                current.spaceID == targetID && currentState.spaces.contains(where: { space in space.id == targetID && !space.hidden })
            } ?? true)
            guard !currentState.isDesignAgent(current), current.designID == nil, current.coordinatorFor == nil,
                  current.startedBy == nil, current.dispatchedFrom == nil, current.automationOrigin == nil,
                  !Self.unattendedAgentIDs(in: currentState).contains(agentID),
                  stillOwnsScope, self.mcpSetupCallerSessionIsCurrent(pending, client: client, state: currentState) else {
                self.pendingMCPSetups.removeValue(forKey: proposal.id)
                self.cancellingMCPSetups.remove(proposal.id)
                self.reply(.error(id: id, code: "stale_request", message: "The requesting thread or its MCP scope changed. Submit the proposal again."), to: client)
                return
            }
            guard let result else {
                self.pendingMCPSetups.removeValue(forKey: proposal.id)
                self.cancellingMCPSetups.remove(proposal.id)
                self.reply(.error(id: id, code: "review_unavailable", message: "The local Shepherd app did not complete MCP setup review."), to: client)
                return
            }
            if case .failed("stale_request", _) = result {
                self.pendingMCPSetups.removeValue(forKey: proposal.id)
                self.cancellingMCPSetups.remove(proposal.id)
                self.reply(.error(id: id, code: "stale_request", message: "The approved MCP configuration or requesting thread changed. Submit the proposal again."), to: client)
                return
            }
            guard case .mcpSetup(let outcome, let configReceipt) = result else {
                self.pendingMCPSetups.removeValue(forKey: proposal.id)
                self.cancellingMCPSetups.remove(proposal.id)
                self.reply(.error(id: id, code: "invalid_reply", message: "The local Shepherd app returned an unexpected MCP setup result."), to: client)
                return
            }
            guard outcome == .saved else {
                self.pendingMCPSetups.removeValue(forKey: proposal.id)
                self.cancellingMCPSetups.remove(proposal.id)
                self.reply(.mcpSetup(id: id, scope: proposal.scope, outcome: outcome), to: client)
                return
            }
            let cancelled = self.cancellingMCPSetups.contains(proposal.id)
            Task { @MainActor [weak self, weak client] in
                guard let self, let client else { return }
                let requested = cancelled ? false : await self.requestMCPSetupRefreshIfCurrent(
                    pending, proposalID: proposal.id, scope: proposal.scope, configReceipt: configReceipt)
                self.queue.async {
                    guard let latest = self.pendingMCPSetups.removeValue(forKey: proposal.id),
                          latest.fd == client.fd, latest.requestID == id,
                          self.clients[client.fd] === client else { return }
                    let cancelledDuringAcceptance = self.cancellingMCPSetups.contains(proposal.id)
                    self.cancellingMCPSetups.remove(proposal.id)
                    let finalState = self.store.state
                    guard let finalAgent = finalState.agents.first(where: { $0.id == agentID }),
                          finalAgent.spaceID == latest.ownerSpaceID,
                          (latest.destinationSpaceID.map({ targetID in
                              finalState.spaces.contains(where: { $0.id == targetID && !$0.hidden })
                                  && finalAgent.spaceID == targetID
                          }) ?? true),
                          self.mcpSetupCallerSessionIsCurrent(latest, client: client, state: finalState) else {
                        self.reply(.error(id: id, code: "stale_request", message: "The requesting thread or its MCP scope changed. Submit the proposal again."), to: client)
                        return
                    }
                    let assignmentCurrent = self.mcpRefreshAssignmentIsCurrent(agentID, expected: latest.refreshAssignment, in: finalState)
                    guard let finalOutcome = mcpSetupOutcomeAfterSavedConfig(
                        refreshAccepted: requested, cancelled: cancelled || cancelledDuringAcceptance,
                        assignmentCurrent: assignmentCurrent) else {
                        self.reply(.error(id: id, code: "stale_request", message: "The requesting thread or its MCP scope changed. Submit the proposal again."), to: client)
                        return
                    }
                    self.reply(.mcpSetup(id: id, scope: proposal.scope, outcome: finalOutcome), to: client)
                }
            }
        }
    }

    /// Server queue: the Pi peer or host-tools session and its owner still match the proposal.
    private func mcpSetupCallerSessionIsCurrent(_ pending: PendingMCPSetup, client: ExtensionConnection, state: ShepherdState) -> Bool {
        if let binding = client.hostTools {
            return binding.agentID == pending.agentID && binding.sessionID == pending.sessionID
                && hostToolsBindingLive(agentID: pending.agentID, sessionID: binding.sessionID)
        }
        guard connection(client, speaksFor: pending.agentID) else { return false }
        return mcpSetupBoundSessionID(pending.agentID, state: state) == pending.sessionID
    }

    /// Server queue: the requesting agent's live pane session, if it has been bound yet.
    private func mcpSetupBoundSessionID(_ agentID: AgentID, state: ShepherdState) -> SessionID? {
        guard let agent = state.agents.first(where: { $0.id == agentID }), let paneID = agent.paneID,
              let sessionID = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID)?.sessionID,
              self.agentID(forSession: sessionID) == agentID,
              let (session, _) = rpcSession(sessionID), session.isAlive, session.launchAgentID == agentID else { return nil }
        return sessionID
    }

    /// Main actor: revalidates the approved save against the live owner and session before requesting a refresh.
    @MainActor
    private func requestMCPSetupRefreshIfCurrent(_ pending: PendingMCPSetup, proposalID: UUID,
                                                  scope: MCPSetupScope, configReceipt: MCPSetupConfigReceipt?) async -> Bool? {
        let currentState = state
        guard let current = currentState.agents.first(where: { $0.id == pending.agentID }),
              current.spaceID == pending.ownerSpaceID, !currentState.isDesignAgent(current), current.designID == nil,
              current.coordinatorFor == nil, current.startedBy == nil, current.dispatchedFrom == nil,
              current.automationOrigin == nil, !Self.unattendedAgentIDs(in: currentState).contains(pending.agentID),
              pending.destinationSpaceID.map({ targetID in
                  current.spaceID == targetID && currentState.spaces.contains(where: { $0.id == targetID && !$0.hidden })
              }) ?? true else { return nil }
        let currentSessionID = current.paneID.flatMap { paneID in
            currentState.tabs.first(where: { $0.id == current.tabID })?.layout.leaf(withID: paneID)?.sessionID
        }
        if let configReceipt,
           !mcpSetupReceiptIsCurrent(configReceipt, proposalID: proposalID, scope: scope, pending: pending, state: currentState) {
            return nil
        }
        guard let expectedSessionID = pending.sessionID else { return false }
        guard currentSessionID == expectedSessionID else { return nil }
        guard mcpRefreshAssignmentIsCurrent(pending.agentID, expected: pending.refreshAssignment, in: currentState) else { return false }
        let acceptingIf: @Sendable () -> Bool = { [weak self] in
            guard let self,
                  let latest = self.pendingMCPSetups[proposalID],
                  latest.fd == pending.fd, latest.requestID == pending.requestID, latest.agentID == pending.agentID,
                  latest.ownerSpaceID == pending.ownerSpaceID, latest.destinationSpaceID == pending.destinationSpaceID,
                  latest.sessionID == pending.sessionID, latest.refreshAssignment == pending.refreshAssignment,
                  !self.cancellingMCPSetups.contains(proposalID),
                  let client = self.clients[latest.fd] else { return false }
            let latestState = self.store.state
            guard let agent = latestState.agents.first(where: { $0.id == latest.agentID }),
                  agent.spaceID == latest.ownerSpaceID, !latestState.isDesignAgent(agent), agent.designID == nil,
                  agent.coordinatorFor == nil, agent.startedBy == nil, agent.dispatchedFrom == nil,
                  agent.automationOrigin == nil, !Self.unattendedAgentIDs(in: latestState).contains(latest.agentID),
                  (latest.destinationSpaceID.map { targetID in
                      targetID == agent.spaceID && latestState.spaces.contains { $0.id == targetID && !$0.hidden }
                  } ?? true),
                  self.mcpSetupCallerSessionIsCurrent(latest, client: client, state: latestState),
                  self.mcpRefreshAssignmentIsCurrent(latest.agentID, expected: latest.refreshAssignment, in: latestState) else { return false }
            return true
        }
        return await requestMCPRefresh(for: pending.agentID, sessionID: expectedSessionID,
                                       assignment: pending.refreshAssignment, acceptingIf: acceptingIf)
    }

    /// Main actor: a successful OAuth result may refresh only the exact entry the app says it saved.
    /// Older clients omit the receipt and retain their existing non-OAuth save behavior.
    private func mcpSetupReceiptIsCurrent(_ receipt: MCPSetupConfigReceipt, proposalID: UUID,
                                          scope: MCPSetupScope, pending: PendingMCPSetup, state: ShepherdState) -> Bool {
        guard receipt.signature.count == 64,
              receipt.signature.allSatisfy({ $0.isHexDigit }) else { return false }
        let file: MCPConfigFile
        switch scope.kind {
        case .global:
            guard pending.destinationSpaceID == nil else { return false }
            file = mcpConfigFile
        case .space:
            guard let spaceID = scope.spaceID, pending.destinationSpaceID == spaceID,
                  pending.ownerSpaceID == spaceID,
                  let space = state.spaces.first(where: { $0.id == spaceID && !$0.hidden }) else { return false }
            let root = space.path == "~" ? hooks.home
                : (space.path.hasPrefix("~/") ? hooks.home + space.path.dropFirst(1) : space.path)
            file = MCPConfigFile(url: URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(".shepherd", isDirectory: true).appendingPathComponent("mcp.json"))
        }
        guard case .document(let document) = file.read(), let entry = document.server(receipt.name) else { return false }
        let normalizedName = receipt.name.replacingOccurrences(of: "-", with: "_")
        guard document.servers.filter({ $0.name.replacingOccurrences(of: "-", with: "_") == normalizedName }).count == 1 else {
            return false
        }
        return receipt.signature == MCPSetupConfigSignature.make(proposalID: proposalID, scope: scope,
                                                                  name: entry.name, entry: entry.json)
    }

    /// Server queue: an agent's app tool. Its space and folder are read here; the apps files and
    /// processes off the queue (`AppTools`), and the answer comes back to the queue.
    private func appTool(id: Int, agentID: AgentID, action: AppToolAction, name: String?, lines: Int?, edit: AppToolEdit?, client: ExtensionConnection) {
        let state = store.state
        guard let agent = state.agents.first(where: { $0.id == agentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
            return
        }
        let home = hooks.home
        let space = state.spaces.first { $0.id == agent.spaceID && !$0.hidden }.map { space in
            (id: space.id, name: space.name, root: space.path == "~" ? home : space.path.hasPrefix("~/") ? home + space.path.dropFirst() : space.path)
        }
        let tab = state.tabs.first { $0.id == agent.tabID }
        let cwd = (agent.paneID.flatMap { tab?.layout.leaf(withID: $0) } ?? tab?.layout.firstLeaf)?.cwd
        let place = AppTools.Place(space: space, cwd: cwd, home: home, unattended: Self.unattendedAgentIDs(in: state).contains(agentID))
        let apps = self.apps
        Task.detached { [weak self] in
            let result = await AppTools.serve(action, name: name, lines: lines, edit: edit, place: place, apps: apps)
            self?.queue.async {
                switch result {
                case .success(let text):
                    // Settings and the thread header read the space's apps again.
                    if action == .save || action == .remove { self?.pushSettingsChanged(.apps) }
                    self?.reply(.appResult(id: id, text: text), to: client)
                case .failure(let refusal): self?.reply(.error(id: id, code: refusal.code, message: refusal.message), to: client)
                }
            }
        }
    }

    /// Server queue: a remote client's thread header lists, runs or stops a space's apps
    /// (`apps.v1`); this Mac's app runs Settings › Apps' and reads their output (`apps.v2`). The
    /// space and the thread's folder are read here; the files and processes off the queue
    /// (`AppTools.remote`).
    private func remoteApps(id: Int, request: RemoteAppsRequest, client: ExtensionConnection) {
        let state = store.state
        let home = hooks.home
        var place = AppTools.Place(space: nil, cwd: nil, home: home, unattended: false)
        if let spaceID = request.spaceID {
            guard let space = state.spaces.first(where: { $0.id == spaceID && !$0.hidden }) else {
                send(.error(id: id, code: "no_such_space", message: "That space isn't on this host."), to: client)
                return
            }
            let root = space.path == "~" ? home : space.path.hasPrefix("~/") ? home + space.path.dropFirst() : space.path
            place.space = (space.id, space.name, root)
            if case .run(_, _, _, let agentID?) = request, let agent = state.agents.first(where: { $0.id == agentID && $0.spaceID == space.id }) {
                let tab = state.tabs.first { $0.id == agent.tabID }
                place.cwd = (agent.paneID.flatMap { tab?.layout.leaf(withID: $0) } ?? tab?.layout.firstLeaf)?.cwd
            }
        }
        let apps = self.apps
        Task.detached { [weak self] in
            let result = await AppTools.remote(request, place: place, apps: apps)
            self?.queue.async {
                guard let self, self.clients[client.fd] === client else { return }
                switch result {
                case .success(let answer): self.send(.apps(id: id, result: answer), to: client)
                case .failure(let refusal): self.send(.error(id: id, code: refusal.code, message: refusal.message), to: client)
                }
            }
        }
    }

    private func announceSuggestions(_ snapshot: SuggestionsSnapshot) {
        pushSettingsChanged(.suggestions)
        guard let handler = onSuggestionsChanged else { return }
        hopToMain { handler(snapshot) }
    }

    /// Server queue: one remote design request (`designs.v1`), answered by the server itself
    /// with no GUI hop, through the same mutations the host's canvas uses. Refused while the
    /// Design tool is off here. Files are read and written on the design store's queue.
    private func remoteDesign(id: Int, request: RemoteDesignRequest, client: ExtensionConnection) {
        guard designsServed, advertisedCapabilities.contains(RemoteProtocol.designsCapability) else {
            send(.error(id: id, code: RemoteDesignCode.off, message: "The Design tool is off on this host."), to: client)
            return
        }
        if let needed = request.capability, !advertisedCapabilities.contains(needed) {
            send(.error(id: id, code: "unsupported", message: "This host doesn't take that design request."), to: client)
            return
        }
        if case .watch(let designIDs) = request {
            // Pushes go only to a client that said it reads them.
            guard client.knowsDesigns else {
                send(.error(id: id, code: "update_required", message: "This client doesn't read pushed design changes."), to: client)
                return
            }
            client.watchedDesigns = Set(designIDs)
            send(.design(id: id, result: .ok), to: client)
            return
        }
        if case .create(let draft) = request {
            remoteCreateDesign(id: id, draft: draft, client: client)
            return
        }
        if case .ensureAgent(let designID) = request {
            remoteEnsureDesignAgent(id: id, designID: designID, client: client)
            return
        }
        if case .buildSystem(let spaceID) = request {
            remoteBuildDesignSystem(id: id, spaceID: spaceID, client: client)
            return
        }
        switch request {
        case .importBegin, .importChunk, .importFinish, .importCancel:
            remoteDesignImport(id: id, request: request, client: client)
            return
        case .importPrepare, .importConfirm, .importDiscard:
            localDesignImport(id: id, request: request, client: client)
            return
        case .mentionCatalog where !client.isLocal:
            send(.error(id: id, code: "local_only", message: "The whole catalog goes only to this Mac's app."), to: client)
            return
        default:
            break
        }
        let service = RemoteDesignService(server: self)
        // The connection is only touched back on the server queue.
        let connection = ChangesUnchecked(value: client)
        let limit = maxPayloadBytes(for: client)
        Task.detached { [weak self] in
            let answer: RemoteReply
            do {
                answer = .design(id: id, result: try await service.answer(request))
            } catch {
                let refusal = RemoteDesignRefusal(error)
                answer = .error(id: id, code: refusal.code, message: refusal.message)
            }
            // Encoded here, not on the server queue: a reply carries up to a chunk of file bytes.
            let payload: Data
            if let encoded = try? NDJSON.encode(answer), encoded.count - 1 <= limit {
                payload = encoded
            } else if let refusal = try? NDJSON.encode(RemoteReply.error(id: id, code: "too_large",
                                                                          message: "The answer exceeds the remote payload limit.")) {
                payload = refusal
            } else {
                return
            }
            self?.queue.async {
                let client = connection.value
                guard let self, self.clients[client.fd] === client else { return }
                self.enqueuePayload(payload, to: client)
            }
        }
    }

    /// Issues & PRs for a remote client: the same `forge` answer this Mac's app gets, run off
    /// the queue (gh can take seconds) and sent back on it.
    private func remoteForge(id: Int, request: RemoteForgeRequest, client: ExtensionConnection) {
        let connection = ChangesUnchecked(value: client)
        let context = forgeContext()
        let forge = forge
        Task.detached { [weak self] in
            let answer: RemoteReply = switch await forge.answer(request, context: context) {
            case .success(let value): .forgeResult(id: id, result: value)
            case .failure(let error): .error(id: id, code: error.code.rawValue, message: error.message)
            }
            guard let payload = (try? NDJSON.encode(answer)).flatMap({ $0.count - 1 <= NDJSON.maxPayloadBytes ? $0 : nil })
                ?? (try? NDJSON.encode(RemoteReply.error(id: id, code: "too_large", message: "The answer exceeds the remote payload limit."))) else { return }
            self?.queue.async {
                guard let self, self.clients[connection.value.fd] === connection.value else { return }
                self.enqueuePayload(payload, to: connection.value)
            }
        }
    }

    /// Server queue: tells the remote clients watching a design that it changed: its files (at
    /// `revision`), its comments (at `commentsRevision`), or both.
    private func pushDesignChanged(_ designID: DesignID, revision: UInt64?, commentsRevision: UInt64?) {
        guard designsServed else { return }
        let watchers = clients.values.filter { $0.isRemote && $0.authenticated && $0.knowsDesigns && $0.watchedDesigns.contains(designID) }
        guard !watchers.isEmpty,
              let payload = try? NDJSON.encode(RemoteReply.designChanged(designID: designID, revision: revision,
                                                                         commentsRevision: commentsRevision)) else { return }
        for client in watchers { enqueuePayload(payload, to: client) }
    }

    /// A design's comments changed: the app's canvas and the remote clients watching it pull them.
    func designCommentsChanged(_ designID: DesignID) async {
        let revision = try? await designs.comments(designID).revision
        await enqueueValue {
            self.designRevised(designID)
            // The fleet's copy follows at once, as a board write's does, not at the next file event.
            self.fleet?.syncEngine.localChanged()
            self.pushDesignChanged(designID, revision: nil, commentsRevision: revision)
        }
    }

    /// Any thread: the daily look for newer skill commits, when it's due (`SkillsStore.checkUpdatesIfDue`),
    /// on the skills queue; a check that ran tells this Mac's app, whose Skills page reads it again.
    public func checkSkillUpdatesIfDue() {
        let skillsStore = skills
        skillsQueue.async { [weak self] in
            guard skillsStore.checkUpdatesIfDue() != nil else { return }
            self?.queue.async { self?.pushSettingsChanged(.skills) }
        }
    }

    /// A remote client reading or changing this host's skills, on a skills queue; its answer comes
    /// back here, and a change tells the GUI, whose Skills page follows.
    private func remoteSkills(id: Int, request: RemoteSkillsRequest, client: ExtensionConnection) {
        let skillsStore = self.skills, git = skillsQueue, files = skillsFilesQueue
        let fetches = switch request {
        case .lookUp, .install, .checkUpdates: true
        case .fetch, .installFiles, .setOn, .setInvocation, .remove, .restore, .configure: false
        }
        let work: @Sendable (Set<String>?) -> Void = { [weak self] present in
            let outcome: Result<RemoteSkillsResult, SkillsStore.StoreError>
            do {
                outcome = .success(try skillsStore.perform(request, present: present))
            } catch let error as SkillsStore.StoreError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.writeFailed(error.localizedDescription))
            }
            guard let self else { return }
            let answer: @Sendable () -> Void = {
                var result = outcome
                // Read again where the other changes are made, so an answer that waited on git never undoes, on the
                // client's page, one answered before it.
                if fetches, case .success(.skills) = result { result = .success(.skills(skillsStore.withPi(skillsStore.snapshot()))) }
                self.answerSkills(result, id: id, request: request, client: client)
            }
            if fetches { files.async(execute: answer) } else { answer() }
        }
        if case .install = request {
            // Read ahead of any later request: a removal made while this waits for git must stay one.
            files.async {
                let present = skillsStore.installedNames()
                git.async { work(present) }
            }
        } else {
            (fetches ? git : files).async { work(nil) }
        }
    }

    private func answerSkills(_ result: Result<RemoteSkillsResult, SkillsStore.StoreError>, id: Int, request: RemoteSkillsRequest,
                              client: ExtensionConnection) {
        queue.async {
            if request.changesSkills, case .success(.skills(let snapshot)) = result {
                self.pushSettingsChanged(.skills)
                self.fleet?.syncEngine.localChanged()
                if let handler = self.onSkillsChanged { self.hopToMain { handler(snapshot) } }
            }
            guard self.clients[client.fd] === client else { return }
            switch result {
            case .success(let answer): self.send(.skills(id: id, result: answer), to: client)
            case .failure(let error): self.send(.error(id: id, code: error.code, message: error.description), to: client)
            }
        }
    }

    /// A remote client's Settings › Hooks request, on this host's files: the catalog reads the
    /// spaces the app keeps (shown ones), as the Mac's page does.
    private func remoteHooks(id: Int, request: RemoteHooksRequest, client: ExtensionConnection) {
        let catalog = hooks
        let spaces = store.state.spaces.filter { !$0.hidden }.map(\.path)
        let work = { [weak self] in
            let home = catalog.home
            let roots = spaces.compactMap { path in
                catalog.spaceRoot(forCwd: path == "~" ? home : path.hasPrefix("~/") ? home + path.dropFirst(1) : path)
            }
            let result: Result<RemoteHooksResult, HookCatalog.RequestError>
            do {
                result = .success(try catalog.perform(request, spaceRoots: roots))
            } catch let error as HookCatalog.RequestError {
                result = .failure(error)
            } catch {
                result = .failure(.init(code: "hook_write_failed", description: error.localizedDescription))
            }
            guard let self else { return }
            self.queue.async {
                if request.changesHooks, case .success = result {
                    self.pushSettingsChanged(.hooks)
                    if let handler = self.onHooksChanged { self.hopToMain { handler() } }
                }
                guard self.clients[client.fd] === client else { return }
                switch result {
                case .success(let answer): self.send(.hooks(id: id, result: answer), to: client)
                case .failure(let error): self.send(.error(id: id, code: error.code, message: error.description), to: client)
                }
            }
        }
        if case .test = request { DispatchQueue.global(qos: .userInitiated).async(execute: work) } else { hooksQueue.async(execute: work) }
    }

    /// A remote draft as the host would save it: a name and a prompt that are not blank, and a
    /// directory that exists on the host.
    static func validatedAutomation(_ draft: RemoteAutomationDraft) -> Result<(name: String, prompt: String, cwd: String), AutomationDraftError> {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .failure(.init(code: "invalid_automation", message: "A loop needs a name.")) }
        guard !prompt.isEmpty else { return .failure(.init(code: "invalid_automation", message: "A loop needs a prompt.")) }
        let cwd = (draft.cwd as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(.init(code: "no_such_directory", message: "\(cwd) is not a directory on the host"))
        }
        return .success((name, prompt, cwd))
    }

    /// Create a space from a host-side directory. Pure state — no GUI
    /// involvement — so the server handles it directly, mirroring the GUI's
    /// own addSpace (space + shell tab in one snapshot).
    private func remoteAddSpace(id: Int, path: String, client: ExtensionConnection) {
        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            send(.error(id: id, code: "no_such_directory", message: "\(expanded) is not a directory on the host"), to: client)
            return
        }
        if let verify = verifyCheckoutAvailable {
            hopToMain { [weak self] in
                let refusal = Result { try MainActor.assumeIsolated { try verify(expanded) } }
                self?.queue.async {
                    guard let self else { return }
                    if case .failure(let error) = refusal {
                        self.send(.error(id: id, code: "busy", message: String(describing: error)), to: client)
                    } else { self.insertSpace(id: id, path: expanded, client: client) }
                }
            }
            return
        }
        insertSpace(id: id, path: expanded, client: client)
    }

    private func insertSpace(id: Int, path expanded: String, client: ExtensionConnection) {
        guard !store.state.spaces.contains(where: { $0.path == expanded }) else {
            send(.error(id: id, code: "conflict", message: "a space for \(expanded) already exists"), to: client)
            return
        }
        let space = Space(name: (expanded as NSString).lastPathComponent, path: expanded)
        do {
            // A new project goes on top, as one added on this Mac does.
            try mutateState { $0.spaces.insert(space, at: 0) }
        } catch {
            send(.error(id: id, code: "persist_failed", message: String(describing: error)), to: client)
            return
        }
        send(.spaceAdded(id: id, spaceID: space.id), to: client)
    }

    /// Server queue: a paired device sets a space's parent and name (`RemoteProjectsRequest.organize`),
    /// as Add space and the space's Settings do on this Mac (`editProject`), then gets the listing's
    /// first page back.
    private func remoteOrganizeSpace(id: Int, spaceID: SpaceID, name: String?, parentID: SpaceID?, client: ExtensionConnection) {
        let connection = ChangesUnchecked(value: client)
        Task { [weak self] in
            guard let self else { return }
            let result: Result<RemoteProjectsResult, Error>
            do {
                _ = try await self.editProject(spaceID, edit: ProjectEdit(name: name, parentProjectID: parentID?.rawValue ?? ""))
                result = .success(try await self.projects.request(.list(offset: 0), state: self.state))
            } catch { result = .failure(error) }
            self.queue.async {
                let client = connection.value
                guard self.clients[client.fd] === client else { return }
                switch result {
                case .success(let value): self.send(.projects(id: id, result: value), to: client)
                case .failure(let error):
                    self.send(.error(id: id, code: (error as? ProjectFileError)?.code ?? "project_failed", message: String(describing: error)), to: client)
                }
            }
        }
    }

    /// Server queue: a remote New design, made by the app (like `remoteCreateAgent`) once the
    /// brief and the system's name check out here.
    private func remoteCreateDesign(id: Int, draft: RemoteDesignCreate, client: ExtensionConnection) {
        guard let handler = onRemoteCreateDesign else {
            send(.error(id: id, code: "unsupported", message: "host cannot create designs (no GUI)"), to: client)
            return
        }
        guard let brief = RemoteDesignCreate.brief(draft.brief) else {
            send(.error(id: id, code: "invalid_brief", message: "A design needs a brief of at most \(RemoteDesignCreate.maxBriefBytes) bytes."),
                 to: client)
            return
        }
        if let namespace = draft.systemNamespace, !DesignPath.isSystemNamespace(namespace) {
            send(.error(id: id, code: "invalid_system", message: "\"\(namespace)\" names no design system."), to: client)
            return
        }
        var request = draft
        request.brief = brief
        hopToMain { [weak self] in
            handler(request) { result in
                guard let self else { return }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let made):
                        self.send(.design(id: id, result: .created(designID: made.designID, agentID: made.agentID)), to: client)
                    case .failure(let error):
                        self.send(.error(id: id, code: "create_failed", message: error.message), to: client)
                    }
                }
            }
        }
    }

    /// Server queue: a design's agent for a remote client: the one it has, else one the app
    /// starts. A system build is never opened remotely.
    private func remoteEnsureDesignAgent(id: Int, designID: DesignID, client: ExtensionConnection) {
        guard let design = store.state.designs.first(where: { $0.id == designID && !$0.buildsSystem }) else {
            send(.error(id: id, code: DesignStoreError.noSuchDesign(designID).code, message: "unknown design \(designID)"), to: client)
            return
        }
        let agents = store.state.agents
        if let agent = agents.first(where: { $0.id == design.agentID }) ?? agents.first(where: { $0.designID == designID }) {
            send(.design(id: id, result: .agent(agent.id)), to: client)
            return
        }
        guard let handler = onRemoteEnsureDesignAgent else {
            send(.error(id: id, code: "unsupported", message: "host cannot start design agents (no GUI)"), to: client)
            return
        }
        hopToMain { [weak self] in
            handler(designID) { result in
                guard let self else { return }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let agent): self.send(.design(id: id, result: .agent(agent)), to: client)
                    case .failure(let error): self.send(.error(id: id, code: "start_failed", message: error.message), to: client)
                    }
                }
            }
        }
    }

    /// Server queue: a remote send carrying references to this host's designs, through the same
    /// path as the host's own (`nativeThread(agentID:request:)`: resolved, kept and fenced here).
    private func remoteReferenceSend(id: Int, agentID: AgentID, request: NativeThreadRequest, client: ExtensionConnection) {
        let connection = ChangesUnchecked(value: client)
        Task.detached { [weak self] in
            guard let self else { return }
            let reply: RemoteReply
            do {
                reply = .nativeThread(id: id, result: try await self.nativeThread(agentID: agentID, request: request))
            } catch RemoteHostClientError.rejected(let code, let message) {
                reply = .error(id: id, code: code, message: message)
            } catch {
                reply = .error(id: id, code: "design_references_failed", message: String(describing: error))
            }
            self.queue.async { self.send(reply, to: connection.value) }
        }
    }

    /// Server queue: a remote "Build one from a repo" in one of this host's spaces (never the
    /// reserved designs space), started by the app.
    private func remoteBuildDesignSystem(id: Int, spaceID: SpaceID, client: ExtensionConnection) {
        guard let space = store.state.spaces.first(where: { $0.id == spaceID }), !space.holdsDesigns, !space.holdsProjects else {
            send(.error(id: id, code: "no_such_space", message: "unknown space \(spaceID)"), to: client)
            return
        }
        guard let handler = onRemoteBuildDesignSystem else {
            send(.error(id: id, code: "unsupported", message: "host cannot build design systems (no GUI)"), to: client)
            return
        }
        hopToMain { [weak self] in
            handler(spaceID) { result in
                guard let self else { return }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let made):
                        self.send(.design(id: id, result: .created(designID: made.designID, agentID: made.agentID)), to: client)
                    case .failure(let error):
                        self.send(.error(id: id, code: "create_failed", message: error.message), to: client)
                    }
                }
            }
        }
    }

    /// Server queue: another device's Claude Design ZIP, uploaded in order to a private file, then
    /// imported by the app. One at a time per connection; it goes with the connection.
    private func remoteDesignImport(id: Int, request: RemoteDesignRequest, client: ExtensionConnection) {
        let refuse = { (code: String, message: String) in self.send(.error(id: id, code: code, message: message), to: client) }
        guard let handler = onRemoteImportDesign else {
            refuse("unsupported", "host cannot import designs (no GUI)")
            return
        }
        switch request {
        case .importBegin(let name, let size):
            guard !client.designImporting else { refuse("import_busy", "An import is under way."); return }
            do {
                client.designImport = try RemoteDesignImportUpload(root: store.url.deletingLastPathComponent().appendingPathComponent("remote-design-imports"),
                                                                   name: name, size: size)
                send(.design(id: id, result: .importStarted(uploadID: client.designImport!.id)), to: client)
            } catch let failure as RemoteDesignImportFailure {
                refuse(failure.code, failure.message)
            } catch {
                refuse("import_failed", String(describing: error))
            }
        case .importChunk(let uploadID, let offset, let data):
            guard let upload = client.designImport, upload.id == uploadID, !client.designImporting else { refuse("no_such_import", "No such import."); return }
            do {
                try upload.append(data, at: offset)
                send(.design(id: id, result: .ok), to: client)
            } catch let failure as RemoteDesignImportFailure {
                refuse(failure.code, failure.message)
            } catch {
                client.designImport = nil
                refuse("import_failed", String(describing: error))
            }
        case .importCancel(let uploadID):
            if client.designImport?.id == uploadID, !client.designImporting { client.designImport = nil }
            send(.design(id: id, result: .ok), to: client)
        case .importFinish(let uploadID):
            guard let upload = client.designImport, upload.id == uploadID, !client.designImporting else { refuse("no_such_import", "No such import."); return }
            guard upload.isComplete else { refuse("import_incomplete", "The host has \(upload.received) of \(upload.size) bytes."); return }
            client.designImporting = true
            let url = upload.url
            hopToMain { [weak self] in
                handler(url) { result in
                    guard let self else { return }
                    self.queue.async {
                        // The file goes either way: a failed import uploads again.
                        client.designImporting = false
                        if client.designImport?.id == uploadID { client.designImport = nil }
                        guard self.clients[client.fd] === client else { return }
                        switch result {
                        case .success(let made):
                            self.send(.design(id: id, result: .created(designID: made.designID, agentID: made.agentID)), to: client)
                        case .failure(let failure):
                            self.send(.error(id: id, code: failure.code, message: failure.message), to: client)
                        }
                    }
                }
            }
        default:
            break
        }
    }

    /// Server queue: this Mac's own Import, from its app (the host reads the same disk), with the
    /// choices Import offers: unreadable boards and a project already in Designs ask.
    private func localDesignImport(id: Int, request: RemoteDesignRequest, client: ExtensionConnection) {
        guard client.isLocal else {
            send(.error(id: id, code: "local_only", message: "Only this Mac's app imports from its disk."), to: client)
            return
        }
        let reply = { [weak self] (result: Result<RemoteDesignResult, Error>) in
            self?.queue.async {
                guard let self, self.clients[client.fd] === client else { return }
                switch result {
                case .success(let answer): self.send(.design(id: id, result: answer), to: client)
                case .failure(let failure as DesignImportFailure): self.send(.design(id: id, result: .importFailed(failure)), to: client)
                case .failure(let error):
                    let refusal = RemoteDesignRefusal(error)
                    self.send(.error(id: id, code: refusal.code, message: refusal.message), to: client)
                }
            }
        }
        switch request {
        case .importPrepare(let path):
            Task {
                do {
                    let preview = try await self.prepareDesignImport(from: URL(fileURLWithPath: path)) { [weak self] step in
                        self?.queue.async { self?.send(.designImportProgress(step), to: client) }
                    }
                    reply(.success(.importPrepared(preview)))
                } catch {
                    reply(.failure(error))
                }
            }
        case .importConfirm(let preview, let name, let skipping):
            guard let handler = onLocalFinishImport else {
                send(.error(id: id, code: "unsupported", message: "host cannot import designs"), to: client)
                return
            }
            hopToMain {
                handler(preview, name, skipping) { result in
                    reply(result.map { .created(designID: $0.designID, agentID: $0.agentID) })
                }
            }
        case .importDiscard(let previewID):
            Task {
                await self.cancelDesignImport(previewID)
                reply(.success(.ok))
            }
        default:
            break
        }
    }

    /// The design systems changed: the app lists them again, and so does each remote client
    /// that reads the push (`designSystemsCapability`). Any thread.
    func designSystemsDidChange() {
        hopToMain { [weak self] in self?.onDesignSystemsChanged?() }
        queue.async { [weak self] in
            self?.fleet?.syncEngine.localChanged()
            guard let self, self.offeredCapabilities.contains(RemoteProtocol.designSystemsCapability),
                  let payload = try? NDJSON.encode(RemoteReply.designSystemsChanged) else { return }
            for client in self.clients.values where client.isRemote && client.authenticated
                && client.clientCapabilities.contains(RemoteProtocol.designSystemsCapability) {
                self.enqueuePayload(payload, to: client)
            }
        }
    }

    /// The fleet's Macs or their routes changed: each remote client that follows the fleet (`fleetFollowCapability`) reads it again.
    /// It is a hint with nothing in it, so what a client may know of the fleet stays what `fleetRead` answers it. Server queue.
    private func pushFleetViewChanged() {
        guard offeredCapabilities.contains(RemoteProtocol.fleetFollowCapability),
              let payload = try? NDJSON.encode(RemoteReply.fleetViewChanged) else { return }
        for client in clients.values where client.isRemote && client.authenticated && client.fleetPeerID == nil
            && client.clientCapabilities.contains(RemoteProtocol.fleetFollowCapability) {
            enqueuePayload(payload, to: client)
        }
    }

    private func remoteCreateAgent(id: Int, request: RemoteCreateAgentRequest, client: ExtensionConnection) {
        // Both name files in the harnesses' homes.
        guard [request.agentID?.rawValue, request.piSessionID].allSatisfy({ $0.map(SkillsStore.isName) ?? true }) else {
            send(.error(id: id, code: "invalid", message: "A thread's id and its conversation's must be plain names, not paths."), to: client)
            return
        }
        guard let handler = onRemoteCreateAgent else {
            send(.error(id: id, code: "unsupported", message: "host cannot create agents (no GUI)"), to: client)
            return
        }
        guard request.standalone || store.state.spaces.contains(where: { $0.id == request.spaceID }) else {
            send(.error(id: id, code: "no_such_space", message: "unknown space \(request.spaceID)"), to: client)
            return
        }
        hopToMain { [weak self] in
            handler(request) { result in
                guard let self else { return }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let agentID):
                        self.send(.agentCreated(id: id, agentID: agentID), to: client)
                    case .failure(let error):
                        self.send(.error(id: id, code: "create_failed", message: error.message), to: client)
                    }
                }
            }
        }
    }

    /// Raw bytes per remote output frame. Base64 expands 4/3× and the JSON
    /// envelope adds ≈100 bytes, so 256 KiB raw stays well under the 1 MiB
    /// NDJSON payload limit.
    static let remoteOutputChunkBytes = 256 * 1024
    /// Scrollback lines a paired device is replayed. The full 2,000-line styled scrollback can pass
    /// `maxQueuedReplyBytes` once base64 and framing are added, which disconnects the client. This
    /// Mac's own app, whose queue holds it, is replayed all the host keeps.
    static let remoteReplayScrollbackLines = 500
    /// A paired device whose queue would pass this is sent no more of a terminal's output: once
    /// the queue is back under `remoteOutputResumeBytes` it is replayed the screen as it then is.
    static let remoteOutputStaleBytes = 1024 * 1024
    static let remoteOutputResumeBytes = 256 * 1024

    /// Bracketed paste + optional Return — the composer's transport. One
    /// literal block regardless of newlines (raw input would submit each
    /// line), then the submit key, acked.
    private func remotePaste(id: Int, sessionID: SessionID, text: String, submit: Bool, client: ExtensionConnection) {
        guard let session = sessions[sessionID]?.pty, session.isAlive else {
            send(.error(id: id, code: "no_such_session", message: "session is not running or has no terminal"), to: client)
            return
        }
        guard session.writeInput(RemoteProtocol.composedInput(text: text, submit: submit)) else {
            send(.error(id: id, code: "input_rejected", message: "Terminal input is closed or full. Try again."), to: client)
            return
        }
        send(.ok(id: id), to: client)
    }

    /// Record one viewer's grid and apply the min across viewers —
    /// smallest-screen-wins. No generation fences needed: our transport
    /// delivers reports in order per client.
    private func recordRemoteViewport(sessionID: SessionID, fd: Int32, cols: Int, rows: Int) {
        guard TerminalGrid.isValid(cols: cols, rows: rows) else { return }
        if clients[fd]?.isLocal == true { lastLocalGrid = (cols, rows) }
        remoteViewports[sessionID, default: [:]][fd] = (cols, rows)
        applyMinViewport(sessionID: sessionID)
    }

    private func applyMinViewport(sessionID: SessionID) {
        guard let session = sessions[sessionID]?.pty else { return }
        let remote = Array((remoteViewports[sessionID] ?? [:]).values)
        let grids = remote.isEmpty ? localViewports[sessionID].map { [$0] } ?? [] : remote
        guard let minCols = grids.map(\.cols).min(),
              let minRows = grids.map(\.rows).min() else { return }
        // Viewport reports arrive on every surface layout, attach, and detach.
        // A same-size resize would SIGWINCH the child into a full repaint for
        // nothing; attach paths get their redraw from the snapshot instead.
        guard session.cols != minCols || session.rows != minRows else { return }
        resizePTY(session, sessionID: sessionID, cols: minCols, rows: minRows)
    }

    /// Server queue. Every PTY resize goes through here: what the child prints next redraws
    /// its screen, which is not news (`TerminalNews`).
    private func resizePTY(_ session: PTYSession, sessionID: SessionID, cols: Int, rows: Int) {
        guard TerminalGrid.isValid(cols: cols, rows: rows) else { return }
        outputStates[sessionID]?.news.resized(at: .now)
        session.resize(cols: cols, rows: rows)
    }

    /// The host GUI's own surface size. It controls the PTY only while no
    /// remote viewers are attached; remote viewers share their own min-grid.
    public func reportLocalViewport(sessionID: SessionID, cols: Int, rows: Int) {
        queue.async {
            guard TerminalGrid.isValid(cols: cols, rows: rows) else { return }
            self.localViewports[sessionID] = (cols, rows)
            self.applyMinViewport(sessionID: sessionID)
        }
    }

    /// Attach a remote client: record its grid, apply the min, snapshot, and
    /// queue the replay — all in this queue turn, so output delivered after
    /// it can never be missing from between snapshot and stream.
    private func remoteAttach(
        id: Int,
        sessionID: SessionID,
        cols: Int,
        rows: Int,
        viewportGeneration: UInt64,
        client: ExtensionConnection
    ) {
        guard let entry = sessions[sessionID] else {
            send(.error(id: id, code: "no_such_session", message: "unknown session \(sessionID)"), to: client)
            return
        }
        guard let session = entry.pty else {
            send(.error(id: id, code: "no_terminal", message: "session \(sessionID) is an RPC session and has no terminal"), to: client)
            return
        }
        // A zero-sized attach is the legacy request to replay without reporting a viewport.
        guard (cols == 0 && rows == 0) || TerminalGrid.isValid(cols: cols, rows: rows) else {
            send(.error(id: id, code: "invalid_viewport", message: "terminal grid is out of bounds"), to: client)
            return
        }
        recordRemoteViewport(sessionID: sessionID, fd: client.fd, cols: cols, rows: rows)
        remoteAttachments[sessionID, default: []].insert(client.fd)
        client.staleOutput.remove(sessionID)
        send(.attached(
            id: id,
            attachment: RemoteAttachment(
                sessionID: sessionID,
                cols: session.screen.cols,
                rows: session.screen.rows,
                viewportGeneration: viewportGeneration
            )
        ), to: client)
        sendReplay(of: session, sessionID: sessionID, to: client)
        if !session.isAlive {
            send(.sessionExited(sessionID: sessionID, code: nil), to: client)
        }
    }

    /// The screen as it is now, in frames that fit the wire. It starts by clearing the receiver.
    private func sendReplay(of session: PTYSession, sessionID: SessionID, to client: ExtensionConnection) {
        let replay = session.screen.snapshot(scrollbackLimit: client.isLocal ? nil : Self.remoteReplayScrollbackLines)
        var offset = replay.startIndex
        while offset < replay.endIndex {
            let end = replay.index(offset, offsetBy: Self.remoteOutputChunkBytes, limitedBy: replay.endIndex) ?? replay.endIndex
            send(.output(sessionID: sessionID, data: replay.subdata(in: offset..<end)), to: client)
            offset = end
        }
    }

    /// Server queue, its own turn (never inside a drain): replays terminals a paired device fell
    /// behind on, one at a time while its queue is low.
    private func sendStaleOutput(to client: ExtensionConnection) {
        client.staleCatchUpQueued = false
        guard clients[client.fd] === client else { return }
        while client.queuedReplyBytes < Self.remoteOutputResumeBytes, let sessionID = client.staleOutput.popFirst() {
            guard remoteAttachments[sessionID]?.contains(client.fd) == true,
                  let session = sessions[sessionID]?.pty else { continue }
            sendReplay(of: session, sessionID: sessionID, to: client)
        }
    }

    private func streamToRemoteClients(sessionID: SessionID, data: Data) {
        guard let fds = remoteAttachments[sessionID], !fds.isEmpty else { return }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: Self.remoteOutputChunkBytes, limitedBy: data.endIndex) ?? data.endIndex
            let chunk = data.subdata(in: offset..<end)
            let payload: Data
            do {
                payload = try NDJSON.encode(RemoteReply.output(sessionID: sessionID, data: chunk))
                guard payload.count - 1 <= NDJSON.maxPayloadBytes else {
                    throw LineBufferError.payloadTooLarge(bytes: payload.count - 1, terminated: true)
                }
            } catch {
                ShepherdLog.error("could not encode remote output: \(error)")
                for fd in fds {
                    if let client = clients[fd] { disconnect(client, reason: "remote output unencodable") }
                }
                return
            }
            // Share immutable encoded bytes, not queue accounting or write offsets. A stalled
            // paired device misses output, not its connection, without disrupting the others.
            for fd in fds {
                guard let client = clients[fd] else { continue }
                if !client.isLocal {
                    if client.staleOutput.contains(sessionID) { continue }
                    if client.queuedReplyBytes + payload.count > Self.remoteOutputStaleBytes {
                        client.staleOutput.insert(sessionID)
                        continue
                    }
                }
                enqueuePayload(payload, to: client)
                // This Mac's own app is the terminal's screen: like a terminal emulator, a slow one
                // slows the program writing to it rather than losing the connection.
                if client.isLocal, client.queuedReplyBytes >= Self.localOutputHighWaterMark,
                   client.heldOutput.insert(sessionID).inserted {
                    sessions[sessionID]?.pty?.suspendOutputReading()
                }
            }
            offset = end
        }
    }

    /// Reads the terminals `client` held again once it has caught up, or is gone (`clientPauses`: the
    /// ones it asked to pause too).
    private func releaseHeldOutput(of client: ExtensionConnection, clientPauses: Bool = false) {
        var released = client.heldOutput
        client.heldOutput.removeAll()
        if clientPauses {
            released.formUnion(client.pausedByClient)
            client.pausedByClient.removeAll()
        }
        for sessionID in released { resumeTerminalIfUnheld(sessionID) }
    }

    /// Reads a terminal again unless a local app is behind on it or asked to pause it, or the
    /// in-process renderer is.
    private func resumeTerminalIfUnheld(_ sessionID: SessionID) {
        let held = clients.values.contains { $0.heldOutput.contains(sessionID) || $0.pausedByClient.contains(sessionID) }
        guard !held, outputStates[sessionID]?.readSuspended != true else { return }
        sessions[sessionID]?.pty?.resumeOutputReading()
    }

    private func send(_ reply: RemoteReply, to client: ExtensionConnection) {
        guard clients[client.fd] === client else { return }
        let payload: Data
        do {
            payload = try NDJSON.encode(reply)
        } catch {
            ShepherdLog.error("could not encode remote reply: \(error)")
            disconnect(client, reason: "reply unencodable")
            return
        }
        guard payload.count - 1 <= maxPayloadBytes(for: client) else {
            if case .state(let id, var state) = reply, state.sidebarIcons != nil {
                state.sidebarIcons = nil
                send(.state(id: id, state: state), to: client)
                return
            }
            switch reply {
            case .nativeThread(let id, _), .nativeThreadDelta(let id, _):
                send(.nativeThread(id: id, result: .failure(code: "too_large",
                    message: "The thread exceeds the remote transport capacity. View it on the host Mac.")), to: client)
                return
            default: break
            }
            if case .state(let id, _) = reply {
                send(.error(id: id, code: RemoteProtocol.stateTooLargeCode,
                    message: "The workspace exceeds the remote transport capacity. View it on the host Mac."), to: client)
                return
            }
            disconnect(client, reason: "reply over the \(maxPayloadBytes(for: client))-byte frame cap (\(payload.count - 1) B)")
            return
        }
        // The workspace a fetch answers with is one the next push can be a delta of.
        var holds: RemoteStateHeld?
        if case .state(_, let state) = reply, takesStateDeltas(client) {
            holds = RemoteStateHeld(snapshot: RemoteStateSnapshot(state, wholeBytes: payload.count), sequence: 0)
        }
        enqueuePayload(payload, to: client, holds: holds)
        // It named no icon revision: the next push does, with the thumbnails, which that delta leaves out when they are the same.
        if holds != nil { client.sentIconRevision = nil }
    }

    /// Server queue: answers a remote client's request of a thread as what that client reads. `answer` hears nothing once the
    /// client is gone.
    private func answerNativeThread(agentID: AgentID, request: NativeThreadRequest, requestBytes: Int, client: ExtensionConnection,
                                    answer: @escaping (NativeOutcome, ExtensionConnection) -> Void) {
        let olderClient = !client.clientCapabilities.contains(RemoteProtocol.nativeQueueCapability)
        dispatchNativeThread(agentID: agentID, request: request, requestBytes: requestBytes, olderClient: olderClient,
                             startupDialogs: client.clientCapabilities.contains(RemoteProtocol.nativeStartupDialogsCapability),
                             previews: client.clientCapabilities.contains(RemoteProtocol.nativeThreadPreviewCapability),
                             stalls: client.clientCapabilities.contains(RemoteProtocol.nativeThreadStalledCapability),
                             readsGoalReady: client.clientCapabilities.contains(RemoteProtocol.nativeGoalReadyCapability),
                             transportAuthorization: { [weak self, weak client] in
                                 guard let self, let client else { return false }
                                 guard client.authenticated && self.clients[client.fd] === client else { return false }
                                 if case .questionPreview(let query) = request {
                                     let offered = self.offeredCapabilities(to: client)
                                     guard offered.contains(RemoteProtocol.nativeQuestionPreviewCapability) else { return false }
                                     let pictures = self.rpcThread(forAgent: agentID)?.dialogs.first?.pictures
                                     if pictures?.first(where: { $0.previewToken == query.token })?.design != nil {
                                         return client.knowsDesigns && offered.contains(RemoteProtocol.designsCapability)
                                     }
                                 }
                                 if case .retry = request { return client.clientCapabilities.contains(RemoteProtocol.checkpointRecoveryCapability) }
                                 return true
                             }) { [weak self, weak client] outcome in
            guard let self, let client, self.clients[client.fd] === client else { return }
            answer(outcome, client)
        }
    }

    /// Server queue: answers a pull with what changed since the page the client holds, or with the whole page. The page is taken
    /// after this client's own edits (`dispatchNativeThread`), so what is kept is what was sent.
    private func answerPull(_ pull: NativeThreadPull, id: Int, agentID: AgentID, outcome: NativeOutcome, client: ExtensionConnection) {
        switch outcome {
        case .result(.snapshot(let snapshot)):
            let page = client.threadPages[agentID].flatMap { $0.id == pull.held && $0.snapshot.revision == pull.revision ? $0 : nil }
            client.threadPages.keep(snapshot, of: agentID, answering: id)
            if let page, let delta = NativeThreadDelta(from: page.snapshot, to: snapshot) {
                send(.nativeThreadDelta(id: id, delta: delta), to: client)
            } else {
                send(.nativeThread(id: id, result: .snapshot(value: snapshot)), to: client)
            }
        case .result(let result):
            if case .unchanged = result {} else { client.threadPages.release(agentID) }
            send(.nativeThread(id: id, result: result), to: client)
        case .failure(let code, let message):
            client.threadPages.release(agentID)
            send(.error(id: id, code: code, message: message), to: client)
        }
    }

    /// Send a terminal reply (an auth failure) and close once it flushes.
    private func sendFinal(_ reply: RemoteReply, to client: ExtensionConnection) {
        client.closeAfterFlush = true
        send(reply, to: client)
    }

    /// Server queue, after a commit: remote clients are owed the workspace as it stands. The push
    /// goes out behind whatever the queue already holds, so the commits of a burst (a run of status
    /// reports, a flood of thread events) share one encode and one frame per client. A frame to a
    /// remote client that is not a state sends it first (`enqueuePayload`), so none is sent ahead
    /// of the state it follows.
    private func scheduleRemoteState() {
        remoteStateOwed = true
        queueRemoteStateFlush()
    }

    /// Server queue: only a checkout's branch or changed-file count moved, as it does after most
    /// tools a working thread runs. A frame is the whole workspace, so paired devices get these
    /// gathered; any other push carries them too.
    private func scheduleCheckoutState() {
        localCheckoutOwed = true
        queueRemoteStateFlush()
        pairedCheckoutOwed = true
        guard !pairedCheckoutArmed else { return }
        pairedCheckoutArmed = true
        queue.asyncAfter(deadline: .now() + pairedCheckoutDelay) { [weak self] in
            self?.pairedCheckoutArmed = false
            self?.flushPairedCheckoutState()
        }
    }

    /// Server queue: what `scheduleCheckoutState` still owes paired devices.
    func flushPairedCheckoutState() {
        guard pairedCheckoutOwed else { return }
        pairedCheckoutOwed = false
        broadcastRemoteState(store.state, to: stateReaders.filter { !$0.isLocal })
    }

    private func queueRemoteStateFlush() {
        guard !remoteStateFlushQueued else { return }
        remoteStateFlushQueued = true
        queue.async { [weak self] in
            guard let self else { return }
            self.remoteStateFlushQueued = false
            self.flushRemoteState()
        }
    }

    /// Server queue: pushes the workspace as it is now to whoever `scheduleRemoteState` owes it.
    private func flushRemoteState() {
        if remoteStateOwed {
            remoteStateOwed = false
            releasePagesOfRemovedThreads()
            broadcastRemoteState(store.state)
        } else if localCheckoutOwed {
            localCheckoutOwed = false
            broadcastRemoteState(store.state, to: stateReaders.filter(\.isLocal))
        }
    }

    /// Server queue, after a commit: no client pulls a thread that is gone.
    private func releasePagesOfRemovedThreads() {
        let holding = clients.values.filter { !$0.threadPages.pages.isEmpty }
        guard !holding.isEmpty else { return }
        let agents = Set(store.state.agents.map(\.id))
        for client in holding { client.threadPages.release { !agents.contains($0) } }
    }

    /// The clients that are pushed the workspace.
    private var stateReaders: [ExtensionConnection] {
        clients.values.filter { $0.isRemote && $0.authenticated && $0.fleetPeerID == nil }
    }

    /// Push a fresh state snapshot to every authenticated remote client.
    private func broadcastRemoteState(_ full: ShepherdState) {
        localCheckoutOwed = false
        pairedCheckoutOwed = false
        broadcastRemoteState(full, to: stateReaders)
    }

    /// Each client's view of `full` (`remoteState`): with or without designs, and with legacy thinking
    /// levels only while an older client is connected and an agent has a level it cannot decode. A
    /// client that reads deltas is sent what changed since the workspace it holds, any other its whole
    /// view, encoded once per view actually sent (`RemoteStateFrames`).
    private func broadcastRemoteState(_ full: ShepherdState, to remotes: [ExtensionConnection]) {
        guard !remotes.isEmpty else { return }
        let full = withFailuresBeingSaved(full)
        var frames = RemoteStateFrames(), counted = 0
        let revision = sidebarIcons != nil ? iconRevision : nil
        var skipped = false
        for client in remotes {
            let designs = seesDesigns(client) && !full.designs.isEmpty
            let legacy = client.knowsLegacyThinkingOnly
            let whole = takesWholeWorkspace(client)
            let summaries = wantsProjectSummaries(client, whole: whole)
            let includeIcons = revision != nil && client.sentIconRevision != revision
            var view = RemoteStateView(designs: designs, legacy: legacy, whole: whole, summaries: summaries, includeIcons: includeIcons)
            let held = takesStateDeltas(client) ? client.heldState : nil, limit = maxPayloadBytes(for: client)
            // The client's own view is made first; only that is kept and compared.
            func shown() -> ShepherdState {
                // A thread that moved to another Mac is this host's tombstone, never a thread a client sees.
                let shown = (designs ? full : full.withoutDesigns).withoutMoved
                var state = whole ? shown : shown.withoutProjectCoordinators.withoutProjectExecutions
                if summaries { state = state.withProjectSummaries }
                state.sidebarIconRevision = revision
                state.chosenSpaceIcons = chosenSpaceIcons
                state.sidebarIcons = includeIcons ? sidebarIcons : nil
                return legacy ? state.legacyThinkingLevels() : state
            }
            var frame = frames.frame(of: shown(), as: view, after: held, limit: limit)
            var deliveredRevision = revision
            if revision != nil, frame == nil {
                // A decoration must not displace a workspace near this reader's frame cap.
                var plain = remoteState(full, for: client)
                plain.sidebarIcons = nil
                plain.sidebarIconRevision = nil
                view.plain = true
                frame = frames.frame(of: legacy ? plain.legacyThinkingLevels() : plain, as: view, after: held, limit: limit)
                deliveredRevision = nil
            }
            let encoded = frames.wholeEncodes - counted
            counted += encoded
            encodedStateFramesLock.withLock { encodedStateFramesCount += encoded }
            // Over a paired client's frame cap, its last state stands; the local app's cap holds it.
            if let frame {
                dropUnsentStateFrames(for: client)
                // Retain the first frame carrying new pixels until written. Otherwise a
                // coalesced successor could reference an image set the reader never saw.
                let baseline = deliveredRevision != nil && includeIcons
                client.sentIconRevision = deliveredRevision
                enqueuePayload(frame.payload, to: client, state: true, retainBaseline: baseline,
                               holds: takesStateDeltas(client) ? frame.holds : nil)
            } else if !skipped {
                skipped = true
                ShepherdLog.error("state broadcast of \(frames.largestWhole) B exceeds a client's frame cap; skipped for it")
            }
        }
    }

    /// Whether `client` is pushed what changed instead of the whole workspace (`RemoteReply.stateDelta`).
    private func takesStateDeltas(_ client: ExtensionConnection) -> Bool {
        client.fleetPeerID == nil && client.clientCapabilities.contains(RemoteProtocol.stateDeltaCapability)
            && advertisedCapabilities.contains(RemoteProtocol.stateDeltaCapability)
    }

    /// A turn's failure is committed only once it is on disk (`recordAgentFailure`), after the status it goes with.
    /// A client judges the turn by the push that carries the status, so that push carries the failure too.
    private func withFailuresBeingSaved(_ state: ShepherdState) -> ShepherdState {
        guard !failureIntents.isEmpty else { return state }
        var state = state
        for index in state.agents.indices {
            if let intent = failureIntents[state.agents[index].id] { state.agents[index].lastFailure = intent.value }
        }
        return state
    }

    /// The largest frame `client` reads: the local app's, or a remote client's.
    private func maxPayloadBytes(for client: ExtensionConnection) -> Int {
        client.isLocal ? NDJSON.localMaxPayloadBytes : NDJSON.maxPayloadBytes
    }

    /// A burst of live changes queues one state frame each; only the newest matters, so the ones a
    /// slow client has not begun to read go. The newest was made from a state no dropped one carries
    /// (`ExtensionConnection.heldState`).
    private func dropUnsentStateFrames(for client: ExtensionConnection) {
        var index = 0
        while index < client.pendingReplies.count {
            guard client.canDrop(index) else { index += 1; continue }
            client.queuedReplyBytes -= client.pendingReplies[index].payload.count
            client.pendingReplies.remove(at: index)
        }
    }

    func executionDidCommit(_ receipt: ProjectExecutionReceipt) {
        for client in clients.values where client.isRemote && client.authenticated && client.watchedExecutions.contains(receipt.key) {
            send(.projectExecutionChanged(key: receipt.key, revision: receipt.revision), to: client)
        }
    }

    /// Whether a remote client is sent the host's designs and the agents that draw them: only
    /// while the host serves designs (`designs.v1`, its experiment on) and the client reads them.
    /// Any other client has no design screen, so a design's agent would show there as a thread.
    private func seesDesigns(_ client: ExtensionConnection) -> Bool {
        client.knowsDesigns && offeredCapabilities.contains(RemoteProtocol.designsCapability)
    }

    /// The workspace as `client` is sent it (`seesDesigns`).
    private func remoteState(_ state: ShepherdState, for client: ExtensionConnection) -> ShepherdState {
        let shown = (seesDesigns(client) ? state : state.withoutDesigns).withoutMoved
        let whole = takesWholeWorkspace(client)
        let stripped = whole ? shown : shown.withoutProjectCoordinators.withoutProjectExecutions
        return wantsProjectSummaries(client, whole: whole) ? stripped.withProjectSummaries : stripped
    }

    /// This Mac's app showing the host's threads as its own (`localThreadsCapability`): it draws
    /// Projects, their coordinators and workers from the state.
    /// Whether `client` is sent Project summaries instead of the full records: it listed
    /// `logicalProjects.summaries.v1` and is not this Mac's own app reading the whole workspace.
    /// A client that does not list it (every older client) keeps the full records, as does a host
    /// too old to offer them (it never sends summaries at all).
    private func wantsProjectSummaries(_ client: ExtensionConnection, whole: Bool) -> Bool {
        !whole && client.clientCapabilities.contains(RemoteProtocol.projectSummariesCapability)
    }

    private func takesWholeWorkspace(_ client: ExtensionConnection) -> Bool {
        client.isLocal && client.clientCapabilities.contains(RemoteProtocol.localThreadsCapability)
    }

    // MARK: - Extension socket (server queue)

    private func acceptPending(on listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                ShepherdLog.error("accept failed: errno \(errno)")
                return
            }
            Self.configureAccepted(fd)

            let peer = Self.peerProcessID(of: fd)
            let client = ExtensionConnection(fd: fd, peerPID: peer)
            startReading(client)
        }
    }

    /// Sets an accepted descriptor up: non-blocking, closed on exec, no SIGPIPE.
    private static func configureAccepted(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Server queue: takes `client` and reads its descriptor, closing it when the source is cancelled.
    private func startReading(_ client: ExtensionConnection) {
        let fd = client.fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.handleReadable(fd: fd) }
        source.setCancelHandler { close(fd) }
        client.readSource = source
        clients[fd] = client
        source.activate()
    }

    /// Any thread: one end of a new connection to this server's extension socket, for the host's own tool calls on a
    /// Kestrel thread (`ShepherdHostTools`). The server holds the other end as speaking for `agentID` while `sessionID` is
    /// that agent's live process, as a pi's extension connection speaks for its pi's agent: a socket pair, so no other
    /// process can hold it. Adopting the server's end is a hop to the server queue, never a wait on it.
    nonisolated func hostToolsConnection(agentID: AgentID, sessionID: SessionID) throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw ToolFailure("Shepherd is not reachable.", code: "disconnected") }
        var one: Int32 = 1
        for fd in pair {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        let serverEnd = pair[1]
        _ = fcntl(serverEnd, F_SETFL, fcntl(serverEnd, F_GETFL, 0) | O_NONBLOCK)
        queue.async { [weak self] in
            guard let self, self.isStarted, self.hostToolsBindingLive(agentID: agentID, sessionID: sessionID) else {
                close(serverEnd)
                return
            }
            let client = ExtensionConnection(fd: serverEnd)
            client.hostTools = (agentID, sessionID)
            self.startReading(client)
        }
        return pair[0]
    }

    /// Whose goal the thread `sessionID` reports: its pane's agent, or the one it was launched for while no pane holds it
    /// yet. A respawned thread can say its goal before it is bound, and says it only once.
    private func goalAgent(forSession sessionID: SessionID) -> AgentID? {
        if let bound = agentID(forSession: sessionID) { return bound }
        guard case .rpc(let session, _)? = sessions[sessionID], session.isAlive else { return nil }
        return session.launchAgentID
    }

    /// Server queue: whether `sessionID` is `agentID`'s live process, as `isPiProcess` asks of a pid: the session bound to
    /// its thread, or one launched for it that no thread holds yet.
    private func hostToolsBindingLive(agentID: AgentID, sessionID: SessionID) -> Bool {
        guard case .rpc(let session, _)? = sessions[sessionID], session.isAlive else { return false }
        if let bound = self.agentID(forSession: sessionID) { return bound == agentID }
        return session.launchAgentID == agentID
    }

    /// Reads what a connection has sent, `readBudgetPerTurn` bytes at most in this queue turn: the
    /// read source fires again while the socket holds more, so a remote upload or a chatty
    /// extension never holds the server queue for its whole burst.
    static let readBudgetPerTurn = 1024 * 1024

    private func handleReadable(fd: Int32) {
        guard let client = clients[fd] else { return }
        var buf = [UInt8](repeating: 0, count: 32 * 1024)
        var consumed = 0
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                let lines: [Data]
                do {
                    lines = try client.lineBuffer.append(Data(bytes: buf, count: n))
                } catch {
                    ShepherdLog.warning("extension framing violation on fd \(fd): \(error)")
                    disconnect(client, reason: "framing violation: \(error)")
                    return
                }
                for line in lines {
                    guard clients[fd] === client else { return }
                    if client.isRemote {
                        handleRemoteLine(line, from: client)
                    } else {
                        handleLine(line, from: client)
                    }
                }
                consumed += n
                if consumed >= Self.readBudgetPerTurn { return }
                continue
            }
            if n == 0 {
                disconnect(client, reason: "peer closed")
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            disconnect(client, reason: "read failed: errno \(errno)")
            return
        }
    }

    /// Tells this Mac's app showing the host's threads as its own that automations' triggers
    /// changed (`AutomationHosting.triggersChanged`). Any thread.
    func pushAutomationsChanged() {
        queue.async { [self] in sendToLocalApps(.automationsChanged()) }
    }

    /// Server queue: a loop's cycles or journal changed. This Mac's app reads it again, and so does
    /// each remote client that reads the push (it lists `loopsCapability`): a phone's Loops and
    /// sidebar, another Mac's. It is a hint naming the loop; the client asks for what it shows.
    func pushLoopChanged(_ id: AutomationID, cycleID: UUID?) {
        let reply = RemoteReply.automationsChanged(automationID: id, cycleID: cycleID)
        sendToLocalApps(reply)
        guard offeredCapabilities.contains(RemoteProtocol.loopsCapability), let payload = try? NDJSON.encode(reply) else { return }
        for client in clients.values where client.isRemote && !client.isLocal && client.authenticated && client.fleetPeerID == nil
            && client.clientCapabilities.contains(RemoteProtocol.loopsCapability) {
            enqueuePayload(payload, to: client)
        }
    }

    /// Most pages are local. Phones and tablets also opt in to harness changes: the hint
    /// carries no account data, and only a visible page needs to ask for it.
    func pushSettingsChanged(_ page: RemoteSettingsPage) {
        let reply = RemoteReply.settingsChanged(page: page)
        sendToLocalApps(reply)
        guard page == .harnessAccounts, offeredCapabilities.contains(RemoteProtocol.harnessAccountsCapability) else { return }
        for client in clients.values where client.isRemote && !client.isLocal && client.authenticated && client.fleetPeerID == nil
            && client.clientCapabilities.contains(RemoteProtocol.harnessAccountsCapability) {
            send(reply, to: client)
        }
    }

    /// Any thread: `pushSettingsChanged` on the server queue.
    public func settingsChanged(_ page: RemoteSettingsPage) {
        queue.async { [self] in
            pushSettingsChanged(page)
            if page == .harnessAccounts { fleet?.syncEngine.localChanged() }
        }
    }

    /// Server queue: sends `reply` to each of this Mac's apps that show the host's threads as their own.
    /// `listing`: only to an app that also lists that capability.
    func sendToLocalApps(_ reply: RemoteReply, listing: String? = nil) {
        for app in clients.values where app.isLocal && app.authenticated
            && app.clientCapabilities.contains(RemoteProtocol.localThreadsCapability)
            && listing.map(app.clientCapabilities.contains) != false {
            send(reply, to: app)
        }
    }

    /// Says `message` in `agentID`'s thread in this Mac's app showing the host's threads as its
    /// own (the host has no window to say it in). Any thread.
    public func noticeToLocalApps(agentID: AgentID, message: String) {
        queue.async { [self] in sendToLocalApps(.threadNotice(agentID: agentID, message: message)) }
    }

    /// Server queue: tells the main actor whether this Mac's own app is connected now.
    private func localAppsChanged() {
        let connected = clients.values.contains {
            $0.isLocal && $0.authenticated && $0.clientCapabilities.contains(RemoteProtocol.localThreadsCapability)
        }
        hopToMain { [weak self] in MainActor.assumeIsolated { self?.localAppConnected = connected } }
    }

    private func disconnect(_ client: ExtensionConnection, reason: String) {
        guard clients[client.fd] === client else { return }
        if client.isRemote {
            ShepherdLog.connection("\(client.isLocal ? "local app" : "remote client") on fd \(client.fd) disconnected: \(reason) "
                + "(\(client.queuedReplyBytes) B unwritten)")
        }
        hostUpdateRequests[.client(client.fd)] = nil
        for proposalID in pendingMCPSetups.filter({ $0.value.fd == client.fd }).map(\.key) {
            pendingMCPSetups[proposalID] = nil
            cancellingMCPSetups.remove(proposalID)
            relayToApp(.mcpSetupCancelled(proposalID: proposalID)) { _ in }
        }
        let parked = parkedForUpdate.filter { $0.value.fd == client.fd }.keys
        if !parked.isEmpty {
            for agentID in parked { parkedForUpdate[agentID] = nil }
            publishParkedAgents()
        }
        fleet?.connectionClosed(client.fd)
        clients.removeValue(forKey: client.fd)
        for lookup in client.childLookups.values { lookup.cancel() }
        client.childLookups.removeAll()
        // An extension disconnect before delivery leaves the automation prompt unsent.
        for (deliveryID, pending) in peerDeliveries where pending.client === client && !pending.dispatched
            && (pending.receipt != nil || pending.automationDelivery != nil) {
            peerDeliveries.removeValue(forKey: deliveryID)
            if let operation = pending.automationDelivery {
                automationDeliveryScopes.removeValue(forKey: operation)
                runLog.delivery(operation, agentID: pending.agentID,
                                status: .refusedNotSent("The thread disconnected before receiving the message."))
            }
        }
        for span in client.personWrites { changes.endWrite(span) }
        client.personWrites.removeAll()
        for (token, request) in agentRequests where !request.deletionConfirmed && (request.caller === client || request.target === client) {
            finishAgentRequest(token, result: .init(text: "agent connection closed", code: "disconnected"))
        }
        client.upload = nil
        client.tunnels?.closeAll()
        for task in client.projectMCPRequests.values { task.cancel() }
        client.projectMCPRequests.removeAll()
        for read in client.directoryReads.values { read.task.cancel() }
        client.directoryReads.removeAll()
        if let device = client.fleetDeviceID {
            if isStarted, !clients.values.contains(where: { $0.fleetDeviceID == device }) {
                let cleanup = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.projectMCPDisconnects[device] = nil
                    // Do not cancel a new login if a device reconnects while cleanup hops to the actor.
                    let cutoff = ContinuousClock.now
                    Task { await self.projects.cancelWaitingMCP(owner: device, startedBefore: cutoff) }
                }
                projectMCPDisconnects[device] = cleanup
                queue.asyncAfter(deadline: .now() + projectMCPDisconnectGrace, execute: cleanup)
            }
        } else {
            Task { await projects.cancelMCP(owner: client.projectMCPOwner) }
        }
        client.tunnels = nil
        browserDriveConnectionClosed(client)
        if client.isLocal, client.authenticated {
            localAppsChanged()
            // A closed window shows nothing: every thread's phone pushes go out again.
            pushNotifications.focused = nil
            localFocusedPane = nil
        }
        for (token, relay) in designRelays where relay.fd == client.fd {
            endDesignRelay(token, .failed(code: relay.code, message: Self.appLeftWhileDrawing))
        }
        for (token, relay) in appRelays where relay.fd == client.fd { appRelays.removeValue(forKey: token)?.answer(nil) }
        if client.isLocal { appExecutorsLeft() }
        for (id, pending) in childCommandPending where pending.client === client {
            childCommandPending.removeValue(forKey: id)?.completion("Children extension disconnected. Refresh before acting.")
        }
        // Requests the app is still working on for a connection that went (the agent was stopped,
        // or its pi exited) are told to the app, which drops the ones not yet started.
        var abandoned = false
        for (token, asker) in browserPending where asker === client {
            browserPending.removeValue(forKey: token)
            abandoned = true
        }
        if abandoned, let agentID = client.browserAgentID { hopToMain { [weak self] in self?.onBrowserAbandoned?(agentID) } }
        if client.isRemote {
            for sessionID in remoteAttachments.keys {
                remoteAttachments[sessionID]?.remove(client.fd)
            }
            for sessionID in remoteViewports.keys where remoteViewports[sessionID]?[client.fd] != nil {
                remoteViewports[sessionID]?.removeValue(forKey: client.fd)
                applyMinViewport(sessionID: sessionID)
            }
        }
        client.readSource?.cancel()
        client.readSource = nil
        client.writeSource?.cancel()
        client.writeSource = nil
        client.pendingReplies.removeAll(keepingCapacity: false)
        client.pendingReplyOffset = 0
        client.queuedReplyBytes = 0
        releaseHeldOutput(of: client, clientPauses: true)
        if !client.isRemote, client.shouldLogDisconnect { ShepherdLog.info("status extension disconnected (fd \(client.fd), process \(client.peerPID.map(String.init) ?? "unknown")): \(reason)") }
    }

    /// The id of a request its sender waits on; nil for a report, and for a park, which is answered only when it is refused.
    private static func answeredRequestID(_ line: Data, _ message: ExtensionMessage) -> Int? {
        struct Header: Decodable { var id: Int? }
        if case .parkForUpdate = message { return nil }
        if case .cancelChildModel = message { return nil }
        return (try? JSONDecoder().decode(Header.self, from: line))?.id
    }

    private func handleLine(_ line: Data, from client: ExtensionConnection) {
        let message: ExtensionMessage
        do {
            message = try NDJSON.decode(ExtensionMessage.self, from: line)
        } catch {
            ShepherdLog.error("undecodable extension message: \(error)")
            return
        }
        if !client.isRemote, let id = Self.answeredRequestID(line, message) { client.outstanding[id] = .now }
        // A connection speaks only for the agent whose pi opened it, whatever the message says:
        // asked before anything is read, so a refused hello can neither register nor displace.
        // These legacy extension frames have no sender field. On a host that has
        // Orchestrators, only an ordinary live pi can mutate unattended work;
        // never infer authority from a reachable socket or a child's parent ID.
        if orchestratorsEnabled != nil {
            switch message {
            case .createAutomation, .updateAutomation, .deleteAutomation, .startAutomation, .stopAutomation:
                let hostTools = client.hostTools.map { hostToolsBindingLive(agentID: $0.agentID, sessionID: $0.sessionID) } ?? false
                guard hostTools || client.peerPID.map({ pid in sessions.values.contains(where: { entry in
                    guard case .rpc(let session, _) = entry, session.isAlive, session.processIdentifier == pid,
                          let id = agentID(forSession: session.id) ?? session.launchAgentID else { return false }
                    return isPiProcess(pid, ofAgent: id)
                }) }) == true else { refuse(message, on: client); return }
            default: break
            }
        }
        if let agentID = message.speaksFor, !connection(client, speaksFor: agentID) {
            refuse(message, on: client)
            return
        }
        // The fleet tools answer for themselves, ahead of the scope lists below: a thread that may not send work
        // is told `fleet_scope`, whichever kind of thread it is (the lists below refuse them too, as a second wall).
        switch message {
        case .fleetListHosts, .fleetDispatch, .fleetDispatchStatus, .fleetDispatchMessage, .fleetDispatchCancel, .fleetDispatchClose, .fleetDispatchRename, .fleetListDispatches:
            serveFleetTool(message, from: client)
            return
        default: break
        }
        let coordinatorPeer = store.state.agents.contains { agent in
            agent.coordinatorFor != nil && (agent.id == message.speaksFor || agent.id == client.agentID
                || isPiProcess(client.peerPID, ofAgent: agent.id))
        }
        if coordinatorPeer {
            switch message {
            case .setAgentStatus, .setAgentName, .setAgentSession, .helloAgent, .projectRuntime, .projectContext, .responseTiming, .nativeQueueBoundary, .parkForUpdate: break
            default:
                if let id = message.replyID { reply(.error(id: id, code: "project_scope", message: "Coordinator peer, automation and external tools are unavailable."), to: client) }
                return
            }
        }
        let assignedWorker = store.state.agents.contains { agent in
            isProjectWorker(agent.id) && (agent.id == message.speaksFor || agent.id == client.agentID
                || agent.id == client.childrenAgentID || isPiProcess(client.peerPID, ofAgent: agent.id))
        }
        if assignedWorker {
            switch message {
            case .spawnAgent, .moveAgent, .renameAgent, .groupAgents, .sendToAgent, .coordinateAgent, .createAutomation, .updateAutomation, .startAutomation,
                 .createLoop, .updateLoop, .loopPick, .loopSignal,
                 .fleetListHosts, .fleetDispatch, .fleetDispatchStatus, .fleetDispatchMessage, .fleetDispatchCancel, .fleetDispatchClose, .fleetDispatchRename:
                if let id = message.replyID { reply(.error(id: id, code: "project_scope", message: "Peer threads, automations and Fleet are unavailable in Projects; report extra work to the coordinator, which assigns Project threads."), to: client) }
                return
            default: break
            }
        }
        switch message {
        case .sendToAgent(let id, _, let target, _, _), .coordinateAgent(let id, _, let target, _):
            if store.state.isProjectCoordinator(target) {
                reply(.error(id: id, code: "project_scope", message: "Use the Project controls; ordinary peers cannot steer an owned worker."), to: client)
                return
            }
        default: break
        }
        switch message {
        case .orchestrator(let id, let agent, let request):
            // The connection already speaks for `agent`; the desk refuses a thread that is no Orchestrator.
            orchestratorCall(request, from: agent) { result in
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let text): self.reply(.orchestrator(id: id, text: text), to: client)
                    case .failure(let error): self.reply(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "orchestrator_failed", message: String(describing: error)), to: client)
                    }
                }
            }
        case .projectContext(let id, let agentID, let projectID, let request):
            Task {
                let result: Result<ProjectContextResult, Error>
                do { result = .success(try await self.projectContext(agentID: agentID, projectID: projectID, request: request)) }
                catch { result = .failure(error) }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let value): self.reply(.projectContext(id: id, result: value), to: client)
                    case .failure(let error):
                        self.reply(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_context_failed", message: String(describing: error)), to: client)
                    }
                }
            }
        case .projectPublish(let id, let agentID, let request):
            Task {
                let result: Result<ProjectPublicationResult, Error>
                do { result = .success(try await self.projectPublish(agentID, request: request)) }
                catch { result = .failure(error) }
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let value): self.reply(.projectPublish(id: id, result: value), to: client)
                    case .failure(let error):
                        let refusal = error as? LogicalProjectsError
                        self.reply(.error(id: id, code: refusal?.code ?? "publication_failed",
                            message: refusal?.description ?? "Publication could not be persisted. Retained receipts are not automatically replayed."), to: client)
                    }
                }
            }
        case .projectRuntime(let id, let agentID, let projectID, let revision, let request):
            let responseGrant: ProjectToolResponseGrant
            do {
                responseGrant = try projectToolResponseGrant(projectID, agentID: agentID, request: request)
            } catch {
                reply(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_failed", message: String(describing: error)), to: client)
                return
            }
            Task {
                let result: Result<Project, Error>
                do { result = .success(try await self.projectTool(agentID: agentID, projectID: projectID, expectedRevision: revision, request: request, responseGrant: responseGrant)) }
                catch { result = .failure(error) }
                // Catalog discovery may launch a process. Keep it off the queue, before revalidating the reply.
                let models = (try? result.get().coordinatorAgentID) == agentID ? self.projectModelListing().models : []
                self.queue.async {
                    guard self.clients[client.fd] === client else { return }
                    switch result {
                    case .success(let project):
                        do {
                            _ = try self.validateProjectToolResponse(project, request: request, grant: responseGrant)
                        } catch {
                            self.reply(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_failed", message: String(describing: error)), to: client)
                            return
                        }
                        // Coordinators can discover owner-local Spaces before linking them. Workers only see linked Spaces.
                        let discovery = project.coordinatorAgentID == agentID && request == .read
                        let spaces = self.store.state.spaces.filter { space in !space.hidden && (discovery || project.linkedSpaces.contains { $0.spaceID == space.id && $0.destination == .local }) }
                        // The other Macs it may place work on, as the owner's app reaches them now: their exact references and Spaces
                        // are what assign admits, so the coordinator copies them and never infers a host or maps a path.
                        let hosts = discovery ? self.appExecutors.filter { $0.reference != .local
                            && (project.settings.hostPolicy == .anyConnected || project.settings.allowedHosts.contains($0.reference)) } : []
                        self.reply(.projectRuntime(id: id, project: project, spaces: spaces, models: models, hosts: hosts), to: client, revocation: { [weak self] in
                                guard let self else { return .error(id: id, code: "project_forbidden", message: "Project owner is unavailable.") }
                                do { _ = try self.validateProjectToolResponse(project, request: request, grant: responseGrant); return nil }
                                catch { return .error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_failed", message: String(describing: error)) }
                        })
                    case .failure(let error): self.reply(.error(id: id, code: (error as? LogicalProjectsError)?.code ?? "project_failed", message: String(describing: error)), to: client)
                    }
                }
            }
        case .setAgentStatus(let agentID, let status):
            if client.statusAgentID == nil {
                client.statusAgentID = agentID
                if drainingForUpdate { reply(.drainingForUpdate, to: client) }
            }
            // A parked agent that reports anything but work has left its boundary (Stop released it).
            if status != .working { unpark(agentID) }
            // A report read from a pi that has since stopped must not put its kept agent back to work.
            if status != .idle, agentWaitsForRetry(agentID) {
                ShepherdLog.info("dropped a late \(status) status for agent \(agentID): its pi stopped")
                break
            }
            applyAgentStatus(agentID: agentID, status: status)
        case .nativeQueueBoundary(let id, let agentID, let piSessionID, let expiresAt):
            let now = Date().timeIntervalSince1970 * 1000
            guard expiresAt.isFinite, expiresAt > now, expiresAt <= now + 10_000,
                  let thread = rpcThread(forAgent: agentID), thread.piSessionID == piSessionID else {
                reply(.error(id: id, code: "stale_boundary", message: "The native queue boundary is no longer current."), to: client)
                return
            }
            thread.deliverAtBoundary(expiresAt: expiresAt) { [weak self, weak client] in
                guard let self, let client, self.clients[client.fd] === client else { return }
                self.reply(.ok(id: id), to: client)
            }
        case .parkForUpdate(let id, let agentID, let piSessionID):
            unpark(agentID)
            // A thread moving to another harness holds here until the other one has it (`SessionServer+HarnessSwitch`).
            if holdForHarnessSwitch(agentID, piSessionID: piSessionID, park: (client.fd, id)) { break }
            guard parksForUpdate(agentID, piSessionID: piSessionID), drainHeldOpen(asking: agentID) == nil else {
                reply(.ok(id: id), to: client)
                return
            }
            // Not answered: pi holds before its next model request until this host stops it, or until an agent that won't park
            // keeps the host up after all (`releaseParksWhileDrainHeldOpen`).
            parkedForUpdate[agentID] = (client.fd, id)
            ShepherdLog.info("agent \(agentID) parked for the update")
            publishParkedAgents()
        case .responseTiming(let agentID, let seq, let mark, let at):
            // Display-only: the thread's response timing (RPCThreadState.recordResponseMark).
            rpcThread(forAgent: agentID)?.recordResponseMark(mark, seq: seq, at: at)
        case .generateTitle(let id, let agentID, let prompt):
            // Only a live Pi namer may request a native title, and only on its host-selected model.
            guard client.hostTools == nil, let session = rpcThread(forAgent: agentID)?.session,
                  session.isAlive, session.launchAgentID == agentID, prompt.utf8.count <= 64 * 1024,
                  let choice = TextGeneration(session.textGenerationModel), choice.engine == .kestrel,
                  let engine = kestrelEngine else {
                reply(.error(id: id, code: "title_unavailable", message: "No native title model available."), to: client)
                return
            }
            let cwd = session.cwd
            answerOffQueue(id: id, client: client) { _ in
                guard let title = await choice.nativeReply(prompt: prompt, title: true, kestrel: engine, cwd: cwd) else {
                    return .error(id: id, code: "title_failed", message: "Couldn't generate a title.")
                }
                return .generatedTitle(id: id, text: title)
            }
        case .setAgentName(let agentID, let name, let sessionID, let provisional):
            applyAgentName(agentID: agentID, name: name, sessionID: sessionID, provisional: provisional)
        case .setAgentSession(let agentID, let piSessionID):
            applyAgentSession(agentID: agentID, piSessionID: piSessionID)
        case .setAgentChildren(let agentID, let children, let resultPending):
            applyAgentChildren(agentID: agentID, children: children, resultPending: resultPending)
        case .cancelChildModel(let id, let agentID):
            guard client.childrenAgentID == agentID, let lookup = client.childLookups.removeValue(forKey: id) else { return }
            client.outstanding[id] = nil
            lookup.cancel()
        case .resolveChildModel(let id, let agentID, let model, let thinking):
            guard client.childrenAgentID == agentID, client.hostTools == nil, !client.isRemote,
                  store.state.agents.contains(where: { $0.id == agentID && ($0.engine ?? .pi) == .pi }) else {
                reply(.error(id: id, code: "child_controller", message: "Requires this Pi thread's registered helper controller."), to: client)
                return
            }
            // resolveModel waits on the selected inventory probes. Never block a server queue.
            let cancellation = ToolCallCancellation()
            client.childLookups.updateValue(cancellation, forKey: id)?.cancel()
            Thread.detachNewThread { [weak client] in
                let response: ExtensionReply
                do {
                    let route = try self.resolvePiChildModel(model, agentID: agentID, effort: thinking, cancellation: cancellation)
                    response = .childModel(id: id, model: route)
                } catch {
                    let reason = (error as? HostChildren.Failure)?.description ?? error.localizedDescription
                    response = .error(id: id, code: "child_model", message: reason)
                }
                self.queue.async { [weak client] in
                    guard let client, self.clients[client.fd] === client, client.childLookups[id] === cancellation else { return }
                    client.childLookups[id] = nil
                    guard client.childrenAgentID == agentID, self.connection(client, speaksFor: agentID) else { return }
                    self.reply(response, to: client)
                }
            }
        case .childFast(let id, let agentID, let owner, let model, let cwd, let prompt):
            guard client.childrenAgentID == agentID, let session = rpcThread(forAgent: agentID)?.session,
                  session.processIdentifier == client.peerPID else {
                reply(.error(id: id, code: "speed_refused", message: "No active parent controller."), to: client); return
            }
            Task { @MainActor in
                let answer: ExtensionReply
                do {
                    try await self.authorizeChildFast(agentID: agentID, owner: owner, session: session,
                                                      model: model, cwd: cwd, prompt: prompt)
                    answer = .ok(id: id)
                } catch { answer = .error(id: id, code: "speed_refused", message: String(describing: error)) }
                self.queue.async {
                    guard self.clients[client.fd] === client, client.childrenAgentID == agentID else { return }
                    self.reply(answer, to: client)
                }
            }
        case .childScope(let id, let agentID, let sessionID, let userTimestamp):
            guard client.childrenAgentID == agentID, client.projectChildScopes else {
                reply(.error(id: id, code: "child_scope", message: "Scoped child controller is not registered for this agent."), to: client); return
            }
            switch admitProjectChild(agentID: agentID, sessionID: sessionID, userTimestamp: userTimestamp) {
            case .success(let admitted): reply(.childScope(id: id, scope: admitted.scope, deadline: admitted.deadline), to: client)
            case .failure(let refusal): reply(.error(id: id, code: refusal.code, message: refusal.message), to: client)
            }
        case .stopBashProcesses(let agentID, let scope):
            guard client.childrenAgentID == agentID else { return }
            enqueueBashSweep(agentID, scope: scope)
        case .helloChildren(let agentID, let projectScopes):
            guard store.state.agents.contains(where: { $0.id == agentID }), client.agentID == nil else { return }
            // One pi is the agent's: its connection stays. Another pi's (a stray second process for the
            // thread) is refused, not let to replace it: each would take the other's place every reconnect,
            // and each publishes its own child runs over the thread's.
            if let current = rpcThread(forAgent: agentID)?.session, current.isAlive, let pid = client.peerPID, pid != current.processIdentifier,
               clients.values.contains(where: { $0 !== client && $0.childrenAgentID == agentID && $0.peerPID == current.processIdentifier }) {
                if refusedChildrenPeers.insert("\(agentID.rawValue):\(pid)").inserted {
                    ShepherdLog.warning("children connection for agent \(agentID) refused: process \(pid) is not the pi bound to its thread (\(current.processIdentifier))")
                }
                disconnect(client, reason: "not the thread's pi")
                return
            }
            for previous in Array(clients.values) where previous !== client && previous.childrenAgentID == agentID {
                disconnect(previous, reason: "replaced by a newer children connection")
            }
            client.childrenAgentID = agentID
            client.projectChildScopes = projectScopes == true
            // A withdrawal may have happened while disconnected. Never infer it from an empty
            // queue: pi may already be taking the batch.
            if let thread = rpcThread(forAgent: agentID), let waiting = thread.parentInputWaiting,
               waiting == !thread.items.isEmpty {
                reply(.parentInput(waiting: waiting), to: client)
            }
            if client.projectChildScopes, !handingOff.contains(agentID), let thread = rpcThread(forAgent: agentID), !thread.piBusy,
               currentProjectChildScope[agentID] != nil {
                // Reconnecting reads controller completion, never restarts work or retries Stop.
                projectWorkerSettled(agentID: agentID)
                executionSettled(agentID: agentID, thread: thread)
            }
        case .childCommandResult(let id, let error):
            guard let pending = childCommandPending[id], pending.client === client else { return }
            childCommandPending.removeValue(forKey: id)?.completion(error)
        case .helloBrowser(let agentID):
            // A thread's agent only: an unknown agent, a design's agent, or a connection that is
            // already someone else's registers nothing, and its requests are refused. (Only the
            // agent's own pi got this far, and a refusal left the agent's real connection alone:
            // the check came before the one it would replace.)
            guard let agent = store.state.agents.first(where: { $0.id == agentID }), agent.designID == nil,
                  client.agentID == nil, client.childrenAgentID == nil, client.browserAgentID == nil else { return }
            for previous in Array(clients.values) where previous !== client && previous.browserAgentID == agentID {
                disconnect(previous, reason: "replaced by a newer browser connection")
            }
            client.browserAgentID = agentID
        case .browser(let id, let agentID, let request):
            routeBrowserRequest(request, agentID: agentID, requestID: id, client: client)
        case .notify(let agentID, let title, let body):
            hopToMain { [weak self] in self?.onNotify?(agentID, title, body) }
        case .helloAgent(let agentID):
            client.agentID = agentID
            // Results held for this thread while its pi was away go now.
            fleet?.dispatch.parentConnected(agentID)
        case .coordinateAgent(let id, let agentID, let targetAgentID, let request):
            coordinateAgent(id: id, agentID: agentID, targetAgentID: targetAgentID, request: request, client: client)
        case .agentResponse(let agentID, let token, let result):
            guard let pending = agentRequests[token], pending.target === client,
                  pending.targetAgentID == agentID, client.agentID == agentID else { return }
            guard result.text.utf8.count <= 64 * 1024 else {
                finishAgentRequest(token, result: .init(text: "agent response exceeds 64 KiB", code: "reply_too_large"))
                return
            }
            finishAgentRequest(token, result: result)
        case .cancelAgentRequest(let id, let agentID):
            guard connection(client, speaksFor: agentID) else { return }
            for (token, pending) in agentRequests where pending.caller === client && pending.id == id && !pending.deletionConfirmed {
                finishAgentRequest(token, result: .init(text: "request cancelled", code: "cancelled"))
            }
            for proposalID in pendingMCPSetups.filter({ $0.value.fd == client.fd && $0.value.requestID == id && $0.value.agentID == agentID }).map(\.key) {
                guard cancellingMCPSetups.insert(proposalID).inserted else { continue }
                relayToApp(.mcpSetupCancelled(proposalID: proposalID)) { _ in }
            }
        case .editProject(let id, let agentID, let projectID, let request):
            routeProjectRequest(.edit(projectID: projectID, request: request), agentID: agentID, requestID: id, client: client)
        case .deleteProject(let id, let agentID, let projectID):
            routeProjectRequest(.delete(projectID: projectID), agentID: agentID, requestID: id, client: client)
        case .registerProject(let id, let agentID, let path, let name):
            routeProjectRequest(.register(path: path, name: name), agentID: agentID, requestID: id, client: client)
        case .refreshProjects(let id, let agentID):
            routeProjectRequest(.refresh, agentID: agentID, requestID: id, client: client)
        case .addChildProject(let id, let agentID, let parentPath, let path, let name, let create):
            routeProjectRequest(.child(parentPath: parentPath, path: path, name: name, create: create), agentID: agentID, requestID: id, client: client)
        case .prepareProjectConfiguration(let id, _, _):
            // Spaces need no approval any more; agents started by an older build still ask first.
            reply(.ok(id: id), to: client)
        case .listAgents(let id, let agentID, let details):
            guard !refusesDesignPeer(id: id, sender: agentID, client: client) else { return }
            routeAgentPeerRequest(.list(agentID: agentID, details: details), requestID: id, client: client)
        case .sendToAgent(let id, let agentID, let targetAgentID, let text, let delivery):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                reply(.error(id: id, code: "invalid", message: "text is required"), to: client)
                return
            }
            guard !refusesDesignPeer(id: id, sender: agentID, target: targetAgentID, client: client) else { return }
            guard agentActionAllowed(senderID: agentID, requestID: id, client: client,
                                     problem: sendProblem(sender: agentID, target: targetAgentID)) else { return }
            routeAgentPeerRequest(.send(agentID: agentID, targetAgentID: targetAgentID, text: text, delivery: delivery),
                                  requestID: id, client: client)
        case .peerMessageReceived(let agentID, let deliveryID):
            guard var pending = peerDeliveries[deliveryID], pending.agentID == agentID,
                  pending.client === client, !pending.dispatched else { return }
            guard pending.authorization?() != false else {
                peerDeliveries.removeValue(forKey: deliveryID)
                return
            }
            if pending.delivery == .task {
                pending.received = true
                peerDeliveries[deliveryID] = pending
                dispatchPeerTask(deliveryID)
            }
        case .renameAgent(let id, let agentID, let targetAgentID, let name):
            guard !Self.unattendedAgentIDs(in: store.state).contains(agentID) else {
                reply(.error(id: id, code: "not_a_thread", message: "Automation runs cannot rename threads."), to: client)
                return
            }
            let target = targetAgentID ?? agentID
            guard !refusesDesignPeer(id: id, sender: agentID, target: target, client: client),
                  target == agentID || agentActionAllowed(senderID: agentID, requestID: id, client: client, problem: nil) else { return }
            renameLiveThread(target, to: name) { [weak self, weak client] result in
                guard let self, let client else { return }
                switch result {
                case .success(let names): self.reply(.agentRenamed(id: id, oldName: names.oldName, newName: names.newName), to: client)
                case .failure(let error): self.reply(.error(id: id, code: error.code, message: error.description), to: client)
                }
            }
        case .groupAgents(let id, let agentID, let targetAgentIDs, let name):
            guard threadGroupsEnabled else {
                reply(.error(id: id, code: "unsupported", message: "Thread groups is off. Turn it on in Settings ▸ Experiments."), to: client)
                return
            }
            guard !Self.unattendedAgentIDs(in: store.state).contains(agentID) else {
                reply(.error(id: id, code: "not_a_thread", message: "Automation runs cannot group threads."), to: client)
                return
            }
            let targets = targetAgentIDs.isEmpty ? [agentID] : targetAgentIDs
            let state = store.state
            guard targets.allSatisfy({ target in state.agents.contains { $0.id == target && state.isSidebarThread($0) } }) else {
                reply(.error(id: id, code: "no_such_agent", message: "Group only this Mac's threads, by their ids from agent_list."), to: client)
                return
            }
            guard targets.allSatisfy({ !refusesDesignPeer(id: id, sender: agentID, target: $0, client: client) }),
                  targets == [agentID] || agentActionAllowed(senderID: agentID, requestID: id, client: client, problem: nil) else { return }
            var group: ThreadGroup?
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) {
                guard !name.isEmpty else {
                    reply(.error(id: id, code: "invalid_name", message: "A group needs a name."), to: client)
                    return
                }
                // The group a thread here already has by that name, so an agent adds to it rather than making a second one.
                group = state.agents.lazy.compactMap(\.group).first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    ?? ThreadGroup(name: String(name.prefix(80)))
            }
            scheduleStateMutation({ [group] state in
                for index in state.agents.indices where targets.contains(state.agents[index].id) { state.agents[index].group = group }
            }) { [weak self, weak client] result in
                guard let self, let client else { return }
                switch result {
                case .success: self.reply(.ok(id: id), to: client)
                case .failure(let error): self.reply(.error(id: id, code: "group_failed", message: String(describing: error)), to: client)
                }
            }
        case .moveAgent(let id, let agentID, let targetAgentID, let spaceID):
            guard agentID != targetAgentID else {
                reply(.error(id: id, code: "self_control", message: "An active agent cannot move itself. Ask another thread or move it manually after it finishes."), to: client)
                return
            }
            guard !refusesDesignPeer(id: id, sender: agentID, target: targetAgentID, client: client),
                  agentActionAllowed(senderID: agentID, requestID: id, client: client, problem: nil) else { return }
            guard !Self.unattendedAgentIDs(in: store.state).contains(agentID) else {
                reply(.error(id: id, code: "not_a_thread", message: "Automation runs cannot move threads."), to: client)
                return
            }
            routeAgentPeerRequest(.move(agentID: agentID, targetAgentID: targetAgentID, spaceID: spaceID), requestID: id, client: client)
        case .fleetListHosts, .fleetDispatch, .fleetDispatchStatus, .fleetDispatchMessage, .fleetDispatchCancel, .fleetDispatchClose, .fleetDispatchRename, .fleetListDispatches:
            break // Served ahead of the scope lists above (`serveFleetTool`).
        case .spawnAgent(let id, let agentID, let cwd, let prompt, let model, let thinking, let place, let branch, let speed):
            guard !cwd.isEmpty, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                reply(.error(id: id, code: "invalid", message: "cwd and prompt are required"), to: client)
                return
            }
            var level: ThinkingLevel?
            if let thinking, !thinking.isEmpty {
                guard let parsed = ThinkingLevel(rawValue: thinking) else {
                    reply(.error(id: id, code: "invalid", message: "thinking must be one of " + ThinkingLevel.allCases.map(\.rawValue).joined(separator: ", ")), to: client)
                    return
                }
                level = parsed
            }
            let pinnedModel = model.flatMap { $0.isEmpty ? nil : $0 }
            guard !refusesDesignPeer(id: id, sender: agentID, client: client) else { return }
            guard agentActionAllowed(senderID: agentID, requestID: id, client: client,
                                     problem: spawnProblem(sender: agentID, cwd: cwd)) else { return }
            let pinnedBranch = branch.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            routeAgentPeerRequest(.spawn(agentID: agentID, cwd: cwd, prompt: prompt, model: pinnedModel, thinking: level, place: place, branch: pinnedBranch,
                                         byPerson: spawnByPerson(agentID), speed: speed),
                                  requestID: id, client: client)
        case .createAutomation(let id, let name, let prompt, let cwd, let enabled, let start, let deleteAfterRun, let settings):
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty, !cwd.isEmpty else {
                reply(.error(id: id, code: "invalid", message: "name, prompt, and cwd are required"), to: client)
                return
            }
            var automation = Automation(name: trimmedName, prompt: trimmedPrompt, cwd: cwd, enabled: enabled, deleteAfterRun: deleteAfterRun)
            if let settings {
                do { try settings.apply(to: &automation) } catch {
                    reply(.error(id: id, code: "invalid_automation", message: error.message), to: client)
                    return
                }
            }
            routeAutomationRequest(.create(automation: automation, start: start), requestID: id, client: client)
        case .listAutomations(let id):
            routeAutomationRequest(.list, requestID: id, client: client)
        case .loopList, .loopRead, .loopSignal, .createLoop, .updateLoop, .loopPick, .loopSuggest, .loopOptions, .loopReflect, .loopMetric, .loopNote:
            serveLoopTool(message, from: client)
        case .updateAutomation(let id, let automationID, let name, let prompt, let cwd, let enabled, let settings):
            routeAutomationRequest(
                .update(automationID: automationID, name: name, prompt: prompt, cwd: cwd, enabled: enabled, settings: settings),
                requestID: id,
                client: client
            )
        case .deleteAutomation(let id, let automationID):
            routeAutomationRequest(.delete(automationID: automationID), requestID: id, client: client)
        case .startAutomation(let id, let automationID):
            routeAutomationRequest(.start(automationID: automationID), requestID: id, client: client)
        case .stopAutomation(let id, let automationID):
            routeAutomationRequest(.stop(automationID: automationID), requestID: id, client: client)
        case .listPanes(let id, let agentID):
            routePaneRequest(.list(agentID: agentID), requestID: id, client: client)
        case .openPane(let id, let agentID, let axis, let cwd, let relativeTo, let command):
            routePaneRequest(
                .open(agentID: agentID, axis: axis, cwd: cwd, relativeTo: relativeTo, command: command),
                requestID: id,
                client: client
            )
        case .closePane(let id, let agentID, let paneID):
            routePaneRequest(.close(agentID: agentID, paneID: paneID), requestID: id, client: client)
        case .focusPane(let id, let agentID, let paneID):
            routePaneRequest(.focus(agentID: agentID, paneID: paneID), requestID: id, client: client)
        case .sendPaneInput(let id, let agentID, let paneID, let text, let submit):
            routePaneRequest(
                .sendInput(agentID: agentID, paneID: paneID, text: text, submit: submit),
                requestID: id,
                client: client
            )
        case .readPane(let id, let agentID, let paneID):
            routePaneRequest(.read(agentID: agentID, paneID: paneID), requestID: id, client: client)
        case .app(let id, let agentID, let action, let name, let lines, let edit):
            appTool(id: id, agentID: agentID, action: action, name: name, lines: lines, edit: edit, client: client)
        case .requestReview(let id, let agentID, let cwd, let reference):
            routeReviewRequest(.start(agentID: agentID, cwd: cwd, reference: reference), requestID: id, client: client)
        case .suggestInstruction(let id, let agentID, let line, let reason, let file):
            suggestInstruction(id: id, agentID: agentID, line: line, reason: reason, file: file, client: client)
        case .mcpSetup(let id, let agentID, let request):
            mcpSetup(id: id, agentID: agentID, request: request, client: client)
        case .designList(let id, let agentID):
            guard designsServed else {
                reply(.error(id: id, code: "design_disabled", message: "The Design tool experiment is off."), to: client)
                return
            }
            guard let agent = store.state.agents.first(where: { $0.id == agentID }) else {
                reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
                return
            }
            guard agent.designID != nil || isOrdinaryDesignToolUser(agent) else {
                reply(.error(id: id, code: "not_a_thread", message: "Design tools require an interactive thread."), to: client)
                return
            }
            reply(.designList(id: id, designs: store.state.designs.filter {
                !$0.buildsSystem && (agent.designID == $0.id || (agent.designID == nil && !store.state.isDesignAgent(agent)))
            }, notes: agent.designID == nil ? fleetDesignNotes() : []), to: client)
        case .designCreate(let id, let agentID, let name, let systemNamespace):
            guard ordinaryDesignToolUser(id: id, agentID: agentID, client: client) != nil else { return }
            answerOffQueue(id: id, client: client) { server in
                .design(id: id, snapshot: try await server.createThreadDesign(name: name, systemNamespace: systemNamespace))
            }
        case .designSystemList(let id, let agentID):
            guard ordinaryDesignToolUser(id: id, agentID: agentID, client: client) != nil else { return }
            answerOffQueue(id: id, client: client) { server in
                .designSystems(id: id, listing: DesignSystemListing(systems: await server.designSystems.list(), installed: [], primary: nil))
            }
        case .designSystemCreate(let id, let agentID, let system):
            guard let agent = ordinaryDesignToolUser(id: id, agentID: agentID, client: client) else { return }
            let spaceID = agent.spaceID
            answerOffQueue(id: id, client: client) { server in
                .designSystemWritten(id: id, result: try await server.createThreadDesignSystem(system, spaceID: spaceID))
            }
        case .designRead(let id, let agentID, let designID, let path):
            designRequest(id: id, agentID: agentID, designID: designID, path: path, client: client) { server, path in
                if let path { return .designBoard(id: id, board: try await server.designBoard(designID, path: path)) }
                var snapshot = try await server.designSnapshot(designID)
                // Thread notes belong to the canvas viewer, not the design agent.
                snapshot.threadNotesWarning = nil
                return .design(id: id, snapshot: snapshot)
            }
        case .designWriteBoard(let id, let agentID, let designID, let path, let source, let baseRevision, let tokens):
            designRequest(id: id, agentID: agentID, designID: designID, path: path, client: client) { server, path in
                guard let path else { throw DesignStoreError.invalidPath("", .empty) }
                var result = try await server.writeDesignBoard(designID, path: path, source: source, baseRevision: baseRevision, tokens: tokens, runtimeLint: true)
                if result.changed { result.board = await server.keepWrittenBoard(agentID: agentID, designID: designID, path: path, created: result.created == true) }
                return .designWritten(id: id, result: result)
            }
        case .designEditBoard(let id, let agentID, let designID, let path, let edits, let baseRevision, let tokens):
            designRequest(id: id, agentID: agentID, designID: designID, path: path, client: client) { server, path in
                guard let path else { throw DesignStoreError.invalidPath("", .empty) }
                var edited = try await server.editDesignBoard(designID, path: path, edits: edits, baseRevision: baseRevision, tokens: tokens, runtimeLint: true)
                if edited.result.changed { edited.result.board = await server.keepWrittenBoard(agentID: agentID, designID: designID, path: path, created: false) }
                return .designEdited(id: id, result: edited.result, replaced: edited.replaced)
            }
        case .designEditBoards(let id, let agentID, let designID, let request):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                .designBatchEdited(id: id, result: try await server.editDesignBoards(designID, request: request, runtimeLint: true))
            }
        case .designSearch(let id, let agentID, let designID, let query):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                .designSearchResult(id: id, result: try await server.searchDesign(designID, query: query))
            }
        case .designCheckpoint(let id, let agentID, let designID, let request):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                .designCheckpoints(id: id, result: try await server.designCheckpoint(designID, request: request))
            }
        case .designRender(let id, let agentID, let designID, let request):
            designRequest(id: id, agentID: agentID, designID: designID, path: request.path, client: client) { server, _ in
                let rendered = try await server.renderDesignBoard(designID, request: request)
                return .designRendered(id: id, text: rendered.text, image: rendered.image)
            }
        case .designExport(let id, let agentID, let designID, let request):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                .designExported(id: id, path: try await server.exportDesign(designID, request: request).path)
            }
        case .designExtract(let id, let agentID, let designID, let request):
            designRequest(id: id, agentID: agentID, designID: designID, path: request.path, client: client) { server, _ in
                .designExtracted(id: id, result: try await server.extractDesignPiece(designID, request: request, runtimeLint: true))
            }
        case .designUpdateIndex(let id, let agentID, let designID, let changes, let baseRevision, let options):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                let result = try await server.updateDesignIndex(designID, patch: changes, baseRevision: baseRevision, options: options)
                return .designWritten(id: id, result: result)
            }
        case .designComments(let id, let agentID, let designID):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                .designComments(id: id, comments: try await server.designComments(designID))
            }
        case .designCommentReply(let id, let agentID, let designID, let commentID, let text):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client, ownerOnly: true) { server, _ in
                guard let comment = UUID(uuidString: commentID) else { throw DesignStoreError.noSuchComment(commentID) }
                let outcome = try await server.replyToDesignComment(designID, commentID: comment, text: text, author: .agent)
                return .designComment(id: id, comment: outcome.comment)
            }
        case .designSystemRead(let id, let agentID, let designID, let namespace):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                if let namespace { return .designSystem(id: id, system: try await server.designSystem(namespace)) }
                return .designSystems(id: id, listing: try await server.designSystemListing(designID))
            }
        case .designSystemWrite(let id, let agentID, let designID, let system):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client) { server, _ in
                .designSystemWritten(id: id, result: try await server.writeDesignSystem(system, for: designID))
            }
        case .designProposeComments(let id, let agentID, let designID, let call, let proposals):
            designRequest(id: id, agentID: agentID, designID: designID, path: nil, client: client, ownerOnly: true) { server, _ in
                .designProposals(id: id, proposals: try await server.proposeDesignComments(designID, call: call, proposals: proposals))
            }
        case .designGet(let id, let agentID, let reference, let what):
            designGetRequest(id: id, agentID: agentID, reference: reference, what: what, client: client)
        case .designNote(let id, let agentID, let reference, let text):
            designNoteRequest(id: id, agentID: agentID, reference: reference, text: text, client: client)
        case .designPropose(let id, let agentID, let reference, let source, let title):
            guard store.state.agents.contains(where: { $0.id == agentID }) else {
                reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
                return
            }
            answerOffQueue(id: id, client: client) { server in
                .designReference(id: id, answer: try await server.proposeDesignBoard(agentID: agentID, reference: reference, source: source, title: title))
            }
        }
    }

    /// Server queue: an ordinary thread's design_get. Only an agent that is no design's is
    /// answered, and only from a copy the user sent into its thread: the copy is read on its
    /// store's queue, never the design as it is now, and the reply comes back here.
    private func designGetRequest(id: Int, agentID: AgentID, reference raw: String, what: String, client: ExtensionConnection) {
        let refuse = { (error: DesignReferenceError) in self.reply(.error(id: id, code: error.code, message: error.message), to: client) }
        let state = store.state
        guard let found = state.agents.first(where: { $0.id == agentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
            return
        }
        guard !state.isDesignAgent(found), found.designID == nil else { return refuse(.notAThread) }
        let agent = readableGrants(found)
        guard let reference = DesignReference(string: raw) else { return refuse(.invalid(raw)) }
        guard let aspect = DesignReferenceAspect(rawValue: what) else {
            return refuse(DesignReferenceError("invalid_what", "what must be one of "
                + DesignReferenceAspect.allCases.map(\.rawValue).joined(separator: ", ") + "."))
        }
        guard reference.host == .local else { return refuse(.remote) }
        guard agent.designGrant(designID: reference.designID, board: reference.board?.rawValue,
                                element: reference.element?.description, revision: reference.revision, page: reference.page) != nil else {
            return refuse(.notGranted)
        }
        answerOffQueue(id: id, client: client) { server in
            .designReference(id: id, answer: try await DesignReferenceService(server: server).answer(reference, aspect: aspect, agent: agent))
        }
    }

    /// Server queue: an ordinary thread's design_note. A short note on a board or element the
    /// thread was sent, kept beside the design's project; a new note from the thread on the same
    /// piece replaces its last.
    private func designNoteRequest(id: Int, agentID: AgentID, reference raw: String, text: String, client: ExtensionConnection) {
        let refuse = { (error: DesignReferenceError) in self.reply(.error(id: id, code: error.code, message: error.message), to: client) }
        let state = store.state
        guard let found = state.agents.first(where: { $0.id == agentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
            return
        }
        guard !state.isDesignAgent(found), found.designID == nil else { return refuse(.notAThread) }
        let agent = readableGrants(found)
        guard let reference = DesignReference(string: raw) else { return refuse(.invalid(raw)) }
        guard reference.host == .local else { return refuse(.remote) }
        guard let board = reference.board else {
            return refuse(DesignReferenceError("no_piece", "A note goes on a board or an element, not a whole page or design."))
        }
        guard let grant = agent.designGrant(designID: reference.designID, board: board.rawValue,
                                            element: reference.element?.description, revision: reference.revision, page: reference.page) else {
            return refuse(.notGranted)
        }
        guard state.designs.contains(where: { $0.id == reference.designID }) else {
            return refuse(DesignReferenceError("no_such_design", "That design is no longer here."))
        }
        guard let words = DesignThreadNote.cleaned(text) else {
            return refuse(DesignReferenceError("invalid_note", "A note is plain text, 1 to \(DesignThreadNote.maxLength) characters."))
        }
        let now = Self.nowMilliseconds()
        let recent = (noteTimes[agentID] ?? []).filter { now - $0 < DesignThreadNote.rateWindow * 1000 }
        guard recent.count < DesignThreadNote.rateLimit else {
            noteTimes[agentID] = recent
            return refuse(DesignReferenceError("rate_limited", "This thread left \(DesignThreadNote.rateLimit) notes in the last "
                + "\(Int(DesignThreadNote.rateWindow / 60)) minutes. Leave one note when the work is done."))
        }
        noteTimes[agentID] = recent + [now]
        let note = DesignThreadNote(agentID: agentID, thread: agent.name, board: board, element: reference.element, label: grant.label,
                                    revision: grant.revision, text: words, createdAt: now)
        let designID = reference.designID
        answerOffQueue(id: id, client: client) { server in
            do {
                let kept = try await server.designs.addThreadNote(designID, note)
                server.designNotesChanged(designID)
                return .designNote(id: id, note: kept)
            } catch let error as DesignStoreError {
                if case .threadNotesUnavailable = error {
                    // The user can repair the file and retry on this thread without waiting.
                    await server.enqueueValue {
                        if let index = server.noteTimes[agentID]?.firstIndex(of: now) {
                            server.noteTimes[agentID]?.remove(at: index)
                        }
                    }
                }
                // Recovery details belong on the canvas, not in the implementing agent's tool output.
                return .error(id: id, code: error.code, message: "Thread notes can't be saved right now. Tell the user to open the design.")
            }
        }
    }

    /// Server queue: answers `client` with what `body` works out off the queue, back on it.
    func answerOffQueue(id: Int, client: ExtensionConnection,
                                _ body: @escaping @Sendable (SessionServer) async throws -> ExtensionReply) {
        nextDesignRequest += 1
        let token = nextDesignRequest
        designRequestClients[token] = client
        Task { [weak self] in
            guard let self else { return }
            let answer: ExtensionReply
            do {
                answer = try await body(self)
            } catch let error as DesignReferenceError {
                answer = .error(id: id, code: error.code, message: error.message)
            } catch let error as DesignStoreError {
                answer = .error(id: id, code: error.code, message: error.description)
            } catch let error as DesignSystemError {
                answer = .error(id: id, code: error.code, message: error.description)
            } catch {
                answer = .error(id: id, code: "design_failed", message: String(describing: error))
            }
            self.queue.async {
                guard let client = self.designRequestClients.removeValue(forKey: token) else { return }
                self.reply(answer, to: client)
            }
        }
    }

    /// Asks the app to draw a reference's copy off screen into its folder.
    func captureDesignReference(_ request: DesignReferenceCaptureRequest) async throws -> DesignReferenceCaptured {
        let result: Result<DesignReferenceCaptured, DesignReferenceError> = await withCheckedContinuation { continuation in
            hopToMain { [weak self] in
                guard let handler = self?.onDesignReferenceCapture else {
                    continuation.resume(returning: .failure(.noRenderer))
                    return
                }
                handler(request) { continuation.resume(returning: $0) }
            }
        }
        return try result.get()
    }

    // MARK: - Design references

    /// Pins a reference for a composer chip, the @ picker, Copy reference or the Implement sheet:
    /// the design is here, the board on its canvas and the
    /// element in its source, at the reference's revision when a pin kept that version, else as
    /// they are now, pinned now. Answers the pinned reference, what the host read of it, and what
    /// a send of it would carry (the sheet's footer). Reads on the design store's queue; changes
    /// nothing in the workspace.
    public func pinDesignReference(_ reference: DesignReference) async throws -> PreparedDesignReference {
        try await DesignReferenceService(server: self).prepare(reference, state: state)
    }

    /// Resolves each reference a send to `agentID` carries and keeps its copy (`DesignReferencePayload`);
    /// none is kept if any fails. Refused for a design's agent, more than
    /// `DesignReferenceRecord.maxPerMessage`, another Mac's design, and a piece that is gone.
    func captureDesignReferences(_ references: [DesignReference], for agentID: AgentID) async throws -> [SentDesignReference] {
        let state = self.state
        guard let agent = state.agents.first(where: { $0.id == agentID }) else {
            throw DesignReferenceError("no_such_agent", "no such agent")
        }
        guard !state.isDesignAgent(agent), agent.designID == nil else { throw DesignReferenceError.notAThread }
        guard references.count <= DesignReferenceRecord.maxPerMessage else { throw DesignReferenceError.tooMany }
        let service = DesignReferenceService(server: self)
        var kept: [SentDesignReference] = []
        do {
            for reference in references {
                kept.append(try await service.capture(reference, for: agentID, state: state, at: Self.nowMilliseconds()))
            }
        } catch {
            await designReferencePayloads.remove(agentID: agentID, payloads: kept.map(\.payload.id))
            throw error
        }
        return kept
    }

    /// Lets `agentID` read the copies `grants` name (design_get), persisted with the agent;
    /// refused for a design's agent or a design no longer here. A grant this replaces (the same
    /// piece sent again at one revision) or pushes past the cap takes its copy with it.
    ///
    /// `withholding`: the grants belong to a send on its way to the thread, so the thread holds
    /// their copies back from design_get until its `send` takes them (and while they wait in its
    /// queue), marked in the same queue turn that commits them.
    public func grantDesignReferences(_ grants: [DesignGrant], to agentID: AgentID, withholding: Bool = false) async throws {
        guard !grants.isEmpty else { return }
        let gone = try await enqueue { () throws -> [DesignGrant] in
            let state = self.store.state
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { throw SessionServerError.noSuchAgent(agentID) }
            guard !state.isDesignAgent(state.agents[index]), state.agents[index].designID == nil else { throw DesignReferenceError.notAThread }
            for grant in grants where !state.designs.contains(where: { $0.id == grant.designID }) {
                throw DesignReferenceError("no_such_design", "That design is no longer here.")
            }
            if withholding { self.rpcThread(forAgent: agentID)?.sendingDesignPayloads.formUnion(grants.compactMap(\.payload)) }
            var agent = state.agents[index]
            let gone = agent.addDesignGrants(grants)
            guard agent != state.agents[index] else { return gone }
            try self.mutateState { $0.agents[index] = agent }
            return gone
        }
        await designReferencePayloads.remove(agentID: agentID, payloads: gone.compactMap(\.payload))
    }

    /// Takes back what a send kept that never reached the thread (pi refused it, or its queued
    /// message was taken back before pi read it): the grants naming those copies, and the copies.
    func withdrawDesignReferences(_ payloads: [UUID], from agentID: AgentID) async {
        guard !payloads.isEmpty else { return }
        try? await enqueue {
            guard let index = self.store.state.agents.firstIndex(where: { $0.id == agentID }) else { return }
            let current = self.store.state.agents[index].designGrants
            let kept = current.filter { grant in grant.payload.map { !payloads.contains($0) } ?? true }
            guard kept != current else { return }
            try self.mutateState { $0.agents[index].designGrants = kept }
        }
        await designReferencePayloads.remove(agentID: agentID, payloads: payloads)
    }

    /// The copy `payloadID` that `agentID` was sent (the chip's preview): its manifest, and the
    /// folder its files are in. Nil when there is none.
    public func designReferencePayload(agentID: AgentID, payloadID: UUID) async -> (payload: DesignReferencePayload, folder: URL)? {
        guard let payload = await designReferencePayloads.load(agentID: agentID, payload: payloadID),
              let folder = designReferencePayloads.folder(for: agentID, payload: payloadID) else { return nil }
        return (payload, folder)
    }

    /// How a sent chip stands against its design now (DesignRefStates): current, updated since
    /// (the design's revision now and what changed, from the copy sent), or deleted. Reads off
    /// the main thread and the server's queue.
    public func designReferenceFreshness(agentID: AgentID, payloadID: UUID) async -> DesignReferenceFreshness {
        guard let payload = await designReferencePayloads.load(agentID: agentID, payload: payloadID) else { return .deleted }
        return await DesignReferenceService(server: self).freshness(payload.reference, payload: payload, state: state)
    }

    /// How a composer chip's pinned reference stands against its design now: "Send vN" offers the
    /// new version when it moved on.
    public func designReferenceFreshness(_ reference: DesignReference) async -> DesignReferenceFreshness {
        await DesignReferenceService(server: self).freshness(reference, payload: nil, state: state)
    }

    /// What one "Looked at…" line says: `aspects` read from the copy of `ref` the thread was sent
    /// (the one pinned at its revision, else the latest). Nil when the thread holds none.
    public func designReferenceLookedAt(agentID: AgentID, ref: String, aspects: Set<DesignReferenceAspect>) async -> DesignReferenceLookedAt? {
        guard let reference = DesignReference(string: ref),
              let agent = state.agents.first(where: { $0.id == agentID }),
              let grant = agent.designGrant(designID: reference.designID, board: reference.board?.rawValue,
                                            element: reference.element?.description, revision: reference.revision, page: reference.page),
              let payloadID = grant.payload,
              let payload = await designReferencePayloads.load(agentID: agentID, payload: payloadID) else { return nil }
        return DesignReferenceLookedAt.make(payload, aspects: aspects)
    }

    /// What the composer's @ picker lists from this Mac: its designs, their boards and elements.
    /// Derived off the main thread and the server's queue; a design unchanged since the last
    /// call is not read again.
    public func designMentionCatalog() async -> DesignMentionCatalog {
        let state = self.state
        return await Task.detached(priority: .userInitiated) {
            await DesignReferenceService(server: self).mentionCatalog(state: state)
        }.value
    }

    /// The notes threads left on a design (the canvas's thread pins), oldest first.
    public func designThreadNotes(_ designID: DesignID) async throws -> [DesignThreadNote] {
        try await designs.threadNotes(designID)
    }

    /// Removes a thread's note from the canvas (the user's Resolve).
    public func removeDesignThreadNote(_ designID: DesignID, noteID: UUID) async throws {
        guard try await designs.removeThreadNote(designID, noteID: noteID) else {
            throw DesignReferenceError("no_such_note", "That note is no longer on the design.")
        }
        designNotesChanged(designID)
    }

    /// A design's thread notes changed: this Mac's app's canvas reads them again
    /// (`designNotesChanged`). Any thread.
    func designNotesChanged(_ designID: DesignID) {
        hopToMain { [weak self] in self?.onDesignThreadNotesChanged?(designID) }
        queue.async { [self] in
            sendToLocalApps(.designNotesChanged(designID: designID))
            fleet?.syncEngine.localChanged()
        }
    }

    private func isOrdinaryDesignToolUser(_ agent: Agent) -> Bool {
        agent.designID == nil && agent.coordinatorFor == nil && !store.state.isDesignAgent(agent)
            // A loop's Solutions thread may draw an option's mockup.
            && (!Self.unattendedAgentIDs(in: store.state).contains(agent.id) || agent.automationOrigin?.loopStep?.step == .solutions)
    }

    /// Server queue: the ordinary thread behind a request that makes designs or design systems
    /// (`design_create`, `system_create`) or lists systems, else nil once the refusal is answered:
    /// while the Design tool is served, never for a design's agent, a coordinator or an automation.
    private func ordinaryDesignToolUser(id: Int, agentID: AgentID, client: ExtensionConnection) -> Agent? {
        guard designsServed else {
            reply(.error(id: id, code: "design_disabled", message: "The Design tool experiment is off."), to: client)
            return nil
        }
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
            return nil
        }
        guard isOrdinaryDesignToolUser(agent) else {
            reply(.error(id: id, code: "not_a_thread", message: "Design tools require an interactive thread."), to: client)
            return nil
        }
        return agent
    }

    /// Server queue: one explicitly targeted design request. Design agents stay scoped to their
    /// own design; ordinary threads may work on existing canvases. Paths are checked before reads. The
    /// files are read and written on the design store's queue; the reply comes back here.
    private func designRequest(id: Int, agentID: AgentID, designID: DesignID, path: String?, client: ExtensionConnection, ownerOnly: Bool = false,
                               _ body: @escaping @Sendable (SessionServer, DesignPath?) async throws -> ExtensionReply) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "no such agent"), to: client)
            return
        }
        let ownDesign = agent.designID == designID
        guard store.state.designs.contains(where: { $0.id == designID && (ownDesign || !$0.buildsSystem) }),
              ownDesign || (!ownerOnly && isOrdinaryDesignToolUser(agent)) else {
            reply(.error(id: id, code: "not_your_design", message: "this agent cannot access design \(designID)"), to: client)
            return
        }
        guard ownDesign || designsServed else {
            reply(.error(id: id, code: "design_disabled", message: "The Design tool experiment is off."), to: client)
            return
        }
        var boardPath: DesignPath?
        if let path {
            do { boardPath = try DesignPath.validate(path) } catch {
                reply(.error(id: id, code: DesignStoreError.invalidPath(path, error).code,
                             message: DesignStoreError.invalidPath(path, error).description), to: client)
                return
            }
        }
        // The connection stays on this queue; the task carries only a token for it.
        nextDesignRequest += 1
        let token = nextDesignRequest
        designRequestClients[token] = client
        activeDesignRequests[token] = designID
        Task { [weak self] in
            guard let self else { return }
            let answer: ExtensionReply
            do {
                answer = try await body(self, boardPath)
            } catch let error as DesignStoreError {
                answer = .error(id: id, code: error.code, message: error.description)
            } catch let error as DesignSystemError {
                answer = .error(id: id, code: error.code, message: error.description)
            } catch let error as SessionServerError {
                answer = .error(id: id, code: "design_refused", message: error.description)
            } catch let error as DesignRenderFailure {
                answer = .error(id: id, code: error.code, message: error.message)
            } catch {
                answer = .error(id: id, code: "design_failed", message: String(describing: error))
            }
            self.queue.async {
                self.activeDesignRequests.removeValue(forKey: token)
                guard let client = self.designRequestClients.removeValue(forKey: token) else { return }
                self.reply(answer, to: client)
            }
        }
    }

    private func coordinateAgent(id: Int, agentID: AgentID, targetAgentID: AgentID,
                                 request: AgentCoordinationRequest, client: ExtensionConnection) {
        guard !movingThreads.contains(targetAgentID) else {
            reply(.error(id: id, code: "thread_moving", message: "The target thread is moving to another space."), to: client)
            return
        }
        guard client.agentID == agentID,
              let sender = store.state.agents.first(where: { $0.id == agentID }),
              store.state.agents.contains(where: { $0.id == targetAgentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "registered sender and existing target required"), to: client)
            return
        }
        guard !refusesDesignPeer(id: id, sender: agentID, target: targetAgentID, client: client) else { return }
        guard agentID != targetAgentID || request.operation == .read else {
            reply(.error(id: id, code: "self_control", message: "an agent cannot control, wait for, or delete itself"), to: client)
            return
        }
        guard agentRequests.values.filter({ $0.caller === client }).count < 16,
              !agentRequests.values.contains(where: { $0.caller === client && $0.id == id }) else {
            reply(.error(id: id, code: "busy", message: "too many pending agent requests or duplicate id"), to: client)
            return
        }
        var forwarded = request
        if request.operation == .steer {
            guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 32 * 1024 else {
                reply(.error(id: id, code: "invalid", message: "steering text must contain 1 to 32768 bytes"), to: client)
                return
            }
            forwarded.text = AgentMessageFraming.framed(from: sender.name, text)
        }
        let gated: Bool
        switch request.operation {
        case .read where agentID != targetAgentID, .steer, .interrupt, .delete: gated = true
        default: gated = false
        }
        if gated {
            // A refused coordination answers as a result, not an error (the tool reads `result.code`).
            let problem = request.operation == .delete ? nil : coordinationProblem(targetAgentID: targetAgentID)
            guard agentActionAllowed(senderID: agentID, requestID: id, client: client, problem: problem, refusalAsResult: true) else { return }
        }
        relayCoordination(id: id, agentID: agentID, targetAgentID: targetAgentID, request: request,
                          forwarded: forwarded, client: client)
    }

    /// Server queue: relays a live request to the target's own connection under a token of its
    /// own (or, for a deletion, hands it to the app). Recheck the target before forwarding.
    private func relayCoordination(id: Int, agentID: AgentID, targetAgentID: AgentID, request: AgentCoordinationRequest,
                                   forwarded: AgentCoordinationRequest, client: ExtensionConnection) {
        guard store.state.agents.contains(where: { $0.id == agentID }),
              store.state.agents.contains(where: { $0.id == targetAgentID }) else {
            reply(.error(id: id, code: "no_such_agent", message: "registered sender and existing target required"), to: client)
            return
        }
        guard agentRequests.values.filter({ $0.caller === client }).count < 16,
              !agentRequests.values.contains(where: { $0.caller === client && $0.id == id }) else {
            reply(.error(id: id, code: "busy", message: "too many pending agent requests or duplicate id"), to: client)
            return
        }
        let target = clients.values.first { !$0.isRemote && $0.agentID == targetAgentID }
        guard request.operation == .delete || target != nil || answersForHarness(targetAgentID) else {
            reply(.error(id: id, code: "not_running", message: "target has no live Shepherd extension connection"), to: client)
            return
        }
        let token = UUID().uuidString
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.agentRequests[token]?.deletionConfirmed == false else { return }
            self.finishAgentRequest(token, result: .init(text: "agent request timed out", code: "timeout"))
        }
        agentRequests[token] = PendingAgentRequest(caller: client, target: request.operation == .delete ? nil : target,
                                                  targetAgentID: targetAgentID, id: id, timer: timer)
        queue.asyncAfter(deadline: .now() + (request.operation == .delete ? 120 : agentRequestBound), execute: timer)
        if request.operation == .delete {
            guard let handler = onAgentPeerRequest else {
                finishAgentRequest(token, result: .init(text: "agent deletion unavailable", code: "unsupported"))
                return
            }
            hopToMain { [weak self] in
                handler(.delete(agentID: agentID, targetAgentID: targetAgentID, requestID: token)) { outcome in
                    guard let self else { return }
                    self.queue.async {
                        let result: AgentCoordinationResult
                        switch outcome {
                        case .ok: result = .init(text: "deleted agent \(targetAgentID); process termination requested; worktree and branch kept")
                        case .failed(let code, let message): result = .init(text: message, code: code)
                        case .agents: result = .init(text: "invalid deletion response", code: "invalid")
                        }
                        self.finishAgentRequest(token, result: result)
                    }
                }
            }
        } else if answersForHarness(targetAgentID) {
            // A harness without an extension to answer it: the host does, from the thread it serves.
            answerHarnessCoordination(targetAgentID: targetAgentID, request: forwarded) { [weak self] result in
                self?.finishAgentRequest(token, result: result)
            }
        } else if let target {
            reply(.agentRequest(id: 0, requestID: token, targetAgentID: targetAgentID, request: forwarded), to: target)
        }
    }

    // MARK: - Agent access policy

    /// Server queue: enforce the access policy before an agent's call is served, and answer the
    /// caller when it is not. True when the caller may go on. `problem` is the call's own
    /// preflight (a missing target, a bad folder), answered as an error after the policy allows it.
    /// A synchronous verdict on purpose: this used to take escaping `perform`/`fail` closures, and
    /// Swift 6.3.3 at -O mislaid their weak captures onto the live `state.spaces` buffer, which
    /// corrupted the array's count on every agent_read (SHEPHERD-MACOS-2, SHEPHERD-MACOS-3).
    private func agentActionAllowed(senderID: AgentID, requestID: Int, client: ExtensionConnection,
                                    problem: (code: String, message: String)?, refusalAsResult: Bool = false) -> Bool {
        switch AgentMessageGate.verdict(
            policy: agentMessagePolicy,
            senderIsAutomation: Self.unattendedAgentIDs(in: store.state).contains(senderID)) {
        case .refuse(let code, let message):
            if refusalAsResult {
                reply(.agentResult(id: requestID, result: .init(text: message, code: code)), to: client)
            } else {
                reply(.error(id: requestID, code: code, message: message), to: client)
            }
            return false
        case .perform:
            if let problem {
                reply(.error(id: requestID, code: problem.code, message: problem.message), to: client)
                return false
            }
            return true
        }
    }

    /// Why a message to `target` could not be delivered whoever allowed it, or nil.
    private func sendProblem(sender: AgentID, target: AgentID) -> (code: String, message: String)? {
        let state = store.state
        guard sender != target else { return ("self_send", "an agent cannot message itself") }
        guard state.agents.contains(where: { $0.id == sender }) else { return ("no_such_agent", "unknown agent \(sender)") }
        guard state.agents.contains(where: { $0.id == target }) else { return ("no_such_agent", "unknown agent \(target)") }
        return nil
    }

    /// Whether the turn a thread calls agent_spawn in is one a person started: its latest message came from a client's send. With none
    /// since its pi started, its opening prompt's: a person's unless another thread, Fleet or an automation started it. Server queue.
    func spawnByPerson(_ agentID: AgentID) -> Bool {
        if let known = rpcThread(forAgent: agentID)?.lastInputFromPerson { return known }
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else { return false }
        return agent.startedBy == nil && agent.dispatchedFrom == nil && agent.automationOrigin == nil
            && !Self.unattendedAgentIDs(in: store.state).contains(agentID)
    }

    /// Why a new thread could not be started in `cwd`, or nil.
    private func spawnProblem(sender: AgentID, cwd: String) -> (code: String, message: String)? {
        let state = store.state
        guard state.agents.contains(where: { $0.id == sender }) else { return ("no_such_agent", "unknown agent \(sender)") }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: (cwd as NSString).expandingTildeInPath, isDirectory: &isDirectory),
              isDirectory.boolValue else { return ("no_such_directory", "\(cwd) is not a directory") }
        return nil
    }

    /// Why a live request to `target` could not be served, or nil: it has no panes connection.
    private func coordinationProblem(targetAgentID: AgentID) -> (code: String, message: String)? {
        guard clients.values.contains(where: { !$0.isRemote && $0.agentID == targetAgentID }) || answersForHarness(targetAgentID) else {
            return ("not_running", "target has no live Shepherd extension connection")
        }
        return nil
    }

    /// A design's agent is no peer thread: it neither lists, messages, spawns, reads nor controls
    /// agents, and none of them reach it. Refused here as well as in its launch (no panes
    /// extension), so an older installed extension cannot get around it.
    private func refusesDesignPeer(id: Int, sender: AgentID, target: AgentID? = nil, client: ExtensionConnection) -> Bool {
        let state = store.state
        if state.isDesignAgent(sender) {
            reply(.error(id: id, code: "not_a_thread", message: "a design's agent does not coordinate with threads"), to: client)
            return true
        }
        if let target, state.isDesignAgent(target) {
            reply(.error(id: id, code: "not_a_thread", message: "\(target) draws a design; it is not a thread"), to: client)
            return true
        }
        return false
    }

    private func finishAgentRequest(_ token: String, result: AgentCoordinationResult) {
        guard let pending = agentRequests.removeValue(forKey: token) else { return }
        pending.timer.cancel()
        reply(.agentResult(id: pending.id, result: result), to: pending.caller)
        if pending.target == nil {
            hopToMain { [weak self] in self?.onAgentPeerCancellation?(token) }
        }
    }

    /// Claim before deleting. Cancellation, disconnection or timeout before claiming prevents deletion.
    public func claimAgentDeletion(_ token: String) async -> Bool {
        await enqueueValue {
            guard var pending = self.agentRequests[token], pending.target == nil,
                  !pending.deletionConfirmed else { return false }
            pending.deletionConfirmed = true
            pending.timer.cancel()
            self.agentRequests[token] = pending
            return true
        }
    }

    /// Receipt-to-queue transfer happens on the state-owning queue, with no untracked gap.
    private func dispatchPeerTask(_ id: Int) {
        guard var pending = peerDeliveries[id], pending.received, !pending.dispatched,
              let thread = rpcThread(forAgent: pending.agentID), thread.isServable,
              thread.session.isAlive, thread.session.id == pending.sessionID else { return }
        guard pending.authorization?() != false else {
            peerDeliveries.removeValue(forKey: id)
            return
        }
        // The model read it from `fleet_wait` or `fleet_read` while it was on its way.
        if let result = pending.fleetResultID, fleet?.dispatch.readResults.contains(result) == true {
            peerDeliveries.removeValue(forKey: id)
            return
        }
        if let operation = pending.automationDelivery {
            if let scope = pending.scope, automationDeliveryScopes[operation] == nil {
                automationDeliveryScopes[operation] = scope
            }
            guard permitsAutomationDelivery(operation, agentID: pending.agentID) else {
                peerDeliveries.removeValue(forKey: id)
                automationDeliveryScopes.removeValue(forKey: operation)
                runLog.delivery(operation, agentID: pending.agentID,
                                status: .refusedNotSent(AutomationDeliveryReview.changed))
                return
            }
        }
        if let wake = pending.receipt?.wake, !wake.allowed(on: self, for: pending.agentID) {
            peerDeliveries.removeValue(forKey: id)
            return
        }
        pending.dispatched = true
        peerDeliveries[id] = pending
        thread.lastInputFromPerson = false
        let wake = pending.receipt?.wake
        let authorization = pending.authorization
        let targetAgentID = pending.agentID
        let automationDelivery = pending.automationDelivery
        let operation = automationDelivery ?? wake?.operation ?? UUID()
        let authorizationID = authorization == nil && wake == nil && automationDelivery == nil ? nil : UUID()
        thread.send(id: operation, text: pending.text, delivery: .followUp, images: [], alone: true, fleetResultID: pending.fleetResultID,
                    workReportBatch: pending.workReportBatch, fromPerson: false, authorizationID: authorizationID,
                    authorization: { [weak self] in
                        guard authorization?() != false, let self else { return false }
                        if let automationDelivery {
                            guard self.permitsAutomationDelivery(automationDelivery, agentID: targetAgentID) else { return false }
                        }
                        return self.wakeAuthorization(wake, for: targetAgentID)()
                    }) { [weak self] result in
            // Refusal stays fenced until exit; successful dispatch or queueing is now tracked.
            if case .accepted(let accepted) = result, accepted == operation {
                self?.peerDeliveries.removeValue(forKey: id)?.receipt?.accepted()
            } else if pending.automationDelivery != nil, let self {
                self.automationDeliveryScopes.removeValue(forKey: operation)
                if case .failure(let code, let message) = result {
                    switch code {
                    case "send_cancelled":
                        self.peerDeliveries.removeValue(forKey: id)
                        self.runLog.delivery(operation, agentID: pending.agentID, status: .withdrawn)
                    case "delivery_changed", "persist_failed", "queue_full", "host_updating", "native_starting":
                        self.peerDeliveries.removeValue(forKey: id)
                        self.runLog.delivery(operation, agentID: pending.agentID, status: .refusedNotSent(message))
                    default:
                        self.runLog.delivery(operation, agentID: pending.agentID,
                                             status: .refused(message.isEmpty ? "The thread did not confirm delivery." : message))
                    }
                } else {
                    self.runLog.delivery(operation, agentID: pending.agentID, status: .refused("The thread did not confirm delivery."))
                }
            } else if self?.peerDeliveries[id]?.receipt != nil || authorization?() == false {
                // The Orchestrator's durable outbox still owns this work.
                self?.peerDeliveries.removeValue(forKey: id)
            }
        }
    }

    /// Atomically verifies Stop/delivery consent, registers the thread run, and hands off
    /// the delivery in one server-queue turn so no gap exists between consent and dispatch.
    func deliverAutomationToThread(automationID: AutomationID, agentID: AgentID, text: String,
                                   trigger: String?, triggerURL: String?,
                                   scope: AutomationDeliveryScope?, stopFence: AutomationStopFence?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try requireStarted()
                    if let stopFence { try checkStopFence(stopFence) }
                    if let scope { try checkDelivery(scope) }
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                guard store.state.agents.contains(where: { $0.id == agentID }),
                      !movingThreads.contains(agentID), peerDeliveries.count < 4096,
                      peerDeliveries.values.filter({ $0.agentID == agentID }).count < 64 else {
                    continuation.resume(throwing: AgentStartFailure(message: "The loop's thread didn't accept its message"))
                    return
                }
                let runID = UUID()
                if let client = clients.values.first(where: { $0.agentID == agentID }) {
                    guard peerDeliveries.values.reduce(0, { $0 + $1.text.utf8.count }) + text.utf8.count <= 2 * NDJSON.maxPayloadBytes,
                          let payload = try? NDJSON.encode(ExtensionReply.message(id: nextPeerDeliveryID + 1, text: text, delivery: .task)),
                          payload.count - 1 <= NDJSON.maxPayloadBytes else {
                        continuation.resume(throwing: AgentStartFailure(message: "The loop's thread didn't accept its message"))
                        return
                    }
                    nextPeerDeliveryID += 1
                    let id = nextPeerDeliveryID
                    let runtime = sessions.first { _, value in
                        if case .rpc(let rpc, _) = value { return rpc.isAlive && rpc.processIdentifier == client.peerPID }
                        return false
                    }?.key ?? store.state.agents.first(where: { $0.id == agentID }).flatMap { agent in
                        store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
                    }
                    if let scope { automationDeliveryScopes[runID] = scope }
                    runLog.openThreadRun(automationID, agentID: agentID, trigger: trigger, triggerURL: triggerURL, runID: runID)
                    peerDeliveries[id] = PendingPeerDelivery(agentID: agentID, client: client, sessionID: runtime, text: text,
                                                             delivery: .task, fleetResultID: nil, automationDelivery: runID,
                                                             scope: scope, workReportBatch: nil,
                                                             authorizationLead: nil, authorization: nil)
                    enqueuePayload(payload, to: client)
                    if clients[client.fd] === client {
                        continuation.resume()
                    } else {
                        peerDeliveries.removeValue(forKey: id)
                        automationDeliveryScopes.removeValue(forKey: runID)
                        let reason = "The loop's thread didn't accept its message"
                        runLog.delivery(runID, agentID: agentID, status: .refusedNotSent(reason))
                        continuation.resume(throwing: RecordedAutomationFailure(description: reason,
                                                                                startup: AutomationStartup(phase: .failed, delivery: .notSent)))
                    }
                    return
                }
                guard let agent = store.state.agents.first(where: { $0.id == agentID }), (agent.engine ?? .pi) != .pi,
                      let thread = rpcThread(forAgent: agentID), thread.isServable, thread.session.isAlive,
                      text.utf8.count <= NDJSON.maxPayloadBytes else {
                    continuation.resume(throwing: AgentStartFailure(message: "The loop's thread didn't accept its message"))
                    return
                }
                if let scope { automationDeliveryScopes[runID] = scope }
                runLog.openThreadRun(automationID, agentID: agentID, trigger: trigger, triggerURL: triggerURL, runID: runID)
                thread.lastInputFromPerson = false
                thread.send(id: runID, text: text, delivery: .followUp, images: [], alone: true,
                            fleetResultID: nil, fromPerson: false) { [weak self] result in
                    if case .accepted = result {
                        continuation.resume()
                        return
                    }
                    self?.automationDeliveryScopes.removeValue(forKey: runID)
                    if case .failure(let code, let message) = result {
                        switch code {
                        case "delivery_changed":
                            self?.runLog.delivery(runID, agentID: agentID, status: .refusedNotSent(AutomationDeliveryReview.changed))
                            if scope != nil {
                                continuation.resume(throwing: AgentStartFailure(message: AutomationDeliveryReview.changed))
                            } else {
                                continuation.resume(throwing: RecordedAutomationFailure(
                                    description: AutomationDeliveryReview.changed,
                                    startup: AutomationStartup(phase: .failed, delivery: .notSent)))
                            }
                        case "send_cancelled":
                            self?.runLog.delivery(runID, agentID: agentID, status: .withdrawn)
                            let reason = "The loop's thread stopped before accepting its message"
                            continuation.resume(throwing: RecordedAutomationFailure(description: reason,
                                                                                    startup: AutomationStartup(phase: .cancelled, delivery: .notSent)))
                        case "persist_failed", "queue_full", "host_updating", "native_starting":
                            let reason = message.isEmpty ? "The loop's thread didn't accept its message" : message
                            self?.runLog.delivery(runID, agentID: agentID, status: .refusedNotSent(reason))
                            continuation.resume(throwing: RecordedAutomationFailure(description: reason,
                                                                                    startup: AutomationStartup(phase: .failed, delivery: .notSent)))
                        default:
                            let reason = message.isEmpty ? "The loop's thread didn't accept its message" : message
                            self?.runLog.delivery(runID, agentID: agentID, status: .refused(reason))
                            continuation.resume(throwing: RecordedAutomationFailure(description: reason,
                                                                                    startup: AutomationStartup(.failed(reason))))
                        }
                    } else {
                        let reason = "The loop's thread didn't accept its message"
                        self?.runLog.delivery(runID, agentID: agentID, status: .refused(reason))
                        continuation.resume(throwing: RecordedAutomationFailure(description: reason,
                                                                                startup: AutomationStartup(.failed(reason))))
                    }
                }
            }
        }
    }

    // Recheck the outbox after asynchronous checkpoint preparation, without testing
    // for an empty input lane: this very operation now occupies it.
    private func wakeAuthorization(_ wake: OrchestratorWake?, for id: AgentID) -> @Sendable () -> Bool {
        guard let wake else { return { true } }
        return { [weak self] in
            guard let self else { return false }
            return wake.current(on: self, for: id) && self.rpcThread(forAgent: id)?.historyUnread == false
        }
    }

    /// Push a peer-thread message to an agent's registered extension
    /// connection, or directly to a live non-Pi RPC thread for `.task` delivery.
    /// Returns false when the agent has no live connection/servable thread, or dispatch fails.
    public func pushMessage(toAgent agentID: AgentID, text: String, delivery: AgentMessageDelivery = .task, fleetResultID: UUID? = nil,
                            workReportBatch: NativeWorkReportBatch? = nil) async -> Bool {
        await pushMessage(toAgent: agentID, text: text, delivery: delivery, fleetResultID: fleetResultID, automationDelivery: nil, workReportBatch: workReportBatch, wake: nil)
    }

    func pushMessage(toAgent agentID: AgentID, text: String, delivery: AgentMessageDelivery = .task,
                     fleetResultID: UUID? = nil, automationDelivery: UUID? = nil, scope: AutomationDeliveryScope? = nil,
                     workReportBatch: NativeWorkReportBatch? = nil, wake: OrchestratorWake?, review: UUID? = nil,
                     authorizedBy authorizationLead: AgentID? = nil,
                     authorization: (@Sendable () -> Bool)? = nil) async -> Bool {
        if let wake, let report = wake.report, !text.utf8.elementsEqual(report.text.utf8) { return false }
        let batch = wake == nil ? workReportBatch : wake?.report?.batch
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let wake, wake.receiptCurrent(on: self, for: agentID),
                   let thread = rpcThread(forAgent: agentID), thread.isServable, thread.historyUnread {
                    // Reading is safe before dispatch authorization: an unread startup history
                    // cannot prove that this operation was not already consumed. Sending still
                    // waits for a complete read and the fresh authorization below.
                    if !thread.historyWorkPending { thread.refreshMessages() }
                    continuation.resume(returning: false)
                    return
                }
                guard authorization?() != false else {
                    continuation.resume(returning: false)
                    return
                }
                if let scope, (try? checkDelivery(scope.automation.id, request: scope.request, scope: scope,
                                                  operation: automationDelivery)) == nil {
                    continuation.resume(returning: false)
                    return
                }
                let wakeAuth = wakeAuthorization(wake, for: agentID)
                let queuedAuthorization: @Sendable () -> Bool = { [weak self] in
                    guard authorization?() != false, let self else { return false }
                    if let review, !self.store.state.agents.contains(where: {
                        $0.orchestrator?.work(of: agentID)?.expectsReview(review) == true
                    }) { return false }
                    if let automationDelivery {
                        guard self.permitsAutomationDelivery(automationDelivery, agentID: agentID) else { return false }
                    }
                    return wakeAuth()
                }
                if let wake, wake.receiptCurrent(on: self, for: agentID),
                   let thread = rpcThread(forAgent: agentID), thread.isServable {
                    // A matching durable row is not a receipt: it has not reached the worker.
                    // Rebind only missing runtime closures to this exact, currently authorized
                    // wake; an existing false closure remains a Stop or revocation.
                    switch thread.reauthorizeQueuedWake(operationID: wake.operation, text: text, batch: batch,
                                                        authorization: queuedAuthorization) {
                    case .restored:
                        continuation.resume(returning: false)
                        return
                    case .executable, .unavailable:
                        // Report revisions can legitimately enrich the batch while keeping
                        // the operation. Let receipt validation decide; an invalid row still
                        // blocks a second send because this operation is already present.
                        continuation.resume(returning: wake.survived(in: thread))
                        return
                    case .absent:
                        break
                    }
                    if wake.survived(in: thread) {
                        continuation.resume(returning: true)
                        return
                    }
                }
                guard wake?.allowed(on: self, for: agentID) != false,
                      !movingThreads.contains(agentID), peerDeliveries.count < 4096,
                      peerDeliveries.values.filter({ $0.agentID == agentID }).count < 64 else {
                    continuation.resume(returning: false)
                    return
                }
                // Reviews need RPC acceptance with the reserved operation, not a socket write.
                if review == nil, let client = clients.values.first(where: {
                    $0.agentID == agentID && connection($0, speaksFor: agentID)
                }) {
                    nextPeerDeliveryID += 1
                    let id = nextPeerDeliveryID
                    guard peerDeliveries.values.reduce(0, { $0 + $1.text.utf8.count }) + text.utf8.count <= 2 * NDJSON.maxPayloadBytes else {
                        continuation.resume(returning: false)
                        return
                    }
                    guard let payload = try? NDJSON.encode(ExtensionReply.message(id: id, text: text, delivery: delivery)),
                          payload.count - 1 <= NDJSON.maxPayloadBytes else {
                        continuation.resume(returning: false)
                        return
                    }
                    let runtime = sessions.first { _, value in
                        if case .rpc(let rpc, _) = value { return rpc.isAlive && rpc.processIdentifier == client.peerPID }
                        return false
                    }?.key ?? store.state.agents.first(where: { $0.id == agentID }).flatMap { agent in
                        store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: agent.paneID ?? PaneID())?.sessionID
                    }
                    peerDeliveries[id] = PendingPeerDelivery(agentID: agentID, client: client, sessionID: runtime, text: text,
                                                             delivery: delivery, fleetResultID: fleetResultID,
                                                             automationDelivery: automationDelivery, scope: scope,
                                                             workReportBatch: batch, authorizationLead: authorizationLead,
                                                             authorization: authorization)
                    if let wake {
                        peerDeliveries[id]?.receipt = OrchestratorReceipt(wake, continuation)
                        queue.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
                            guard self?.peerDeliveries[id]?.dispatched == false else { return }
                            self?.peerDeliveries.removeValue(forKey: id)
                        }
                    }
                    enqueuePayload(payload, to: client)
                    if wake == nil { continuation.resume(returning: clients[client.fd] === client) }
                    return
                }
                // Reviews and harnesses without a persistent extension socket go directly to RPC.
                guard delivery == .task,
                      let agent = store.state.agents.first(where: { $0.id == agentID }), review != nil || (agent.engine ?? .pi) != .pi,
                      let thread = rpcThread(forAgent: agentID), thread.isServable, thread.session.isAlive,
                      text.utf8.count <= NDJSON.maxPayloadBytes else {
                    continuation.resume(returning: false)
                    return
                }
                thread.lastInputFromPerson = false
                // A durable wake keeps its own recovery identity; the review token names the captured reply.
                let operation = automationDelivery ?? review ?? wake?.operation ?? UUID()
                let authorizationID = authorization == nil ? nil : UUID()
                thread.send(id: operation, text: text, delivery: .followUp, images: [], alone: true,
                            fleetResultID: fleetResultID, workReportBatch: batch, fromPerson: false, authorizationID: authorizationID,
                            review: review.map { ReviewDispatch(thread: agentID, token: $0) },
                            authorization: queuedAuthorization) { result in
                    if case .accepted(let accepted) = result, accepted == operation { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }
            }
        }
    }

    /// Drops extension deliveries owned by a stopped Orchestrator. The attached fence also rejects
    /// a send that has already crossed this queue and is waiting on the thread's prompt preflight.
    func cancelOrchestratorDeliveries(authorizedBy leadID: AgentID) async {
        await enqueueValue {
            self.peerDeliveries = self.peerDeliveries.filter { $0.value.authorizationLead != leadID }
        }
    }

    /// Ignore buffered updates from a replaced pane or a host that has shut down.
    func automationAgent(for receipt: AgentStartupReceipt) -> Agent? {
        guard isStarted, let agent = store.state.agents.first(where: { $0.id == receipt.agentID }),
              let pane = agent.paneID,
              store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: pane)?.sessionID == receipt.sessionID
        else { return nil }
        return agent
    }

    private enum AutomationEngine { case notStarted, starting, ready, leftToRetry }

    static let automationEngineLimit = Duration.seconds(30)

    /// A thread whose engine couldn't be started keeps its place as one whose engine stopped does: its snapshot says why,
    /// never "starting" for ever, and Retry (or its harness's install) starts it. `silentOnly` leaves a problem already there.
    @MainActor
    func keepRefusedStart(_ agentID: AgentID, error: Error, silentOnly: Bool = false) async {
        let failure = error as? AgentStartFailure
        let problem = NativeStartProblem(kind: failure?.kind ?? .refused, lines: [failure?.message ?? String(describing: error)],
                                         cause: failure?.cause)
        // The workspace's own short holds pass by themselves: a thread with no engine is asked again at its next read.
        // A workspace that can't be saved doesn't: asked again, it would only start and stop engines.
        let unsaved = if case SessionServerError.persistFailed = error { true } else { false }
        let passing = error is ProjectFileError || (error is SessionServerError && !unsaved)
        let unbound = await enqueueValue { () -> (tab: TabID, pane: PaneID, session: SessionID)? in
            var problem = problem
            guard let agent = self.store.state.agents.first(where: { $0.id == agentID }), let paneID = agent.paneID,
                  let leaf = self.store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID) else { return nil }
            // An engine still running keeps the pane: a hand-off gives up on a slow start without stopping it.
            if let sessionID = leaf.sessionID, self.sessions[sessionID]?.isAlive == true { return nil }
            if let sessionID = leaf.sessionID, let kept = self.keptStarts[sessionID] {
                guard !silentOnly || kept.problem == nil || kept.retrying else { return nil }
                problem.holdsMessage = kept.openingPrompts.isEmpty ? nil : true
                self.keptStarts[sessionID] = KeptStart(problem: problem, openingPrompts: kept.openingPrompts)
                self.announceStartPhase(.cantStart, agentID: agentID)
                self.recordAgentFailure(agentID: agentID, self.failureTitle(problem, agent: agentID))
                self.sendToLocalApps(.agentStartProblem(agentID: agentID, problem: problem))
                self.fleet?.dispatch.agentStopped(agentID, problem: problem, title: self.failureTitle(problem, agent: agentID))
                self.threadRevised(sessionID: sessionID)
                return nil
            }
            guard !passing else { return nil }
            // No engine ever ran: the pane holds an id of its own for the problem, as for a pi that exited.
            let sessionID = SessionID()
            self.keptStarts[sessionID] = KeptStart(problem: problem)
            return (agent.tabID, paneID, sessionID)
        }
        guard let unbound else { return }
        do {
            try await updatePaneSession(tabID: unbound.tab, paneID: unbound.pane, sessionID: unbound.session)
            await enqueueValue {
                self.announceStartPhase(.cantStart, agentID: agentID)
                self.fleet?.dispatch.agentStopped(agentID, problem: problem, title: self.failureTitle(problem, agent: agentID))
            }
        } catch {
            ShepherdLog.warning("couldn't keep why \(agentID) didn't start: \(error)")
            await enqueueValue {
                self.keptStarts[unbound.session] = nil
                self.unboundStarts[agentID] = problem
                self.announceStartPhase(.cantStart, agentID: agentID)
                self.recordAgentFailure(agentID: agentID, self.failureTitle(problem, agent: agentID))
                self.sendToLocalApps(.agentStartProblem(agentID: agentID, problem: problem))
                self.fleet?.dispatch.agentStopped(agentID, problem: problem, title: self.failureTitle(problem, agent: agentID))
            }
        }
    }

    /// Server queue: the thread is being started again, or has an engine.
    private func clearUnboundStart(_ agentID: AgentID) {
        guard unboundStarts.removeValue(forKey: agentID) != nil else { return }
        if setHarnessStopped(false, agentID: agentID) {
            let committedState = store.state
            scheduleRemoteState()
            hopToMain { [weak self] in self?.onStateChanged?(committedState) }
        }
        sendToLocalApps(.agentStartProblem(agentID: agentID, problem: nil))
    }

    /// Retry for a thread whose pane couldn't be saved.
    func retryUnboundStart(_ agentID: AgentID) async {
        await enqueueValue {
            guard self.unboundStarts[agentID] != nil else { return }
            self.clearUnboundStart(agentID)
            self.announceStartPhase(.starting, agentID: agentID)
        }
    }

    /// Threads waiting only for a harness that is installed now start, as Retry starts them.
    private func startThreadsAwaitingHarness() {
        queue.async {
            guard let demand = self.onNativeThreadDemand else { return }
            for (sessionID, kept) in self.keptStarts where !kept.retrying && kept.problem?.kind == .harnessMissing
                && kept.openingPrompts.isEmpty { // A first message waits for the person's Retry.
                guard let agentID = self.agentID(forSession: sessionID),
                      let agent = self.store.state.agents.first(where: { $0.id == agentID }), agent.coordinatorFor == nil,
                      self.harnessIsInstalled(agent.engine ?? .pi) else { continue }
                self.keptStarts[sessionID]?.retrying = true
                self.startProblemCleared(kept, sessionID: sessionID)
                self.announceStartPhase(.starting, agentID: agentID)
                self.threadRevised(sessionID: sessionID)
                self.hopToMain { demand(agentID) }
            }
        }
    }

    /// False for a harness Shepherd downloads and hasn't: nothing can start on it.
    private func harnessIsInstalled(_ engine: AgentEngine) -> Bool {
        guard let store = harnessOffer.runtimeStore(for: engine) else { return true }
        return store.active(engine.rawValue) != nil
    }

    /// Server queue: what a thread's engine needs before an automation's message can reach it.
    private func automationEngine(_ agentID: AgentID) -> AutomationEngine {
        // A side chat has no host tools, so its engine would never connect to be sent anything.
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), agent.coordinatorFor == nil, agent.sideChatOf == nil,
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }),
              let paneID = agent.paneID, let leaf = tab.layout.leaf(withID: paneID) else { return .leftToRetry }
        guard unboundStarts[agentID] == nil else { return .leftToRetry }
        guard let sessionID = leaf.sessionID else { return .notStarted }
        if let kept = keptStarts[sessionID], sessions[sessionID]?.isAlive != true {
            return kept.retrying ? .starting : .leftToRetry
        }
        guard let session = sessions[sessionID] else {
            return retiredRPCSessions.keys.contains(sessionID) ? .leftToRetry : .notStarted
        }
        guard session.isAlive else { return .leftToRetry }
        let isPi = (agent.engine ?? .pi) == .pi
        let serves = session.thread?.isServable == true && (!isPi || clients.values.contains { $0.agentID == agentID })
        return serves ? .ready : .starting
    }

    /// After a host start a thread nobody opened has no engine, so an automation that sends to it
    /// starts one and waits for its extension. An engine that stopped or failed to start is the
    /// person's to Retry.
    @MainActor
    func startThreadForAutomation(_ agentID: AgentID) async -> Bool {
        var engine = await enqueueValue { self.automationEngine(agentID) }
        if engine == .notStarted {
            guard let demand = onNativeThreadDemand else { return false }
            demand(agentID)
        }
        let deadline = ContinuousClock.now + Self.automationEngineLimit
        while engine == .notStarted || engine == .starting, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
            engine = await enqueueValue { self.automationEngine(agentID) }
        }
        return engine == .ready && !Task.isCancelled
    }

    /// Project requests use the app's live adoption and settings reload path.
    private func routeProjectRequest(_ request: ProjectRequest, agentID: AgentID, requestID: Int, client: ExtensionConnection) {
        guard store.state.agents.contains(where: { $0.id == agentID && $0.designID == nil }) else {
            reply(.error(id: requestID, code: "no_such_agent", message: "Project tools require a live thread."), to: client)
            return
        }
        guard let handler = onProjectRequest else {
            reply(.error(id: requestID, code: "unsupported", message: "Project control unavailable."), to: client)
            return
        }
        hopToMain { [weak self, weak client] in
            handler(request) { outcome in
                guard let self, let client else { return }
                self.queue.async {
                    switch outcome {
                    case .success(let result):
                        self.reply(.projectResult(id: requestID, space: result.space, created: result.created), to: client)
                    case .failure(let error):
                        self.reply(.error(id: requestID, code: error.code, message: error.description), to: client)
                    }
                }
            }
        }
    }

    /// Hand a peer-thread request to the GUI and write its reply back.
    private func routeAgentPeerRequest(_ request: AgentPeerRequest, requestID: Int, client: ExtensionConnection) {
        guard let handler = onAgentPeerRequest else {
            reply(.error(id: requestID, code: "unsupported", message: "agent peers unavailable"), to: client)
            return
        }
        hopToMain { [weak self, weak client] in
            handler(request) { outcome in
                guard let self, let client else { return }
                self.queue.async { self.reply(outcome.withID(requestID), to: client) }
            }
        }
    }

    /// Hand an automation request to the GUI and write its reply back, the
    /// same shape as pane routing.
    private func routeAutomationRequest(_ request: AutomationRequest, requestID: Int, client: ExtensionConnection) {
        let target: AutomationID?
        switch request {
        case .create(let automation, _): target = automation.id
        case .list: target = nil
        case .update(let id, _, _, _, _, _), .delete(let id), .start(let id), .stop(let id): target = id
        }
        if let target, store.state.automations.contains(where: { $0.id == target && $0.projectID != nil }) {
            reply(.error(id: requestID, code: Self.projectAutomationScopeError.code,
                         message: Self.projectAutomationScopeError.description), to: client)
            return
        }
        guard let handler = onAutomationRequest else {
            reply(.error(id: requestID, code: "unsupported", message: "automations unavailable"), to: client)
            return
        }
        hopToMain { [weak self, weak client] in
            handler(request) { outcome in
                guard let self, let client else { return }
                self.queue.async { self.reply(outcome.withID(requestID), to: client) }
            }
        }
    }

    /// Hand a pane request to the GUI and write its reply back to the client.
    /// The GUI owns layouts, so the server only correlates the request id.
    private func routePaneRequest(_ request: PaneRequest, requestID: Int, client: ExtensionConnection) {
        guard let handler = onPaneRequest else {
            reply(.error(id: requestID, code: "unsupported", message: "terminal control unavailable"), to: client)
            return
        }
        hopToMain { [weak self, weak client] in
            handler(request) { outcome in
                guard let self, let client else { return }
                // Replies are written on the server queue, like every other
                // socket write, so they cannot interleave with a read.
                self.queue.async { self.reply(outcome.withID(requestID), to: client) }
            }
        }
    }

    /// Hand a browser request to the app and write its reply back to the client. The agent is the
    /// connection's, never the request's: a request naming anyone else is refused whoever sends
    /// it, so a tool acts only on its own thread's page.
    private func routeBrowserRequest(_ request: BrowserRequest, agentID: AgentID, requestID: Int, client: ExtensionConnection) {
        guard let registered = client.browserAgentID, registered == agentID else {
            reply(.error(id: requestID, code: "not_registered",
                         message: "This connection is not registered for that agent's browser."), to: client)
            return
        }
        guard let agent = store.state.agents.first(where: { $0.id == registered }) else {
            reply(.error(id: requestID, code: "no_such_agent", message: "no such agent"), to: client)
            return
        }
        guard agent.designID == nil else {
            reply(.error(id: requestID, code: "not_a_thread", message: "A design's agent has no browser."), to: client)
            return
        }
        // A viewer that shows the agent's page owns it: the request runs there, not on the host's own.
        if routeBrowserRequestToOwner(request, agentID: registered, requestID: requestID, client: client) { return }
        guard let handler = onBrowserRequest else {
            // The background host has no page of its own: the app's window, connected over
            // `host.sock`, runs it.
            if let app = localBrowserClient(),
               routeBrowserRequestToOwner(request, agentID: registered, requestID: requestID, client: client, ownerFD: app.fd) { return }
            reply(.error(id: requestID, code: "unavailable",
                         message: "The browser needs Shepherd's window, and it is closed. Open Shepherd and call the tool again."), to: client)
            return
        }
        nextBrowserToken += 1
        let token = nextBrowserToken
        browserPending[token] = client
        queue.asyncAfter(deadline: .now() + browserDeadline) { [weak self] in
            guard let self, let client = self.browserPending.removeValue(forKey: token) else { return }
            self.reply(.error(id: requestID, code: "timeout", message: "The browser did not answer in time."), to: client)
            // The agent has given up on it: what is queued behind it should not run either.
            self.hopToMain { [weak self] in self?.onBrowserAbandoned?(registered) }
        }
        hopToMain { [weak self] in
            handler(registered, request) { outcome in
                guard let self else { return }
                self.queue.async {
                    guard let client = self.browserPending.removeValue(forKey: token) else { return }
                    self.reply(outcome.reply(id: requestID), to: client)
                }
            }
        }
    }

    // MARK: - Browser drive (server queue)

    /// This host lets viewers own agents' browsers now (`browser.drive.v1`, which goes with tunnels).
    private var browserDriveOffered: Bool { offeredCapabilities.contains(RemoteProtocol.browserDriveCapability) }

    /// A viewer claims an agent's browser: the most recent claim wins. Only a client that listed the
    /// capability, for an agent that exists here and has a browser (a thread, never a design's).
    private func remoteBrowserClaim(id: Int, agentID: AgentID, client: ExtensionConnection) {
        guard browserDriveOffered, client.clientCapabilities.contains(RemoteProtocol.browserDriveCapability) else {
            send(.error(id: id, code: "unsupported", message: "This host does not hand its browser to a viewer."), to: client)
            return
        }
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), agent.designID == nil else {
            send(.error(id: id, code: "no_such_agent", message: "Agent no longer exists on the host."), to: client)
            return
        }
        switch browserOwners.claim(agentID, by: client.fd) {
        case .tooMany:
            send(.error(id: id, code: "too_many", message: "This client owns as many browsers as it may."), to: client)
            return
        case .owned(let previous?):
            // The last to claim wins: the one before is told, and what it was asked dies with it.
            failDriveRequests(ownerFD: previous, agent: agentID)
            if let loser = clients[previous] { send(.browserDrive(.ended(agentID: agentID, reason: BrowserDriveEnd.superseded)), to: loser) }
        case .owned(nil), .unchanged:
            break
        }
        // The host's own page for the agent is the app's: its address comes back from the app,
        // and the claim stands unless another viewer took it meanwhile.
        guard let handler = onBrowserPageURL else {
            send(.browserClaimed(id: id, url: nil), to: client)
            return
        }
        handler(agentID) { [weak self] page in
            let url = BrowserDriveURL.offered(page)
            self?.queue.async {
                guard let self, self.clients[client.fd] === client else { return }
                guard self.browserOwners.owner(of: agentID) == client.fd else {
                    self.send(.error(id: id, code: BrowserDriveEnd.superseded, message: "Another viewer has this browser now."), to: client)
                    return
                }
                self.send(.browserClaimed(id: id, url: url), to: client)
            }
        }
    }

    /// A viewer gives an agent's browser back. One that does not own it changes nothing.
    private func remoteBrowserRelease(_ agentID: AgentID, client: ExtensionConnection) {
        guard browserOwners.release(agentID, by: client.fd) else { return }
        failDriveRequests(ownerFD: client.fd, agent: agentID)
    }

    /// The owner's answer to a request it was handed: only for a request that is still waiting and
    /// that this viewer was handed, and cut to what the agent may be given.
    private func remoteBrowserAnswer(token: Int, outcome: BrowserOutcome, client: ExtensionConnection) {
        guard let pending = driveRequests[token], pending.ownerFD == client.fd else { return }
        driveRequests.removeValue(forKey: token)
        reply(outcome.fromViewer.reply(id: pending.requestID), to: pending.asker)
        if let url = pending.opened, case .result = outcome { announceBrowserPageOpened(agentID: pending.agentID, url: url) }
    }

    /// Hands a request to the viewer that owns the agent's browser. False when none does, and the
    /// host's own page answers. The agent's 120 s deadline holds: a viewer that does not answer in
    /// time ends the request, loses the browser, and is told.
    private func routeBrowserRequestToOwner(_ request: BrowserRequest, agentID: AgentID, requestID: Int, client: ExtensionConnection,
                                            ownerFD fallback: Int32? = nil) -> Bool {
        guard let ownerFD = browserOwners.owner(of: agentID) ?? fallback else { return false }
        guard browserDriveOffered, let owner = clients[ownerFD], owner.authenticated,
              owner.clientCapabilities.contains(RemoteProtocol.browserDriveCapability) else {
            browserOwners.drop(agent: agentID)
            return false
        }
        guard !request.isTabManagement || owner.clientCapabilities.contains(RemoteProtocol.browserTabsCapability) else {
            reply(.error(id: requestID, code: "unavailable", message: "The viewer showing this browser does not support tabs. Update that viewer or release its browser claim."), to: client)
            return true
        }
        guard !request.shows || owner.clientCapabilities.contains(RemoteProtocol.browserShowCapability) else {
            reply(.error(id: requestID, code: "unavailable", message: "The Shepherd showing this browser can't bring it into view. Tell the user to open the Browser tab."), to: client)
            return true
        }
        nextDriveToken += 1
        let token = nextDriveToken
        func address(_ request: BrowserRequest) -> String? {
            switch request {
            case .open(let url, _): url
            case .newTab(let url, _): url
            case .tab(_, let request): address(request)
            default: nil
            }
        }
        let ownPage = browserOwners.owner(of: agentID) == nil
        driveRequests[token] = DriveRequest(asker: client, requestID: requestID, agentID: agentID, ownerFD: ownerFD,
                                            opened: ownPage ? address(request) : nil)
        queue.asyncAfter(deadline: .now() + browserDeadline) { [weak self] in
            guard let self, let pending = self.driveRequests.removeValue(forKey: token) else { return }
            self.reply(.error(id: pending.requestID, code: "timeout", message: "The viewer showing the page did not answer in time."),
                       to: pending.asker)
            // A viewer that cannot answer is not the agent's hands: the host's page has it back.
            guard self.browserOwners.owner(of: pending.agentID) == pending.ownerFD else { return }
            self.browserOwners.drop(agent: pending.agentID)
            self.failDriveRequests(ownerFD: pending.ownerFD, agent: pending.agentID)
            if let owner = self.clients[pending.ownerFD] {
                self.send(.browserDrive(.ended(agentID: pending.agentID, reason: BrowserDriveEnd.unresponsive)), to: owner)
            }
        }
        send(.browserDrive(.request(token: token, agentID: agentID, request: request)), to: owner)
        return true
    }

    /// Ends what is waiting on `ownerFD` (for one agent, or all): each asker is told the viewer is
    /// gone, and the agent's next call reaches whoever owns the browser then.
    private func failDriveRequests(ownerFD: Int32, agent: AgentID? = nil) {
        for (token, pending) in driveRequests where pending.ownerFD == ownerFD && (agent == nil || pending.agentID == agent) {
            driveRequests.removeValue(forKey: token)
            reply(.error(id: pending.requestID, code: BrowserDriveCode.viewerGone,
                         message: "The Mac that was showing this page went away, so the browser is back on this host's own page. "
                             + "Call the tool again."), to: pending.asker)
        }
    }

    /// A connection closed: what it asked on the agent's behalf is given up, and what it owned as a
    /// viewer is let go.
    private func browserDriveConnectionClosed(_ client: ExtensionConnection) {
        // The agent's connection went (Stop, or pi exited): the viewer must not run what it queued.
        var abandoned: [AgentID] = []
        for (token, pending) in driveRequests where pending.asker === client {
            driveRequests.removeValue(forKey: token)
            if !abandoned.contains(pending.agentID) { abandoned.append(pending.agentID) }
        }
        for agentID in abandoned { pushToBrowserOwner(agentID, .abandoned(agentID: agentID)) }
        guard client.isRemote else { return }
        _ = browserOwners.drop(viewer: client.fd)
        failDriveRequests(ownerFD: client.fd)
    }

    /// The app over `host.sock`, when it runs browser requests (it lists the drive capability).
    private func localBrowserClient() -> ExtensionConnection? {
        clients.values.first { $0.isLocal && $0.authenticated && $0.clientCapabilities.contains(RemoteProtocol.browserDriveCapability) }
    }

    /// Tells the viewer that owns `agentID`'s browser, or the app that runs it for a host with no
    /// page of its own, if there is one.
    private func pushToBrowserOwner(_ agentID: AgentID, _ push: BrowserDrivePush) {
        queue.async { [self] in
            let fallback = onBrowserRequest == nil ? localBrowserClient()?.fd : nil
            guard let ownerFD = browserOwners.owner(of: agentID) ?? fallback, let owner = clients[ownerFD] else { return }
            send(.browserDrive(push), to: owner)
        }
    }

    /// An agent that is gone takes its owner with it.
    private func pruneBrowserOwners(_ state: ShepherdState) {
        let live = Set(state.agents.filter { $0.designID == nil }.map(\.id))
        for agentID in browserOwners.agents where !live.contains(agentID) {
            guard let ownerFD = browserOwners.owner(of: agentID) else { continue }
            browserOwners.drop(agent: agentID)
            failDriveRequests(ownerFD: ownerFD, agent: agentID)
            if let owner = clients[ownerFD] { send(.browserDrive(.ended(agentID: agentID, reason: BrowserDriveEnd.agentGone)), to: owner) }
        }
    }

    /// The agent opened `url` in the host's own page while no viewer owned its browser: the
    /// viewers that read it mark the thread's Browser tab, as the host does for a thread of its own
    /// (`BrowserDrivePush.opened`). A page that is not on the web, or a thread a viewer owns, says
    /// nothing. Any thread.
    public func announceBrowserPageOpened(agentID: AgentID, url: String) {
        guard let offered = BrowserDriveURL.offered(url) else { return }
        queue.async { [self] in
            guard browserDriveOffered, browserOwners.owner(of: agentID) == nil,
                  store.state.agents.contains(where: { $0.id == agentID && $0.designID == nil }) else { return }
            for client in clients.values where client.isRemote && client.authenticated
                && client.clientCapabilities.contains(RemoteProtocol.browserDriveCapability) {
                send(.browserDrive(.opened(agentID: agentID, url: offered)), to: client)
            }
        }
    }

    /// The viewer connection that owns an agent's browser, for tests.
    func browserOwnerFD(of agentID: AgentID) -> Int32? { queue.sync { browserOwners.owner(of: agentID) } }

    /// Test seam: how long the app has to answer a browser request.
    public func setBrowserDeadline(_ seconds: TimeInterval) {
        queue.sync { browserDeadline = seconds }
    }

    /// Hand a review request to the GUI and write its reply back to the client.
    private func routeReviewRequest(_ request: ReviewRequest, requestID: Int, client: ExtensionConnection) {
        // The folder this request replaced as the review's, to put back if the request is refused.
        let replaced: (agentID: AgentID, target: String, previous: String?)?
        if case .start(let agentID, let cwd?, _) = request, let index = store.state.agents.firstIndex(where: { $0.id == agentID }),
           store.state.agents[index].reviewTarget != Self.reviewPath(cwd) {
            let target = Self.reviewPath(cwd)
            replaced = (agentID, target, store.state.agents[index].reviewTarget)
            // Persisted: a review aimed at another folder still reads after a host restart.
            try? mutateState { $0.agents[index].reviewTarget = target }
        } else {
            replaced = nil
        }
        guard let handler = onReviewRequest else {
            reply(.error(id: requestID, code: "unsupported", message: "no review handler"), to: client)
            return
        }
        hopToMain { [weak self, weak client] in
            handler(request) { outcome in
                guard let self else { return }
                let client = client
                self.queue.async {
                    // The open review stays on the earlier folder, so that one must still read.
                    if case .failed = outcome, let replaced,
                       let index = self.store.state.agents.firstIndex(where: { $0.id == replaced.agentID }),
                       self.store.state.agents[index].reviewTarget == replaced.target {
                        try? self.mutateState { $0.agents[index].reviewTarget = replaced.previous }
                    }
                    if let client { self.reply(outcome.withID(requestID), to: client) }
                }
            }
        }
    }

    func reply(_ message: ExtensionReply, to client: ExtensionConnection, revocation: (() -> ExtensionReply?)? = nil) {
        guard clients[client.fd] === client else { return }
        client.outstanding[replyID(message)] = nil

        // Queued image payloads go only to the authenticated child controller, with pi's
        // 8 MiB RPC bound. Other extension replies retain their 1 MiB bound.
        let limit: Int = if case .childStart = message { 8 * 1024 * 1024 } else { NDJSON.maxPayloadBytes }
        let payload: Data
        do {
            let encoded = try NDJSON.encode(message)
            if encoded.count - 1 <= limit {
                payload = encoded
            } else {
                ShepherdLog.warning(
                    "extension reply for request \(replyID(message)) exceeds the \(NDJSON.maxPayloadBytes)-byte payload limit"
                )
                payload = try NDJSON.encode(ExtensionReply.error(
                    id: replyID(message),
                    code: "reply_too_large",
                    message: "reply exceeds the maximum payload size"
                ))
            }
        } catch {
            ShepherdLog.error("could not encode extension reply: \(error)")
            disconnect(client, reason: "extension reply unencodable")
            return
        }

        guard payload.count - 1 <= limit else {
            ShepherdLog.error("reply_too_large fallback exceeded the payload limit")
            disconnect(client, reason: "extension reply fallback over the frame cap")
            return
        }
        enqueuePayload(payload, to: client, limit: max(Self.maxQueuedReplyBytes, limit + 1), revocation: revocation)
    }

    /// Queue an encoded NDJSON payload on a connection's write queue, bounded
    /// by `maxQueuedReplyBytes`. Shared by extension replies and remote
    /// replies/broadcasts.
    private func enqueuePayload(_ payload: Data, to client: ExtensionConnection, limit: Int? = nil,
                                revocation: (() -> ExtensionReply?)? = nil, state: Bool = false, retainBaseline: Bool = false,
                                holds: RemoteStateHeld? = nil) {
        guard clients[client.fd] === client else { return }
        // A paired device's checkout counts can wait: they never hold a frame back.
        if client.isRemote, client.authenticated, !state, remoteStateOwed || client.isLocal && localCheckoutOwed {
            flushRemoteState()
            guard clients[client.fd] === client else { return }
        }
        let limit = limit ?? (client.isLocal ? Self.maxQueuedLocalReplyBytes : Self.maxQueuedReplyBytes)
        guard client.queuedReplyBytes + payload.count <= limit else {
            disconnect(client, reason: "reply queue overflow (\(client.queuedReplyBytes) B queued, \(payload.count) B more, limit \(limit) B)")
            return
        }
        client.pendingReplies.append(.init(payload: payload, revocation: revocation, state: state && !retainBaseline, holds: holds))
        client.queuedReplyBytes += payload.count
        drainReplies(for: client)
    }

    private func replyID(_ message: ExtensionReply) -> Int {
        switch message {
        case .parentInput, .drainingForUpdate, .stopManagedBash: return 0
        case .projectPublish(let id, _), .projectContext(let id, _), .orchestrator(let id, _), .childModel(let id, _), .childScope(let id, _, _), .projectChildren(let id, _, _, _), .projectRuntime(let id, _, _, _, _), .childStart(let id, _, _, _), .childCommand(let id, _, _, _, _), .ok(let id), .projectResult(let id, _, _),
             .error(let id, _, _),
             .panes(let id, _),
             .paneOpened(let id, _),
             .paneContent(let id, _, _),
             .reviewResult(let id, _), .generatedTitle(let id, _), .appResult(let id, _), .loopResult(let id, _),
             .mcpSetup(let id, _, _),
             .automations(let id, _),
             .agents(let id, _, _),
             .fleetHosts(let id, _), .fleetDispatch(let id, _), .fleetDispatches(let id, _, _),
             .message(let id, _, _),
             .agentRequest(let id, _, _, _),
             .agentResult(let id, _), .agentRenamed(let id, _, _),
             .suggestion(let id, _),
             .designList(let id, _, _),
             .design(let id, _),
             .designBoard(let id, _),
             .designWritten(let id, _),
             .designEdited(let id, _, _),
             .designBatchEdited(let id, _),
             .designSearchResult(let id, _),
             .designCheckpoints(let id, _),
             .designRendered(let id, _, _),
             .designExported(let id, _),
             .designExtracted(let id, _),
             .designComments(let id, _),
             .designComment(let id, _),
             .designSystems(let id, _),
             .designSystem(let id, _),
             .designSystemWritten(let id, _),
             .designProposals(let id, _),
             .designReference(let id, _),
             .designNote(let id, _),
             .browserResult(let id, _, _):
            return id
        }
    }

    /// Drain queued replies on the server queue. A nonblocking socket that
    /// cannot accept more bytes waits for a write-source event instead of
    /// blocking the server queue or dropping an otherwise valid reply.
    func resumeProjectReplies() { clients.values.forEach { drainReplies(for: $0) } }

    private func drainReplies(for client: ExtensionConnection) {
        guard clients[client.fd] === client else { return }

        while !client.pendingReplies.isEmpty {
            if let revocation = client.pendingReplies[0].revocation {
                if projectReplyWriteHeld?() == true { return }
                if let refusal = revocation() {
                    // Never splice a refusal into a partially written NDJSON frame or finish
                    // disclosing private bytes after revocation. Close that stream instead.
                    guard client.pendingReplyOffset == 0, let encoded = try? NDJSON.encode(refusal) else {
                        disconnect(client, reason: "reply revoked mid-frame"); return
                    }
                    client.queuedReplyBytes += encoded.count - client.pendingReplies[0].payload.count
                    client.pendingReplies[0] = .init(payload: encoded)
                }
            }
            let payload = client.pendingReplies[0].payload
            let offset = client.pendingReplyOffset
            guard offset < payload.count else {
                client.finishFirstReply()
                continue
            }

            let result = payload.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(client.fd, base.advanced(by: offset), payload.count - offset)
            }
            if result > 0 {
                client.pendingReplyOffset += result
                client.queuedReplyBytes -= result
                if !client.heldOutput.isEmpty, client.queuedReplyBytes < Self.localOutputHighWaterMark / 4 {
                    releaseHeldOutput(of: client)
                }
                if !client.staleOutput.isEmpty, !client.staleCatchUpQueued,
                   client.queuedReplyBytes < Self.remoteOutputResumeBytes {
                    client.staleCatchUpQueued = true
                    queue.async { [weak self, weak client] in
                        guard let self, let client else { return }
                        self.sendStaleOutput(to: client)
                    }
                }
                if client.pendingReplyOffset == payload.count { client.finishFirstReply() }
                continue
            }
            if result < 0, errno == EINTR { continue }
            if result < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                armReplyWriter(for: client)
                // Tunnel reads that were held for this queue go on once it is low again.
                if client.tunnels?.isPaused == true { client.tunnels?.backlogDidDrain() }
                return
            }

            ShepherdLog.warning("extension reply write failed on fd \(client.fd): errno \(errno)")
            disconnect(client, reason: "write failed: errno \(errno)")
            return
        }

        client.writeSource?.cancel()
        client.writeSource = nil
        if client.tunnels?.isPaused == true { client.tunnels?.backlogDidDrain() }
        if client.closeAfterFlush {
            disconnect(client, reason: "closed after its final reply")
        }
    }

    private func armReplyWriter(for client: ExtensionConnection) {
        guard clients[client.fd] === client, client.writeSource == nil else { return }
        let source = DispatchSource.makeWriteSource(fileDescriptor: client.fd, queue: queue)
        source.setEventHandler { [weak self, weak client] in
            guard let self, let client else { return }
            self.drainReplies(for: client)
        }
        source.setCancelHandler {}
        client.writeSource = source
        source.activate()
    }

    /// A thread that serves `running` (what a client's Stop button follows) while its agent's status, which the sidebar shows, says
    /// it is not working, for longer than a run takes to report its start: logged once, with what holds the run state. This runs only
    /// when a client asks for a snapshot, so a line proves the host holds the state and its absence proves nothing (a resting client
    /// asks for none). Any status or run change restarts the count.
    private func logRunDisagreement(agentID: AgentID, status: AgentStatus, thread: RPCThreadState) {
        let hostRunning = thread.running || thread.retryDispatch != nil
        guard thread.runDisagreement.shouldWarn(disagrees: hostRunning && (status == .done || status == .idle)) else { return }
        ShepherdLog.warning("agent \(agentID): thread serves running (rpc=\(thread.running) retryDispatch=\(thread.retryDispatch != nil) doneHeld=\(thread.doneHeld) piBusy=\(thread.piBusy) settleCapture=\(thread.settleCapture != nil)) but its status is \(status.rawValue) for \(thread.runDisagreement.seconds())s; pi last spoke \(thread.secondsSinceLastEvent)s ago")
    }

    /// Server queue: the status an open card gives a thread. An approval, a question or a hook's ask waits on the person
    /// whether or not a run is on, else its run says. A harness other than pi has no status extension, so its runs come
    /// here too; pi's extension reports its own, but hears nothing of a card no asking tool opened (a hook's ask).
    /// `running` is the run state just reported; without it only a card has changed, and only one that was up counts.
    /// A card that came and went on a thread that has run nothing leaves it idle, not finished.
    private func applyHarnessStatus(agentID: AgentID, thread: RPCThreadState, running: Bool? = nil) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else { return }
        if RPCThreadState.question(in: thread.dialogs) != nil {
            if !thread.running, agent.status == .done || agent.status == .idle {
                restedUnderCard[agentID] = (thread.turnSequence, agent.status)
            }
            applyAgentStatus(agentID: agentID, status: .blocked)
        } else if running != nil || agent.status == .blocked {
            let rested = restedUnderCard.removeValue(forKey: agentID)
            let running = running ?? thread.running
            // No run since the card went up: the thread is as it was, not finished anew.
            if !running, let rested, rested.turn == thread.turnSequence {
                applyAgentStatus(agentID: agentID, status: rested.status, restoring: true)
            } else {
                let rest: AgentStatus = thread.turnSequence > 0 ? .done : .idle
                applyAgentStatus(agentID: agentID, status: running ? .working : rest)
            }
        }
    }

    /// `restoring`: the thread goes back to where it rested, which is no new completion and moves nothing in Recents.
    private func updateSleepAssertion() {
        let working = isStarted && (
            store.state.agents.contains { $0.status == .working }
                || sessions.values.contains {
                    if case .rpc(_, let thread) = $0 { return thread.running }
                    return false
                }
        )
        sleepAssertion.setWorking(working)
    }

    private func applyAgentStatus(agentID: AgentID, status: AgentStatus, restoring: Bool = false) {
        let thread = rpcThread(forAgent: agentID)
        // A turn began after the helpers ended: its own settle is judged from here.
        if status == .working, thread?.hasUnfinishedSubagents != true { helperHolds.withLock { $0[agentID] = nil } }
        let goal = thread?.goal
        let status: AgentStatus = if goal?.state == .needsYou && status != .working {
            .blocked
        } else if goal?.isActive == true && (status == .idle || status == .done) {
            // pi can settle between goal turns.
            RPCThreadState.question(in: thread?.dialogs ?? []) == nil ? .working : .blocked
        } else {
            status
        }
        var failure: TurnFailure?
        if status == .done, let thread {
            // Between queued turns pi settles for a moment; the agent is not done (and must not
            // post "Agent finished") while its queue goes next. And the extension's report can
            // arrive before pi's own settle on stdout, which says how the turn ended: wait for it.
            if thread.continuesAfterSettle || thread.running {
                thread.doneHeld = true
                return
            }
            failure = thread.turnFailure
            scheduleAutomationCleanup(agentID: agentID)
        }
        let settledAssistantText = status == .done && !restoring ? thread?.settledAssistantText : nil
        let quotaExhaustion = settledAssistantText.map(ProviderLimit.isQuotaExhaustion) ?? false
        let reportText = failure == nil && !quotaExhaustion ? settledAssistantText : nil
        if let index = store.state.agents.firstIndex(where: { $0.id == agentID }) {
            let current = store.state.agents[index].status
            if current == status {
                // Nothing to persist or broadcast (extension reconnects re-send
                // the current status); the callback still fires so launch UI
                // learns pi is up.
                let completion = status == .done && !restoring
                    ? OrchestratorTurnCompletion(rpcLifetime: thread?.generation,
                                                 turnSequence: thread?.turnSequence,
                                                 completedAt: store.state.agents[index].completedAt,
                                                 failure: failure, quotaExhaustion: quotaExhaustion, assistantText: reportText)
                    : nil
                hopToMain { [weak self] in
                    self?.onAgentStatus?(agentID, status, failure)
                    if let completion { self?.onOrchestratorTurnCompleted?(agentID, completion) }
                }
                return
            }
            thread?.runDisagreement.reset()
            if !current.canTransition(to: status) {
                ShepherdLog.warning("agent \(agentID): invalid status transition \(current.rawValue) -> \(status.rawValue); applying anyway")
            }
            // Two reports a turn: kept in memory, never validated or written on their own. A turn
            // starting or ending moves the agent up Recents; nothing else a turn reports does.
            let before = store.state
            let moved = !restoring && AgentStatus.movesRecents(from: current, to: status)
            let now = Self.nowMilliseconds()
            store.updateLive {
                $0.agents[index].status = status
                if moved { $0.agents[index].lastActiveAt = now }
                // Each completion names itself by its time, always past the one before (even within a
                // millisecond, or with the clock set back), so it is never mistaken for one already seen.
                if status == .done, !restoring { $0.agents[index].completedAt = max(now, ($0.agents[index].completedAt ?? 0) + 1) }
            }
            // Failure metadata is written later. Settle with the actual turn's
            // outcome now, not the previous turn's persisted lastFailure.
            runLog.record(from: before, to: store.state) { agent in
                agent.id == agentID ? failure.map { $0.message ?? "The turn failed." } : agent.lastFailure
            }
            observeLoops(from: before, to: store.state)
            updateSleepAssertion()
            // A turn's failure outlives the status (which a relaunch resets): written to state.json.
            if status == .done, let message = failure?.message { recordAgentFailure(agentID: agentID, message) }
            else if status == .working || status == .done { recordAgentFailure(agentID: agentID, nil) }
        } else {
            ShepherdLog.warning("setAgentStatus for unknown agent \(agentID); dropped")
            return
        }
        let committedState = store.state
        let completion = status == .done && !restoring
            ? OrchestratorTurnCompletion(rpcLifetime: thread?.generation,
                                         turnSequence: thread?.turnSequence,
                                         completedAt: committedState.agents.first { $0.id == agentID }?.completedAt,
                                         failure: failure, quotaExhaustion: quotaExhaustion, assistantText: reportText)
            : nil
        scheduleRemoteState()
        // A dispatched thread that settled has a result to send back.
        if !restoring { fleet?.dispatch.agentStatusChanged(agentID, status) }
        hopToMain { [weak self] in
            self?.onAgentStatus?(agentID, status, failure)
            if let completion { self?.onOrchestratorTurnCompleted?(agentID, completion) }
            self?.onStateChanged?(committedState)
        }
    }

    /// Server queue: where each thread rested when a card went up outside a run (its turn count and status).
    private var restedUnderCard: [AgentID: (turn: Int, status: AgentStatus)] = [:]

    /// Server queue: a goal that no longer waits, with no question open, takes its thread out of Needs you.
    private func endRestoredGoalWait(_ agentID: AgentID) {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }),
              store.state.agents[index].goalWaitingOn != nil,
              RPCThreadState.question(in: rpcThread(forAgent: agentID)?.dialogs ?? []) == nil else { return }
        // A thread's status report may have moved it on already: its words still go.
        store.updateLive {
            if $0.agents[index].status == .blocked { $0.agents[index].status = .idle }
            $0.agents[index].waitingOn = nil
            $0.agents[index].waitingReason = nil
        }
    }

    /// Server queue: what ended the agent's last run badly (`Agent.lastFailure`), kept in
    /// state.json so a relaunch shows the row as failed rather than idle; nil clears it. Writes
    /// only when it changes, and never fails the run it records.
    /// A start problem's title, naming the harness the thread runs on.
    func failureTitle(_ problem: NativeStartProblem, agent: AgentID) -> String {
        problem.title(for: store.state.agents.first { $0.id == agent }?.engine ?? .pi)
    }

    func recordAgentFailure(agentID: AgentID, _ message: String?) {
        guard let index = recoveryAgentIndex(agentID) else { return }
        if let intent = failureIntents[agentID] {
            guard intent.value != message else { return }
        } else if store.state.agents[index].lastFailure == message { return }
        let token = UUID()
        failureIntents[agentID] = (message, token)
        scheduleMetadataMutation(agent: agentID, kind: .failure, { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
            state.agents[index].lastFailure = message
        }, completed: {
            if self.failureIntents[agentID]?.token == token { self.failureIntents.removeValue(forKey: agentID) }
        })
    }

    /// Server queue: the question an agent's thread asks first changed (its title and the
    /// agent's short reason for it). Live state, like a status: broadcast at once and never
    /// written on its own (nor ever to state.json). `dialogID` names the question: one that replaces another in
    /// the same words is pushed too, since an answer to the first's push is refused.
    func applyAgentQuestion(agentID: AgentID, question: String?, reason: String? = nil, dialogID: String? = nil) {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }) else { return }
        let thread = rpcThread(forAgent: agentID)
        if let question, let thread, thread.pushRunArmed, !thread.stopRequested,
           thread.pushQuestion != dialogID ?? question {
            thread.pushQuestion = dialogID ?? question
            // Its options become buttons under the push (NotifPhoneRich's per-question actions).
            let dialog = thread.dialogs.first { $0.id == dialogID }
            let prompt = dialog.map(NativeQuestionPrompt.init(dialog:))
            // A hook's consent has none: it is given in its thread, where the whole command shows.
            let consent = dialog.map(NativeHookPrompt.isConsent) ?? false
            let words = consent ? NativeHookPrompt.spoken(dialog) : question
            sendPush(agentID: agentID, kind: .needsAnswer, preview: words,
                     detail: prompt.flatMap { !consent && $0.blocked == nil ? PushDetail.question(options: $0.options.map(\.title)) : nil },
                     eventID: dialogID.map { NotificationAnswer.eventID(generation: thread.generation, dialog: $0) })
        } else if question == nil {
            thread?.pushQuestion = nil
        }
        let goal = thread?.goal
        let agent = store.state.agents[index]
        // A thread that has not reported its goal or question yet keeps the words a restart restored.
        let question = question ?? (goal?.state == .needsYou ? goal?.metaLabel : goal == nil ? agent.goalWaitingOn : nil)
            ?? agent.keptQuestion
        let reason = question == nil ? nil : reason
        guard agent.waitingOn != question || agent.waitingReason != reason else { return }
        store.updateLive {
            $0.agents[index].waitingOn = question
            $0.agents[index].waitingReason = reason
        }
        let committedState = store.state
        scheduleRemoteState()
        hopToMain { [weak self] in self?.onStateChanged?(committedState) }
    }

    /// Server queue: `Agent.keptQuestion`, written at once: the question is what a restart reads.
    private func keepQuestion(_ question: String?, agentID: AgentID) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else { return }
        let question = agent.engine == .muse ? question : nil
        guard agent.keptQuestion != question else { return }
        do {
            try mutateState { state in
                guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
                state.agents[index].keptQuestion = question
            }
        } catch { ShepherdLog.warning("agent \(agentID): its open question was not saved: \(error)") }
    }

    /// Server queue: a reopened thread has put back every question its harness held. None: the one a restart showed is gone.
    func endKeptQuestion(agentID: AgentID) {
        guard store.state.agents.first(where: { $0.id == agentID })?.keptQuestion != nil,
              RPCThreadState.question(in: rpcThread(forAgent: agentID)?.dialogs ?? []) == nil else { return }
        keepQuestion(nil, agentID: agentID)
        applyAgentQuestion(agentID: agentID, question: nil)
        if store.state.agents.first(where: { $0.id == agentID })?.status == .blocked { applyAgentStatus(agentID: agentID, status: .idle) }
    }

    /// Server queue: a done agent's last child settled. The sidebar showed it working while they
    /// ran, so their end is a completion of its own (`Agent.completedAt`), unseen on every device.
    /// Server queue. A parent's child rows, from pi's children extension or the host's own runtime (`HostChildren`): full
    /// replacement. Rows feed both the thread snapshot (cards) and the sidebar (onAgentChildren).
    func applyAgentChildren(agentID: AgentID, children: [ChildRun], resultPending: Bool = false) {
        let active = { (rows: [ChildRun]) in rows.contains { !$0.isTerminal && $0.paused != true } }
        let before = rpcThread(forAgent: agentID)?.subagents ?? []
        let wasActive = active(before)
        // Ahead of the rows: a run anyone can see is one the Changes engine has heard of.
        changes.noteChildren(agentID: agentID, runs: children)
        rpcThread(forAgent: agentID)?.childResultPending = resultPending
        rpcThread(forAgent: agentID)?.setSubagents(children)
        rpcThread(forAgent: agentID)?.kestrelFeatures?.hooks?.children(children)
        let published = publishedChildren.children(of: agentID)
        publishedChildren.apply(agentID: agentID, children: children)
        // Publishers repeat their rows; only a change is pushed.
        if published != children { pushChildren(agentID) }
        syncChildSweepTimer()
        noteHelpers(agentID)
        if wasActive, !active(children) {
            noteChildrenSettled(agentID)
            harnessChildrenSettled(agentID)
        }
        let touchedFiles = CheckoutMonitor.childrenTouchedFiles(from: before, to: children)
        hopToMain { [weak self] in
            self?.onAgentChildren?(agentID, children)
            if touchedFiles { self?.onAgentChildrenTouchedFiles?(agentID) }
        }
    }

    /// Server queue: a thread's rows for a `.children` query, swept first so a quiet publisher keeps only its
    /// finished transcripts.
    func sweptChildren(of agentID: AgentID) -> [ChildRun] {
        sweepChildRows()
        return publishedChildren.children(of: agentID)
    }

    /// Server queue: drops quiet publishers' live rows and pushes the threads that lost some.
    func sweepChildRows(now: Date = Date()) {
        let before = publishedChildren.rows
        if publishedChildren.sweep(now: now) {
            for (agentID, rows) in before where publishedChildren.children(of: agentID) != rows { pushChildren(agentID) }
        }
        syncChildSweepTimer()
    }

    private func syncChildSweepTimer() {
        if publishedChildren.rows.isEmpty {
            childSweepTimer?.cancel()
            childSweepTimer = nil
        } else if childSweepTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 15, repeating: 15)
            timer.setEventHandler { [weak self] in self?.sweepChildRows() }
            childSweepTimer = timer
            timer.resume()
        }
    }

    private func pushChildren(_ agentID: AgentID) {
        guard store.state.agents.contains(where: { $0.id == agentID }) else { return }
        for client in clients.values where client.authenticated { sendChildren(agentID, to: client) }
    }

    /// Server queue: every thread's rows for a client that just connected, empty for the threads without any, so what
    /// it kept through a dropped link is replaced.
    private func sendAllChildren(to client: ExtensionConnection) {
        for agent in store.state.agents { sendChildren(agent.id, to: client) }
    }

    private func sendChildren(_ agentID: AgentID, to client: ExtensionConnection) {
        // Not `offeredCapabilities`: nothing filters this one out of it, and this runs for every thread and client.
        guard advertisedCapabilities.contains(RemoteProtocol.agentChildrenCapability),
              client.clientCapabilities.contains(RemoteProtocol.agentChildrenCapability),
              let payload = try? NDJSON.encode(RemoteReply.agentChildrenChanged(
                agentID: agentID, children: publishedChildren.children(of: agentID))),
              // Rows are never worth a client: too many to send, and it keeps what it had.
              payload.count - 1 <= maxPayloadBytes(for: client),
              client.isLocal || Self.childRowsFit(payload.count, behind: client.queuedReplyBytes) else { return }
        enqueuePayload(payload, to: client)
    }

    /// Whether a remote client's queue takes `bytes` of subagent rows. Room for one whole reply stays free: the
    /// workspace it asks for next would otherwise overflow the queue and drop it.
    nonisolated static func childRowsFit(_ bytes: Int, behind queued: Int) -> Bool {
        queued + bytes + NDJSON.maxPayloadBytes + 1 <= maxQueuedReplyBytes
    }

    private func noteChildrenSettled(_ agentID: AgentID) {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }),
              store.state.agents[index].status == .done else { return }
        let now = Self.nowMilliseconds()
        store.updateLive { $0.agents[index].completedAt = max(now, ($0.agents[index].completedAt ?? 0) + 1) }
        let committedState = store.state
        scheduleRemoteState()
        hopToMain { [weak self] in self?.onStateChanged?(committedState) }
    }

    /// `noteAgentSend` for the Git merge's turn (SessionServer+DesignGit).
    func noteAgentSendForGit(_ agentID: AgentID) { noteAgentSend(agentID) }

    /// Server queue: a message was sent to the agent, which moves it up Recents.
    private func noteAgentSend(_ agentID: AgentID) {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }) else { return }
        if let thread = rpcThread(forAgent: agentID) {
            thread.pushRunArmed = true
            thread.pushAwaitingStart = !thread.running
        }
        let now = Self.nowMilliseconds()
        store.updateLive { $0.agents[index].lastActiveAt = now }
        let committedState = store.state
        scheduleRemoteState()
        hopToMain { [weak self] in self?.onStateChanged?(committedState) }
    }

    /// Now, as `Agent.lastActiveAt` keeps it.
    public static func nowMilliseconds() -> Double { (Date().timeIntervalSince1970 * 1000).rounded() }

    /// Record which pi session an agent is in, so relaunching reopens the
    /// conversation the user was last working in rather than the original one.
    private func applyAgentSession(agentID: AgentID, piSessionID: String) {
        let trimmed = piSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SkillsStore.isName(trimmed) else { return }
        let owner = rpcThread(forAgent: agentID)
        let generation = owner?.generation
        let observedSession = owner?.piSessionID
        scheduleMetadataMutation(agent: agentID, kind: .session, { state in
            guard self.rpcThread(forAgent: agentID) === owner,
                  (owner?.generation == generation && owner?.piSessionID == observedSession)
                    || owner?.piSessionID == trimmed,
                  let index = state.agents.firstIndex(where: { $0.id == agentID }),
                  state.agents[index].effectivePiSessionID != trimmed else { return }
            // A different conversation reopens naming, but never before it is durable.
            state.agents[index].piSessionID = trimmed
            state.agents[index].nameIsFinal = false
        })
    }

    /// Same display limit as the namer's /name reports. Line breaks become spaces. Keep joiners
    /// and emoji flag tags, but drop other control and format characters. Pi validates and saves the name.
    static func cleanSessionName(_ name: String) -> String {
        let singleLine = name.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines).joined(separator: " ")
        var inFlag = false
        let printable = String(singleLine.unicodeScalars.filter {
            if inFlag, (0xE0020...0xE007F).contains($0.value) {
                inFlag = $0.value != 0xE007F
                return true
            }
            inFlag = $0.value == 0x1F3F4
            let category = $0.properties.generalCategory
            return $0.value == 0x200C || $0.value == 0x200D || (category != .control && category != .format)
        })
        let trimmed = printable.trimmingCharacters(in: .whitespacesAndNewlines)
        var units = 0
        let capped = String(trimmed.prefix { character in
            units += character.utf16.count
            return units <= 60
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return capped.unicodeScalars.contains {
            $0.properties.generalCategory != .format && !$0.properties.isWhitespace
        } ? capped : ""
    }

    /// Server queue. A Fleet receiver can use this once it resolves a dispatch to a local thread.
    func renameLiveThread(_ agentID: AgentID, to name: String,
                          completion: @escaping (Result<(oldName: String, newName: String), ProjectFileError>) -> Void) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else {
            if let fleet, fleet.dispatch.outbound.values.contains(where: {
                $0.targetHostID != nil && $0.targetHostID != fleet.hostID && ($0.remoteAgentID == agentID || UUID(uuidString: agentID.rawValue) == $0.id)
            }) {
                return completion(.failure(ProjectFileError("other_host", "That thread is on another Mac. Use dispatchID instead if you dispatched it.")))
            }
            return completion(.failure(ProjectFileError("no_such_agent", "No thread with that ID exists on this Mac. Only local agent_list IDs are supported.")))
        }
        guard store.state.isOrdinaryThread(agent) else {
            return completion(.failure(ProjectFileError("not_a_thread", "That agent is not an ordinary thread.")))
        }
        guard let thread = rpcThread(forAgent: agentID), thread.session.isAlive, thread.isServable else {
            return completion(.failure(ProjectFileError("not_running", "The thread has no ready Pi process. Start or reconnect it before renaming.")))
        }
        guard liveRenames[agentID] == nil else {
            return completion(.failure(ProjectFileError("rename_pending", "A rename is already in progress for this thread.")))
        }
        let pending = LiveRename(session: thread.session.id, generation: thread.generation, name: Self.cleanSessionName(name), finish: completion)
        liveRenames[agentID] = pending
        thread.session.request(.setSessionName(pending.name)) { [weak self] result in
            guard let self, self.liveRenames[agentID] === pending, !pending.observed else { return }
            // Pi and Kestrel report the new name themselves. The other harnesses only answer that they took it.
            if case .success(let response) = result, response.success, let engine = agent.engine, engine != .pi, engine != .kestrel,
               let owner = self.rpcThread(forAgent: agentID) {
                self.sessionNameChanged(pending.name, agentID: agentID, owner: owner)
                if pending.observed { return }
            }
            self.liveRenames[agentID] = nil
            if case .success(let response) = result, !response.success, let error = response.error {
                pending.finish(.failure(ProjectFileError("rename_refused", error)))
            } else {
                pending.finish(.failure(ProjectFileError("rename_unconfirmed", "Pi did not confirm the rename. Check the current thread name before retrying.")))
            }
        }
    }

    /// Only a pending tool rename can override a title here. The namer still reports other
    /// Pi name changes through setAgentName, which can only replace a provisional title.
    private func sessionNameChanged(_ name: String, agentID: AgentID, owner: RPCThreadState) {
        guard !name.isEmpty, let pending = liveRenames[agentID], !pending.observed,
              pending.session == owner.session.id, pending.generation == owner.generation, pending.name == name,
              let agent = store.state.agents.first(where: { $0.id == agentID }) else { return }
        pending.observed = true
        let generation = owner.generation
        scheduleStateMutation({ state in
            guard self.rpcThread(forAgent: agentID) === owner, owner.generation == generation,
                  let index = state.agents.firstIndex(where: { $0.id == agentID }),
                  state.isOrdinaryThread(state.agents[index]) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            state.agents[index].name = name
            state.agents[index].nameIsFinal = true
        }) { result in
            self.liveRenames[agentID] = nil
            switch result {
            case .success: pending.finish(.success((agent.name, name)))
            case .failure: pending.finish(.failure(ProjectFileError("rename_unconfirmed", "Pi set the name, but Shepherd could not save it.")))
            }
        }
    }

    /// Apply a namer-proposed title. Provisional names only: a user rename (or
    /// a final title that already landed) marks the agent final and wins forever. A
    /// `provisional` title (the namer's first pass) leaves the name open for its second.
    private func applyAgentName(agentID: AgentID, name: String, sessionID: String?, provisional: Bool = false) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let owner = rpcThread(forAgent: agentID)
        let generation = owner?.generation
        scheduleMetadataMutation(agent: agentID, kind: .name, { state in
            guard self.rpcThread(forAgent: agentID) === owner,
                  owner?.generation == generation || (sessionID != nil && owner?.piSessionID == sessionID),
                  let index = state.agents.firstIndex(where: { $0.id == agentID }),
                  !state.agents[index].nameIsFinal else { return }
            if let sessionID, sessionID != state.agents[index].effectivePiSessionID { return }
            state.agents[index].name = trimmed
            state.agents[index].nameIsFinal = !provisional
        })
    }

    // MARK: - State mutations (server queue)

    /// Apply a state mutation, persist it, and notify the GUI.
    func mutateState(_ mutate: (inout ShepherdState) -> Void) throws {
        try requireStarted()
        guard !projectFolderOperation else { throw ProjectFileError("project_busy", "A project folder operation is in progress. Retry after it completes.") }
        let before = store.state
        do {
            try store.update { state in
                mutate(&state)
                Self.reconcileProjectAutomations(&state, before: before)
            }
        } catch {
            throw SessionServerError.persistFailed(String(describing: error))
        }
        stateDidCommit(before: before)
    }

    /// Server queue, after a successfully persisted commit (including an off-queue staged one).
    func stateDidCommit(before: ShepherdState) {
        let state = store.state
        if before.spaces != state.spaces {
            _ = setSidebarIcons(Self.icons(sidebarIcons ?? [:], from: before.spaces, stillIn: Self.iconFolders(state.spaces)))
            scanIcons()
        }
        refreshExecutionSpaceAuthority(before: before.spaces)
        refreshNativeRecoveryAuthority(before: before)
        for old in before.projects {
            let next = state.projects.first { $0.id == old.id }
            let oldCaller = before.agents.first { $0.id == old.coordinatorAgentID }
            let newCaller = state.agents.first { $0.id == next?.coordinatorAgentID }
            if next?.ownerID != old.ownerID || next?.coordinatorAgentID != old.coordinatorAgentID
                || old.linkedSpaces.contains(where: { next?.linkedSpaces.contains($0) != true })
                || next?.settings.hostPolicy != old.settings.hostPolicy
                || next?.settings.allowedHosts != old.settings.allowedHosts
                || oldCaller?.coordinatorFor != newCaller?.coordinatorFor || oldCaller?.id != newCaller?.id {
                projectReadAuthority[old.id] = UUID()
            }
        }
        projectReadAuthority = projectReadAuthority.filter { key, _ in state.projects.contains { $0.id == key } }
        pruneProjectChildScopes()
        armProjectReminders()
        if state.agents.count < before.agents.count {
            let live = Set(state.agents.map(\.id))
            peerDeliveries = peerDeliveries.filter { live.contains($0.value.agentID)
                && $0.value.authorizationLead.map(live.contains) != false }
            // A deleted agent's turns end, but what it wrote stays on record for the turns it overlapped.
            for gone in before.agents where !live.contains(gone.id) { changes.agentEnded(gone.id) }
        }
        if !retiredRPCSessions.isEmpty {
            let bound = Set(state.tabs.flatMap { $0.layout.leaves.compactMap(\.sessionID) })
            retiredRPCSessions = retiredRPCSessions.filter { bound.contains($0.key) }
        }
        retireUnownedDeadSessions()
        let oldWatchers = Set(before.automations.filter { $0.projectID != nil }.compactMap(\.agentID))
        for agent in before.agents where oldWatchers.contains(agent.id) && !state.agents.contains(where: { $0.id == agent.id }) {
            for tab in before.tabs where tab.id == agent.tabID || tab.inspectorFor == agent.id {
                for session in tab.layout.leaves.compactMap(\.sessionID) { killSessionOnQueue(session) }
            }
        }
        for old in before.projects where !state.projects.contains(where: { $0.id == old.id }) {
            projectRunStarts[old.id] = nil
            for agent in old.tasks.map(\.workerAgentID) + [old.coordinatorAgentID].compactMap({ $0 }) {
                projectPromptInFlight[agent] = nil
                projectStartedPrompts.remove(agent)
                projectInterrupts.remove(agent)
                projectInterruptAcknowledged.remove(agent)
            }
            if let coordinator = before.agents.first(where: { $0.id == old.coordinatorAgentID && $0.coordinatorFor == old.id }) {
                for tab in before.tabs where tab.id == coordinator.tabID || tab.inspectorFor == coordinator.id {
                    for session in tab.layout.leaves.compactMap(\.sessionID) { killSessionOnQueue(session) }
                }
            }
        }
        let oldProjects = ProjectSettingsStore.directories(in: before)
        let newProjects = ProjectSettingsStore.directories(in: state)
        if before.spaces != state.spaces, fleet != nil { queue.async { [weak self] in self?.fleetSpacesChanged() } }
        // A design made, renamed or deleted here is the fleet's at once (`FleetDesignsSource`), not at the next file event.
        if fleet != nil, before.designs.map(FleetDesignsSource.Meta.keyed) != state.designs.map(FleetDesignsSource.Meta.keyed) {
            queue.async { [weak self] in self?.fleet?.syncEngine.localChanged() }
        }
        // A thread's worktree is a place a checkout of a repository may be found from (`FleetRepoFinder`), and one the fleet
        // indexes: the index stops watching one that no thread works in any more.
        let oldWorktrees = Set(before.agents.compactMap(\.worktreePath)), worktrees = Set(state.agents.compactMap(\.worktreePath))
        if fleet != nil, oldWorktrees != worktrees {
            let gone = !oldWorktrees.isSubset(of: worktrees)
            queue.async { [weak self] in
                if gone { self?.fleet?.index.dropUnwanted() }
                self?.refreshRepoCandidates()
            }
        }
        if before.spaces != state.spaces || !oldProjects.elementsEqual(newProjects, by: { $0.0 == $1.0 && $0.1 == $1.1 }) {
            projects.remember(before)
            projects.remember(state)
        }
        runLog.record(from: before, to: state) { agent in
            // A watcher may have completed even before its link committed.
            guard agent.status == .done, let thread = self.rpcThread(forAgent: agent.id) else { return agent.lastFailure }
            return thread.turnFailure.map { $0.message ?? "The turn failed." }
        }
        observeLoops(from: before, to: state)
        // A fast watcher may settle before the GUI has linked its agent to the automation.
        for automation in state.automations where automation.deleteAfterRun && automation.projectID == nil {
            if let agentID = automation.agentID,
               before.automations.first(where: { $0.id == automation.id })?.agentID != agentID {
                scheduleAutomationCleanup(agentID: agentID)
            }
        }
        // An agent that goes takes the copies of design references it was sent, and its tier file.
        if before.agents.count != state.agents.count || before.agents.map(\.id) != state.agents.map(\.id) {
            let gone = Set(before.agents.map(\.id)).subtracting(state.agents.map(\.id))
            designReferencePayloads.removeAgents(gone)
            if !gone.isEmpty {
                // Their turn records go too, but a deleted design's agents wait out its undo window:
                // Undo brings them back with their cards.
                let held = Set(pendingDesignDeletions.values.flatMap { $0.agents.map(\.value.id) })
                changes.forget(gone.subtracting(held))
            }
            for agentID in gone {
                do { try agentRecovery.save(nil, for: agentID) }
                catch { ShepherdLog.warning("Could not remove agent recovery checkpoint") }
                executionExited(agentID: agentID, stopped: false)
                ServiceTierFile.remove(for: agentID, in: pi.files)
            }
        }
        syncServiceTiers(state)
        scheduleRemoteState()
        hopToMain { [weak self] in self?.onStateChanged?(state) }
        announceServableThreads()
        if !browserOwners.isEmpty { pruneBrowserOwners(state) }
    }

    /// Server queue: every thread shows its agent's tier (`Agent.serviceTier`). A thread commits
    /// only when its own changed, so this costs nothing on the mutations that don't touch it.
    private func syncServiceTiers(_ state: ShepherdState) {
        guard !sessions.isEmpty else { return }
        let tiers = Dictionary(state.agents.map { ($0.id, $0.serviceTier) }, uniquingKeysWith: { first, _ in first })
        for (sessionID, session) in sessions {
            guard let thread = session.thread, let agentID = agentID(forSession: sessionID), let tier = tiers[agentID] else { continue }
            thread.serviceTier = tier
        }
    }

    /// Changes an agent's service tier (the composer's Speed control, and a remote client's
    /// `setServiceTier`): persisted, written to the file its pi reads on every request (so the
    /// next model call of a running agent carries it), and shown on every client's thread.
    public func setServiceTier(_ tier: ServiceTier, for agentID: AgentID) async throws {
        try await enqueue { try self.applyServiceTier(tier, to: agentID) }
    }

    /// Server queue. The file goes first, so a change that can't be kept leaves nothing half
    /// done, and a state that can't be saved puts the file back.
    func applyServiceTier(_ tier: ServiceTier, to agentID: AgentID) throws {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }) else { throw SessionServerError.noSuchAgent(agentID) }
        let previous = store.state.agents[index].serviceTier
        guard previous != tier else { return }
        // Another harness was already told by its thread (`RPCThreadState.enginesKeepServiceTier`); pi reads a file.
        let piReads = store.state.agents[index].runsOnPi
        if piReads {
            do {
                try ServiceTierFile.write(tier, for: agentID, in: pi.files)
            } catch {
                throw SessionServerError.persistFailed("the speed file: \(error)")
            }
        }
        do {
            try mutateState { $0.agents[index].serviceTier = tier }
        } catch {
            if piReads { try? ServiceTierFile.write(previous, for: agentID, in: pi.files) }
            throw error
        }
        ShepherdLog.info("agent \(agentID) speed \(tier.rawValue)")
    }

    /// Before an agent's pi starts: its tier file says what its agent's tier is, from a new
    /// agent's first turn to a relaunch or a Retry. A pi the app didn't start for an agent (no
    /// variable naming the file) gets none.
    private func writeServiceTierFile(forLaunch params: CreateSessionParams) {
        guard params.runtime == .rpc, let raw = params.env?["SHEPHERD_AGENT_ID"], params.env?[ServiceTierExtension.environmentKey] != nil else { return }
        let agentID = AgentID(rawValue: raw)
        let tier = store.state.agents.first(where: { $0.id == agentID })?.serviceTier ?? .standard
        do {
            try ServiceTierFile.write(tier, for: agentID, in: pi.files)
        } catch {
            ShepherdLog.warning("couldn't write agent \(agentID)'s speed file: \(error)")
        }
    }

    /// Server queue: tell the app about every serving thread whose agent is now bound to it.
    private func announceServableThreads() {
        guard !unannouncedServable.isEmpty else { return }
        for sessionID in unannouncedServable {
            guard let agentID = agentID(forSession: sessionID), unannouncedServable.remove(sessionID) != nil else { continue }
            // Pi may have served before its Agent/Tab existed. Finish recovery now that an
            // owner is bound; remove the announcement first because recovery can commit state.
            restoreAgentRecovery(sessionID: sessionID)
            hopToMain { [weak self] in self?.onNativeThreadServable?(agentID) }
        }
    }

    public func putState(_ newState: ShepherdState) async throws {
        try await enqueue {
            guard newState.projectExecutions == self.store.state.projectExecutions else {
                throw LogicalProjectsError("conflict", "Execution receipts are executor-owned.")
            }
            guard newState.projects == self.store.state.projects,
                  newState.automations.filter({ $0.projectID != nil }) == self.store.state.automations.filter({ $0.projectID != nil }) else {
                throw LogicalProjectsError("conflict", "Logical projects must be changed through their revision-checked service.")
            }
            try self.mutateState { $0 = newState }
        }
    }

    /// Replace a tab's pane tree without allowing a stale structural snapshot
    /// to erase live pane-to-session bindings. A pane keeps its binding when
    /// the same PaneID remains in the new tree; new panes start unbound.
    public func updateLayoutStructure(tabID: TabID, layout: PaneNode) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.tabs.firstIndex(where: { $0.id == tabID }) else {
                throw SessionServerError.noSuchTab(tabID)
            }
            state.tabs[index].layout = Self.preservingSessionBindings(from: state.tabs[index].layout, in: layout)
        }
    }

    /// Update one pane's binding without replacing the surrounding tree. This
    /// keeps a binding write safe when a structural layout write is queued
    /// before or after it.
    public func updatePaneSession(
        tabID: TabID,
        paneID: PaneID,
        sessionID: SessionID?
    ) async throws {
        try await updatePaneSession(tabID: tabID, paneID: paneID, sessionID: sessionID, interrupted: nil)
    }

    func updatePaneSession(
        tabID: TabID,
        paneID: PaneID,
        sessionID: SessionID?,
        interrupted: InterruptedWork?
    ) async throws {
        // Refuse a process started for a moving thread before staging; retry validation below
        // has no effects, and is rerun after every conflicting workspace commit.
        let expected = try await enqueue {
            guard let tab = self.store.state.tabs.first(where: { $0.id == tabID }) else { throw SessionServerError.noSuchTab(tabID) }
            guard let leaf = tab.layout.leaf(withID: paneID) else { throw SessionServerError.noSuchPane(paneID) }
            if self.store.state.agents.contains(where: { $0.tabID == tabID && $0.paneID == paneID && self.movingThreads.contains($0.id) }) {
                if let sessionID, case .rpc(let rpc, _)? = self.sessions[sessionID] {
                    self.startRecords[sessionID]?.requestStop()
                    rpc.kill()
                }
                throw ProjectFileError("thread_moving", "This thread is moving to another space.")
            }
            return (tab.spaceID, leaf.cwd, leaf.agentID, leaf.sessionID)
        }
        try await mutateStateOffQueue({ state in
            if let interrupted, !interrupted.matches(state) { throw CancellationError() }
            guard let index = state.tabs.firstIndex(where: { $0.id == tabID }) else { throw SessionServerError.noSuchTab(tabID) }
            guard let leaf = state.tabs[index].layout.leaf(withID: paneID) else { throw SessionServerError.noSuchPane(paneID) }
            guard state.tabs[index].spaceID == expected.0, leaf.cwd == expected.1,
                  leaf.agentID == expected.2, leaf.sessionID == expected.3 else {
                throw SessionServerError.conflict("Pane ownership changed while binding its process.")
            }
            guard !state.agents.contains(where: { $0.tabID == tabID && $0.paneID == paneID && self.movingThreads.contains($0.id) }) else {
                throw ProjectFileError("thread_moving", "This thread is moving to another space.")
            }
            state.tabs[index].layout = state.tabs[index].layout.updatingLeaf(paneID) { $0.sessionID = sessionID }
        }, didCommit: { before in
            let previous = before.tabs.first(where: { $0.id == tabID })?.layout.leaf(withID: paneID)?.sessionID
            // Started only to compact before its thread moves: what was sent meanwhile is for the harness it moves to.
            if let sessionID, let agent = self.agentID(forSession: sessionID), self.harnessSwitches[agent]?.startsToCompact == true {
                self.sessions[sessionID]?.thread?.heldForHandOff = true
                self.sessions[sessionID]?.thread?.handOffBegan = true
            }
            if let previous, previous != sessionID { self.sessions[previous]?.thread?.startup?.finish(.cancelled) }
            // A pi started again in place of one that stopped takes over the
            // opening prompt that one never read.
            if let previous, previous != sessionID, let kept = self.keptStarts.removeValue(forKey: previous) {
                // The hold is consumed: no staged pick reviews anything anymore.
                if let owner = before.tabs.first(where: { $0.id == tabID })?.layout.leaf(withID: paneID)?.agentID {
                    self.stagedModelPicks[owner] = nil
                }
                self.startProblemCleared(kept, sessionID: sessionID ?? previous)
                if let sessionID, self.keptStarts[sessionID] != nil {
                    // The replacement also exited before its pane was bound.
                    self.keptStarts[sessionID]?.openingPrompts.append(contentsOf: kept.openingPrompts)
                } else if let sessionID, let thread = self.sessions[sessionID]?.thread {
                    for prompt in kept.openingPrompts { thread.takeOver(prompt) }
                }
            }
            if let sessionID, let agent = self.agentID(forSession: sessionID) { self.clearUnboundStart(agent) }
            // Messages sent before this pi existed go to it, after its opening prompt; to the next one when it already stopped.
            if let sessionID, let agent = self.agentID(forSession: sessionID) { self.askedWithoutPi[agent] = nil }
            if let sessionID, let agent = self.agentID(forSession: sessionID), let waiting = self.waitingForPi.removeValue(forKey: agent) {
                if self.sessions[sessionID]?.isAlive != true, self.keptStarts[sessionID] != nil {
                    self.keptStarts[sessionID]?.openingPrompts.append(contentsOf: waiting)
                } else if let thread = self.sessions[sessionID]?.thread {
                    for item in waiting { thread.hold(item) }
                }
            }
            if let sessionID { self.sessions[sessionID]?.thread?.startupBound() }
            // A pi that exited before its pane was bound (a refused launch) had no agent to tell this
            // Mac's app why (`sessionDidExit`): say so now.
            if let sessionID, let kept = self.keptStarts[sessionID], !kept.retrying, let problem = kept.problem,
               self.sessions[sessionID]?.isAlive != true, let agent = self.agentID(forSession: sessionID) {
                self.recordAgentFailure(agentID: agent, self.failureTitle(problem, agent: agent))
                self.sendToLocalApps(.agentStartProblem(agentID: agent, problem: problem))
            }
            // What its start reached before its pane was bound had no agent to tell.
            if let sessionID, let agent = self.agentID(forSession: sessionID) {
                if self.sessions[sessionID]?.isAlive == true, let thread = self.sessions[sessionID]?.thread {
                    if thread.startup != nil { self.announceStartPhase(.starting, agentID: agent) }
                    else if thread.isServable { self.announceStartPhase(nil, agentID: agent) }
                } else if let kept = self.keptStarts[sessionID], !kept.retrying {
                    self.announceStartPhase(kept.problem.flatMap { $0.kind == .stopped ? nil : .cantStart }, agentID: agent)
                }
            }
            // Revisions pi reached before its pane was bound had no agent to reach.
            if let sessionID, self.sessions[sessionID]?.thread != nil {
                self.threadRevised(sessionID: sessionID)
                for id in self.peerDeliveries.keys.sorted() where self.peerDeliveries[id]?.sessionID == sessionID {
                    self.dispatchPeerTask(id)
                }
            }
        })
    }

    /// `first` puts it at the top of the projects (a project the user adds: the sidebar's project
    /// tree lists new ones on top); otherwise it goes last.
    public func addSpace(_ space: Space, first: Bool = false) async throws {
        try await enqueue { try self.addSpaceOnQueue(space, first: first) }
    }

    private func addSpaceOnQueue(_ space: Space, first: Bool) throws {
        guard !store.state.spaces.contains(where: { $0.id == space.id }) else {
            throw SessionServerError.conflict("space \(space.id) already exists")
        }
        try mutateState {
            if first { $0.spaces.insert(space, at: 0) } else { $0.spaces.append(space) }
        }
    }

    /// Folder creation/validation and physical transfers must not race each other.
    private func withProjectDirectoryAccess<T>(_ operation: () async throws -> T) async throws -> T {
        try await enqueue {
            try self.requireStarted()
            guard !self.projectFolderOperation else { throw ProjectFileError("project_busy", "A project folder operation is in progress.") }
            self.projectDirectoryRequests += 1
        }
        do {
            let result = try await operation()
            _ = await enqueueValue { self.projectDirectoryRequests -= 1 }
            return result
        } catch {
            _ = await enqueueValue { self.projectDirectoryRequests -= 1 }
            throw error
        }
    }

    public func registerProject(path: String, name: String) async throws -> (space: Space, created: Bool) {
        try await registerProject(path: path, name: name, admission: nil)
    }

    func registerProject(path: String, name: String, admission: (@Sendable () throws -> Void)?) async throws -> (space: Space, created: Bool) {
        try await withProjectDirectoryAccess { try await registerProjectDirectory(path: path, name: name, admission: admission) }
    }

    /// Validate off the state queue; deduplicate and persist atomically on it.
    private func registerProjectDirectory(path: String, name: String, admission: (@Sendable () throws -> Void)? = nil) async throws -> (space: Space, created: Bool) {
        let spaces = state.spaces
        let prepared = try await Task.detached(priority: .userInitiated) {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), !path.contains("\0"),
                  !name.isEmpty, name.count <= 256,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ProjectFileError("invalid", "Provide an absolute directory path and a display name of 1–256 characters without control characters.")
            }
            let canonical = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: canonical, isDirectory: &directory), directory.boolValue,
                  FileManager.default.isReadableFile(atPath: canonical) else {
                throw ProjectFileError("invalid_path", "Project path must be an existing readable directory.")
            }
            let aliases = Set(spaces.filter {
                URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().path == canonical
            }.map(\.path))
            return (Space(name: name, path: canonical), aliases)
        }.value
        return try await enqueue {
            try admission?()
            if let existing = self.store.state.spaces.first(where: { $0.path == prepared.0.path || prepared.1.contains($0.path) }) {
                return (existing, false)
            }
            try self.addSpaceOnQueue(prepared.0, first: true)
            return (prepared.0, true)
        }
    }

    public func editProject(_ id: SpaceID, edit: ProjectEdit) async throws -> Space {
        // An ordinary edit (no folder action) stages and writes off the server queue, guarded and
        // revalidated against current state on every attempt.
        if edit.folderAction == .none {
            return try await commitStateOffQueue { state -> Space in
                guard let index = state.spaces.firstIndex(where: { $0.id == id && !$0.hidden }) else {
                    throw ProjectFileError("no_such_project", "No registered local project has that ID.")
                }
                let updated = try ProjectEditing.updated(state.spaces[index], edit: edit, spaces: state.spaces)
                state.spaces[index] = updated
                return updated
            }
        }
        let prepared = try await enqueue { () -> (Space, ShepherdState, [String]) in
            try self.requireStarted()
            guard !self.projectFolderOperation, edit.folderAction == .none || self.projectDirectoryRequests == 0 else {
                throw ProjectFileError("project_busy", "Another project folder request is in progress. Retry after it completes.")
            }
            guard let current = self.store.state.spaces.first(where: { $0.id == id && !$0.hidden }) else {
                throw ProjectFileError("no_such_project", "No registered local project has that ID.")
            }
            var editing = current
            if edit.folderAction == .copy { editing.id = SpaceID(); editing.sidebarHidden = false }
            let candidates = edit.folderAction == .copy ? self.store.state.spaces + [editing] : self.store.state.spaces
            let updated = try ProjectEditing.updated(editing, edit: edit, spaces: candidates)
            self.projectFolderOperation = true
            return (updated, self.store.state, self.sessions.values.filter(\.isAlive).map { $0.info.cwd })
        }
        let plan: ProjectFolderTransfer.Plan
        do {
            plan = try await Task.detached(priority: .userInitiated) {
                try ProjectFolderTransfer.plan(space: prepared.0, edit: edit, state: prepared.1, liveDirectories: prepared.2,
                    protectedPaths: [self.store.url.deletingLastPathComponent().path, self.pi.home.path,
                                     (self.pi.userHome as NSString).appendingPathComponent(".pi"),
                                     (self.pi.userHome as NSString).appendingPathComponent(".agents"),
                                     "/Applications", "/System", "/Library", Bundle.main.bundlePath])
            }.value
            try await Task.detached(priority: .userInitiated) { try ProjectFolderTransfer.perform(plan) }.value
        } catch {
            _ = await enqueueValue { self.projectFolderOperation = false }
            throw error
        }
        do {
            return try await enqueue {
                self.projectFolderOperation = false
                var updated = prepared.0
                updated.path = plan.destination
                do {
                    try self.mutateState { state in
                        if plan.action == .copy {
                            state.spaces.insert(updated, at: 0)
                        } else {
                            for index in state.spaces.indices {
                                if state.spaces[index].id == id { state.spaces[index] = updated }
                                else if let path = plan.paths[state.spaces[index].id] { state.spaces[index].path = path }
                            }
                        }
                    }
                } catch { self.projectFolderOperation = true; throw error }
                return updated
            }
        } catch {
            let restored = plan.action == .move ? await Task.detached { ProjectFolderTransfer.rollbackMove(plan) }.value : false
            _ = await enqueueValue { self.projectFolderOperation = false }
            throw ProjectFileError("registration_failed", "Folder operation completed but registration failed: \(error). \(restored ? "The folder was moved back to its original path." : "Inspect " + plan.destination + "; it was left in place. No files were deleted to recover.")")
        }
    }

    public func addChildProject(parentPath: String, path: String, name: String, create: Bool) async throws -> (space: Space, created: Bool) {
        try await withProjectDirectoryAccess {
            try await addChildProjectDirectory(parentPath: parentPath, path: path, name: name, create: create)
        }
    }

    private func addChildProjectDirectory(parentPath: String, path: String, name: String, create: Bool) async throws -> (space: Space, created: Bool) {
        let spaces = state.spaces
        let prepared = try await Task.detached(priority: .userInitiated) {
            let directory = try ChildProjectDirectory.prepare(parentPath: parentPath, path: path, name: name, create: create)
            let parent = URL(fileURLWithPath: (parentPath as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
            let parentID = spaces.first {
                !$0.hidden && URL(fileURLWithPath: ($0.path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path == parent
            }?.id
            return (directory, parentID)
        }.value
        let directory = prepared.0
        let folderName = URL(fileURLWithPath: directory.path).lastPathComponent
        let displayName = !directory.createdDirectory && name.caseInsensitiveCompare(URL(fileURLWithPath: path).lastPathComponent) == .orderedSame ? folderName : name
        do {
            let result = try await registerProjectDirectory(path: directory.path, name: displayName)
            if result.created, let parentID = prepared.1 {
                return (try await editProject(result.space.id, edit: ProjectEdit(parentProjectID: parentID.rawValue)), true)
            }
            return result
        }
        catch {
            if directory.createdDirectory {
                throw ProjectFileError("registration_failed", "Created \(directory.path), but registration failed: \(error). Select Existing folder to retry. The folder was left in place.")
            }
            throw error
        }
    }

    /// Moves a space to sit just before `target`, or last when `target` is nil: the order the
    /// sidebar's project tree draws its projects in.
    /// This Mac's own app's change to a space (`RemoteRequest.spaceAction`).
    func performSpaceAction(_ action: RemoteSpaceAction, on spaceID: SpaceID) async throws {
        // One queued step, so a change made meanwhile (a rename, Locate Folder…) is not written back over.
        func updating(_ change: @escaping @Sendable (inout Space) -> Void) async throws {
            try await mutateStateOffQueue { state in
                guard let index = state.spaces.firstIndex(where: { $0.id == spaceID }) else {
                    throw SessionServerError.noSuchSpace(spaceID)
                }
                change(&state.spaces[index])
            }
        }
        switch action {
        case .rename(let name): _ = try await editProject(spaceID, edit: ProjectEdit(name: name))
        case .setWorktreeBase(let base): try await updating { $0.worktreeBase = base }
        case .setSidebarHidden(let hidden): try await updating { $0.sidebarHidden = hidden }
        case .move(let before): try await moveSpace(spaceID, before: before)
        case .delete: try await deleteSpace(spaceID)
        case .relocate(let path): try await relocateSpaceStoppingThreads(spaceID, to: path)
        }
    }

    /// A paired device's rename, Hide from Sidebar, reorder or Remove of a space (`RemoteRequest.spaceLifecycle`), as the
    /// sidebar's menu does on this Mac. It acts on a space the host shows a device (never a reserved one), and a `move`
    /// target must be one too. Never touches a folder.
    func performSpaceLifecycle(_ action: RemoteSpaceLifecycle, on spaceID: SpaceID) async throws {
        let shown = await enqueueValue { Set(self.store.state.spaces.filter { !$0.hidden }.map(\.id)) }
        func requireShown(_ id: SpaceID) throws {
            guard shown.contains(id) else { throw ProjectFileError("no_such_space", "That space isn't on this host.") }
        }
        try requireShown(spaceID)
        switch action {
        case .rename(let name): try await performSpaceAction(.rename(name: name), on: spaceID)
        case .setSidebarHidden(let hidden):
            // Eligibility and the write are one queued step that sets only `sidebarHidden`.
            try await mutateStateOffQueue { state in
                guard let index = state.spaces.firstIndex(where: { $0.id == spaceID && !$0.hidden }) else {
                    throw ProjectFileError("no_such_space", "That space isn't on this host.")
                }
                state.spaces[index].sidebarHidden = hidden
            }
        case .move(let before):
            if let before { try requireShown(before) }
            try await performSpaceAction(.move(before: before), on: spaceID)
        case .remove: try await performSpaceAction(.delete, on: spaceID)
        }
    }

    /// Locate Folder… for this Mac's app (`ShepherdViewModel.relocateSpace`): the threads
    /// inside the old folder stop, the space moves, and their conversations follow. Starting them
    /// again is the caller's.
    func relocateSpaceStoppingThreads(_ spaceID: SpaceID, to path: String) async throws {
        let state = await enqueueValue { self.store.state }
        guard let old = state.spaces.first(where: { $0.id == spaceID })?.path else { throw SessionServerError.noSuchSpace(spaceID) }
        let target = Self.canonicalFolder(path)
        // The folder it already has: no thread stops for that.
        guard target != Self.canonicalFolder(old) else { return }
        let moving = state.agents.compactMap { agent -> (session: String, from: String, to: String, live: SessionID?, kestrel: Bool)? in
            guard let pane = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: agent.paneID ?? PaneID()),
                  let to = Self.relocated(pane.cwd, from: old, to: target) else { return nil }
            return (agent.effectivePiSessionID, pane.cwd, to, pane.sessionID, agent.engine == .kestrel)
        }
        // A Kestrel thread's conversation is kept by its folder too: Kestrel copies it for the new one.
        let kestrel = kestrelEngine
        if let first = state.agents.first(where: { agent in agent.engine == .kestrel && moving.contains { $0.session == agent.effectivePiSessionID } }),
           kestrel == nil {
            throw ProjectFileError("unsupported", "“\(first.name)” runs on Kestrel, which this Shepherd doesn't have. Nothing was moved.")
        }
        // A pi still running would write to the conversation being moved.
        let deadline = ContinuousClock.now + .seconds(10)
        for thread in moving {
            guard let session = thread.live, await sessionInfo(sessionID: session)?.isAlive == true else { continue }
            await stopKeepingAgent(sessionID: session)
            while await sessionInfo(sessionID: session)?.isAlive == true {
                guard ContinuousClock.now < deadline else { throw ProjectFileError("busy", "A thread did not stop. Nothing was moved.") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        _ = try await relocateSpace(spaceID, to: path)
        let root = pi.sessionsRoot
        await Task.detached(priority: .userInitiated) {
            for thread in moving {
                if thread.kestrel, let kestrel {
                    do { try KestrelSessionFile.copy(engine: kestrel, sessionID: thread.session, cwd: thread.from, to: thread.to, move: true) }
                    catch { ShepherdLog.info("couldn't move Kestrel session \(thread.session) to \(thread.to): \(error)") }
                } else {
                    PiSessionFile.relocate(sessionID: thread.session, from: thread.from, to: thread.to, sessionsRoot: root)
                }
            }
        }.value
    }

    public func moveSpace(_ spaceID: SpaceID, before target: SpaceID?) async throws {
        try await mutateStateOffQueue { state in
            let spaces = state.spaces
            guard spaces.contains(where: { $0.id == spaceID }) else { throw SessionServerError.noSuchSpace(spaceID) }
            if let target, !spaces.contains(where: { $0.id == target }) { throw SessionServerError.noSuchSpace(target) }
            guard let moved = spaces.moving(spaceID, before: target), moved != spaces else { return }
            state.spaces = moved
        }
    }

    /// Remove a space with everything that lives in it: its agents, their
    /// layouts and utility tabs, and every session
    /// running in any of them. Spaces nested by path are separate entities
    /// and are untouched — they simply stop rendering as children.
    public func deleteSpace(_ spaceID: SpaceID) async throws {
        try await enqueue {
            guard self.store.state.spaces.contains(where: { $0.id == spaceID }) else {
                throw SessionServerError.noSuchSpace(spaceID)
            }
            let doomedAgents = Set(self.store.state.agents.filter { $0.spaceID == spaceID }.map(\.id))
            let doomedTabs = self.store.state.tabs.filter { tab in
                tab.spaceID == spaceID
                    || tab.inspectorFor.map(doomedAgents.contains) == true
            }
            let sessions = Set(doomedTabs.flatMap { $0.layout.leaves.compactMap(\.sessionID) })

            // Persist the final state before terminating anything, matching
            // deleteAgent: a failed write must not leave orphaned kills.
            let doomedTabIDs = Set(doomedTabs.map(\.id))
            try self.mutateState {
                $0.spaces.removeAll { $0.id == spaceID }
                for index in $0.spaces.indices where $0.spaces[index].parentID == spaceID {
                    $0.spaces[index].parentID = nil
                    $0.spaces[index].parentIsExplicit = true
                }
                $0.agents.removeAll { doomedAgents.contains($0.id) }
                $0.tabs.removeAll { doomedTabIDs.contains($0.id) }
                for i in $0.automations.indices where $0.automations[i].agentID.map(doomedAgents.contains) == true {
                    $0.automations[i].agentID = nil
                }
                // Designs outlive their agents (and their space): opening one starts a fresh agent.
                for i in $0.designs.indices where $0.designs[i].agentID.map(doomedAgents.contains) == true {
                    $0.designs[i].agentID = nil
                }
            }
            for sessionID in sessions {
                self.killSessionOnQueue(sessionID)
            }
        }
    }

    /// A folder as Locate Folder… compares it.
    public nonisolated static func canonicalFolder(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// `path` moved from under `old` to under `new`; nil when it is not inside `old`.
    public nonisolated static func relocated(_ path: String, from old: String, to new: String) -> String? {
        let standard = (path as NSString).standardizingPath, old = (old as NSString).standardizingPath
        if standard == old { return new }
        return standard.hasPrefix(old + "/") ? new + standard.dropFirst(old.count) : nil
    }

    /// Points a space whose folder moved at `path`, an existing directory no other space holds.
    /// Everything recorded inside its old folder follows: spaces registered there, its threads'
    /// and terminals' folders, worktree paths and automations. Never touches files; the caller
    /// stops the threads first and moves their conversations.
    public func relocateSpace(_ spaceID: SpaceID, to path: String) async throws -> Space {
        let canonical = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        guard canonical.hasPrefix("/"), FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ProjectFileError("invalid_path", "Choose an existing folder.")
        }
        return try await enqueue {
            guard let space = self.store.state.spaces.first(where: { $0.id == spaceID && !$0.hidden }) else {
                throw SessionServerError.noSuchSpace(spaceID)
            }
            let old = space.path
            func moved(_ path: String) -> String? { Self.relocated(path, from: old, to: canonical) }
            let affected = Set(self.store.state.spaces.filter { !$0.hidden && moved($0.path) != nil }.map(\.id))
            guard !self.store.state.spaces.contains(where: { !affected.contains($0.id) && ($0.path as NSString).standardizingPath == canonical }) else {
                throw ProjectFileError("destination_registered", "Another space already uses that folder.")
            }
            try self.mutateState { state in
                for index in state.spaces.indices where affected.contains(state.spaces[index].id) {
                    state.spaces[index].path = moved(state.spaces[index].path)!
                }
                for index in state.tabs.indices {
                    for leaf in state.tabs[index].layout.leaves {
                        guard let cwd = moved(leaf.cwd) else { continue }
                        state.tabs[index].layout = state.tabs[index].layout.updatingLeaf(leaf.id) { $0.cwd = cwd }
                    }
                }
                for index in state.agents.indices {
                    if let path = state.agents[index].worktreePath.flatMap(moved) { state.agents[index].worktreePath = path }
                }
                for index in state.automations.indices {
                    if let cwd = moved(state.automations[index].cwd) { state.automations[index].cwd = cwd }
                }
            }
            return self.store.state.spaces.first { $0.id == spaceID }!
        }
    }

    public func updateSpace(_ space: Space) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.spaces.firstIndex(where: { $0.id == space.id }) else {
                throw SessionServerError.noSuchSpace(space.id)
            }
            state.spaces[index] = space
        }
    }

    public func updateTab(_ tab: ShepherdCore.Tab) async throws {
        try await enqueue {
            guard let index = self.store.state.tabs.firstIndex(where: { $0.id == tab.id }) else {
                throw SessionServerError.noSuchTab(tab.id)
            }
            try self.mutateState { $0.tabs[index] = tab }
        }
    }

    public func addAgent(_ agent: Agent) async throws {
        try await mutateStateOffQueue { state in
            try self.validateProjectAgentCreation(agent)
            try self.validateExecutionAgentCreation(agent)
            guard !state.agents.contains(where: { $0.id == agent.id }) else {
                throw SessionServerError.conflict("agent \(agent.id) already exists")
            }
            guard state.spaces.contains(where: { $0.id == agent.spaceID }) else {
                throw SessionServerError.noSuchSpace(agent.spaceID)
            }
            guard state.tabs.contains(where: { $0.id == agent.tabID }) else {
                throw SessionServerError.noSuchTab(agent.tabID)
            }
            state.agents.append(agent)
        }
    }

    /// Add a top-level agent and its private layout atomically. This prevents
    /// observers from seeing an orphan tab and gives the GUI one canonical
    /// snapshot to adopt instead of racing two mutation broadcasts.
    public func addAgent(_ agent: Agent, withTab tab: ShepherdCore.Tab) async throws {
        try await addAgent(agent, withTab: tab, authorized: { _ in true })
    }

    /// Adds a top-level agent only while the request's host-local authority still holds in this state commit.
    func addAgent(_ agent: Agent, withTab tab: ShepherdCore.Tab,
                  authorized: @escaping @Sendable (ShepherdState) -> Bool) async throws {
        try await mutateStateOffQueue { state in
            guard authorized(state) else {
                throw AgentStartFailure(message: "The Orchestrator assignment changed before its worker was created.")
            }
            try self.validateProjectAgentCreation(agent)
            try self.validateExecutionAgentCreation(agent, tab: tab)
            guard !state.agents.contains(where: { $0.id == agent.id }) else {
                throw SessionServerError.conflict("agent \(agent.id) already exists")
            }
            guard !state.tabs.contains(where: { $0.id == tab.id }) else {
                throw SessionServerError.conflict("tab \(tab.id) already exists")
            }
            guard state.spaces.contains(where: { $0.id == agent.spaceID }) else {
                throw SessionServerError.noSuchSpace(agent.spaceID)
            }
            guard agent.tabID == tab.id else {
                throw SessionServerError.conflict("agent \(agent.id) does not reference tab \(tab.id)")
            }
            guard agent.spaceID == tab.spaceID else {
                throw SessionServerError.conflict("agent and tab belong to different spaces")
            }
            state.tabs.append(tab)
            state.agents.append(agent)
        }
    }

    public func updateAgent(_ agent: Agent) async throws {
        try await enqueue {
            guard let index = self.store.state.agents.firstIndex(where: { $0.id == agent.id }) else {
                throw SessionServerError.noSuchAgent(agent.id)
            }
            try self.mutateState { $0.agents[index] = agent }
        }
    }

    /// Record the branch and changed-file count the app read from an agent's checkout. Live
    /// state, like a status: broadcast at once (remote clients draw it in their headers), never
    /// validated or written on its own, and a no-op when nothing changed.
    public func setAgentCheckout(_ agentID: AgentID, _ checkout: AgentCheckout?, directory: String? = nil) async {
        await setAgentCheckouts([agentID], checkout, directory: directory)
    }

    /// One shared checkout read publishes once. Membership and directory authority are checked
    /// here, not in the app's earlier snapshot, so moved/deleted agents never receive stale data.
    /// A worktree whose branch changed outside Shepherd (an agent or a terminal ran `git switch`)
    /// has it recorded for every thread in it, persisted, so labels and pull request links follow.
    public func setAgentCheckouts(_ agentIDs: [AgentID], _ checkout: AgentCheckout?, directory: String? = nil) async {
        await enqueueValue {
            let members = Set(agentIDs)
            let layouts = Dictionary(self.store.state.tabs.map { ($0.id, $0.layout) }, uniquingKeysWith: { first, _ in first })
            let switched = checkout.map(\.branch).flatMap { Self.looksDetached($0) ? nil : $0 }
            func renamed(_ agent: Agent) -> Bool { switched != nil && agent.worktreeBranch != nil && agent.worktreeBranch != switched }
            let indices = self.store.state.agents.indices.filter { index in
                let agent = self.store.state.agents[index]
                guard members.contains(agent.id), agent.checkout != checkout || renamed(agent) else { return false }
                if let directory {
                    let layout = layouts[agent.tabID]
                    let cwd = layout?.leaves.first { $0.agentID == agent.id }?.cwd ?? agent.worktreePath ?? layout?.firstLeaf.cwd
                    guard let cwd,
                          URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath).standardized.path == directory else { return false }
                }
                return true
            }
            guard !indices.isEmpty else { return }
            if let switched, indices.contains(where: { renamed(self.store.state.agents[$0]) }),
               (try? self.mutateState({ state in
                   for index in indices {
                       state.agents[index].checkout = checkout
                       if let recorded = state.agents[index].worktreeBranch {
                           if state.agents[index].worktreeOriginalBranch == nil { state.agents[index].worktreeOriginalBranch = recorded }
                           state.agents[index].worktreeBranch = switched
                       }
                   }
               })) != nil { return }
            self.store.updateLive { state in
                for index in indices { state.agents[index].checkout = checkout }
            }
            let committedState = self.store.state
            self.scheduleCheckoutState()
            self.hopToMain { [weak self] in self?.onStateChanged?(committedState) }
        }
    }

    /// `CheckoutStatus` reads a detached HEAD as its short commit: no branch to record.
    // ponytail: a branch literally named like a 7-digit hex commit is never recorded.
    nonisolated static func looksDetached(_ branch: String) -> Bool {
        branch.count == 7 && branch.allSatisfy(\.isHexDigit)
    }

    /// Persist a hand-entered agent title without replacing the rest of the
    /// agent snapshot that may have changed since the UI rendered it.
    public func renameAgent(_ agentID: AgentID, to name: String) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, state.agents[index].name != trimmed else { return }
            state.agents[index].name = trimmed
            state.agents[index].nameIsFinal = true
        }
    }

    /// The branch card's Rename branch…, Switch branch… and Change base…: what Shepherd records for
    /// a worktree agent's branch and base, so the branch card and Delete Worktree act on the branch
    /// the worktree is really on. Only a worktree agent has them; nil leaves a field as it is.
    /// `baseCommit` is the commit a new checkout actually started from, recorded once when it is made.
    public func setAgentWorktree(_ agentID: AgentID, branch: String? = nil, base: String? = nil, baseCommit: String? = nil) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            guard state.agents[index].worktreeBranch != nil else { throw SessionServerError.conflict("Not a worktree thread") }
            if let branch = branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
                state.agents[index].worktreeBranch = branch
                // The person's rename or switch: Delete removes this branch, even when the host's
                // checkout refresh saw it first and kept the old name as Shepherd's own.
                state.agents[index].worktreeOriginalBranch = nil
            }
            if let base = base?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
                state.agents[index].worktreeBase = base
            }
            if let baseCommit, GitWorktree.isCommitOID(baseCommit) {
                state.agents[index].worktreeBaseCommit = baseCommit
            }
        }
    }

    /// A person opened the agent's completion `upTo` on some device: Done drops it everywhere.
    /// Only raises what was seen, and never past the agent's latest completion.
    public func markCompletionSeen(_ agentID: AgentID, upTo: Double) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            let agent = state.agents[index]
            let seen = min(upTo, agent.completedAt ?? upTo)
            guard seen > (agent.seenCompletedAt ?? -.infinity) else { return }
            state.agents[index].seenCompletedAt = seen
        }
    }

    /// Mutes or unmutes the thread's pushes on this host, for every phone (`RemoteAgentAction.mutePushes`).
    public func setPushMuted(_ agentID: AgentID, muted: Bool) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            state.agents[index].pushMuted = muted
        }
    }

    /// Puts the thread in a group, or takes it out with nil (`RemoteAgentAction.setGroup`, `agent_group`). The name is trimmed; a blank
    /// one is refused. Kept whether or not Thread groups is on, so turning it off and on again loses nothing.
    public func setThreadGroup(_ agentID: AgentID, _ group: ThreadGroup?) async throws {
        var group = group
        if let name = group?.name.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !name.isEmpty, !(group?.id.isEmpty ?? true) else { throw SessionServerError.conflict("A group needs a name.") }
            group?.name = String(name.prefix(80))
        }
        try await mutateStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            state.agents[index].group = group
        }
    }

    public func reorderAgent(_ agentID: AgentID, onto target: AgentID) async throws {
        try await mutateStateOffQueue { state in
            let agents = state.agents
            guard let from = agents.firstIndex(where: { $0.id == agentID }),
                  let to = agents.firstIndex(where: { $0.id == target }),
                  agents[from].spaceID == agents[to].spaceID else {
                throw SessionServerError.conflict("Agents must belong to the same space")
            }
            guard from != to, let moved = agents.moving(agentID, before: target) else { return }
            state.agents = moved
        }
    }

    // MARK: - Automations (server queue)

    /// Delete the saved unscoped watcher and, once it is gone, its dedicated thread: without the
    /// automation the thread would fall into the ordinary thread lists. Only a thread in the
    /// reserved Automations space goes; any other linked thread is someone's own and stays.
    /// Recheck the link and actual pi settlement on the queue: an old event cannot delete a new run.
    /// Paused/held follow-ups still belong to this run even though they won't drain yet.
    func scheduleAutomationCleanup(agentID: AgentID) {
        guard let thread = rpcThread(forAgent: agentID) else { return }
        let ids = store.state.automations.filter {
            $0.projectID == nil && $0.deleteAfterRun && $0.agentID == agentID
        }.map(\.id)
        guard !ids.isEmpty else { return }
        queue.async { [weak self, weak thread] in
            guard let self, let thread, self.rpcThread(forAgent: agentID) === thread,
                  thread.actualTurnSettled, !thread.piBusy, !thread.continuesAfterSettle, thread.items.isEmpty,
                  !thread.stopRequested, thread.dialogs.isEmpty, thread.goal?.isActive != true,
                  thread.goal?.state != .needsYou, !self.isWaitingOnHelpers(agentID),
                  self.store.state.agents.first(where: { $0.id == agentID })?.status != .blocked else { return }
            var removed = false
            do {
                try self.mutateState { state in
                    let count = state.automations.count
                    state.automations.removeAll {
                        ids.contains($0.id) && $0.agentID == agentID && $0.deleteAfterRun && $0.projectID == nil
                    }
                    removed = state.automations.count != count
                }
            } catch {
                ShepherdLog.warning("automation cleanup failed: \(error)")
                return
            }
            let state = self.store.state
            guard removed, let agent = state.agents.first(where: { $0.id == agentID }),
                  state.spaces.contains(where: { $0.id == agent.spaceID && $0.holdsAutomations }),
                  !state.automations.contains(where: { $0.agentID == agentID }) else { return }
            Task {
                do { try await self.deleteAgent(agentID) } catch SessionServerError.noSuchAgent {
                } catch { ShepherdLog.warning("watcher thread cleanup failed: \(error)") }
            }
        }
    }

    /// Each automation's latest run while it is open, or ended unsettled with its agent kept (its
    /// pi stopped on its own, its thread stays), from any thread without waiting for the server
    /// queue: a state broadcast or awaited mutation is always reflected in it. The local
    /// GUI reads whether a run is live (`AutomationRun.isLive`) from it.
    public var openAutomationRuns: [AutomationID: AutomationRun] {
        runLog.openRuns
    }

    /// Why the run history can't be read (the file, the reason, how to fix it), or nil. No
    /// automation starts while it is set.
    public func automationRunHistoryProblem() async -> String? {
        await enqueueValue { self.runLog.recheck() }
    }

    /// The runs the host kept for an automation, oldest first; a run's agent only while it exists.
    public func automationRuns(_ automationID: AutomationID) async -> [AutomationRun] {
        await enqueueValue { self.runLog.runs(for: automationID, in: self.store.state) }
    }

    /// A run delivered to an existing thread (`.thread` destination) opens in the run log.
    public func openAutomationThreadRun(_ automationID: AutomationID, agentID: AgentID, trigger: String?, triggerURL: String?) async {
        await enqueueValue { self.runLog.openThreadRun(automationID, agentID: agentID, trigger: trigger, triggerURL: triggerURL) }
    }

    /// A triggered run, or a launch run, that never started.
    public func recordAutomationFailure(_ automationID: AutomationID, trigger: String?, triggerURL: String?, message: String,
                                        startup: AutomationStartup? = nil) async {
        await enqueueValue {
            self.runLog.recordFailure(automationID, trigger: trigger, triggerURL: triggerURL, message: message, startup: startup)
            // No thread to fail: the automation itself is what the push names (and opens).
            guard let automation = self.store.state.automations.first(where: { $0.id == automationID }),
                  let id = UUID(uuidString: automationID.rawValue) else { return }
            self.pushNotifications.send(agentID: AgentID(rawValue: id.uuidString.lowercased()), kind: .error, title: automation.name,
                                        preview: message, group: "automation:\(automationID.rawValue)", subtitle: "Loop failed",
                                        tracksThread: false)
        }
    }

    /// The user opened a run's thread: its runs lose their unread dot.
    public func markAutomationRunsRead(agentID: AgentID) async {
        await enqueueValue { self.runLog.markRead(agentID: agentID) }
    }

    public func addAutomation(_ automation: Automation) async throws {
        try await enqueue {
            guard automation.projectID == nil else { throw Self.projectAutomationScopeError }
            guard !self.store.state.automations.contains(where: { LoopStore.sharesFolder($0.id, automation.id) }) else {
                throw SessionServerError.conflict("automation \(automation.id) already exists")
            }
            try self.mutateState { $0.automations.append(automation) }
        }
    }

    public func updateAutomation(_ automation: Automation) async throws {
        try await enqueue {
            guard let index = self.store.state.automations.firstIndex(where: { $0.id == automation.id }) else {
                throw SessionServerError.noSuchAutomation(automation.id)
            }
            guard self.store.state.automations[index].projectID == nil, automation.projectID == nil else {
                throw Self.projectAutomationScopeError
            }
            try self.mutateState { $0.automations[index] = automation }
        }
    }

    /// Remove the saved automation only; a running agent keeps running and
    /// stays in the sidebar as an ordinary agent.
    public func removeAutomation(_ automationID: AutomationID) async throws {
        try await enqueue {
            guard self.store.state.automations.first(where: { $0.id == automationID })?.projectID == nil else {
                throw Self.projectAutomationScopeError
            }
            guard self.store.state.automations.contains(where: { $0.id == automationID }) else {
                throw SessionServerError.noSuchAutomation(automationID)
            }
            self.stopPendingAutomationWork(automationID)
            try self.mutateState { $0.automations.removeAll { $0.id == automationID } }
            // A Goal loop's cycles, journal, readings and inbox go with it.
            self.loopStore.remove(automationID)
        }
    }

    /// Delete a top-level agent in one server queue turn: remove the agent and
    /// its private layout together, then terminate every process in its
    /// layout. The GUI never observes the invalid intermediate state where
    /// only one side of that relationship exists.
    public func deleteAgent(_ agentID: AgentID) async throws {
        try await deleteAgent(agentID, retirement: nil)
    }

    /// A checkpoint exists only while the host has something to recover. Inspect
    /// the directory off-queue, then fence the answer at the state mutation.
    func checkAutomaticRetirement(_ retirement: AutomaticRetirement) async throws -> UInt64 {
        let id = retirement.agent.id
        let (file, revision) = await enqueueValue { (self.agentRecovery.file(for: id), self.agentRecovery.revision(for: id)) }
        do {
            try await Task.detached {
                try AgentRecoveryStore.verifyAbsent(file)
                try retirement.checkout?.validate()
            }.value
        } catch { throw OrchestratorRefusal("Cannot verify an empty queue and unchanged checkout. Thread kept.") }
        return revision
    }

    private func checkoutHasOtherSession(_ path: String, except own: SessionID?) -> Bool {
        let root = PiHome.canonical(path)
        return sessions.contains { id, session in
            guard id != own, session.isAlive else { return false }
            let cwd = PiHome.canonical(session.info.cwd)
            return cwd == root || cwd.hasPrefix(root + "/")
        }
    }

    func verifyNoCheckoutSessions(_ path: String) async throws {
        if await enqueueValue({ self.checkoutHasOtherSession(path, except: nil) }) {
            throw OrchestratorRefusal("Another session uses the checkout.")
        }
    }

    func deleteAgent(_ agentID: AgentID, retirement: AutomaticRetirement?, revision: UInt64? = nil,
                     checkedTabs: [Tab]? = nil) async throws {
        let deleted = state.agents.first { $0.id == agentID }
        let (_, sweep) = try await deleteAgent(agentID, closingDispatch: nil, retirement: retirement,
                                                revision: revision, checkedTabs: checkedTabs)
        // A Kestrel thread's launch wrote its instructions beside its conversation (`KestrelLaunch.command`): they go with it. Its
        // conversation stays where Kestrel keeps it, as a pi thread's session file does.
        if let deleted, let home = adapterHome(of: deleted.engine) ?? (deleted.engine == .kestrel ? kestrelEngine?.home : nil) {
            let sessionID = deleted.effectivePiSessionID
            await Task.detached { KestrelSessionFile.removeLaunchFiles(sessionID: sessionID, home: home) }.value
        } else if let deleted, deleted.engine == .claude, let claude = harnesses[.claude] as? ClaudeHarness {
            await Task.detached { claude.removeLaunchFiles(sessionID: deleted.effectivePiSessionID) }.value
        }
        // Its side chats (`/btw`) go with it: no list holds them to reach otherwise.
        for sideChat in state.agents where retirement == nil && sideChat.sideChatOf == agentID {
            do { try await deleteAgent(sideChat.id) } catch SessionServerError.noSuchAgent {}
        }
        _ = await sweep?.value
    }

    private func deleteAgent(_ agentID: AgentID, closingDispatch: UUID?, retirement: AutomaticRetirement? = nil,
                             revision: UInt64? = nil, checkedTabs: [Tab]? = nil) async throws
        -> (Set<SessionID>, Task<ThreadProcessSweep.Report, Never>?) {
        try await enqueue {
            guard let agent = self.store.state.agents.first(where: { $0.id == agentID }) else {
                throw SessionServerError.noSuchAgent(agentID)
            }
            // Peer claims and checkout validation can both predate a failed write.
            // Revalidate on the state-owning queue in the same turn as removal.
            guard self.pendingReports[agentID] == nil else { throw OrchestratorRefusal("Saving review reports. Retry closing shortly.") }
            guard !self.store.state.agents.contains(where: { $0.orchestrator?.work(of: agentID)?.reviewProtected == true }) else {
                throw OrchestratorReports.unavailable
            }
            if let retirement {
                let thread = self.rpcThread(forAgent: agentID)
                guard let revision, self.agentRecovery.stillAbsent(agentID, at: revision),
                      self.store.state.tabs == checkedTabs, retirement.matches(agent, state: self.store.state),
                      thread?.canRetireAutomatically != false, self.unboundStarts[agentID] == nil,
                      !self.movingThreads.contains(agentID), !self.handingOff.contains(agentID),
                      self.harnessSwitches[agentID] == nil, self.askedWithoutPi[agentID] == nil,
                      self.waitingForPi[agentID]?.isEmpty != false,
                      !self.peerDeliveries.values.contains(where: { $0.agentID == agentID }),
                      !self.keptStarts.contains(where: { !$0.value.openingPrompts.isEmpty && self.agentID(forSession: $0.key) == agentID })
                else { throw OrchestratorRefusal("The work changed or is active. Its thread was kept.") }
                if let checkout = retirement.checkout,
                   self.checkoutHasOtherSession(checkout.path, except: thread?.session.id) {
                    throw OrchestratorRefusal("Another session uses the checkout.")
                }
            }
            if let closingDispatch {
                let thread = self.rpcThread(forAgent: agentID)
                // A cancelled pi can retain its last busy flag and queue after being killed.
                // Keep the normal checks if the person has since restarted the thread.
                let discardsQueue = self.fleet?.dispatch.inbound[closingDispatch]?.record.state == .cancelled
                    && thread.map { !$0.session.isAlive || self.startRecords[$0.session.id]?.stop == .requested } == true
                guard agent.dispatchedFrom?.dispatchID == closingDispatch, agent.movedTo == nil,
                      discardsQueue || (agent.status != .working && agent.status != .blocked
                          && thread?.piBusy != true && thread?.items.isEmpty != false) else {
                    throw FleetDispatchRefusal(code: "not_settled", message: "The thread is active, has queued work, or has moved. It was not closed.")
                }
            }
            guard let tab = self.store.state.tabs.first(where: { $0.id == agent.tabID }) else {
                throw SessionServerError.noSuchTab(agent.tabID)
            }

            // The agent's own layout plus its inspector tab (if any) die
            // together — an inspector without its agent is meaningless.
            let doomedTabs = self.store.state.tabs.filter {
                $0.id == agent.tabID || $0.inspectorFor == agentID
            }
            let layoutSessions = Set(doomedTabs.flatMap { $0.layout.leaves.compactMap(\.sessionID) })

            // Persist the valid final state before terminating anything. If
            // persistence fails, the user's processes and workspace remain
            // untouched rather than becoming an unrecorded partial deletion.
            let doomedTabIDs = Set(doomedTabs.map(\.id))
            // A thread that is closed sends nothing more: its dispatches end, and a dispatched thread's ends too.
            self.fleet?.dispatch.cancelDispatches(ownedBy: agentID)
            self.fleet?.dispatch.agentRemoved(agentID)
            self.fleetCommandAgents.set(agentID, false)
            try self.mutateState {
                $0.agents.removeAll { $0.id == agentID }
                $0.tabs.removeAll { doomedTabIDs.contains($0.id) }
                // The automation outlives its run; it just stops running.
                for i in $0.automations.indices where $0.automations[i].agentID == agentID {
                    $0.automations[i].agentID = nil
                }
                // The design stays; opening it starts a fresh agent.
                for i in $0.designs.indices where $0.designs[i].agentID == agentID {
                    $0.designs[i].agentID = nil
                }
            }

            // Nothing will come for it now: a message waiting for its pi goes with it.
            self.waitingForPi[agentID] = nil
            self.askedWithoutPi[agentID] = nil
            self.unboundStarts[agentID] = nil
            self.stagedModelPicks[agentID] = nil
            var tracked = Set<OwnedProcessTree.Birth>()
            for sessionID in layoutSessions {
                // A stopped pi's session is already retired; its kept start (and the opening
                // prompt it holds) goes with the agent.
                self.keptStarts.removeValue(forKey: sessionID)
                self.killSessionOnQueue(sessionID)
                if closingDispatch != nil, let session = self.sessions[sessionID] {
                    if session.isAlive { session.signalProcessGroup(SIGKILL) }
                    if let rpc = session.thread?.session { tracked.formUnion(rpc.trackedProcessBirths) }
                }
            }
            return (layoutSessions, self.sweepThreadProcesses(agentID, tracked: tracked, forget: true))
        }
    }

    /// Server queue: what waits in a thread's queue (`FleetDispatchHost.queuedMessages`). One whose pi isn't serving it holds what
    /// its recovery checkpoint does.
    private func fleetQueuedMessages(_ agentID: AgentID) -> FleetQueuedMessages {
        let thread = rpcThread(forAgent: agentID).flatMap { $0.session.isAlive ? $0 : nil }
        if let thread, !thread.restoringRecovery || thread.recoveryAtLaunch == nil {
            // Held while pi starts: the first begins a turn once pi serves, and the rest queue behind it.
            let held = thread.unreadOpeningPrompts.count
            let starts = held > 0 && thread.bootstrapFailure == nil
            let onItsWay = thread.awaitingSaveRetry || thread.dispatches.contains(where: { $0.expectsMessage })
                || thread.recoveryPreparations.values.contains(where: { $0.operation != nil })
            // A turn's start reaches the status a moment later. A run pi went quiet in didn't just begin, and holds no move.
            let status = store.state.agents.first(where: { $0.id == agentID })?.status
            let begun = thread.running && status != .working && status != .blocked && thread.lastEventAt.duration(to: .now) < .seconds(30)
            return FleetQueuedMessages(
                count: thread.items.count + (starts ? held - 1 : held),
                waits: thread.paused || thread.items.contains(where: { $0.entry.held }) || (held > 0 && !starts),
                starting: starts || onItsWay || begun)
        }
        let saved = try? agentRecovery.checkpoint(for: agentID)
        // What no pi has taken yet, which no checkpoint need hold. A kept start's prompts may be in one too: each counts once.
        let kept = keptStarts.filter { self.agentID(forSession: $0.key) == agentID }.flatMap(\.value.openingPrompts)
        let unsent = waitingForPi[agentID, default: []] + kept
        let ids = Set(((saved?.items ?? []) + (saved?.pending ?? []) + unsent).map(\.entry.id))
        guard !ids.isEmpty else { return FleetQueuedMessages() }
        // `waits`, not `starting`: a move starts no pi, so one that waited for these would wait forever.
        return FleetQueuedMessages(count: ids.count, waits: thread == nil || saved?.paused == true || !unsent.isEmpty)
    }

    /// Server queue: a move to another Mac handed the thread over. Writes its tombstone (`Agent.movedTo`), which nothing starts again, closes
    /// its terminals and its pi's session, and keeps the thread's own layout, so the thread has its place back when it returns. One saved
    /// step: false, with nothing changed, when the workspace can't be saved.
    func fleetTombstone(_ agentID: AgentID, _ moved: MovedTo) -> Bool {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), agent.movedTo == nil,
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }) else { return false }
        let others = tab.layout.leaves.filter { $0.id != agent.paneID }
        var layout = tab.layout
        for leaf in others { layout = layout.closing(pane: leaf.id) ?? layout }
        let inspectors = store.state.tabs.filter { $0.inspectorFor == agentID }
        let inspectorIDs = Set(inspectors.map(\.id))
        let threadSession = agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.sessionID }
        let sessions = others.compactMap(\.sessionID) + inspectors.flatMap { $0.layout.leaves.compactMap(\.sessionID) } + [threadSession].compactMap { $0 }
        do {
            try mutateState { state in
                guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { return }
                state.agents[index].movedTo = moved
                state.agents[index].status = .idle
                state.agents[index].waitingOn = nil
                state.agents[index].waitingReason = nil
                if let tabIndex = state.tabs.firstIndex(where: { $0.id == tab.id }) {
                    state.tabs[tabIndex].layout = layout
                    if let paneID = agent.paneID { state.tabs[tabIndex].layout = layout.updatingLeaf(paneID) { $0.sessionID = nil } }
                }
                state.tabs.removeAll { inspectorIDs.contains($0.id) }
            }
        } catch {
            ShepherdLog.warning("couldn't save the tombstone of \(agentID): \(error)")
            return false
        }
        for session in sessions {
            keptStarts.removeValue(forKey: session)
            killSessionOnQueue(session)
        }
        stagedModelPicks[agentID] = nil
        return true
    }

    /// Server queue: takes the tombstone of `moveID` away, because the other Mac answered that it started no thread.
    func fleetUntombstone(_ agentID: AgentID, moveID: UUID) -> Bool {
        guard store.state.agents.first(where: { $0.id == agentID })?.movedTo?.moveID == moveID else { return false }
        do {
            try mutateState { state in
                if let index = state.agents.firstIndex(where: { $0.id == agentID }) { state.agents[index].movedTo = nil }
            }
            return true
        } catch {
            ShepherdLog.warning("couldn't take the tombstone of \(agentID) away: \(error)")
            return false
        }
    }

    // MARK: - Designs

    /// Makes a design: its folder with a new canvas.json titled with its name, then its record.
    /// A design belongs to no space. A system build's project must exist, and the design's agent
    /// when it names one.
    public func createDesign(_ design: Design) async throws -> DesignSnapshot {
        var design = design
        design.name = design.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !design.name.isEmpty else { throw SessionServerError.conflict("a design needs a name") }
        try await enqueue { try self.checkNewDesign(design) }
        let created = Date(timeIntervalSince1970: design.createdAt / 1000)
        let snapshot = try await designs.create(design.id, title: design.name, at: created)
        design.boardCount = snapshot.index.boards.count
        do {
            try await enqueue {
                try self.checkNewDesign(design)
                try self.mutateState { $0.designs.append(design) }
            }
        } catch {
            try? await designs.delete(design.id)
            throw error
        }
        return snapshot
    }

    private func checkNewDesign(_ design: Design) throws {
        guard !store.state.designs.contains(where: { $0.id == design.id }) else {
            throw SessionServerError.conflict("design \(design.id) already exists")
        }
        if let source = design.sourceSpaceID, !store.state.spaces.contains(where: { $0.id == source }) {
            throw SessionServerError.noSuchSpace(source)
        }
        if let agentID = design.agentID, !store.state.agents.contains(where: { $0.id == agentID }) {
            throw SessionServerError.noSuchAgent(agentID)
        }
    }

    /// Duplicate (DesignMenu): a new design with a new id and "<name> copy" (then "copy 2", …)
    /// for a name, holding a copy of the original's boards, project files, installed systems and
    /// uploads, drawn in the same system. Its versions, comments and agent stay with the
    /// original; the copy's agent starts when it is opened. It goes first in Recents.
    public func duplicateDesign(_ designID: DesignID) async throws -> Design {
        guard let original = state.designs.first(where: { $0.id == designID }), !original.buildsSystem else {
            throw SessionServerError.noSuchDesign(designID)
        }
        let name = DesignNaming.duplicateName(original.name, taken: state.designs.map(\.name))
        let now = Self.nowMilliseconds()
        var copy = Design(name: name, systemNamespace: original.systemNamespace, createdAt: now)
        let snapshot = try await designs.duplicateDesign(designID, as: copy.id, title: name)
        copy.boardCount = snapshot.index.boards.count
        do {
            try await enqueue {
                try self.checkNewDesign(copy)
                try self.mutateState { $0.designs.append(copy) }
            }
        } catch {
            try? await designs.delete(copy.id)
            throw error
        }
        return copy
    }

    /// Remove from Recents (DesignMenu in Recents): the design leaves the sidebar's Recents until
    /// it next changes. It stays on the Designs page.
    public func removeDesignFromRecents(_ designID: DesignID) async throws {
        try await enqueue {
            guard let index = self.store.state.designs.firstIndex(where: { $0.id == designID }) else {
                throw SessionServerError.noSuchDesign(designID)
            }
            let design = self.store.state.designs[index]
            guard design.inRecents else { return }
            let hidden = max(Self.nowMilliseconds(), design.lastActiveAt)
            try self.mutateState { $0.designs[index].recentsHiddenAt = hidden }
        }
    }

    /// Deletes a design, with Undo (DesignDeleted). At once, it leaves the workspace with the
    /// agents that drew it (their layouts too, and their processes stopped, the way Delete Agent
    /// does: a design's chat never becomes a thread), and its folder is set aside. For
    /// `designUndoWindow` the host holds all of it, and `undoDesignDeletion` puts it back where it
    /// was; then the folder is removed for good. Quitting within the window completes the
    /// deletion (state.json no longer lists it), and so does the next launch after a crash.
    /// With `undoable` false (a system build that Delete design system stops) it is gone at once.
    @discardableResult
    public func deleteDesign(_ designID: DesignID, undoable: Bool = true) async throws -> DesignDeletion {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        await enqueueValue { self.designFoldersMoving += 1 }
        var staged = false
        let deletion: DesignDeletion
        do {
            staged = try await designs.stageDeletion(designID)
            deletion = try await enqueue {
                let held = try self.holdDeletedDesign(designID)
                self.designFoldersMoving -= 1
                return held
            }
        } catch {
            if staged { try? await designs.unstageDeletion(designID) }
            await enqueueValue { self.designFoldersMoving -= 1 }
            throw error
        }
        if !undoable {
            await enqueueValue { self.releaseDesignDeletion(designID) }
            try? await designs.finishDeletion(designID)
        }
        return deletion
    }

    /// Server queue: takes a design and its agents out of the workspace, keeping them in
    /// `pendingDesignDeletions` until the undo window closes. The agents' layouts are kept with
    /// new pane ids and no sessions, so a stopped process's late exit never touches the restored
    /// layout, and a restored agent starts a fresh pi on its own session.
    private func holdDeletedDesign(_ designID: DesignID) throws -> DesignDeletion {
        let state = store.state
        guard let designIndex = state.designs.firstIndex(where: { $0.id == designID }) else {
            throw SessionServerError.noSuchDesign(designID)
        }
        let design = state.designs[designIndex]
        let drawers = Set(state.agents.filter { $0.designID == designID }.map(\.id))
        let drawerTabs = Set(state.agents.filter { drawers.contains($0.id) }.map(\.tabID))
        let doomedTabs = state.tabs.filter { drawerTabs.contains($0.id) || $0.inspectorFor.map(drawers.contains) == true }
        let doomedTabIDs = Set(doomedTabs.map(\.id))
        let sessions = Set(doomedTabs.flatMap { $0.layout.leaves.compactMap(\.sessionID) })

        var panes: [PaneID: PaneID] = [:]
        var keptTabs: [PendingDesignDeletion.Kept<Tab>] = []
        for (index, tab) in state.tabs.enumerated() where drawerTabs.contains(tab.id) {
            var kept = tab
            for leaf in tab.layout.leaves {
                let fresh = PaneID()
                panes[leaf.id] = fresh
                kept.layout = kept.layout.updatingLeaf(leaf.id) {
                    $0.id = fresh
                    $0.sessionID = nil
                }
            }
            keptTabs.append(.init(index: index, value: kept))
        }
        let keptAgents: [PendingDesignDeletion.Kept<Agent>] = state.agents.enumerated().compactMap { index, agent in
            guard drawers.contains(agent.id) else { return nil }
            var kept = agent
            kept.paneID = agent.paneID.map { panes[$0] ?? $0 }
            kept.status = .idle
            return .init(index: index, value: kept)
        }
        let until = Date().addingTimeInterval(designUndoWindow)
        let token = UUID()
        pendingDesignDeletions[designID] = PendingDesignDeletion(design: .init(index: designIndex, value: design), agents: keptAgents,
                                                                 tabs: keptTabs, sessions: sessions, token: token)
        do {
            try mutateState {
                $0.designs.removeAll { $0.id == designID }
                $0.agents.removeAll { drawers.contains($0.id) }
                $0.tabs.removeAll { doomedTabIDs.contains($0.id) }
                for i in $0.automations.indices where $0.automations[i].agentID.map(drawers.contains) == true {
                    $0.automations[i].agentID = nil
                }
                for i in $0.designs.indices where $0.designs[i].agentID.map(drawers.contains) == true {
                    $0.designs[i].agentID = nil
                }
            }
        } catch {
            pendingDesignDeletions[designID] = nil
            throw error
        }
        for sessionID in sessions {
            killSessionOnQueue(sessionID)
        }
        queue.asyncAfter(deadline: .now() + designUndoWindow) { [weak self] in
            self?.finishDesignDeletion(designID, token: token)
        }
        return DesignDeletion(designID: designID, name: design.name, undoUntil: until.timeIntervalSince1970 * 1000)
    }

    /// Server queue: the undo window closed on a deletion still held: its folder goes.
    private func finishDesignDeletion(_ designID: DesignID, token: UUID) {
        guard pendingDesignDeletions[designID]?.token == token else { return }
        releaseDesignDeletion(designID)
        let designs = self.designs
        Task { try? await designs.finishDeletion(designID) }
    }

    /// Server queue: a held deletion can no longer be undone, so its agents' turn records go.
    private func releaseDesignDeletion(_ designID: DesignID) {
        guard let pending = pendingDesignDeletions.removeValue(forKey: designID) else { return }
        changes.forget(Set(pending.agents.map(\.value.id)))
    }

    /// Undo (DesignDeleted): a design deleted within the undo window comes back as it was, where
    /// it was: its record, the agents that drew it and their layouts, and its folder. Its agents'
    /// stopped processes are waited out first, so a restored agent's pi (started fresh by the
    /// app, resuming its session) never meets the old one. Refused once the window has closed.
    public func undoDesignDeletion(_ designID: DesignID) async throws {
        let pending = try await enqueue { () throws -> PendingDesignDeletion in
            guard let pending = self.pendingDesignDeletions.removeValue(forKey: designID) else {
                throw SessionServerError.conflict("That design was deleted for good; it can't be restored.")
            }
            self.designFoldersMoving += 1
            return pending
        }
        await waitForSessionsToEnd(pending.sessions)
        do {
            try await designs.unstageDeletion(designID)
            try await enqueue {
                guard !self.store.state.designs.contains(where: { $0.id == designID }) else {
                    throw SessionServerError.conflict("design \(designID) already exists")
                }
                try self.mutateState { state in
                    for kept in pending.tabs.sorted(by: { $0.index < $1.index }) {
                        state.tabs.insert(kept.value, at: min(kept.index, state.tabs.count))
                    }
                    for kept in pending.agents.sorted(by: { $0.index < $1.index }) {
                        state.agents.insert(kept.value, at: min(kept.index, state.agents.count))
                    }
                    state.designs.insert(pending.design.value, at: min(pending.design.index, state.designs.count))
                }
                self.designFoldersMoving -= 1
            }
        } catch {
            // Held again, as it was, so its window still closes on time.
            _ = try? await designs.stageDeletion(designID)
            await enqueueValue {
                self.pendingDesignDeletions[designID] = pending
                self.designFoldersMoving -= 1
                self.queue.asyncAfter(deadline: .now() + self.designUndoWindow) { [weak self] in
                    self?.finishDesignDeletion(designID, token: pending.token)
                }
            }
            throw error
        }
    }

    /// The designs deleted within their undo window, by id.
    public func pendingDesignDeletionIDs() async -> Set<DesignID> {
        await enqueueValue { Set(self.pendingDesignDeletions.keys) }
    }

    /// Waits (off the queue) until none of `sessions` runs, or for as long as a stopped process
    /// can take to go (SIGKILL follows SIGTERM after 3 s).
    private func waitForSessionsToEnd(_ sessions: Set<SessionID>) async {
        guard !sessions.isEmpty else { return }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let running = await enqueueValue { sessions.contains { self.sessions[$0]?.isAlive == true } }
            if !running { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Internal storage and a private working folder for a thread with no user space.
    /// Keeping a backing space preserves existing state and remote-client layout contracts.
    public func standaloneThreadFolder(for agentID: AgentID) async throws -> (spaceID: SpaceID, directory: String) {
        let (root, folder) = try await enqueue { () -> (URL, URL) in
            guard UUID(uuidString: agentID.rawValue) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
            let root = self.store.url.deletingLastPathComponent().appendingPathComponent("threads", isDirectory: true)
            let folder = root.appendingPathComponent(agentID.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (root, folder)
        }
        // Made once, so every retry of the staged write proposes the same space.
        let fresh = Space(name: "No space", path: root.path, hidden: true, holdsThreads: true)
        let id = try await commitStateOffQueue { state -> SpaceID in
            if let space = state.spaces.first(where: \.holdsThreads) { return space.id }
            state.spaces.append(fresh)
            return fresh.id
        }
        return (id, folder.path)
    }

    /// The reserved hidden space design agents live in (`Space.designs()`), made on first use.
    /// Never listed as a project, and never touched by deleting or reordering a space.
    public func designsSpaceID() async throws -> SpaceID {
        let fresh = Space.designs()
        return try await commitStateOffQueue { state -> SpaceID in
            if let existing = state.designsSpace { return existing.id }
            state.spaces.append(fresh)
            return fresh.id
        }
    }

    /// Records which agent draws a design (nil: none; opening it starts one).
    public func setDesignAgent(_ designID: DesignID, agentID: AgentID?) async throws {
        try await enqueue {
            guard let index = self.store.state.designs.firstIndex(where: { $0.id == designID }) else {
                throw SessionServerError.noSuchDesign(designID)
            }
            if let agentID, !self.store.state.agents.contains(where: { $0.id == agentID }) {
                throw SessionServerError.noSuchAgent(agentID)
            }
            guard self.store.state.designs[index].agentID != agentID else { return }
            try self.mutateState { $0.designs[index].agentID = agentID }
        }
    }

    /// A design's index, revision and board hashes.
    public func designSnapshot(_ designID: DesignID) async throws -> DesignSnapshot {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.snapshot(designID)
    }

    /// One board's source.
    public func designBoard(_ designID: DesignID, path: DesignPath) async throws -> DesignBoardSource {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.board(designID, path: path)
    }

    /// Writes a board's whole source (`DesignBoardCheck` first), when the design is still at
    /// `baseRevision` (nil: whatever it is at). A write that changes the files moves the design
    /// up Recents and broadcasts. Agent tools request runtime lint after commit; internal writes
    /// do not trigger offscreen rendering or contend with the live canvas.
    public func writeDesignBoard(_ designID: DesignID, path: DesignPath, source: String,
                                 baseRevision: UInt64? = nil, tokens: DesignTokenMode? = nil, runtimeLint: Bool = false) async throws -> DesignWriteResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        var result = try await designs.writeBoard(designID, path: path, source: source, baseRevision: baseRevision, tokens: tokens)
        try await enqueue { try self.commitDesignWrite(designID, result) }
        if runtimeLint && result.changed {
            let lint = await lintDesignBoard(designID, path: path, revision: result.revision)
            result.report?.runtimeLint = lint
        }
        return result
    }

    /// Applies a `board_edit`'s edits to the board's current text on the design store's queue
    /// and writes the result as `writeDesignBoard` does (`DesignStore.editBoard`): the same
    /// checks, kept version, revision and one broadcast.
    public func editDesignBoard(_ designID: DesignID, path: DesignPath, edits: [DesignBoardEdit],
                                baseRevision: UInt64? = nil, tokens: DesignTokenMode? = nil, runtimeLint: Bool = false) async throws -> DesignBoardEdited {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        var edited = try await designs.editBoard(designID, path: path, edits: edits, baseRevision: baseRevision, tokens: tokens)
        try await enqueue { try self.commitDesignWrite(designID, edited.result) }
        if runtimeLint && edited.result.changed {
            let lint = await lintDesignBoard(designID, path: path, revision: edited.result.revision)
            edited.result.report?.runtimeLint = lint
        }
        return edited
    }

    /// `boards_edit`: the request's edits applied to each board it names, and every board that
    /// changed written as one change (`DesignStore.editBoards`): one revision, one broadcast.
    public func editDesignBoards(_ designID: DesignID, request: DesignBatchEditRequest, runtimeLint: Bool = false) async throws -> DesignBatchResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        var batch = try await designs.editBoards(designID, request: request)
        try await enqueue { try self.commitDesignWrite(designID, batch.result) }
        guard runtimeLint else { return batch }
        let end = Date().addingTimeInterval(designBatchLintBudget)
        for slot in batch.boards.indices where batch.boards[slot].status == .edited {
            guard let path = DesignPath(batch.boards[slot].path) else { continue }
            let lint = Date() < end
                ? await lintDesignBoard(designID, path: path, revision: batch.result.revision, deadline: min(10, end.timeIntervalSinceNow))
                : ["Runtime lint skipped: this batch reached its \(Int(designBatchLintBudget))-second lint budget. Run board_render for this board."]
            batch.boards[slot].report?.runtimeLint = lint
        }
        return batch
    }

    private func lintDesignBoard(_ designID: DesignID, path: DesignPath, revision: UInt64, deadline: TimeInterval = 10) async -> [String] {
        do {
            guard try await designs.snapshot(designID).revision == revision else { return ["Lint skipped: the design changed after this write."] }
            return try await renderDesignBoard(designID, request: DesignRenderRequest(path: path.rawValue), deadline: deadline).diagnostics
        } catch {
            // The write succeeded. An unavailable renderer never turns it into a failed write.
            return ["Runtime lint unavailable: \(error)"]
        }
    }

    /// `board_search`: text, structure or usages over the design's boards.
    public func searchDesign(_ designID: DesignID, query: DesignSearchQuery) async throws -> DesignSearchResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.search(designID, query: query)
    }

    /// `board_extract`: an element becomes a piece and an import takes its place, with exact copies
    /// elsewhere, as one change (`DesignStore.extract`).
    public func extractDesignPiece(_ designID: DesignID, request: DesignExtractRequest, runtimeLint: Bool = false) async throws -> DesignExtractResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        var extracted = try await designs.extract(designID, request: request)
        try await enqueue { try self.commitDesignWrite(designID, extracted.result) }
        if runtimeLint && extracted.result.changed {
            let end = Date().addingTimeInterval(designBatchLintBudget)
            let paths = [request.path, extracted.piece] + extracted.boards.map(\.path)
            for raw in Set(paths).sorted() {
                guard Date() < end, extracted.warnings.count < 64 else {
                    extracted.warnings.append("Runtime lint truncated at its \(Int(designBatchLintBudget))-second or 64-message budget. Run board_render for remaining boards.")
                    break
                }
                guard let path = DesignPath(raw) else { continue }
                let lint = await lintDesignBoard(designID, path: path, revision: extracted.result.revision, deadline: min(10, end.timeIntervalSinceNow))
                extracted.warnings += lint.prefix(64 - extracted.warnings.count).map { "\(raw): \($0)" }
            }
        }
        return extracted
    }

    /// Which boards of the design import which: built once per revision (`DesignStore.usage`).
    public func designUsage(_ designID: DesignID) async throws -> DesignUsageIndex {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.usage(designID)
    }

    /// `checkpoint_create`, `checkpoint_list` and `checkpoint_restore`. A restore is one write,
    /// broadcast like any.
    public func designCheckpoint(_ designID: DesignID, request: DesignCheckpointRequest) async throws -> DesignCheckpointResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        switch request.action {
        case .list:
            return try await designs.checkpoints(designID)
        case .create:
            guard let name = request.name else { throw DesignStoreError.invalidCheckpoint("checkpoint_create needs a name") }
            return try await designs.createCheckpoint(designID, name: name)
        case .restore:
            guard let name = request.name else { throw DesignStoreError.invalidCheckpoint("checkpoint_restore needs a name") }
            let restored = try await designs.restoreCheckpoint(designID, name: name)
            if let write = restored.write { try await enqueue { try self.commitDesignWrite(designID, write) } }
            return restored
        }
    }

    /// How long `board_render` waits for the app to draw a board before it answers `timeout`.
    public static let defaultDesignRenderDeadline: TimeInterval = 60
    var designRenderDeadline: TimeInterval = SessionServer.defaultDesignRenderDeadline
    /// What a write that touches many boards (`boards_edit`, `board_extract`) spends linting after it
    /// has written. The design extension waits 60 seconds for the whole reply (`BATCH_TIMEOUT_MS`),
    /// so this stays well inside it: the reply carries the revision that was written.
    var designBatchLintBudget: TimeInterval = 15

    /// `board_render`: the app draws the board off screen from the files the design store reads
    /// for it, and the picture comes back for the agent (`onDesignRender`). Never a live canvas
    /// view; the app draws one request at a time.
    public func renderDesignBoard(_ designID: DesignID, request: DesignRenderRequest, deadline: TimeInterval? = nil) async throws -> DesignRendered {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let path: DesignPath
        do { path = try DesignPath.validate(request.path) } catch { throw DesignStoreError.invalidPath(request.path, error) }
        if let width = request.width, !DesignRenderRequest.widthRange.contains(width) {
            throw DesignRenderFailure(code: "invalid_render", message: "width is \(DesignRenderRequest.widthRange.lowerBound) to \(DesignRenderRequest.widthRange.upperBound) px")
        }
        if let height = request.height, !DesignRenderRequest.widthRange.contains(height) {
            throw DesignRenderFailure(code: "invalid_render", message: "height is \(DesignRenderRequest.widthRange.lowerBound) to \(DesignRenderRequest.widthRange.upperBound) px")
        }
        if let scale = request.scale, !scale.isFinite || !DesignRenderRequest.scaleRange.contains(scale) {
            throw DesignRenderFailure(code: "invalid_render", message: "scale is 1 to 2")
        }
        if let steps = request.interactions {
            guard steps.count <= DesignInteraction.maxSteps,
                  steps.allSatisfy({ !$0.selector.isEmpty && $0.selector.utf8.count <= 1000 && ($0.text?.utf8.count ?? 0) <= 10000
                      && ($0.action != .type || $0.text != nil) }) else {
                throw DesignRenderFailure(code: "invalid_interaction", message: "Use at most 16 click/type steps, a selector of 1 to 1000 bytes and text of at most 10000 bytes.")
            }
        }
        let end = Date().addingTimeInterval(min(deadline ?? designRenderDeadline, designRenderDeadline))
        for _ in 0..<3 {
            try Task.checkCancellation()
            let revision = try await designs.snapshot(designID).revision
            let files = try await designs.exportFiles(designID, boards: [path])
            guard try await designs.snapshot(designID).revision == revision else { continue }
            let job = DesignRenderJob(designID: designID, path: path, request: request, files: files, deadline: end)
            var rendered = try await drawDesignBoard(job, deadline: max(0, end.timeIntervalSinceNow))
            guard try await designs.snapshot(designID).revision == revision else { continue }
            rendered.text = NativeRedaction.projectData(rendered.text) + " · revision \(revision)"
            rendered.diagnostics = rendered.diagnostics.map(NativeRedaction.projectData)
            return rendered
        }
        throw DesignRenderFailure(code: "stale_render", message: "The design changed during three render attempts. Wait for its writes to finish and retry.")
    }

    private func drawDesignBoard(_ job: DesignRenderJob, deadline: TimeInterval) async throws -> DesignRendered {
        let gate = RenderGate()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline) {
                gate.finish {
                    continuation.resume(throwing: DesignRenderFailure(
                        code: "timeout", message: "The board was not drawn within \(Int(deadline.rounded(.up))) seconds. Try again, or look at its markup."))
                }
            }
            hopToMain { [weak self] in
                guard let handler = self?.onDesignRender else {
                    gate.finish {
                        continuation.resume(throwing: DesignRenderFailure(code: "render_unavailable", message: "Shepherd can't draw boards right now."))
                    }
                    return
                }
                handler(job) { result in
                    gate.finish { continuation.resume(with: result.mapError {
                        DesignRenderFailure(code: $0.code, message: NativeRedaction.projectData($0.message)) as Error
                    }) }
                }
            }
        }
    }

    /// Exports only inside a new design-owned folder, never to an agent-supplied filesystem path.
    public func exportDesign(_ designID: DesignID, request: DesignExportRequest) async throws -> URL {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        guard request.paths.map({ !$0.isEmpty && $0.count <= DesignStore.maxFiles }) ?? true else {
            throw DesignRenderFailure(code: "invalid_export", message: "Select 1 to 512 board paths, or omit paths for all canvas boards.")
        }
        let paths = try request.paths?.map { raw in
            guard let path = DesignPath(raw) else { throw DesignRenderFailure(code: "invalid_export", message: "Not a board path: \(raw)") }
            return path
        }
        let selected: [DesignPath]
        if let paths { selected = paths } else {
            let snapshot = try await designs.snapshot(designID)
            selected = DesignReferenceReading.canvasOrder(snapshot.index).filter { snapshot.boards[$0] != nil }
        }
        let files = try await designs.exportFiles(designID, boards: selected)
        guard !files.boards.isEmpty else { throw DesignRenderFailure(code: "invalid_export", message: "There are no boards to export.") }
        guard let folder = designs.folder(for: designID) else { throw SessionServerError.noSuchDesign(designID) }
        let name = DesignExportNames.destination(request.format, boards: files.boards, design: files.index.title ?? "Design").name
        let destination = folder.appendingPathComponent("exports/\(UUID().uuidString)/" + name)
        let job = DesignExportJob(designID: designID, request: request, files: files, destination: destination,
                                  deadline: Date().addingTimeInterval(designRenderDeadline))
        let gate = RenderGate()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + designRenderDeadline) {
                gate.finish { continuation.resume(throwing: DesignRenderFailure(code: "timeout", message: "The design export timed out.")) }
            }
            hopToMain { [weak self] in
                guard let handler = self?.onDesignExport else {
                    gate.finish { continuation.resume(throwing: DesignRenderFailure(code: "export_unavailable", message: "Shepherd can't export designs right now.")) }
                    return
                }
                handler(job) { result in gate.finish { continuation.resume(with: result.mapError { $0 as Error }) } }
            }
        }
        return destination
    }

    /// Hands an agent's notify banner to this Mac's app showing the host's threads as its own;
    /// false (nothing sent) when no such app is connected. Main actor.
    @MainActor
    public func relayNotifyToLocalApp(agentID: AgentID, title: String, body: String) -> Bool {
        guard localAppConnected else { return false }
        queue.async { [self] in sendToLocalApps(.agentNotify(agentID: agentID, title: title, body: body)) }
        return true
    }

    /// Hands an automation's banner to this Mac's app showing the host's threads as its own;
    /// false (nothing sent) when no such app is connected. Main actor.
    /// `kind` says what a loop's banner is about (nil: an ordinary automation banner), and
    /// `automationID` which loop.
    @MainActor
    public func relayAutomationNotifyToLocalApp(title: String, body: String, kind: AutomationNotifyKind? = nil,
                                                automationID: AutomationID? = nil) -> Bool {
        guard localAppConnected else { return false }
        queue.async { [self] in sendToLocalApps(.automationNotify(title: title, body: body, kind: kind, automationID: automationID)) }
        return true
    }

    /// Hands `job` to the app connected over `host.sock` to draw, for a host with no web view of
    /// its own. The job goes as a file in `design-relay/` (a design's files outgrow a frame), which
    /// is removed once answered. With no app that draws, it waits `designRelayReconnectWait` for
    /// one. `answer` gets the app's result, or a failure with `code`. Any thread; `answer` is
    /// called on the server queue.
    func relayDesign(_ job: DesignRelayJob, code: String, answer: @escaping (DesignRelayResult) -> Void) {
        let until = Date().addingTimeInterval(designRelayReconnectWait)
        let file = designRelayFolder.appendingPathComponent(UUID().uuidString + ".json")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: designRelayFolder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(job).write(to: file, options: .atomic)
            } catch {
                return queue.async { answer(.failed(code: code, message: "Shepherd couldn't hand the design to its app: \(error.localizedDescription)")) }
            }
            queue.async { self.handOffDesign(file, code: code, until: until, answer: answer) }
        }
    }

    /// Server queue: whether this Mac's own app is connected and answers relays (`relayToApp`).
    var appRelayConnected: Bool {
        clients.values.contains { $0.isLocal && $0.authenticated && $0.clientCapabilities.contains(RemoteProtocol.appRelayCapability) }
    }

    /// Hands `job` to the app connected over `host.sock`, for a host with no window of its own.
    /// `answer` gets the app's result, or nil when no such app is connected or it went away
    /// first. Any thread; `answer` is called on the server queue.
    public func relayToApp(_ job: AppRelayJob, answer: @escaping (AppRelayResult?) -> Void) {
        queue.async { [self] in
            let confirmation: Bool
            if case .confirmFastSpawn = job { confirmation = true } else { confirmation = false }
            let requiredCapability: String? = switch job {
            case .mcpSetup, .mcpSetupCancelled: RemoteProtocol.mcpSetupCapability
            default: nil
            }
            guard let app = clients.values.first(where: { client in
                client.isLocal && client.authenticated && client.clientCapabilities.contains(RemoteProtocol.appRelayCapability)
                    && (!confirmation || client.clientCapabilities.contains(RemoteProtocol.fastSpawnConfirmationCapability))
                    && (requiredCapability.map { client.clientCapabilities.contains($0) } ?? true)
            }) else { return answer(nil) }
            nextAppRelayToken += 1
            let token = nextAppRelayToken
            appRelays[token] = (app.fd, answer)
            send(.appRelay(token: token, job: job), to: app)
            let timeout: TimeInterval? = confirmation ? 60 : (requiredCapability == nil ? nil : 330)
            if let timeout {
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.appRelays.removeValue(forKey: token)?.answer(nil)
                }
            }
        }
    }

    var designRelayFolder: URL { supportDirectory.appendingPathComponent("design-relay", isDirectory: true) }

    private func handOffDesign(_ file: URL, code: String, until: Date, answer: @escaping (DesignRelayResult) -> Void) {
        let apps = clients.values.filter { $0.isLocal && $0.authenticated }
        guard let app = apps.first(where: { $0.clientCapabilities.contains(RemoteProtocol.designRelayCapability) }) else {
            guard Date() >= until else {
                queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.handOffDesign(file, code: code, until: until, answer: answer) }
                return
            }
            try? FileManager.default.removeItem(at: file)
            return answer(.failed(code: code, message: apps.isEmpty ? Self.appNotOpen : Self.appTooOld))
        }
        nextDesignRelayToken += 1
        let token = nextDesignRelayToken
        designRelays[token] = (app.fd, file, code, answer)
        send(.designRelay(token: token, jobFile: file.path), to: app)
        // An app that never answers doesn't keep the file: well past any drawing's own deadline.
        queue.asyncAfter(deadline: .now() + 5 * designRenderDeadline) { [weak self] in
            guard let self, designRelays[token] != nil else { return }
            endDesignRelay(token, .failed(code: code, message: "Shepherd's app didn't draw the design."))
        }
    }

    /// Answers relay `token` and removes its job file. Server queue.
    private func endDesignRelay(_ token: Int, _ result: DesignRelayResult) {
        guard let relay = designRelays.removeValue(forKey: token) else { return }
        try? FileManager.default.removeItem(at: relay.file)
        relay.answer(result)
    }

    /// One answer to a render, whichever of the app and the deadline comes first.
    private final class RenderGate: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func finish(_ body: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { body() }
        }
    }

    /// Writes several boards' whole sources as one change: one revision, one broadcast (a tweak
    /// applied to every element of a name). Each board's replaced content is kept as a version.
    public func writeDesignBoards(_ designID: DesignID, sources: [DesignPath: String],
                                  baseRevision: UInt64? = nil) async throws -> DesignBoardsWrite {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let written = try await designs.writeBoards(designID, sources: sources, baseRevision: baseRevision)
        try await enqueue { try self.commitDesignWrite(designID, written.result) }
        return written
    }

    /// A board's kept versions, oldest first (the last `DesignBoardVersion.kept`).
    public func designVersions(_ designID: DesignID, path: DesignPath) async throws -> [DesignBoardVersion] {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.versions(designID, path: path)
    }

    /// Puts boards back to kept versions as one change. With `ifCurrent`, only while each board
    /// still has the hash it names (an undo never takes back a later write); what each held is
    /// kept as its next version, so a restore can itself be undone.
    public func restoreDesignVersions(_ designID: DesignID, _ versions: [DesignPath: Int], ifCurrent: [DesignPath: String]? = nil,
                                      baseRevision: UInt64? = nil) async throws -> DesignBoardsWrite {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let written = try await designs.restore(designID, versions: versions, ifCurrent: ifCurrent, baseRevision: baseRevision)
        try await enqueue { try self.commitDesignWrite(designID, written.result) }
        return written
    }

    /// Applies a canvas_update to the design's index (`DesignIndex.merging`: a JSON merge patch
    /// that keeps every key it doesn't name), when the design is still at `baseRevision`. A new
    /// `title` renames the design.
    public func updateDesignIndex(_ designID: DesignID, patch: JSONValue,
                                  baseRevision: UInt64? = nil, options: DesignCanvasOptions? = nil) async throws -> DesignWriteResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let result = try await designs.updateIndex(designID, patch: patch, baseRevision: baseRevision, options: options)
        try await enqueue { try self.commitDesignWrite(designID, result) }
        return result
    }

    /// Copies a board beside itself as a new board (Duplicate): its file and its canvas entry
    /// as one write, when the design is still at `baseRevision`. Answers the copy's path.
    public func duplicateDesignBoard(_ designID: DesignID, path: DesignPath,
                                     baseRevision: UInt64? = nil) async throws -> DesignDuplicate {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let duplicate = try await designs.duplicateBoard(designID, path: path, baseRevision: baseRevision)
        try await enqueue { try self.commitDesignWrite(designID, duplicate.result) }
        return duplicate
    }

    /// Makes a design from a Claude Design project on disk (a folder or a ZIP) at once: read and
    /// checked by `DesignImport`'s rules (the source is only read), then recorded, named by its
    /// canvas's title. Like any design it belongs to no space and has no agent yet; opening it
    /// starts one. A board that can't be read refuses it (`prepareDesignImport` offers the choice).
    public func importDesign(from folder: URL) async throws -> Design {
        let preview = try await prepareDesignImport(from: folder)
        do {
            return try await finishDesignImport(preview)
        } catch {
            await cancelDesignImport(preview.id)
            throw error
        }
    }

    /// Import, first half (ImportProgress): reads a Claude Design project, a ZIP or a folder,
    /// into staging and checks it (canvas.json, sizes, names, links), reporting its boards as they
    /// land. Answers what it holds; nothing is in Designs until `finishDesignImport`, and a
    /// failure (`DesignImportFailure`) leaves nothing behind. Read off the server's queue.
    public func prepareDesignImport(from url: URL,
                                    progress: @escaping @Sendable (DesignImportProgress) -> Void = { _ in }) async throws -> DesignImportPreview {
        let systems = designSystems
        return try await designs.prepareImport(from: url, at: Self.nowMilliseconds(),
                                               existingSystem: { await systems.existing(files: $0) }, progress: progress)
    }

    /// Import, second half: the staged project becomes a new design named `name` (else its
    /// title), recorded with where it came from; boards that couldn't be read are left out only
    /// with `skippingUnreadable`. Its own design systems come along as systems of their own,
    /// marked with the design they came with, unless this host has them unchanged already.
    public func finishDesignImport(_ preview: DesignImportPreview, name: String? = nil,
                                   skippingUnreadable: Bool = false) async throws -> Design {
        let title = (name ?? preview.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let id = DesignID()
        let now = Self.nowMilliseconds()
        let finished = try await designs.finishImport(preview.id, as: id, title: title.isEmpty ? "Imported design" : title,
                                                      skippingUnreadable: skippingUnreadable)
        var origin = preview.origin
        origin.importedAt = now
        let design = Design(id: id, name: finished.snapshot.index.title ?? title, systemNamespace: preview.systems.first?.namespace,
                            createdAt: now, boardCount: finished.snapshot.index.boards.count, importedFrom: origin)
        do {
            try await enqueue {
                try self.checkNewDesign(design)
                try self.mutateState { $0.designs.append(design) }
            }
        } catch {
            try? await designs.delete(id)
            throw error
        }
        var added = false
        var drawnIn: String?
        for (index, system) in preview.systems.enumerated() {
            guard let files = finished.systems[system.namespace],
                  let adopted = try? await designSystems.adopt(namespace: system.namespace, title: system.title, files: files,
                                                               cameWith: id, at: now) else { continue }
            added = added || adopted.added
            if index == 0 { drawnIn = adopted.namespace }
        }
        if added { designSystemsDidChange() }
        // The system it is drawn in is the one it came with, wherever that was kept: under
        // another name when this host has a different system by its own, or the one this host
        // already had with the same files.
        guard let drawnIn, drawnIn != design.systemNamespace else { return design }
        var named = design
        named.systemNamespace = drawnIn
        try? await enqueue {
            guard let at = self.store.state.designs.firstIndex(where: { $0.id == id }) else { return }
            try self.mutateState { $0.designs[at].systemNamespace = drawnIn }
        }
        return state.designs.first { $0.id == id } ?? named
    }

    /// Import put away (Cancel import, a dialog closed): the staged project goes.
    public func cancelDesignImport(_ id: UUID) async {
        await designs.cancelImport(id)
    }

    /// What an export of a design's `boards` reads: the canvas, those boards and the ones they
    /// import, the project's other files and the uploads they name.
    public func designExportFiles(_ designID: DesignID, boards: [DesignPath]) async throws -> DesignExportFiles {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.exportFiles(designID, boards: boards)
    }

    // MARK: - Design systems

    /// Delete design system (SystemDeleteConfirm): its files go from Shepherd, and so does the
    /// build that made it, if one (its agent stopped; SystemDeleteBuilding: "Deleting stops the
    /// build and keeps nothing from it"). Designs drawn in it keep the copy they installed, and
    /// the repository it was read from is never touched. A built-in is refused.
    public func deleteDesignSystem(_ namespace: String) async throws {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        let summary = try await designSystems.read(namespace).summary
        guard !summary.builtIn else { throw DesignSystemError.readOnly(namespace) }
        if let owner = summary.info.ownerDesignID, state.designs.contains(where: { $0.id == owner && $0.buildsSystem }) {
            try await deleteDesign(owner, undoable: false)
        }
        try await designSystems.delete(namespace)
        designSystemsDidChange()
    }

    /// Rename… a design system: its title, never its namespace. A built-in is refused.
    @discardableResult
    public func renameDesignSystem(_ namespace: String, to title: String) async throws -> DesignSystemSummary {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        let summary = try await designSystems.rename(namespace, to: title, at: Self.nowMilliseconds())
        designSystemsDidChange()
        return summary
    }

    /// Duplicate a design system (a built-in's "Duplicate as a new system"): a new system with
    /// its files, which designs can pick and which can be changed or deleted.
    public func duplicateDesignSystem(_ namespace: String) async throws -> DesignSystemSummary {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        let summary = try await designSystems.duplicate(namespace, at: Self.nowMilliseconds())
        designSystemsDidChange()
        return summary
    }

    /// A system build still reading its project, before it wrote its system (a "building"
    /// card): the build goes, its agent stopped. Nothing to undo.
    public func deleteSystemBuild(_ designID: DesignID) async throws {
        guard state.designs.contains(where: { $0.id == designID && $0.buildsSystem }) else {
            throw SessionServerError.noSuchDesign(designID)
        }
        try await deleteDesign(designID, undoable: false)
    }

    /// Every design system: the built-ins, then those this host built, by namespace.
    public func designSystemSummaries() async -> [DesignSystemSummary] {
        await designSystems.list()
    }

    /// One design system whole: its tokens, README and files.
    public func designSystem(_ namespace: String) async throws -> DesignSystemRead {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        return try await designSystems.read(namespace)
    }

    /// Every file of a design system but Shepherd's record, by path: what its page draws its
    /// specimens from. Read on the store's queue.
    public func designSystemContents(_ namespace: String) async throws -> [String: Data] {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        return try await designSystems.contents(namespace).files
    }

    /// One file of a design system by its path, or nil (`RemoteDesignRequest.systemFile`). Read on
    /// the store's queue.
    public func designSystemFile(_ namespace: String, path: String) async throws -> Data? {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        return try await designSystems.file(namespace, path: path)
    }

    /// What `system_read` lists for a design's agent: every system, and the ones the design has
    /// installed, its own first.
    public func designSystemListing(_ designID: DesignID) async throws -> DesignSystemListing {
        guard let design = state.designs.first(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let systems = await designSystems.list()
        var installed = try await designs.installedSystems(designID)
        if let primary = design.systemNamespace, let at = installed.firstIndex(where: { $0.namespace == primary }) {
            installed.insert(installed.remove(at: at), at: 0)
        }
        return DesignSystemListing(systems: systems, installed: installed, primary: design.systemNamespace)
    }

    /// Writes a design system for the agent of `designID`, which owns it once it has written it
    /// (and only its agent writes it then). Its stylesheets are read from the design's project,
    /// never written. With `install`, it is then copied into the design.
    public func writeDesignSystem(_ write: DesignSystemWrite, for designID: DesignID) async throws -> DesignSystemWriteResult {
        let state = self.state
        guard let design = state.designs.first(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        guard DesignPath.isSystemNamespace(write.namespace) else { throw DesignSystemError.invalidNamespace(write.namespace) }
        // A system build reads its project; any other design has no repository.
        let space = design.sourceSpaceID.flatMap { id in state.spaces.first { $0.id == id } }
        var summary: DesignSystemSummary
        var changed = false
        var notes: [String] = []
        if write.writesFiles {
            let written = try await designSystems.write(write, owner: designID, spaceID: space?.id,
                                                        sourceRoot: space.map { URL(fileURLWithPath: $0.path, isDirectory: true) },
                                                        at: Self.nowMilliseconds())
            summary = written.summary
            changed = written.changed
            notes = written.notes
            if changed { designSystemsDidChange() }
        } else {
            guard write.install == true else {
                throw DesignSystemError.invalidTokens(["nothing to do: pass tokens, files, sources or install"])
            }
            summary = try await designSystems.read(write.namespace).summary
        }
        var installed: DesignWriteResult?
        if write.install == true {
            installed = try await installDesignSystem(designID, namespace: write.namespace)
        }
        return DesignSystemWriteResult(summary: summary, changed: changed, installed: installed, notes: notes)
    }

    /// Installs a design system in a design: its files into `project/ds/<namespace>/` and its
    /// record in canvas.json's `designSystems`, as one write, when the design is still at
    /// `baseRevision`. The design is then drawn in it (`Design.systemNamespace`).
    @discardableResult
    public func installDesignSystem(_ designID: DesignID, namespace: String,
                                    baseRevision: UInt64? = nil) async throws -> DesignWriteResult {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        let (summary, files) = try await designSystems.contents(namespace)
        let record = DesignIndex.SystemRecord.shepherd(title: summary.info.title, namespace: namespace,
                                                        revision: summary.info.revision, copiedAt: Date())
        let result = try await designs.installSystem(designID, namespace: namespace, record: record, files: files,
                                                     baseRevision: baseRevision)
        try await enqueue {
            try self.commitDesignWrite(designID, result)
            guard let index = self.store.state.designs.firstIndex(where: { $0.id == designID }),
                  self.store.state.designs[index].systemNamespace != namespace else { return }
            try self.mutateState { $0.designs[index].systemNamespace = namespace }
        }
        return result
    }

    /// Reads a design system's stylesheets again from its project (read-only) and updates the
    /// tokens that came from them; the system's `syncedAt` moves either way. Designs keep the
    /// copy they installed until it is installed again.
    public func resyncDesignSystem(_ namespace: String) async throws -> DesignSystemSyncResult {
        guard DesignPath.isSystemNamespace(namespace) else { throw DesignSystemError.invalidNamespace(namespace) }
        let info = try await designSystems.read(namespace).summary
        guard !info.builtIn else { throw DesignSystemError.readOnly(namespace) }
        guard let spaceID = info.info.spaceID, let space = state.spaces.first(where: { $0.id == spaceID }) else {
            throw DesignSystemError.noSources("\(namespace)'s project is gone, so there is nothing to read again")
        }
        let result = try await designSystems.resync(namespace, root: URL(fileURLWithPath: space.path, isDirectory: true),
                                                    at: Self.nowMilliseconds())
        designSystemsDidChange()
        return result
    }

    // MARK: - Design comments

    /// What a comment or reply made on the canvas left behind: the comment as kept, and why it
    /// didn't reach the design agent (nil: it went to pi, or waits in its queue).
    public struct DesignCommentOutcome: Sendable {
        public var comment: DesignComment
        public var undelivered: String?
    }

    /// A design's comments, open and resolved.
    public func designComments(_ designID: DesignID) async throws -> DesignComments {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        return try await designs.comments(designID)
    }

    /// Pins a comment to a board's element (checked against the board's source), when the
    /// comments are still at `baseRevision`, and hands it to the design's agent as a turn of its
    /// own through the host queue: at once while pi is idle, else after the turn it is working
    /// on, never into it.
    public func addDesignComment(_ designID: DesignID, draft: DesignCommentDraft,
                                 baseRevision: UInt64? = nil) async throws -> DesignCommentOutcome {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let comment = try await designs.addComment(designID, draft: draft, baseRevision: baseRevision, at: Self.nowMilliseconds())
        await designCommentsChanged(designID)
        let undelivered = await deliverDesignComment(designID, id: comment.id, text: comment.text,
                                                     fence: DesignCommentFence(comment).fenced()).problem
        return DesignCommentOutcome(comment: comment, undelivered: undelivered)
    }

    /// Adds a reply under a comment. The viewer's reply goes to the design's agent like a comment
    /// (fenced, marked a reply); the agent's (`comment_reply`) goes nowhere else.
    public func replyToDesignComment(_ designID: DesignID, commentID: UUID, text: String, author: DesignCommentAuthor = .user,
                                     baseRevision: UInt64? = nil) async throws -> DesignCommentOutcome {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let comment = try await designs.replyToComment(designID, commentID: commentID, author: author, text: text,
                                                       baseRevision: baseRevision, at: Self.nowMilliseconds())
        await designCommentsChanged(designID)
        guard author == .user, let reply = comment.replies.last else { return DesignCommentOutcome(comment: comment) }
        let undelivered = await deliverDesignComment(designID, id: reply.id, text: reply.text,
                                                     fence: DesignCommentFence(comment, reply: true).fenced()).problem
        return DesignCommentOutcome(comment: comment, undelivered: undelivered)
    }

    /// Resolves a comment, or opens it again. Only the viewer resolves: no extension message
    /// reaches this.
    @discardableResult
    public func resolveDesignComment(_ designID: DesignID, commentID: UUID, resolved: Bool = true,
                                     baseRevision: UInt64? = nil) async throws -> DesignComment {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let comment = try await designs.setCommentResolved(designID, commentID: commentID, resolved: resolved,
                                                           baseRevision: baseRevision, at: Self.nowMilliseconds())
        await designCommentsChanged(designID)
        return comment
    }

    /// What settling the design agent's proposals left behind: their comments, and why any that
    /// were to go didn't reach the agent.
    public struct DesignProposalsOutcome: Sendable {
        public var comments: [DesignComment]
        public var undelivered: String?
    }

    /// The viewer's answer to the design agent's proposals from their markup, which the host kept
    /// as comments when the agent made them: each named proposal's comment settled, all at once at
    /// the comments' `baseRevision`. With `deliver` ("Apply both") each one settled now and still
    /// open goes to the agent as a comment does, a turn of its own; without it ("Keep as
    /// comments") they stay on the canvas. A proposal settles once, so it is never sent twice.
    /// One that can't be delivered doesn't hold back the rest; the first reason is answered. A Stop
    /// holds them back: nothing more is sent after it.
    public func settleDesignProposals(_ designID: DesignID, proposals: [String], deliver: Bool,
                                      baseRevision: UInt64? = nil) async throws -> DesignProposalsOutcome {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let settled = try await designs.settleProposals(designID, proposals: proposals, baseRevision: baseRevision,
                                                        at: Self.nowMilliseconds())
        if !settled.settled.isEmpty { await designCommentsChanged(designID) }
        guard deliver else { return DesignProposalsOutcome(comments: settled.comments) }
        var undelivered: String?
        var epoch: UInt64?
        for comment in settled.comments where settled.settled.contains(comment.id) && comment.isOpen {
            let sent = await deliverDesignComment(designID, id: comment.id, text: comment.text, fence: DesignCommentFence(comment).fenced(),
                                                  epoch: epoch)
            undelivered = undelivered ?? sent.problem
            if sent.cancelled { break }
            epoch = epoch ?? sent.epoch
        }
        return DesignProposalsOutcome(comments: settled.comments, undelivered: undelivered)
    }

    // MARK: - Pencil markup

    /// Hands the viewer's Pencil markup to the design's agent as a turn of its own through the
    /// host queue, never into the turn pi is working on: the record, checked against its grammar
    /// and the design (`DesignStore.checkMarkup`: boards on the canvas, elements their sources
    /// have now, labels read from them), fenced as data (`DesignMarkupFence`), then a line saying
    /// what it is. Nothing is kept: why it couldn't reach the agent, or nil.
    public func sendDesignMarkup(_ designID: DesignID, markup: DesignMarkup) async throws -> String? {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let checked = try await designs.checkMarkup(designID, markup)
        return await deliverDesignComment(designID, id: UUID(), text: checked.message, fence: DesignMarkupFence.fenced(checked)).problem
    }

    /// The design agent's proposals from the markup (`markup_propose`), checked against the
    /// design's boards and kept as comments at once, all or none (iPadDesign: "I turned the
    /// Pencil marks into two comments"), sent nowhere until the viewer applies them. The tool's
    /// result carries them for the chat's card.
    public func proposeDesignComments(_ designID: DesignID, call: String,
                                      proposals: [DesignMarkupProposal]) async throws -> [DesignCommentDraft] {
        guard state.designs.contains(where: { $0.id == designID }) else { throw SessionServerError.noSuchDesign(designID) }
        let drafts = try await designs.resolveProposals(designID, call: call, proposals)
        let kept = try await designs.addComments(designID, drafts: drafts, baseRevision: nil, at: Self.nowMilliseconds())
        if !kept.added.isEmpty { await designCommentsChanged(designID) }
        return drafts
    }

    /// How handing the design's agent something went: why it couldn't, or nil; the thread's
    /// `recoveryEpoch` as it was sent; and whether a Stop cancelled it.
    private struct DesignDelivery {
        var problem: String?
        var epoch: UInt64?
        var cancelled = false
    }

    /// Hands a comment (or a reply under one, or Pencil markup) to the design's agent as its own
    /// queued turn: the fence, then the viewer's words, going to pi alone. The epoch moves
    /// on with every Stop: given an earlier send's, this one doesn't go once the agent was stopped after it.
    private func deliverDesignComment(_ designID: DesignID, id: UUID, text: String, fence: String,
                                      epoch: UInt64? = nil) async -> DesignDelivery {
        await withCheckedContinuation { (continuation: CheckedContinuation<DesignDelivery, Never>) in
            queue.async {
                let design = self.store.state.designs.first { $0.id == designID }
                guard let agent = self.store.state.agents.first(where: { $0.id == design?.agentID })
                        ?? self.store.state.agents.first(where: { $0.designID == designID }) else {
                    continuation.resume(returning: DesignDelivery(problem: "The design has no agent."))
                    return
                }
                guard let tab = self.store.state.tabs.first(where: { $0.id == agent.tabID }),
                      let paneID = agent.paneID, let sessionID = tab.layout.leaf(withID: paneID)?.sessionID,
                      let session = self.sessions[sessionID], let thread = session.thread, session.isAlive else {
                    continuation.resume(returning: DesignDelivery(problem: "The design agent isn't running."))
                    return
                }
                guard thread.isServable else {
                    continuation.resume(returning: DesignDelivery(problem: "The design agent is starting."))
                    return
                }
                let current = thread.recoveryEpoch
                guard epoch == nil || epoch == current else {
                    continuation.resume(returning: DesignDelivery(problem: "The send was cancelled before pi started it.", cancelled: true))
                    return
                }
                self.noteAgentSend(agent.id)
                thread.send(id: id, text: text, delivery: .followUp, images: [], alone: true, context: fence) { result in
                    if case .failure(let code, let message) = result {
                        continuation.resume(returning: DesignDelivery(problem: message, epoch: current, cancelled: code == "send_cancelled"))
                    } else {
                        continuation.resume(returning: DesignDelivery(epoch: current))
                    }
                }
            }
        }
    }

    /// `commitDesignWrite` for git's replacement of a design's files (SessionServer+DesignGit).
    func commitDesignWriteForGit(_ designID: DesignID, _ result: DesignWriteResult) throws { try commitDesignWrite(designID, result) }

    /// Server queue: what a write to a design's files changes in its record. A new title is
    /// persisted; the board count and `lastActiveAt` are live, like an agent's status.
    private func commitDesignWrite(_ designID: DesignID, _ result: DesignWriteResult) throws {
        guard result.changed, let index = store.state.designs.firstIndex(where: { $0.id == designID }) else { return }
        designRevised(designID)
        // The fleet's copy of the design follows at once (`FleetDesignsSource`), not at the next file event.
        fleet?.syncEngine.localChanged()
        pushDesignChanged(designID, revision: result.revision, commentsRevision: nil)
        let now = Self.nowMilliseconds()
        let title = result.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty, store.state.designs[index].name != title {
            try mutateState {
                $0.designs[index].name = title
                $0.designs[index].boardCount = result.boardCount
                $0.designs[index].lastActiveAt = now
            }
            return
        }
        store.updateLive {
            $0.designs[index].boardCount = result.boardCount
            $0.designs[index].lastActiveAt = now
        }
        let committedState = store.state
        scheduleRemoteState()
        hopToMain { [weak self] in self?.onStateChanged?(committedState) }
    }

    /// Reads each design's board count off the server's queue after startup, then publishes the
    /// counts that changed as live state.
    private func countDesignBoards() {
        let ids = store.committed.designs.map(\.id)
        guard !ids.isEmpty else { return }
        Task {
            let counts = await designs.boardCounts(ids)
            queue.async {
                let changed = self.store.state.designs.indices.filter {
                    let design = self.store.state.designs[$0]
                    return counts[design.id].map { $0 != design.boardCount } == true
                }
                guard !changed.isEmpty else { return }
                self.store.updateLive { state in
                    for i in changed { state.designs[i].boardCount = counts[state.designs[i].id] }
                }
                let committedState = self.store.state
                self.scheduleRemoteState()
                self.hopToMain { [weak self] in self?.onStateChanged?(committedState) }
            }
        }
    }

    // MARK: - Sessions (server queue)

    public func listSessions() async -> [SessionInfo] {
        await enqueueValue {
            self.sessions.values.map(\.info).sorted { $0.id.rawValue < $1.id.rawValue }
        }
    }

    /// Cheap counters on the server queue; the OS process census runs separately.
    public func resourceState() async -> SessionResourceState {
        await enqueueValue {
            var pi = Set<Int32>(), terminals = Set<Int32>()
            var active = 0, idle = 0, rows = 0, buffered = 0
            for session in self.sessions.values {
                switch session {
                case .rpc(let process, let thread):
                    rows += thread.history.count
                    buffered += process.retainedRecordBytes + process.pendingInputBytes
                    if process.isAlive {
                        pi.insert(process.processIdentifier)
                        if thread.running { active += 1 } else { idle += 1 }
                    }
                case .pty(let process):
                    if process.isAlive { terminals.insert(process.processIdentifier) }
                }
            }
            return SessionResourceState(piPIDs: pi, terminalPIDs: terminals, values: [
                "sessions.active": Double(active), "sessions.idle": Double(idle),
                "sessions.total": Double(self.sessions.count), "transcript.rows": Double(rows),
                "rpc.buffer_bytes": Double(buffered)
            ])
        }
    }

    /// Read one runtime's current liveness without exposing the session
    /// object. Dead sessions remain queryable until explicit retirement.
    public func sessionInfo(sessionID: SessionID) async -> SessionInfo? {
        await enqueueValue { self.sessions[sessionID]?.info }
    }

    /// Tests: the replay a remote attach of this terminal sends now (`remoteReplayScrollbackLines`).
    func remoteReplay(sessionID: SessionID) async -> Data? {
        await enqueueValue { self.sessions[sessionID]?.pty?.screen.snapshot(scrollbackLimit: Self.remoteReplayScrollbackLines) }
    }

    /// Hands a new agent's pi (an RPC session) its opening prompt: held until the thread serves,
    /// then sent before the thread answers any request, so every client's first snapshot shows
    /// it. Its pending row is `OpeningPrompt`'s, which a client can draw while pi starts.
    public func sendOpeningPrompt(_ prompt: OpeningPrompt, sessionID: SessionID) async {
        await enqueueValue { self.sessions[sessionID]?.thread?.sendOpeningPrompt(prompt.text, images: prompt.images, id: prompt.operationID) }
    }

    /// Whether an RPC session's thread serves yet, bound to an agent or not (for tests).
    func threadServes(sessionID: SessionID) async -> Bool {
        await enqueueValue { self.sessions[sessionID]?.thread?.isServable == true }
    }

    /// Whether an RPC session's thread has booted and waits only for its pane (for tests).
    func threadWaitsOnlyForBinding(sessionID: SessionID) async -> Bool {
        await enqueueValue { self.sessions[sessionID]?.thread?.waitsOnlyForBinding == true }
    }

    /// `resuming`: the pi session an agent's pi (an RPC session) is launched to resume. pi's
    /// warning that it found no such session, and will start a new one under its id, then stops it
    /// before it writes anything, and its agent waits (`NativeStartProblem.Kind.resumedAsNew`).
    public func createSession(params: CreateSessionParams, resuming: String? = nil) async throws -> SessionInfo {
        try await createSession(params: params, resuming: resuming, startup: nil)
    }

    func createSession(params: CreateSessionParams, resuming: String? = nil, startup: AgentStartup?,
                       fence: LaunchFence? = nil, interrupted: InterruptedWork? = nil) async throws -> SessionInfo {
        try await enqueue {
            if let interrupted, self.drainingForUpdate || !interrupted.matches(self.store.state) { throw CancellationError() }
            return try self.launchOnQueue(params: params, resuming: resuming, startup: startup, fence: fence)
        }
    }

    /// The last admission check and process creation share one turn with respect to Fleet writes.
    func launchOnQueue(params: CreateSessionParams, resuming: String?, startup: AgentStartup?, fence: LaunchFence?) throws -> SessionInfo {
        dispatchPrecondition(condition: .onQueue(queue))
        try fence?.check(in: store.state, offer: harnessOffer)
        return try makeSessionOnQueue(params: params, resuming: resuming, startup: startup)
    }

    /// Starting an agent's pi again after it stopped, before it served or on its own after
    /// (Retry): its thread says it is starting until the new pi is bound to the pane
    /// (`updatePaneSession`), which takes the opening prompt the stopped pi never read.
    public func retryStart(sessionID: SessionID) async {
        await enqueueValue {
            guard let kept = self.keptStarts[sessionID], !kept.retrying else { return }
            self.keptStarts[sessionID]?.retrying = true
            self.startProblemCleared(kept, sessionID: sessionID)
            if kept.problem?.kind != .stopped, let agent = self.agentID(forSession: sessionID) { self.announceStartPhase(.starting, agentID: agent) }
        }
    }

    /// The first message a thread's stopped harness never read, by its operation: it goes only when the person retries.
    func heldOpening(sessionID: SessionID) async -> UUID? {
        await enqueueValue { self.sessions[sessionID]?.isAlive == true ? nil : self.keptStarts[sessionID]?.openingPrompts.first?.entry.id }
    }

    /// Server queue: the reviewed identity of what `sessionID` holds, for Retry to carry back.
    func heldIdentity(_ session: SessionID) -> HeldOpening? {
        guard let kept = keptStarts[session], let item = kept.openingPrompts.first else { return nil }
        return HeldOpening(sessionID: session, operationID: item.entry.id, revision: kept.revision,
                           operations: kept.openingPrompts.map(\.entry.id),
                           imageCounts: kept.openingPrompts.map { $0.images.count })
    }

    /// Server queue: Retry validated this hold and its replacement isn't bound yet.
    func isRetrying(_ session: SessionID) -> Bool { keptStarts[session]?.retrying == true }

    /// Server queue: whether `retry` authorizes the held set now: the same agent's bound dead
    /// session, and the exact set its card reviewed.
    func currentHold(_ retry: HeldOpening, agent: AgentID) -> Bool {
        !movingThreads.contains(agent) && agentID(forSession: retry.sessionID) == agent
            && heldIdentity(retry.sessionID) == retry && sessions[retry.sessionID]?.isAlive != true
    }

    /// A restart's authority over the held set. A reviewed identity must still match exactly;
    /// a bare restart sends only a legacy-establishable hold (one fresh message on this
    /// agent's bound dead session, not already being retried), and never an ambiguous,
    /// stale, already-retried, or moved one. Ordinary restarts (nothing held) always pass.
    /// A staged model pick must still be the agent record's own: Retry runs the reviewed
    /// choice, never what replaced it.
    func authorizeRetry(_ retry: HeldOpening?, sessionID: SessionID, agentID: AgentID, model: String? = nil) async throws {
        let verdict = await enqueueValue { self.retryVerdict(retry, sessionID: sessionID, agentID: agentID, model: model) }
        try Self.checkRetryVerdict(verdict)
    }

    /// Server queue: `authorizeRetry`'s verdict and the start it allows, in one turn, so no model
    /// pick stages between them: the engine Retry starts is the one it reviewed. Admission is
    /// single-flight: a second Retry while one owns the hold coalesces onto it, answering
    /// success without starting another engine. A legitimate later Retry arrives after
    /// failure, on a fresh kept start that isn't retrying. Returns whether the caller owns
    /// the start. Throws as `authorizeRetry` does.
    func authorizeAndBeginRetry(_ retry: HeldOpening?, sessionID: SessionID, agentID: AgentID, model: String? = nil) async throws -> Bool {
        let (verdict, admitted) = await enqueueValue { () -> (RetryVerdict, Bool) in
            let verdict = self.retryVerdict(retry, sessionID: sessionID, agentID: agentID, model: model)
            guard verdict == .proceed, let kept = self.keptStarts[sessionID] else { return (verdict, true) }
            guard !kept.retrying else { return (verdict, false) }
            self.keptStarts[sessionID]?.retrying = true
            self.startProblemCleared(kept, sessionID: sessionID)
            if kept.problem?.kind != .stopped, let agent = self.agentID(forSession: sessionID) {
                self.announceStartPhase(.starting, agentID: agent)
            }
            return (verdict, true)
        }
        try Self.checkRetryVerdict(verdict)
        return admitted
    }

    /// Server queue: what a restart may do with the held set.
    enum RetryVerdict { case proceed, stale, unreviewed, unreviewable, choiceChanged }

    /// Server queue: the verdict behind `authorizeRetry` and `authorizeAndBeginRetry`.
    func retryVerdict(_ retry: HeldOpening?, sessionID: SessionID, agentID: AgentID, model: String? = nil) -> RetryVerdict {
        guard let kept = keptStarts[sessionID], !kept.openingPrompts.isEmpty else { return .proceed }
        if let retry {
            guard currentHold(retry, agent: agentID) else { return .stale }
        } else {
            guard !movingThreads.contains(agentID),
                  self.agentID(forSession: sessionID) == agentID,
                  kept.problem != nil, !kept.retrying,
                  kept.openingPrompts.count == 1 else { return .unreviewed }
        }
        // A held set carrying what no review can show (page elements) is refused with
        // the reason and the remedy, even with the reviewed identity. What the hold can't
        // be sent on decides before which engine would send it.
        if kept.openingPrompts.contains(where: { !$0.entry.elements.isEmpty }) { return .unreviewable }
        if let staged = stagedModelPick(for: agentID, heldSession: sessionID, revision: kept.revision) {
            let overrideModel = model.map { AgentEngine.parse($0).model }
            guard (store.state.agents.first(where: { $0.id == agentID })?.engine ?? .pi) == staged.target,
                  store.state.agents.first(where: { $0.id == agentID })?.model == staged.model,
                  overrideModel == nil || overrideModel == staged.model else { return .choiceChanged }
        }
        return .proceed
    }

    private static func checkRetryVerdict(_ verdict: RetryVerdict) throws {
        switch verdict {
        case .proceed: return
        case .stale:
            throw RemoteCreateAgentError("That Retry is stale: the held message changed. Review the thread and Retry again.")
        case .unreviewed:
            throw RemoteCreateAgentError("Retry from the thread's card so the held message is reviewed first.")
        case .unreviewable:
            throw RemoteCreateAgentError("Retry can't send the held message: it carries page elements no review can show. Delete this thread and send it again.")
        case .choiceChanged:
            throw RemoteCreateAgentError("The thread's model changed. Review the thread and Retry again.")
        }
    }

    /// Server queue: where the agent's first start stands, for every client's lists. Live, as a status is.
    func announceStartPhase(_ phase: AgentStartPhase?, agentID: AgentID) {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }), store.state.agents[index].startPhase != phase else { return }
        store.updateLive { $0.agents[index].startPhase = phase }
        let committedState = store.state
        scheduleRemoteState()
        hopToMain { [weak self] in self?.onStateChanged?(committedState) }
    }

    /// Opt-in, at most one retry of a stopped attempt. A missing held opening
    /// means delivery could have happened: never reconstruct it from caller text.
    @MainActor
    public func retryStartup(_ previous: AgentStartupReceipt, launch: AgentLaunchSettings,
                             mcp: @escaping AgentSpawn.MCP = { _, _, _, _, _ in nil }) async throws -> AgentStartupReceipt? {
        let sid = previous.sessionID
        guard !previous.isRetry, var fence = previous.fence,
              let claimed = await enqueueValue({ () -> (agent: Agent, unattended: Bool)? in
            guard self.agentID(forSession: sid) == previous.agentID,
                  let kept = self.keptStarts[sid], kept.problem != nil, !kept.retrying else { return nil }
            if let id = previous.openingID, !kept.openingPrompts.contains(where: { $0.entry.id == id }) { return nil }
            guard let agent = self.store.state.agents.first(where: { $0.id == previous.agentID }) else { return nil }
            // Claim atomically on the server queue so concurrent retries cannot double-spawn.
            self.keptStarts[sid]?.retrying = true
            self.startProblemCleared(kept, sessionID: sid)
            let unattended = Self.unattendedAgentIDs(in: self.store.state).contains(agent.id)
            return (agent, unattended)
        }) else { return nil }
        let agent = claimed.agent

        let (updates, events) = AsyncStream<AgentStartupReceipt.Status>.makeStream(bufferingPolicy: .bufferingNewest(16))
        var spawn = AgentSpawn(agent: agent, cwd: "", settings: launch)
        spawn.mcp = mcp
        fence.replacing = sid
        spawn.fence = fence
        spawn.seedProof = fence.resume
        spawn.startup = AgentStartup(opening: nil, events: events, waitsForBinding: true,
                                     withdrawFailedOpening: claimed.unattended, transferredOpeningID: previous.openingID)
        spawn.stillWanted = { [weak self] in
            guard !Task.isCancelled, let pane = agent.paneID else { return false }
            return self?.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: pane)?.sessionID == sid
        }
        do {
            guard let info = try await respawnAgent(spawn) else {
                await enqueueValue { self.keptStarts[sid]?.retrying = false }
                return nil
            }
            return AgentStartupReceipt(agentID: agent.id, sessionID: info.id, openingID: previous.openingID,
                                       updates: updates, isRetry: true, fence: fence)
        } catch let error as PaneBindingFailed {
            await enqueueValue { self.keptStarts[sid]?.retrying = false }
            killSession(error.sessionID)
            throw error
        } catch {
            await enqueueValue { self.keptStarts[sid]?.retrying = false }
            throw error
        }
    }

    /// Held across process shutdown, conversation copy and the atomic workspace update.
    private var movingThreads: Set<AgentID> = []
    /// Opening receipts stashed until their creator resumes after the worker reaches a stable state.
    var startupReceipts: [(AgentID, AgentStartupReceipt)] = []
    /// Server queue: bumped on Stop, Pause or Delete so in-flight automation starts fail closed.
    var automationStopGeneration: [AutomationID: UInt64] = [:]
    /// Main actor: overlapping Stops, Deletes, or Pauses by automation, before their generation
    /// bumps land. A loop start admitted while the count is positive refuses at entry; one
    /// admitted before captures a stale fence. Raised synchronously at entry, lowered when the
    /// request finishes, so an overlapping request cannot clear another's flag early.
    var stoppingAutomations: [AutomationID: Int] = [:]
    /// Server queue: reviewed delivery evidence for pending existing-thread automation deliveries.
    var automationDeliveryScopes: [UUID: AutomationDeliveryScope] = [:]
    private struct PendingPeerDelivery {
        let agentID: AgentID
        weak var client: ExtensionConnection?
        let sessionID: SessionID?
        let text: String
        let delivery: AgentMessageDelivery
        let fleetResultID: UUID?
        var automationDelivery: UUID?
        var scope: AutomationDeliveryScope? = nil
        let workReportBatch: NativeWorkReportBatch?
        let authorizationLead: AgentID?
        let authorization: (@Sendable () -> Bool)?
        var receipt: OrchestratorReceipt?
        var received = false
        var dispatched = false
    }
    private var peerDeliveries: [Int: PendingPeerDelivery] = [:]
    private var nextPeerDeliveryID = 0

    @discardableResult public func moveThread(_ agentID: AgentID, to spaceID: SpaceID) async throws -> Bool {
        try await relocateThread(agentID, missing: "The destination space's folder is missing.", plan: { state, agent, _ in
            guard agent.worktreePath == nil && agent.worktreeBranch == nil else {
                throw ProjectFileError("worktree_thread", "Worktree threads cannot move between spaces.")
            }
            guard let destination = state.spaces.first(where: { $0.id == spaceID && !$0.hidden }) else {
                throw ProjectFileError("no_such_space", "Choose an existing, non-reserved space on this host.")
            }
            return agent.spaceID == spaceID ? nil : destination.path
        }, apply: { state, index, tab in
            state.agents[index].spaceID = spaceID
            state.tabs[tab].spaceID = spaceID
        })
    }

    /// The Switch branch picker's "move here": points a thread at `path`, another checkout of its
    /// space's repository that already has `branch` checked out (a linked worktree, or the main
    /// checkout), as `moveThread` moves one between spaces: its pi stops and its conversation
    /// follows. No git command runs and neither checkout's files change; the worktree it leaves
    /// stays on disk. In a linked worktree the thread records it and its branch (as a worktree
    /// thread); in the main checkout it is an ordinary thread of its space again. False when it
    /// is already there. The caller restarts its pi. A thread with no project has no repository:
    /// `path` is any folder, `branch` is ignored, and it goes there only once its own folder is gone.
    @discardableResult public func moveThreadToCheckout(_ agentID: AgentID, path: String, branch: String) async throws -> Bool {
        let snapshot = state
        guard let agent = snapshot.agents.first(where: { $0.id == agentID }),
              let from = snapshot.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: agent.paneID ?? PaneID())?.cwd,
              let space = snapshot.spaces.first(where: { $0.id == agent.spaceID }) else {
            throw ProjectFileError("no_such_agent", "The thread no longer exists.")
        }
        let target = PiSessionFolder.realPath((path as NSString).expandingTildeInPath)
        if space.holdsThreads {
            return try await relocateThread(agentID, missing: "That folder is missing.", plan: { _, _, pane in
                guard pane.cwd == from, !Self.folderExists(from) else {
                    throw ProjectFileError("workspace_changed", "The thread's folder changed. Nothing was moved.")
                }
                return target
            }, apply: { _, _, _ in })
        }
        // Read-only git: the folder is a registered checkout of the space's repository, on `branch`.
        let main = try await Task.detached(priority: .userInitiated) { () throws -> Bool in
            let notACheckout = ProjectFileError("not_a_checkout", "That folder is not a checkout of this space's repository.")
            guard let repo = try? GitWorktree.primaryCheckout(at: space.path),
                  (try? GitWorktree.primaryCheckout(at: target)) == repo else { throw notACheckout }
            guard (try? GitWorktree.containsCheckout(repo: repo, checkout: target)) == true else {
                // A worktree moved outside git still names its repository, which lists its old folder.
                guard FileManager.default.fileExists(atPath: target + "/.git") else { throw notACheckout }
                throw ProjectFileError("worktree_moved", "Git still has this worktree at its old folder. Run `git worktree repair` in \(target), then choose it again.")
            }
            guard GitWorktree.currentBranch(repo: target) == branch else {
                throw ProjectFileError("workspace_changed", "That checkout is no longer on \(branch). Nothing was moved.")
            }
            // primaryCheckout's spelling of a path, so /private/tmp and /tmp compare equal.
            return repo == URL(fileURLWithPath: target).resolvingSymlinksInPath().standardized.path
        }.value
        // Another thread already there lends its recorded base.
        let base = agent.worktreeBase ?? snapshot.agents.first { $0.worktreePath.map(PiSessionFolder.realPath) == target }?.worktreeBase
        return try await relocateThread(agentID, missing: "That checkout's folder is missing.", plan: { _, agent, pane in
            guard pane.cwd == from else { throw ProjectFileError("workspace_changed", "The thread changed. Nothing was moved.") }
            return PiSessionFolder.realPath(pane.cwd) == target ? nil : target
        }, apply: { state, index, _ in
            state.agents[index].worktreeBranch = main ? nil : branch
            state.agents[index].worktreePath = main ? nil : target
            state.agents[index].worktreeBase = main ? nil : base
            state.agents[index].checkout = nil
        })
    }

    /// Moves a thread's pi to another folder: refused unless it is an ordinary, idle thread; its
    /// pi stopped, its conversation copied to the folder's session directory, and its pane's cwd
    /// rewritten with `apply`, all or nothing. `plan` validates on the server queue (before the
    /// stop and again before the write) and names the folder, nil when nothing needs moving.
    private func relocateThread(_ agentID: AgentID, missing: String,
                                plan: @escaping (ShepherdState, Agent, LeafPane) throws -> String?,
                                apply: @escaping (inout ShepherdState, Int, Int) -> Void) async throws -> Bool {
        let planned = try await enqueue { () -> (Agent, LeafPane, String)? in
            guard let agent = self.store.state.agents.first(where: { $0.id == agentID }),
                  let tab = self.store.state.tabs.first(where: { $0.id == agent.tabID }),
                  let paneID = agent.paneID, let pane = tab.layout.leaf(withID: paneID) else {
                throw ProjectFileError("no_such_agent", "The thread no longer exists.")
            }
            guard self.store.state.isOrdinaryThread(agent), !self.store.state.isProjectWorker(agentID),
                  !self.store.state.isProjectCoordinator(agentID),
                  !self.store.state.automations.contains(where: { $0.agentID == agentID }) else {
                throw ProjectFileError("not_a_thread", "Only ordinary threads can move.")
            }
            let destination = try plan(self.store.state, agent, pane)
            guard !self.movingThreads.contains(agentID), !self.peerDeliveries.values.contains(where: { $0.agentID == agentID }),
                  agent.status != .working, agent.status != .blocked,
                  agent.waitingOn == nil, self.waitingForPi[agentID, default: []].isEmpty else {
                throw ProjectFileError("thread_active", "Wait until the thread is inactive before moving it.")
            }
            if let session = pane.sessionID.flatMap({ self.sessions[$0] }), session.isAlive {
                guard session.thread?.canMoveSpace == true else {
                    throw ProjectFileError("thread_active", "Finish the turn, questions, queued messages and child work before moving this thread.")
                }
                guard session.thread?.piSessionID == agent.effectivePiSessionID else {
                    throw ProjectFileError("thread_active", "The conversation identity is still updating. Try again when it settles.")
                }
            }
            guard !self.sessions.values.contains(where: {
                if case .rpc(let rpc, _) = $0 { return rpc.isAlive && rpc.launchAgentID == agentID && rpc.id != pane.sessionID }
                return false
            }), !self.agentRequests.values.contains(where: { $0.targetAgentID == agentID }) else {
                throw ProjectFileError("thread_active", "The thread is starting or handling another request. Try again when it is inactive.")
            }
            guard let destination else { return nil }
            self.movingThreads.insert(agentID)
            return (agent, pane, destination)
        }
        guard let (agent, pane, destination) = planned else { return false }
        var copy: ThreadSessionMove?
        do {
            var directory: ObjCBool = false
            let cwd = PiSessionFolder.realPath(destination)
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else {
                throw ProjectFileError("no_such_directory", missing)
            }
            let root = pi.sessionsRoot
            // A Claude Code, Codex or Antigravity thread's own files are keyed by thread, not checkout, and each start names
            // the folder: only an earlier pi conversation moves, when there is one.
            let allowMissing = agent.engine == .claude || agent.engine == .codex || agent.engine == .antigravity
                || (pane.sessionID == nil && agent.piSessionID == nil && agent.lastActiveAt == nil)
            // A Kestrel thread's conversation is Kestrel's to copy (`KestrelSessionFile`).
            let kestrel = agent.engine == .kestrel ? kestrelEngine : nil
            if agent.engine == .kestrel, kestrel == nil {
                throw ProjectFileError("unsupported", "This thread runs on Kestrel, which this Shepherd doesn't have. Nothing was moved.")
            }
            _ = try await Task.detached(priority: .userInitiated) {
                if let kestrel {
                    return try ThreadSessionMove.preflight(sessionID: agent.effectivePiSessionID, from: pane.cwd, to: cwd, kestrel: kestrel, allowMissing: allowMissing)
                }
                return try ThreadSessionMove.preflight(sessionID: agent.effectivePiSessionID, from: pane.cwd, to: cwd, root: root, allowMissing: allowMissing)
            }.value
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    guard let sessionID = pane.sessionID, case .rpc(let rpc, let thread)? = self.sessions[sessionID], rpc.isAlive else {
                        continuation.resume(); return
                    }
                    // Ask pi too: its own queue can contain work not yet reported to the host.
                    rpc.request(.getState, timeout: 5) { result in
                        guard thread.canMoveSpace, case .success(let response) = result, response.success,
                              response.data?["isStreaming"]?.boolValue == false,
                              response.data?["isCompacting"]?.boolValue == false,
                              response.data?["pendingMessageCount"]?.doubleValue == 0 else {
                            continuation.resume(throwing: ProjectFileError("thread_active", "The thread is active or its idle state could not be verified. Nothing was moved."))
                            return
                        }
                        self.startRecords[sessionID]?.requestStop()
                        rpc.kill()
                        continuation.resume()
                    }
                }
            }
            if let sessionID = pane.sessionID {
                let deadline = ContinuousClock.now + .seconds(10)
                while await sessionInfo(sessionID: sessionID)?.isAlive == true {
                    guard ContinuousClock.now < deadline else { throw ProjectFileError("move_timeout", "The thread did not stop. Nothing was moved.") }
                    try await Task.sleep(for: .milliseconds(40))
                }
            }
            copy = try await Task.detached(priority: .userInitiated) {
                if let kestrel {
                    return try ThreadSessionMove.prepare(sessionID: agent.effectivePiSessionID, from: pane.cwd, to: cwd, kestrel: kestrel, allowMissing: allowMissing)
                }
                return try ThreadSessionMove.prepare(sessionID: agent.effectivePiSessionID, from: pane.cwd, to: cwd, root: root, allowMissing: allowMissing)
            }.value
            let folderGone = !Self.folderExists(pane.cwd)
            try await enqueue {
                guard let index = self.store.state.agents.firstIndex(where: { $0.id == agentID }),
                      self.store.state.agents[index].spaceID == agent.spaceID,
                      self.store.state.agents[index].effectivePiSessionID == agent.effectivePiSessionID,
                      self.store.state.agents[index].worktreePath == agent.worktreePath,
                      self.store.state.agents[index].worktreeBranch == agent.worktreeBranch,
                      let tab = self.store.state.tabs.firstIndex(where: { $0.id == agent.tabID }),
                      self.store.state.tabs[tab].layout.leaf(withID: pane.id)?.cwd == pane.cwd,
                      (try? plan(self.store.state, self.store.state.agents[index], pane)) == destination else {
                    throw ProjectFileError("workspace_changed", "The thread or destination changed. Nothing was moved.")
                }
                try self.mutateState {
                    apply(&$0, index, tab)
                    $0.tabs[tab].layout = $0.tabs[tab].layout.updatingLeaf(pane.id) { $0.cwd = cwd }
                    guard folderGone else { return }
                    // Its terminals lost that folder too; a running shell is left where it is.
                    for leaf in $0.tabs[tab].layout.leaves where leaf.agentID == nil && leaf.isReview != true {
                        if let session = leaf.sessionID, self.sessions[session]?.isAlive == true { continue }
                        guard let moved = Self.relocated(leaf.cwd, from: pane.cwd, to: cwd) else { continue }
                        $0.tabs[tab].layout = $0.tabs[tab].layout.updatingLeaf(leaf.id) { $0.cwd = moved }
                    }
                }
            }
        } catch {
            if let copy {
                do { try await Task.detached { try copy.rollback() }.value }
                catch { ShepherdLog.warning("Thread move rollback left a conversation copy: \(error)") }
            }
            await enqueueValue { _ = self.movingThreads.remove(agentID) }
            throw error
        }
        if let copy {
            do { try await Task.detached { try copy.finish() }.value }
            catch { ShepherdLog.warning("Thread moved; old conversation backup retained: \(error)") }
        }
        await enqueueValue { _ = self.movingThreads.remove(agentID) }
        return true
    }

    /// Cancel stops pi and its owned descendants, not a person's terminals in the same tab.
    private func terminateFleetThread(_ id: AgentID) {
        guard store.state.agents.contains(where: { $0.id == id && $0.dispatchedFrom != nil && $0.movedTo == nil }) else { return }
        fleet?.dispatch.cancelDispatches(ownedBy: id)
        if let thread = rpcThread(forAgent: id), let session = sessions[thread.session.id], session.isAlive {
            let sessionID = thread.session.id
            startRecords[sessionID]?.requestStop()
            clearAgentRecovery(sessionID: sessionID)
            session.thread?.pushRunArmed = false
            // A pi abort and even SIGTERM can leave tools running. The session owns the
            // group and captures descendants before signaling; no scan by cwd or name.
            session.signalProcessGroup(SIGKILL)
        }
        _ = sweepThreadProcesses(id)
        applyAgentQuestion(agentID: id, question: nil)
        applyAgentStatus(agentID: id, status: .idle)
    }

    /// Stops an agent's pi without retiring its agent (`SessionExit.keepsAgent`).
    public func stopKeepingAgent(sessionID: SessionID) async {
        await enqueueValue {
            guard case .rpc(let session, _)? = self.sessions[sessionID], session.isAlive else { return }
            self.clearAgentRecovery(sessionID: sessionID)
            self.startRecords[sessionID]?.requestStop()
            self.sessions[sessionID]?.thread?.startup?.finish(.cancelled)
            ShepherdLog.info("rpc session \(sessionID) stop requested; its agent stays")
            self.sessions[sessionID]?.thread?.pushRunArmed = false
            session.kill()
        }
    }

    /// `adopting`: an agent the build before this one launched, whose process goes on; nothing is spawned, admitted or prompted.
    private func makeSessionOnQueue(params: CreateSessionParams, resuming: String? = nil, adopting: HostHandoff.Agent? = nil, startup: AgentStartup? = nil) throws -> SessionInfo {
        try requireStarted()
        guard pendingAdoption == nil else { throw SessionServerError.conflict("Shepherd is finishing an update. Try again in a moment.") }
        guard !hostUpdateReserved else { throw ProjectFileError("host_updating", "Host update in progress.") }
        guard !projectFolderOperation else { throw ProjectFileError("project_busy", "A project folder operation is in progress. Retry after it completes.") }
        let server = self
        weak let serverWeak = server
        if params.runtime == .rpc {
            if adopting == nil, let raw = params.env?["SHEPHERD_AGENT_ID"] {
                let agent = AgentID(rawValue: raw)
                guard !movingThreads.contains(agent) else { throw ProjectFileError("thread_moving", "This thread is moving to another space.") }
                // The fence of a move to another Mac: a tombstone never starts a pi again, and a thread being moved starts none either
                // (its conversation and worktree are on their way out).
                guard store.state.agents.first(where: { $0.id == agent })?.movedTo == nil else {
                    throw ProjectFileError("thread_moved", "This thread moved to another Mac.")
                }
                guard fleet?.dispatch.isMoving(agent) != true else { throw ProjectFileError("thread_moving", "This thread is moving to another Mac.") }
                if store.state.isProjectCoordinator(agent) || projectLaunches.contains(agent) || executionWorkers.contains(agent) {
                    try requireProjectsEnabled()
                    if store.state.isProjectCoordinator(agent) || projectLaunches.contains(agent) {
                        guard store.state.projects.contains(where: { p in
                            !p.paused && projectRunStarts[p.id] != nil
                                && (p.coordinatorAgentID == agent || p.tasks.contains { $0.workerAgentID == agent && $0.phase == .reserved })
                        }) else { throw LogicalProjectsError("project_paused", "Project launch admission was revoked.") }
                    }
                    if executionWorkers.contains(agent) {
                        guard store.state.projectExecutions.contains(where: {
                            $0.assignment?.reservedWorkerID == agent && $0.phase == .reserved && !executionCancelled.contains($0.key)
                        }) else { throw LogicalProjectsError("execution_cancelled", "Execution launch admission was revoked.") }
                    }
                }
            }
            if adopting == nil, params.env?["SHEPHERD_PROJECT_COORDINATOR"] == "1" {
                guard let raw = params.env?["SHEPHERD_AGENT_ID"],
                      store.state.agents.contains(where: { $0.id.rawValue == raw && $0.coordinatorFor != nil }) else {
                    throw LogicalProjectsError("no_such_project", "Coordinator was deleted before launch.")
                }
            }
            // A coordinator's project extension takes the owner's own inputs only under this launch's secret, so nothing the person
            // types can pass for one (`RPCThreadState.markProjectInput`).
            var launch = params
            let coordinator = params.env?["SHEPHERD_AGENT_ID"].map { store.state.isProjectCoordinator(AgentID(rawValue: $0)) } ?? false
            // Only pi's project extension takes a mark off; another harness's coordinator keeps its inputs with the thread instead.
            let onPi = params.env?["SHEPHERD_AGENT_ID"].flatMap { id in store.state.agents.first { $0.id.rawValue == id } }?.runsOnPi != false
            let inputMark = adopting != nil ? adopting?.thread.projectInputMark : coordinator && onPi && params.env?["SHEPHERD_PROJECT_CONTEXT"] != nil ? UUID().uuidString : nil
            if let inputMark { launch.env?["SHEPHERD_PROJECT_INPUT_MARK"] = inputMark }
            // Only the serving host can advertise the read-only helper lookup (not a newer client). A launch
            // whose pi stands in for a harness the host doesn't have opts out by presetting the route to "0".
            if onPi, !coordinator, launch.env?["SHEPHERD_NATIVE_CHILDREN"] == "1", launch.env?["SHEPHERD_CHILD_MODEL_ROUTE"] != "0" {
                launch.env?["SHEPHERD_CHILD_MODEL_ROUTE"] = "1"
                launch.env?["SHEPHERD_CHILD_MODEL_CANCEL"] = "1"
            }
            let sessionQueue = DispatchQueue(label: "shepherd.rpc", target: queue)
            let session: RPCSession
            var threadMarker: String?
            if let adopting {
                threadMarker = adopting.marker
                session = RPCSession(adopting: adopting.session, queue: sessionQueue)
            } else {
                writeServiceTierFile(forLaunch: params)
                do {
                let marker = params.env?["SHEPHERD_AGENT_ID"].map { raw in
                    let agent = AgentID(rawValue: raw)
                    // A delayed sweep keeps its old markers, never the replacement pi's.
                    let marker = UUID().uuidString
                    threadProcessMarkers[agent, default: []].insert(marker)
                    return marker
                }
                threadMarker = marker
                session = try RPCSession(params: launch, queue: sessionQueue, processMarker: marker)
                } catch {
                    throw PTYSession.SpawnError(message: String(describing: error))
                }
            }
            let sid = session.id
            launchEnvironments = launchEnvironments.filter { sessions[$0.key]?.isAlive == true }
            launchEnvironments[sid] = (launch.env ?? [:], threadMarker)
            session.beforeOffQueueDecode = beforeOffQueueDecode
            session.dropsSignal = dropsSignal
            let thread = RPCThreadState(session: session, queue: sessionQueue, originStore: originStore)
            thread.projectInputMark = inputMark
            thread.keepsProjectInputs = coordinator && !onPi
            thread.stallBound = threadStallBound
            thread.awakeNow = threadAwakeClock
            thread.workAdmission = { [weak self] in self?.hostUpdateReserved == false }
            if adopting == nil, let id = session.launchAgentID {
                do { thread.recoveryAtLaunch = try agentRecovery.checkpoint(for: id) }
                catch { ShepherdLog.warning("Could not read agent recovery checkpoint") }
            }
            thread.defaultQueueMode = defaultQueueMode
            thread.takesSuggestions = Self.suggestsPrompts(environment: params.env ?? [:])
            thread.suggests = promptSuggestions.on && thread.takesSuggestions
            thread.onSuggest = { [weak serverWeak, weak thread] prompt, done in
                guard let server = serverWeak, let thread else { done(nil); return }
                server.suggestPrompt(prompt, for: thread, sessionQueue: sessionQueue, done: done)
            }
            thread.hiddenCommands = hiddenSlashCommands
            thread.setGoalsEnabled(goalsEnabled, notifyController: false)
            thread.onCommandsListed = { [weak serverWeak] listed in serverWeak?.mergeSlashCommands(listed) }
            let launched = session.launchAgentID.flatMap { id in store.state.agents.first(where: { $0.id == id }) }
            thread.savesCallsAtTheirEnd = launched?.engine?.savesCallsAtTheirEnd == true
            if !onPi || params.env?["SHEPHERD_HARNESS_ENGINE"] != nil || launched?.runsOnPi == false {
                thread.enginesKeepServiceTier = true
                thread.usesHarnessTiming = true
            }
            thread.applyServiceTier = { [weak serverWeak] tier, done in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { done("The agent is gone."); return }
                do {
                    try server.applyServiceTier(tier, to: agentID)
                    done(nil)
                } catch {
                    done("Couldn't change the speed: \(error)")
                }
            }
            thread.onParentInput = { [weak serverWeak] waiting in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                HostChildren.runtime(for: agentID.rawValue)?.parentInput(waiting: waiting)
                guard let children = server.clients.values.first(where: { $0.childrenAgentID == agentID }) else { return }
                server.reply(.parentInput(waiting: waiting), to: children)
            }
            // pi's compaction settings, as this pi reads them: Shepherd's pi home (the launcher
            // pins it, whatever the environment says) and the project's own. Read, never written.
            let piDirectory = pi.home
            let cwd = params.cwd
            thread.usesClaudeContext = params.env?["SHEPHERD_HARNESS_ENGINE"] == AgentEngine.claude.rawValue
            thread.usesMuseContext = params.env?["SHEPHERD_HARNESS_ENGINE"] == AgentEngine.muse.rawValue
            thread.usesCodexContext = params.env?["SHEPHERD_HARNESS_ENGINE"] == AgentEngine.codex.rawValue
            thread.usesAntigravityContext = params.env?["SHEPHERD_HARNESS_ENGINE"] == AgentEngine.antigravity.rawValue
            thread.compactionSettings = { model in PiConfig.compactionSettings(model: model, cwd: cwd, in: piDirectory) }
            // pi is idle and nothing continues (the run a done was held across has settled, or the
            // queue did not go after all): the agent is done even though its report was held.
            // Stop on a thread cancels the work it sent to other Macs, and nothing wakes it back up.
            thread.onStopRequested = { [weak serverWeak] explicit in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                server.withdrawPendingAutomationPeerDeliveries(forAgent: agentID)
                HostChildren.runtime(for: agentID.rawValue)?.parentStopped(explicit: explicit)
                if let children = server.clients.values.first(where: { $0.childrenAgentID == agentID }) {
                    server.reply(.stopManagedBash(sweepChildren: explicit ? true : nil), to: children)
                }
                server.queue.async { server.fleet?.dispatch.cancelDispatches(ownedBy: agentID) }
            }
            thread.onIdleAfterQueue = { [weak serverWeak] in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid),
                      server.store.state.agents.first(where: { $0.id == agentID })?.status == .working else { return }
                server.applyAgentStatus(agentID: agentID, status: .done)
            }
            // Card actions go to the children extension's control channel, never the parent model.
            thread.stopProjectChildren = { [weak serverWeak] explicit, done in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid), let scope = server.currentProjectChildScope[agentID],
                      !server.projectChildStopped.contains(scope) else { done(nil); return }
                server.commandProjectChildren(scope, action: .stop, sweepChildren: explicit ? true : nil) { error in
                    if error == nil { server.projectChildDrained.insert(scope) }
                    done(error)
                }
            }
            thread.dispatchQueueChild = { [weak serverWeak] requestID, text, images, done in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { done("Agent is gone."); return }
                server.startQueueChild(agentID: agentID, requestID: requestID, text: text, images: images, completion: done)
            }
            thread.dispatchSubagentCommand = { [weak serverWeak] runID, action, text, mode, done in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { done("Agent is gone."); return }
                server.sendChildCommand(agentID: agentID, runID: runID, action: action, text: text, mode: mode, completion: done)
            }
            let pictureFolders = { [weak serverWeak, weak thread] (preview: Bool) -> [String]? in
                guard let server = serverWeak, let thread else { return nil }
                // The thread's own folders: where its pi runs, its pane's folder, its worktree.
                var folders = [thread.session.cwd]
                if let agentID = server.agentID(forSession: sid), let agent = server.store.state.agents.first(where: { $0.id == agentID }) {
                    let state = server.store.state
                    if let layout = state.tabs.first(where: { $0.id == agent.tabID })?.layout {
                        // Keep the dock's existing roots. A preview never borrows a sibling pane's folder.
                        let pane = preview ? agent.paneID.flatMap { layout.leaf(withID: $0) } : layout.firstLeaf
                        if let cwd = pane?.cwd { folders.append(cwd) }
                    }
                    if let worktree = agent.worktreePath { folders.append(worktree) }
                }
                return folders
            }
            thread.drawQuestionPictures = { [weak serverWeak] specs, done in
                guard let server = serverWeak, let folders = pictureFolders(false) else { return done([:]) }
                server.drawQuestionPictures(specs, folders: folders, done: done)
            }
            thread.drawQuestionPreview = { [weak serverWeak] source, done in
                guard let server = serverWeak, let folders = pictureFolders(true) else { return done(nil) }
                server.drawQuestionPreview(source, folders: folders, done: done)
            }
            thread.onGoalAbsent = { [weak serverWeak] in
                guard let server = serverWeak, let agentID = server.goalAgent(forSession: sid),
                      let index = server.store.state.agents.firstIndex(where: { $0.id == agentID }),
                      server.store.state.agents[index].goalState != nil else { return }
                server.endRestoredGoalWait(agentID)
                server.store.updateLive {
                    $0.agents[index].goalState = nil
                    $0.agents[index].goalWaitingOn = nil
                }
                let state = server.store.state
                server.scheduleRemoteState()
                server.hopToMain { [weak server] in server?.onStateChanged?(state) }
            }
            thread.onGoalChanged = { [weak serverWeak, weak thread] goal in
                guard let server = serverWeak, let agentID = server.goalAgent(forSession: sid),
                      let index = server.store.state.agents.firstIndex(where: { $0.id == agentID }) else { return }
                let agent = server.store.state.agents[index]
                let previous = agent.goalState
                // An inline goal has no ordinary user message to fill an empty
                // thread's label while the two title passes run.
                if let goal, goal.isActive, previous == nil || previous == NativeGoalState.ready.rawValue,
                   !agent.nameIsFinal, agent.name == NewAgentConfig.provisionalName(for: nil) {
                    server.applyAgentName(agentID: agentID, name: NewAgentConfig.provisionalName(for: goal.text),
                                          sessionID: nil, provisional: true)
                }
                server.store.updateLive {
                    $0.agents[index].goalState = goal?.state.rawValue
                    $0.agents[index].goalWaitingOn = goal?.state == .needsYou ? goal?.metaLabel : nil
                }
                let question = RPCThreadState.question(in: thread?.dialogs ?? [])
                // An open dialog already published its own title and short reason.
                if question == nil { server.applyAgentQuestion(agentID: agentID, question: nil) }
                // A thread no pane holds yet is still starting: only a goal that waits on the person says anything of its status.
                if server.agentID(forSession: sid) != nil || goal?.state == .needsYou {
                    server.applyAgentStatus(agentID: agentID, status: goal?.state == .needsYou || question != nil ? .blocked
                                           : thread?.running == true ? .working : .done)
                }
                let state = server.store.state
                server.scheduleRemoteState()
                // The goal's banners are its watcher's (`ThreadBanners`), from this state.
                server.hopToMain { [weak server] in server?.onStateChanged?(state) }
            }
            thread.onRecoveryChanged = { [weak serverWeak, weak thread] in
                guard let server = serverWeak, let thread, server.isStarted else { return true }
                if thread.restoringRecovery, thread.isServable, !thread.historyUnread, thread.recoveryAtLaunch != nil {
                    server.restoreAgentRecovery(sessionID: sid)
                    return !thread.restoringRecovery
                } else {
                    return server.checkpointAgentRecoveryAsync(sessionID: sid, thread: thread)
                }
            }
            thread.onPrepareRecovery = { [weak serverWeak, weak thread] candidate, progress, authorized, done in
                guard let server = serverWeak, let thread else { done(false); return }
                server.stageAgentRecovery(sessionID: sid, thread: thread, candidate: candidate, cancellation: progress, authorized: authorized, completion: done)
            }
            thread.onRevision = { [weak serverWeak] in serverWeak?.threadRevised(sessionID: sid) }
            thread.onQuestionsRestored = { [weak serverWeak] in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                server.endKeptQuestion(agentID: agentID)
            }
            thread.onQuestionChanged = { [weak serverWeak] question in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                // A host that is stopping takes its cards down; the questions are still open.
                if server.isStarted { server.keepQuestion(question?.title, agentID: agentID) }
                server.applyAgentQuestion(agentID: agentID, question: question?.title, reason: question?.reason, dialogID: question?.id)
                if let thread = server.rpcThread(forAgent: agentID) { server.applyHarnessStatus(agentID: agentID, thread: thread) }
                server.projectWorkerQuestion(agentID: agentID, title: question?.title)
                if let thread = server.rpcThread(forAgent: agentID) { server.executionQuestion(agentID: agentID, thread: thread) }
            }
            // A queued message carrying design references was taken back before pi read it: its
            // grants and copies go.
            thread.onDesignPayloadsWithdrawn = { [weak serverWeak] payloads in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                Task { await server.withdrawDesignReferences(payloads, from: agentID) }
            }
            thread.onCommandActivity = { [weak serverWeak] running in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                server.fleetCommandAgents.set(agentID, running)
            }
            thread.fleetResultRead = { [weak serverWeak] in serverWeak?.fleet?.dispatch.readResults.contains($0) == true }
            thread.onFleetToolAnswer = { [weak serverWeak, weak thread] output in
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid) else { return }
                // These harnesses may cut a long answer before their model reads it, and don't say so.
                let mayCut = thread.usesCodexContext || thread.usesMuseContext || thread.usesAntigravityContext
                server.fleet?.dispatch.resultRead(by: agentID, in: output, limit: mayCut ? 8 * 1024 : .max)
            }
            thread.onToolFinished = { [weak serverWeak] name in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                server.sendToLocalApps(.toolFinished(agentID: agentID, tool: name))
                server.hopToMain { [weak server] in server?.onAgentToolFinished?(agentID, name) }
            }
            // A Kestrel thread's Shepherd tools are the host's own: it registers them before anything else is asked of the
            // thread, and runs each call off the queues (`ShepherdHostTools`). So is its child runtime (`HostChildren`).
            var hostChildren: HostChildren?
            if params.env?[KestrelLaunch.hostToolsKey] == "1", let agent = session.launchAgentID {
                thread.hostTools = ShepherdHostTools(agentID: agent.rawValue, connect: { [weak serverWeak] in
                    guard let server = serverWeak else { throw ToolFailure("Shepherd is not reachable.", code: "disconnected") }
                    return try server.hostToolsConnection(agentID: agent, sessionID: sid)
                }, send: { [weak session] command in
                    sessionQueue.async {
                        guard let session, session.isAlive, !session.send(command),
                              case .toolResponse(let id, _, _) = command else { return }
                        // An answer the channel can't take (a picture past its limit) still ends the call.
                        session.send(.toolResponse(id: id, content: [.text("The tool's answer was too large to send.")], isError: true))
                    }
                })
                // What pi's Shepherd extensions do (questions, goals, hooks, titles), the host does for it over its RPC.
                let sessionID = store.state.agents.first { $0.id == agent }?.effectivePiSessionID ?? sid.rawValue
                let features = KestrelFeatures(agentID: agent, sessionID: sessionID, cwd: params.cwd, environment: params.env ?? [:],
                                               userHome: pi.userHome, stateDirectory: kestrelStateDirectory, queue: sessionQueue)
                features.session = session
                features.thread = thread
                features.namer?.generateExternal = { [pi, kestrelEngine, cwd = params.cwd, weak session] choice, prompt, finish in
                    Task {
                        let title = await choice.title(prompt: prompt, pi: pi, kestrel: kestrelEngine, cwd: cwd)
                        sessionQueue.async {
                            guard session?.isAlive == true else { return }
                            finish(title)
                        }
                    }
                }
                features.onName = { [weak serverWeak] name, provisional in
                    serverWeak?.applyAgentName(agentID: agent, name: name, sessionID: nil, provisional: provisional)
                }
                features.siblingNames = { [weak serverWeak] in
                    serverWeak?.store.state.agents.filter { $0.id != agent }.map(\.name) ?? []
                }
                thread.kestrelFeatures = features
                // Its remote MCP servers' sign-ins are pi's, answered from pi's store and renewed as pi renews them.
                let signIns = kestrelSignIns.signIns(for: agent)
                if !signIns.isEmpty {
                    let piHome = pi.home, renew = KestrelMCPCredentials.renewal(pi)
                    features.mcpCredential = { request in
                        await KestrelMCPCredentials.answer(request, signIns: signIns, piHome: piHome, renew: renew)
                    }
                }
                session.interceptCommand = { [weak features] command, answer in features?.intercept(command, answer: answer) ?? false }
                hostChildren = startHostChildren(agentID: agent, env: params.env ?? [:], cwd: params.cwd, session: session, sessionQueue: sessionQueue,
                                                 threadMarker: threadMarker, hostTools: thread.hostTools, adopting: adopting?.children)
                features.children = hostChildren
            }
            session.onEvent = { [weak thread, weak serverWeak] event in
                hostChildren?.parentEvent(event)
                switch event {
                case .toolRequest(let id, let name, let arguments, let toolCallID):
                    if let features = thread?.kestrelFeatures, features.handlesTool(name) {
                        features.call(id: id, name: name, arguments: arguments)
                    } else {
                        thread?.hostTools?.call(id: id, name: name, arguments: arguments, toolCallID: toolCallID)
                    }
                    return
                case .toolCancel(let id, _):
                    thread?.kestrelFeatures?.cancel(id: id)
                    thread?.hostTools?.cancel(id: id)
                    return
                case .harnessRequest(let kind, let id, let fields):
                    if let features = thread?.kestrelFeatures { features.handle(kind: kind, id: id, fields: fields) }
                    return
                default:
                    break
                }
                thread?.kestrelFeatures?.observe(event)
                if case .sessionInfoChanged(let name) = event {
                    if let name, let thread, let server = serverWeak, let agentID = server.agentID(forSession: sid) {
                        server.sessionNameChanged(name, agentID: agentID, owner: thread)
                    }
                }
                thread?.handle(event)
                if case .messageEnd(let message) = event, message.role == "assistant", message.stopReason == "error",
                   let provider = message.provider, let error = message.errorMessage, let server = serverWeak,
                   let agentID = server.agentID(forSession: sid) {
                    server.hopToMain { [weak server] in server?.onAgentProviderError?(agentID, provider, error) }
                    server.fleet?.providerFailed(provider: provider, error: error)
                }
                // pi emits custom message_end only after appending it to session history. A
                // report receipt on the extension socket alone would not prove that append.
                if case .messageEnd(let message) = event, message.role == "custom", message.customType == "shepherd-peer-report",
                   let raw = message.details?["shepherdPeerDeliveryID"]?.doubleValue, raw.isFinite,
                   let id = Int(exactly: raw), let server = serverWeak,
                   let pending = server.peerDeliveries[id], pending.delivery == .report,
                   pending.sessionID == sid, pending.agentID == server.agentID(forSession: sid) {
                    server.peerDeliveries.removeValue(forKey: id)
                }
            }
            startRecords[sid] = PiStartRecord(resuming: resuming)
            let diagnosticStart = ContinuousClock.now
            if onDiagnosticDuration != nil {
                thread.onDiagnosticDuration = { [weak serverWeak] operation, seconds in
                    serverWeak?.diagnosticDuration(operation, seconds: seconds)
                }
            }
            if onDiagnosticActivity != nil {
                thread.onDiagnosticActivity = { [weak serverWeak] activity in
                    guard let server = serverWeak else { return }
                    server.hopToMain { [weak server] in server?.onDiagnosticActivity?(activity) }
                }
            }
            if onDiagnosticActivityDetails != nil {
                thread.onDiagnosticActivityDetails = { [weak serverWeak] activity, details in
                    guard let server = serverWeak else { return }
                    server.hopToMain { [weak server] in server?.onDiagnosticActivityDetails?(activity, details) }
                }
            }
            let launchAgent = session.launchAgentID?.rawValue ?? ""
            thread.onServable = { [weak serverWeak] in
                // Its reads can finish after its pi exited, which took the record: a dead pi serves nothing.
                guard let server = serverWeak, server.sessions[sid] != nil, server.startRecords[sid] != nil else { return }
                StartTimeline.mark("pi.ready", launchAgent)
                server.startRecords[sid]?.served()
                if let agent = server.agentID(forSession: sid) {
                    if server.sessions[sid]?.thread?.startup == nil { server.announceStartPhase(nil, agentID: agent) }
                    server.recordAgentFailure(agentID: agent, nil)
                    server.fleet?.dispatch.takeUpEndedRuns(of: agent)
                }
                server.diagnosticDuration("agent.start", since: diagnosticStart)
                server.restoreAgentRecovery(sessionID: sid)
                server.unannouncedServable.insert(sid)
                server.announceServableThreads()
                for id in server.peerDeliveries.keys.sorted() where server.peerDeliveries[id]?.sessionID == sid {
                    server.dispatchPeerTask(id)
                }
                server.projectRuntimeReady(agentID: server.agentID(forSession: sid))
                server.executionReady(agentID: server.agentID(forSession: sid))
            }
            thread.onStartupExpired = { [weak serverWeak] in serverWeak?.startRecords[sid]?.requestStop(.timedOut) }
            thread.onStartupEnded = { [weak serverWeak, weak thread] _ in
                // One that never served is told by its exit, with why. One that did is up, whatever became of its message.
                guard thread?.isServable == true, let server = serverWeak, let agent = server.agentID(forSession: sid) else { return }
                server.announceStartPhase(nil, agentID: agent)
            }
            session.onStderr = { [weak serverWeak, weak session] line in
                ShepherdLog.info("rpc session \(sid) stderr: \(line)")
                guard serverWeak?.startRecords[sid]?.note(stderr: line) == true else { return }
                ShepherdLog.warning("rpc session \(sid) would start a new conversation in place of \(resuming ?? "-"); stopping it")
                session?.kill()
            }
            session.onExit = { [weak serverWeak, weak thread] code in
                if serverWeak?.startRecords[sid]?.stop == .requested {
                    thread?.startup?.finish(.cancelled)
                } else {
                    let status = code.map { " (exit code \($0))" } ?? ""
                    thread?.startup?.finish(.failed("The harness exited during startup" + status + "."))
                }
                // The turn ended with its pi: no later one continues in its place.
                if let server = serverWeak, let agentID = server.agentID(forSession: sid) { server.continueOnSwitchedAccount.remove(agentID) }
                thread?.cancelPreparingPrompts()
                // The Undo of a deleted message ends with its pi: its design references go now.
                thread?.withdrawDeletedDesignPayloads(all: true)
                thread?.hostTools?.end()
                thread?.kestrelFeatures?.end()
                if let hostChildren {
                    HostChildren.unregister(hostChildren)
                    Thread.detachNewThread { hostChildren.shutdown() }
                }
                // A question pi can no longer take keeps no pictures, and a drawing under way lands nowhere.
                thread?.questionPicturesEnd()
                serverWeak?.sessionDidExit(sid, code: code)
            }
            thread.beforePrompt = { [weak serverWeak, weak thread] completion in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { completion(); return }
                let capture = {
                    let phase = Self.storageSignposter.beginInterval("Before prompt capture", id: Self.storageSignposter.makeSignpostID())
                    server.changes.prepareTurn(agentID: agentID) {
                        Self.storageSignposter.endInterval("Before prompt capture", phase)
                        sessionQueue.async(execute: completion)
                    }
                }
                // A thread on a harness other than pi hears its Project's live context before the run, as pi's project extension
                // tells pi's (`ProjectLiveContext`), and a design's agent its design's facts, as pi's design extension tells pi's
                // (`DesignLiveContext`). Each is its own section of the thread's instructions.
                func instruct(_ block: String?, section: String, then next: @escaping () -> Void) {
                    guard let block else { next(); return }
                    sessionQueue.async {
                        guard let thread else { next(); return }
                        thread.session.request(.setInstructions(text: block, section: section), timeout: 10) { _ in next() }
                    }
                }
                server.projectLiveContext(agentID: agentID) { project in
                    instruct(project, section: ProjectLiveContext.instructionsSection) {
                        server.queue.async {
                            server.designLiveContext(agentID: agentID) { design in
                                instruct(design, section: DesignLiveContext.instructionsSection, then: capture)
                            }
                        }
                    }
                }
            }
            thread.captureSettledTurn = { [weak serverWeak] completion in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { completion(); return }
                server.changes.turnSettled(agentID: agentID) {
                    sessionQueue.async(execute: completion)
                }
            }
            thread.discardPreparedTurn = { [weak serverWeak] in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                server.changes.promptDiscarded(agentID: agentID)
                server.changes.captureQueue(agentID).async {
                    _ = server.changes.preparedTurns.withValue { $0.removeValue(forKey: agentID) }
                }
            }
            thread.onUserMessageConsumed = { [weak serverWeak, weak thread] operation, entry in
                thread?.startup?.consumed(operation)
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid) else { return }
                if let operation, server.runLog.delivery(operation, agentID: agentID, status: .consumed) {
                    server.automationDeliveryScopes.removeValue(forKey: operation)
                    thread.automationTurnIDs.insert(operation)
                }
                server.designMergeMessageConsumed(operation: operation)
                server.projectChildUserStarted(agentID: agentID, thread: thread, operation: operation)
                if let operation { server.projectPromptStarted(agentID: agentID, deliveryID: operation) }
                server.executionUserStarted(agentID: agentID, session: thread.piSessionID, generation: thread.generation, operation: operation, entryID: entry)
            }
            thread.isAutomationDelivery = { [weak serverWeak] operation in
                guard let server = serverWeak, let agent = server.agentID(forSession: sid) else { return false }
                return server.runLog.ownsDelivery(operation, agentID: agent)
            }
            thread.permitsAutomationDelivery = { [weak serverWeak] operation in
                guard let server = serverWeak, let agent = server.agentID(forSession: sid) else { return false }
                return server.permitsAutomationDelivery(operation, agentID: agent)
            }
            thread.onQueuedMessageRemoved = { [weak serverWeak] operation in
                guard let server = serverWeak, let agent = server.agentID(forSession: sid) else { return }
                server.automationDeliveryScopes.removeValue(forKey: operation)
                server.runLog.delivery(operation, agentID: agent, status: .withdrawn)
            }
            thread.onAutomationDeliveryFailed = { [weak serverWeak] operation, code, message in
                guard let server = serverWeak, let agent = server.agentID(forSession: sid) else { return }
                server.automationDeliveryScopes.removeValue(forKey: operation)
                let automation = server.runLog.automationOwningDelivery(operation).flatMap { id in
                    server.store.state.automations.first { $0.id == id }
                }
                switch code {
                case "send_cancelled":
                    server.runLog.delivery(operation, agentID: agent, status: .withdrawn)
                case "delivery_changed", "persist_failed", "queue_full", "host_updating", "native_starting":
                    server.runLog.delivery(operation, agentID: agent, status: .refusedNotSent(message))
                default:
                    if server.runLog.delivery(operation, agentID: agent, status: .refused(message)),
                       let automation, automation.isTriggered {
                        Task { await server.automationTriggers.startupFailed(automation) }
                    }
                }
            }
            thread.onUnconsumedDispatchRetired = { [weak serverWeak, weak thread] deliveryID in
                thread?.startup?.retired(deliveryID)
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid),
                      server.rpcThread(forAgent: agentID) === thread else { return }
                server.automationDeliveryScopes.removeValue(forKey: deliveryID)
                if server.runLog.delivery(deliveryID, agentID: agentID, status: .refused("Opening delivery was not confirmed.")),
                   let automation = server.runLog.automationOwningDelivery(deliveryID).flatMap({ id in
                       server.store.state.automations.first { $0.id == id }
                   }), automation.isTriggered {
                    Task { await server.automationTriggers.startupFailed(automation) }
                }
                server.projectPromptRetired(agentID: agentID, deliveryID: deliveryID, thread: thread)
            }
            thread.collectingReview = { [weak serverWeak] dispatch in
                guard let server = serverWeak, server.agentID(forSession: sid) == dispatch.thread else { return false }
                return server.store.state.agents.contains { $0.orchestrator?.work(of: dispatch.thread)?.expectsReview(dispatch.token) == true }
            }
            thread.onReviewWithdrawn = { [weak serverWeak] dispatch in serverWeak?.withdrawReview(dispatch) }
            thread.onFinalReply = { [weak serverWeak, weak thread] dispatch, reply, final in
                guard let server = serverWeak, let thread, server.agentID(forSession: sid) == dispatch.thread,
                      server.rpcThread(forAgent: dispatch.thread) === thread else { return }
                server.keepReviewReply(reply, dispatch: dispatch, final: final)
            }
            thread.onActualTurnSettled = { [weak serverWeak, weak thread] in
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid) else { return }
                server.designMergeTurnSettled(agentID: agentID, thread: thread)
                server.projectWorkerSettled(agentID: agentID)
                server.executionSettled(agentID: agentID, thread: thread)
                server.scheduleAutomationCleanup(agentID: agentID)
                server.pushIfSettled(agentID: agentID, thread: thread)
                if server.continueOnSwitchedAccount.remove(agentID) != nil { server.continueSwitchedTurn(agentID, thread: thread) }
                server.harnessTurnSettled(agentID: agentID, thread: thread)
            }
            thread.onBoundaryHeld = { [weak serverWeak, weak thread] in
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid) else { return }
                server.harnessBoundaryHeld(agentID: agentID, thread: thread)
            }
            // A thread on a harness other than pi has no status or namer extension: its status is its engine's runs and
            // the questions it has open (`applyHarnessStatus`), and one started empty wears its first message until it is renamed (`AgentHarness`).
            thread.onSettingChanged = { [weak serverWeak, weak thread] model, thinking in
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid),
                      server.rpcThread(forAgent: agentID) === thread else { return }
                server.rememberHarnessSetting(agentID: agentID, model: model, thinking: thinking)
            }
            thread.onLevelsChanged = { [weak serverWeak, weak thread] model, levels in
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid),
                      server.rpcThread(forAgent: agentID) === thread, thread.model == model,
                      let agent = server.store.state.agents.first(where: { $0.id == agentID }),
                      agent.model == model, let level = agent.thinkingLevel, !levels.contains(level.rawValue) else { return }
                server.rememberHarnessSetting(agentID: agentID, model: nil, thinking: .replace(nil))
            }
            thread.onRunState = { [weak serverWeak, weak thread] running in
                guard let server = serverWeak, let thread, let agentID = server.agentID(forSession: sid) else { return }
                if !running, !thread.automationTurnIDs.isEmpty {
                    for operation in thread.automationTurnIDs {
                        server.runLog.delivery(operation, agentID: agentID,
                                               status: .settled(thread.turnFailure, stopped: thread.stopRequested))
                    }
                    thread.automationTurnIDs.removeAll()
                }
                guard server.store.state.agents.first(where: { $0.id == agentID })?.runsOnPi == false else { return }
                server.applyHarnessStatus(agentID: agentID, thread: thread, running: running)
            }
            thread.onTurnEvent = { [weak serverWeak] event in
                guard let server = serverWeak, let agentID = server.agentID(forSession: sid) else { return }
                if case .message(_, let text) = event,
                   let agent = server.store.state.agents.first(where: { $0.id == agentID }), !agent.runsOnPi,
                   !agent.nameIsFinal, agent.name == NewAgentConfig.provisionalName(for: nil) {
                    server.applyAgentName(agentID: agentID, name: NewAgentConfig.provisionalName(for: text), sessionID: nil, provisional: true)
                }
                switch event {
                case .started:
                    server.rpcThread(forAgent: agentID)?.pushAwaitingStart = false
                    server.changes.turnStarted(agentID: agentID)
                case .message(let timestamp, let text): server.changes.turnMessage(agentID: agentID, timestamp: timestamp, text: text)
                case .settled:
                    server.changes.turnSettled(agentID: agentID)
                case .callStarted(let id, let path): server.changes.callStarted(agentID: agentID, callID: id, path: path)
                case .callEnded(let id, let ok): server.changes.callEnded(agentID: agentID, callID: id, ok: ok)
                }
            }
            sessions[sid] = .rpc(session, thread)
            if let adopting {
                adopt(adopting, folder: params.cwd, session: session, thread: thread, sessionQueue: sessionQueue)
                ShepherdLog.info("rpc session \(sid) taken over: pid \(adopting.session.pid)")
                return session.info
            }
            if let startup {
                thread.awaitingStartupBinding = startup.waitsForBinding
                thread.startup = RPCThreadState.Startup(startup, thread: thread)
                if let opening = startup.opening {
                    thread.sendOpeningPrompt(opening.text, images: opening.images, id: opening.operationID, review: startup.review)
                }
            }
            session.start()
            if let tools = thread.hostTools {
                // The list may take the computer use driver's start to read: off the queue, then registered ahead of the
                // bootstrap, so no prompt reaches the thread before its tools.
                let environment = ShepherdHostTools.environment(launch: params.env ?? [:], folder: params.cwd)
                let extra = thread.kestrelFeatures?.tools ?? []
                DispatchQueue.global(qos: .userInitiated).async { [weak thread] in
                    let registration = tools.registration(environment: environment)
                    sessionQueue.async {
                        guard let thread else { return }
                        var registration = registration
                        if case .registerTools(let list) = registration, let features = thread.kestrelFeatures {
                            registration = .registerTools(features.offered(list + extra.filter { tool in !list.contains { $0.name == tool.name } }))
                        }
                        thread.session.request(registration, timeout: 30) { result in
                            if case .success(let response) = result, response.success { return }
                            ShepherdLog.warning("rpc session \(sid) did not take Shepherd's tools: \(String(describing: result))")
                        }
                        // Its gates and the host's commands are set before any prompt reaches it.
                        thread.kestrelFeatures?.start()
                        thread.bootstrap()
                    }
                }
            } else {
                sessionQueue.async { thread.bootstrap() }
            }
            ShepherdLog.info("rpc session \(sid) created: \(session.command.joined(separator: " "))")
            StartTimeline.mark("pi.spawned", session.launchAgentID?.rawValue ?? "")
            return session.info
        }
        let sessionQueue = DispatchQueue(label: "shepherd.pty", target: queue)
        let session = try PTYSession(params: params, queue: sessionQueue)
        serveTerminal(session)
        ShepherdLog.info(
            "session \(session.id) created \(params.cols)x\(params.rows): \(session.command.joined(separator: " "))"
        )
        return session.info
    }

    /// Server queue: continues an adopted agent's thread where the build before this one left it. Its events wait in its pipe
    /// until the thread, the host's tools and its features are back.
    private func adopt(_ agent: HostHandoff.Agent, folder: String, session: RPCSession, thread: RPCThreadState, sessionQueue: DispatchQueue) {
        thread.adopt(agent.thread)
        // Before the helpers publish again, so a live one doesn't start a second time.
        if let hooks = agent.features?.hooks { thread.kestrelFeatures?.hooks?.adopt(hooks) }
        // Only the questions this host asks for its engine: one the engine itself asks takes its answer over its own pipe.
        let hosted = (agent.features?.calls ?? []).map(\.id)
        thread.kestrelFeatures?.carry(questions: thread.dialogs.map(\.id).filter { id in hosted.contains { id.hasSuffix($0) } })
        guard let tools = thread.hostTools else {
            session.start()
            sessionQueue.async { thread.bootstrap(adopted: true) }
            return
        }
        let environment = ShepherdHostTools.environment(launch: agent.environment, folder: folder)
        let extra = thread.kestrelFeatures?.tools ?? []
        DispatchQueue.global(qos: .userInitiated).async {
            // Fills the tools this build answers with; its process already has them, so nothing is registered again.
            let registration = tools.registration(environment: environment)
            sessionQueue.async {
                if let features = thread.kestrelFeatures {
                    if case .registerTools(let list) = registration {
                        _ = features.offered(list + extra.filter { tool in !list.contains { $0.name == tool.name } })
                    }
                    if let saved = agent.features { features.adopt(saved) }
                }
                tools.adopt(agent.toolCalls ?? [])
                session.start()
                // Kestrel keeps what it was last told: a tool this build no longer defers is offered again.
                if case .registerTools = registration { thread.kestrelFeatures?.republish() }
                thread.bootstrap(adopted: true)
            }
        }
    }

    /// Server queue: a terminal this host runs from here on, spawned or taken over.
    private func serveTerminal(_ session: PTYSession) {
        weak let serverWeak = self
        let sid = session.id
        session.onOutput = { [weak serverWeak] data in
            serverWeak?.deliverOutput(sessionID: sid, data: data)
        }
        session.onExit = { [weak serverWeak] code in
            serverWeak?.sessionDidExit(sid, code: code)
        }
        sessions[sid] = .pty(session)
        outputStates[sid] = SessionOutputState()
        session.start()
    }

    /// Attach atomically and return the screen replay plus the output
    /// watermark represented by that replay.
    public func attachSnapshot(sessionID: SessionID, replay: Bool) async throws -> AttachmentSnapshot {
        try await withCheckedThrowingContinuation { continuation in
            attachSnapshot(sessionID: sessionID, replay: replay) { result in
                continuation.resume(with: result)
            }
        }
    }

    /// Submit before returning, so a later detach cannot overtake this attach.
    /// Completion runs on the main queue, in order with output callbacks.
    public func attachSnapshot(
        sessionID: SessionID,
        replay: Bool,
        completion: @escaping @MainActor (Result<AttachmentSnapshot, Error>) -> Void
    ) {
        queue.async {
            let result = Result {
                guard let entry = self.sessions[sessionID] else {
                    throw SessionServerError.noSuchSession(sessionID)
                }
                guard let session = entry.pty else {
                    throw SessionServerError.noTerminal(sessionID)
                }
                // Same queue turn as registration: no output can slip between the
                // snapshot and the caller seeing `attached`.
                self.attachedSessions.insert(sessionID)
                // Anything still buffered was already fed into `screen`, so the
                // snapshot represents it. Delivering it as well would replay that
                // output on top of the snapshot — which showed up as pi's splash
                // screen drawn twice, with two prompt boxes.
                if let output = self.outputStates[sessionID] {
                    output.pending.removeAll(keepingCapacity: true)
                    output.pendingBytes = 0
                    output.delivery?.cancel()
                    if output.readSuspended {
                        session.resumeOutputReading()
                        output.readSuspended = false
                    }
                    self.deliverPendingExitIfReady(sessionID: sessionID)
                    return AttachmentSnapshot(
                        replay: replay ? session.screen.snapshot() : Data(),
                        outputSequence: output.outputSequence
                    )
                }
                self.deliverPendingExitIfReady(sessionID: sessionID)
                return AttachmentSnapshot(
                    replay: replay ? session.screen.snapshot() : Data(),
                    outputSequence: 0
                )
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Compatibility wrapper for callers that only need the replay bytes.
    public func attach(sessionID: SessionID, replay: Bool) async throws -> Data {
        try await attachSnapshot(sessionID: sessionID, replay: replay).replay
    }

    public func detach(sessionID: SessionID) {
        queue.async {
            self.attachedSessions.remove(sessionID)
            // A detached pane has nowhere to deliver; drop what was buffered.
            if let output = self.outputStates[sessionID] {
                output.pending.removeAll(keepingCapacity: true)
                output.pendingBytes = 0
                output.delivery?.cancel()
                if output.readSuspended {
                    self.sessions[sessionID]?.pty?.resumeOutputReading()
                    output.readSuspended = false
                }
            }
            self.deliverPendingExitIfReady(sessionID: sessionID)
        }
    }

    /// Fire-and-forget input write (dead sessions ignore input). Calls are
    /// ordered: each is enqueued on the server queue in submission order.
    public func write(sessionID: SessionID, data: Data) {
        queue.async {
            guard let session = self.sessions[sessionID]?.pty, session.isAlive else { return }
            session.writeInput(data)
        }
    }

    /// Types `command` and Return into a fresh shell once its line editor reads, so the command
    /// shows once, at the prompt. Written sooner, the terminal echoes it as typeahead before the
    /// shell draws its prompt, and the line editor then shows it again. A shell with no line
    /// editor gets it after `timeout`.
    public func typeCommand(_ command: String, sessionID: SessionID, timeout: TimeInterval = 5) {
        let data = Data((command + "\n").utf8)
        let deadline = DispatchTime.now() + timeout
        queue.async { self.typeWhenLineEditorReads(data, sessionID: sessionID, deadline: deadline) }
    }

    /// Server queue. Checks the terminal's mode every `lineEditorPoll` until the deadline.
    private func typeWhenLineEditorReads(_ data: Data, sessionID: SessionID, deadline: DispatchTime) {
        guard let session = sessions[sessionID]?.pty, session.isAlive else { return }
        guard session.lineEditorReading || DispatchTime.now() >= deadline else {
            queue.asyncAfter(deadline: .now() + Self.lineEditorPoll) { [weak self] in
                self?.typeWhenLineEditorReads(data, sessionID: sessionID, deadline: deadline)
            }
            return
        }
        session.writeInput(data)
    }

    private static let lineEditorPoll: DispatchTimeInterval = .milliseconds(20)

    /// Visible rows of a session's screen, trailing blank lines trimmed. Lets
    /// an agent read what a pane it opened has printed.
    /// Foreground process name of a session's PTY ("zsh", "pi", "htop"),
    /// for display. Nil for unknown sessions or dead children.
    public func foregroundProcessName(sessionID: SessionID) async -> String? {
        await enqueueValue { self.sessions[sessionID]?.pty?.foregroundProcessName }
    }

    /// Current working directory of the foreground process in a session's PTY.
    public func foregroundWorkingDirectory(sessionID: SessionID) async -> String? {
        await enqueueValue { self.sessions[sessionID]?.pty?.foregroundWorkingDirectory }
    }

    /// Foreground command line of a session's PTY ("pi --model x"), for
    /// shell restore. Nil at a bare prompt.
    public func foregroundCommandLine(sessionID: SessionID) async -> String? {
        await enqueueValue { self.sessions[sessionID]?.pty?.foregroundCommandLine }
    }

    /// What each terminal pane of an agent's layout runs now, and how far its output has got
    /// (the terminal panel's tab states, locally and over `RemoteAgentQuery.terminals`). The
    /// agent's own pi pane is never among them. Empty for an unknown agent.
    public func terminalActivity(agentID: AgentID) async -> [RemoteTerminalActivity] {
        await enqueueValue { self.terminalActivity(of: agentID) ?? [] }
    }

    /// Server queue. Nil when the agent or its layout is gone.
    private func terminalActivity(of agentID: AgentID) -> [RemoteTerminalActivity]? {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }),
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }) else { return nil }
        return tab.layout.leaves.compactMap { leaf in
            guard leaf.id != agent.paneID, leaf.agentID == nil, let sessionID = leaf.sessionID,
                  let pty = sessions[sessionID]?.pty else { return nil }
            // A login shell's argv[0] is "-zsh": the program is "zsh".
            let process = pty.foregroundProcessName.map { $0.hasPrefix("-") ? String($0.dropFirst()) : $0 }
            return RemoteTerminalActivity(paneID: leaf.id, sessionID: sessionID, process: process,
                                          command: pty.runningCommandLine,
                                          outputSequence: outputStates[sessionID]?.outputSequence ?? 0,
                                          newsSequence: outputStates[sessionID]?.news.sequence ?? 0)
        }
    }

    public func screenText(sessionID: SessionID) async -> [String]? {
        await enqueueValue {
            guard let session = self.sessions[sessionID]?.pty else { return nil }
            var lines = session.screen.visibleText()
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeLast()
            }
            return lines
        }
    }

    public func resize(sessionID: SessionID, cols: Int, rows: Int) {
        queue.async {
            guard let session = self.sessions[sessionID]?.pty else { return }
            self.resizePTY(session, sessionID: sessionID, cols: cols, rows: rows)
        }
    }

    /// Kills the command running in a session's terminal (Kill process), leaving its shell.
    /// False when nothing but the shell has the terminal, or the session is gone.
    @discardableResult
    public func killForegroundCommand(sessionID: SessionID) async -> Bool {
        await enqueueValue { self.sessions[sessionID]?.pty?.killForegroundCommand() ?? false }
    }

    /// Kills a session's process. A kill of an agent's own pi is Shepherd's stop (its agent stays,
    /// with no problem to show), like `stopKeepingAgent`; the deletion paths retire the agent
    /// first and call `killSessionOnQueue`, so they are unaffected.
    public func killSession(_ sessionID: SessionID) {
        queue.async {
            if self.agentID(forSession: sessionID) != nil {
                self.startRecords[sessionID]?.requestStop()
            }
            self.killSessionOnQueue(sessionID)
        }
    }

    func killSessionOnQueue(_ sessionID: SessionID) {
        clearAgentRecovery(sessionID: sessionID)
        guard let session = sessions[sessionID] else { return }
        session.thread?.startup?.finish(.cancelled)
        if session.isAlive {
            session.thread?.pushRunArmed = false
            session.pty?.killRequested = true
            if onDiagnosticDuration != nil, session.thread != nil, diagnosticStops[sessionID] == nil {
                diagnosticStops[sessionID] = .now
            }
            // An interactive shell ignores SIGTERM and, killed, never saves its history; a
            // terminal closing is SIGHUP to it.
            let signal = session.pty != nil ? SIGHUP : SIGTERM
            ShepherdLog.info("session \(sessionID) kill requested; sending \(signal == SIGHUP ? "SIGHUP" : "SIGTERM") to its process group")
            session.signalProcessGroup(signal)
        } else {
            // reap() already killed the remaining process group members.
            return
        }
        queue.asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
            guard let self, let session = self.sessions[sessionID], session.isAlive else { return }
            ShepherdLog.warning("session \(sessionID) survived its stop signal; sending SIGKILL to its process group")
            session.signalProcessGroup(SIGKILL)
        }
    }

    /// Release a dead session after its consumer has handled the final exit
    /// callback. Late attach remains possible until this method runs.
    public func retireSession(sessionID: SessionID) async {
        await enqueueValue {
            if !self.retireOnQueue(sessionID), self.sessions[sessionID] != nil {
                ShepherdLog.warning("session \(sessionID) retirement ignored while it is still alive")
            }
        }
    }

    /// Server queue: drop a dead session and everything retained with it (its thread's whole
    /// history, its terminal's screen). False when there is no such session, or it still runs.
    @discardableResult
    private func retireOnQueue(_ sessionID: SessionID) -> Bool {
        guard let session = sessions[sessionID], !session.isAlive else { return false }
        if session.thread != nil { retiredRPCSessions.updateValue(session.exitCode, forKey: sessionID) }
        // A kept start outlives its session only while an agent's pane is bound to it.
        if keptStarts[sessionID] != nil, agentID(forSession: sessionID) == nil {
            keptStarts.removeValue(forKey: sessionID)
        }
        unannouncedServable.remove(sessionID)
        session.thread?.startup?.finish(.failed("The harness disconnected during startup."))
        sessions.removeValue(forKey: sessionID)
        attachedSessions.remove(sessionID)
        outputStates[sessionID]?.delivery?.cancel()
        outputStates.removeValue(forKey: sessionID)
        remoteViewports.removeValue(forKey: sessionID)
        localViewports.removeValue(forKey: sessionID)
        ShepherdLog.info("session \(sessionID) retired")
        return true
    }

    /// Server queue: retire a dead session nothing can reach again: no pane binds it, no living
    /// agent's kept start holds its opening prompts, and no terminal output is still delivering
    /// to the app (`deliverPendingExitIfReady` ordering). Bound dead sessions stay attachable
    /// until their pane goes, and unbound ones stay until a state commit sweeps them (a pane
    /// closing or an agent's deletion is such a commit), so a just-exited session can still be
    /// attached for its last output until then. The headless host has no app-side consumer to
    /// retire the rest, so without this sweep every exited session's history leaked for the
    /// host's life.
    private func retireIfUnowned(_ sessionID: SessionID, bound: Set<SessionID>) {
        guard let session = sessions[sessionID], !session.isAlive, !bound.contains(sessionID) else { return }
        if let output = outputStates[sessionID],
           output.delivery != nil || !output.pending.isEmpty || output.exitPending { return }
        if keptStarts[sessionID] != nil, let agent = recoveryAgentID(sessionID: sessionID),
           store.state.agents.contains(where: { $0.id == agent }) { return }
        retireOnQueue(sessionID)
    }

    /// Server queue: the sweep `stateDidCommit` runs: dead sessions no pane binds.
    private func retireUnownedDeadSessions() {
        guard sessions.values.contains(where: { !$0.isAlive }) else { return }
        let bound = Set(store.state.tabs.flatMap { $0.layout.leaves.compactMap(\.sessionID) })
        for sessionID in sessions.keys { retireIfUnowned(sessionID, bound: bound) }
    }

    /// Queue PTY output for the GUI without letting a stalled renderer grow
    /// the queue forever. The PTY has already fed these bytes into its screen,
    /// so dropping them is only valid after detach or when attach snapshots
    /// replace the pending live delivery.
    private func deliverOutput(sessionID: SessionID, data: Data) {
        guard let output = outputStates[sessionID] else { return }
        output.outputSequence &+= 1
        output.news.output(at: .now)
        // Remote streaming happens on the server queue in delivery order and
        // is independent of the GUI's attach state — a headless host has no
        // GUI viewer, and the remote client must still receive output.
        streamToRemoteClients(sessionID: sessionID, data: data)
        guard attachedSessions.contains(sessionID),
              let session = sessions[sessionID]?.pty else { return }

        output.pending.append(.init(data: data, sequence: output.outputSequence))
        output.pendingBytes += data.count
        if output.outstandingBytes >= Self.outputHighWaterMark, !output.readSuspended {
            session.suspendOutputReading()
            output.readSuspended = true
        }
        scheduleOutputDelivery(sessionID: sessionID)
    }

    /// Run on the server queue. Exactly one callback may be in flight on the
    /// main queue for a session. A bounded slice keeps each renderer call
    /// short even when the PTY delivered a large burst before the queue turn.
    private func scheduleOutputDelivery(sessionID: SessionID) {
        guard attachedSessions.contains(sessionID),
              let output = outputStates[sessionID],
              output.delivery == nil,
              !output.pending.isEmpty else { return }

        var data = Data()
        data.reserveCapacity(min(output.pendingBytes, Self.maxOutputDeliveryBytes))
        var endSequence: UInt64 = 0
        while data.count < Self.maxOutputDeliveryBytes, !output.pending.isEmpty {
            let remaining = Self.maxOutputDeliveryBytes - data.count
            if output.pending[0].data.count <= remaining {
                let chunk = output.pending.removeFirst()
                data.append(chunk.data)
                output.pendingBytes -= chunk.data.count
                endSequence = chunk.sequence
            } else {
                let prefix = output.pending[0].data.prefix(remaining)
                data.append(contentsOf: prefix)
                output.pending[0].data.removeFirst(remaining)
                output.pendingBytes -= remaining
                endSequence = output.pending[0].sequence
            }
        }
        output.delivery = OutputDelivery(data: data, endSequence: endSequence)

        let delivery = output.delivery!
        hopToMain { [weak self] in
            guard let self else { return }
            let finish: @Sendable () -> Void = { [weak self] in
                self?.queue.async { [weak self] in
                    self?.finishOutputDelivery(sessionID: sessionID, delivery: delivery)
                }
            }
            if !delivery.isCancelled {
                if let consume = self.onOutputConsumed {
                    consume(sessionID, delivery.data, delivery.endSequence, finish)
                    return
                }
                self.onOutput?(sessionID, delivery.data)
                self.onSequencedOutput?(sessionID, delivery.data, delivery.endSequence)
            }
            finish()
        }
    }

    /// Run on the server queue after parser consumption or retirement.
    private func finishOutputDelivery(sessionID: SessionID, delivery: OutputDelivery) {
        guard let output = outputStates[sessionID],
              output.delivery === delivery else { return }
        output.delivery = nil

        if output.readSuspended,
           output.outstandingBytes <= Self.outputLowWaterMark {
            sessions[sessionID]?.pty?.resumeOutputReading()
            output.readSuspended = false
        }
        scheduleOutputDelivery(sessionID: sessionID)
        deliverPendingExitIfReady(sessionID: sessionID)
    }

    private func sessionDidExit(_ sessionID: SessionID, code: Int32?) {
        if let started = diagnosticStops.removeValue(forKey: sessionID) {
            diagnosticDuration("agent.stop", since: started)
        }
        for (deliveryID, pending) in peerDeliveries where pending.sessionID == sessionID {
            peerDeliveries.removeValue(forKey: deliveryID)
            if !pending.dispatched, let operation = pending.automationDelivery {
                automationDeliveryScopes.removeValue(forKey: operation)
                runLog.delivery(operation, agentID: pending.agentID,
                                status: .refusedNotSent("The thread exited before receiving the message."))
            }
        }
        // Any still-queued automation items in this exited thread were never sent to the engine.
        sessions[sessionID]?.thread?.withdrawQueuedAutomationDeliveries(
            asFailure: (code: "persist_failed", message: "The thread exited before sending the message.")
        )
        let agent = agentID(forSession: sessionID)
        if let agent { fleetCommandAgents.set(agent, false) }
        defer { updateSleepAssertion() }
        if let agent {
            if let thread = sessions[sessionID]?.thread, thread.pushRunArmed, !thread.stopRequested, isStarted {
                thread.pushRunArmed = false
                sendPush(agentID: agent, kind: .error,
                    preview: thread.pushAwaitingStart ? nil : thread.turnFailure?.message)
            }
            // Its helpers can't wake a pi that is gone. A host stopping leaves its loop steps to be marked interrupted.
            if isStarted { endHelperHold(agent) }
            // A planned engine replacement is not a worker failure or an uncertain coordinator delivery.
            if !handingOff.contains(agent) {
                projectRuntimeExited(agentID: agent)
                if let thread = sessions[sessionID]?.thread, rpcThread(forAgent: agent) === thread {
                    thread.bindReview(nil)
                    for item in thread.items + thread.unreadOpeningPrompts {
                        if let review = item.review { withdrawReview(review) }
                    }
                    for dispatch in thread.dispatches { if let review = dispatch.review { withdrawReview(review) } }
                }
            }
            executionExited(agentID: agent)
            designMergeAgentExited(agentID: agent)
            changes.agentEnded(agent)
        }
        ShepherdLog.info("session \(sessionID) exited (code \(code.map(String.init) ?? "signal"))")
        // An agent's pi keeps its agent for any exit while the agent exists: deleting an agent
        // removes it from state before its pi is killed, so a deletion still retires. A pi no
        // pane is bound to keeps its agent for the exits `keepsUnboundAgent` names.
        if let record = startRecords.removeValue(forKey: sessionID), agent != nil || record.keepsUnboundAgent {
            let thread = sessions[sessionID]?.thread
            var problem = record.problem(exitCode: code, signal: thread?.session.exitSignal)
            // Claude Code's conversation always went on with the next message; a stopped one still does.
            if problem?.kind == .stopped, store.state.agents.first(where: { $0.id == agent })?.engine == .claude {
                problem?.resumesOnSend = true
            }
            if problem != nil, problem?.kind != .stopped {
                let owner = store.state.agents.first { $0.id == agent }
                problem = problem?.explained(stop: record.stop, harness: (owner?.engine ?? .pi).rawValue, model: owner?.model,
                                             holdsMessage: thread?.unreadOpeningPrompts.isEmpty == false)
            }
            keptStarts[sessionID] = KeptStart(problem: problem, openingPrompts: thread?.unreadOpeningPrompts ?? [])
            // A new hold supersedes any staged pick: it reviewed an older attempt.
            if let agent { stagedModelPicks[agent] = nil }
            // A stop Shepherd asked for is followed by what it stopped it for.
            if let agent { announceStartPhase(problem.flatMap { $0.kind == .stopped ? nil : .cantStart }, agentID: agent) }
            if let problem, problem.kind == .stopped, let agent {
                if store.state.agents.first(where: { $0.id == agent })?.engine == .claude,
                   isStarted, !handingOff.contains(agent), onNativeThreadDemand != nil,
                   let thread, allowsAgentRecovery(agent, thread: thread),
                   let checkpoint = thread.recoveryCheckpoint(sessionID: thread.piSessionID ?? ""),
                   checkpoint.active, checkpoint.question != true,
                   checkpoint.attempts < AgentRecoveryStore.attemptLimit {
                    ShepherdLog.warning("Claude Code session \(sessionID) stopped mid-turn; auto-continuing (attempt \(checkpoint.attempts + 1)/\(AgentRecoveryStore.attemptLimit))")
                    checkpointAgentRecovery(sessionID: sessionID, thread: thread, force: true, holding: false)
                    keptStarts[sessionID] = KeptStart(problem: nil, openingPrompts: thread.unreadOpeningPrompts, retrying: true)
                    threadRevised(sessionID: sessionID)
                    hopToMain { [weak self] in self?.onNativeThreadDemand?(agent) }
                    return
                }
                ShepherdLog.warning("rpc session \(sessionID) stopped on its own after it served (\(problem.signal.map { "signal \($0)" } ?? "code \(code.map(String.init) ?? "-")")); its agent stays: \(problem.lines.last ?? "")")
                // The queue and the turn wait for Retry: nothing continues on its own, now or at a launch.
                if let thread { checkpointAgentRecovery(sessionID: sessionID, thread: thread, holding: true) }
                settleAgentAfterExit(agent, problem: problem)
            } else {
                ShepherdLog.warning("rpc session \(sessionID) stopped before it served; its agent stays: \(problem.map { "\($0.kind.rawValue) \($0.lines.last ?? "")" } ?? "requested")")
                // A card pi opened before it served can take no answer now. A goal's wait is not a card's, and stays.
                if let agent, isStarted, !handingOff.contains(agent),
                   store.state.agents.contains(where: { $0.id == agent && $0.status == .blocked && $0.goalWaitingOn == nil }) {
                    settleAgentAfterExit(agent, problem: problem)
                }
            }
            if let problem, let agent {
                fleet?.dispatch.agentStopped(agent, problem: problem, title: failureTitle(problem, agent: agent))
                recordAgentFailure(agentID: agent, failureTitle(problem, agent: agent))
                sendToLocalApps(.agentStartProblem(agentID: agent, problem: problem))
            }
            // A thread on screen pulls the problem now, not at its next poll.
            threadRevised(sessionID: sessionID)
            notifySessionExit(sessionID: sessionID, exit: SessionExit(code: code, keepsAgent: true, startProblem: problem))
            return
        }
        // A shell that ends by itself takes its tab; a host that is stopping or asked for the kill keeps it.
        let exitedItself = agent == nil && isStarted && sessions[sessionID]?.pty?.killRequested == false
        // After the exit is reported or queued behind its output: the commit may retire the session.
        defer { if exitedItself { closeExitedTerminal(sessionID) } }
        if let fds = remoteAttachments[sessionID] {
            for fd in fds {
                if let client = clients[fd] {
                    // A viewer that fell behind sees the final screen before the exit.
                    if client.staleOutput.remove(sessionID) != nil, let session = sessions[sessionID]?.pty {
                        sendReplay(of: session, sessionID: sessionID, to: client)
                    }
                    send(.sessionExited(sessionID: sessionID, code: code), to: client)
                }
            }
            remoteAttachments.removeValue(forKey: sessionID)
        }
        guard let output = outputStates[sessionID],
              output.delivery != nil || !output.pending.isEmpty else {
            notifySessionExit(sessionID: sessionID, exit: SessionExit(code: code))
            return
        }
        output.exitPending = true
        output.exitCode = code
    }

    /// Server queue: removes the terminal leaf still bound to `sessionID`. A layout's only leaf stays.
    private func closeExitedTerminal(_ sessionID: SessionID) {
        func bound(_ leaf: LeafPane) -> Bool { leaf.sessionID == sessionID && leaf.agentID == nil }
        guard let tab = store.state.tabs.first(where: { $0.layout.leaves.contains(where: bound) }),
              let leaf = tab.layout.leaves.first(where: bound),
              let layout = tab.layout.closing(pane: leaf.id) else { return }
        do {
            try mutateState { state in
                guard let index = state.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
                state.tabs[index].layout = layout
            }
        } catch {
            ShepherdLog.warning("couldn't close the tab of exited terminal \(leaf.id): \(error)")
        }
    }

    /// Server queue: an agent whose pi stopped on its own is idle, asks nothing, and its open
    /// automation run is over (failed, with why). Written as `applyAgentStatus` writes a status, but
    /// past its held done (the dead thread still reads running) and its goal rule (idle becomes
    /// working for an active goal).
    private func settleAgentAfterExit(_ agentID: AgentID, problem: NativeStartProblem?) {
        applyAgentQuestion(agentID: agentID, question: nil)
        var changed = problem?.kind == .stopped && setHarnessStopped(true, agentID: agentID)
        if let index = store.state.agents.firstIndex(where: { $0.id == agentID }), store.state.agents[index].status != .idle {
            let before = store.state
            let moved = AgentStatus.movesRecents(from: before.agents[index].status, to: .idle)
            let now = Self.nowMilliseconds()
            store.updateLive {
                $0.agents[index].status = .idle
                if moved { $0.agents[index].lastActiveAt = now }
            }
            runLog.record(from: before, to: store.state)
            observeLoops(from: before, to: store.state)
            updateSleepAssertion()
            changed = true
        }
        // A Project task's run follows the task, not the worker's pi.
        if let problem, !store.state.isProjectWorker(agentID), runLog.agentStopped(agentID, failure: failureTitle(problem, agent: agentID)) { changed = true }
        guard changed else { return }
        let committedState = store.state
        scheduleRemoteState()
        hopToMain { [weak self] in
            self?.onAgentStatus?(agentID, .idle, nil)
            self?.onStateChanged?(committedState)
        }
    }

    /// Keep the exit callback behind all output that was read before the
    /// process died: the next state commit may retire the session (see
    /// `retireIfUnowned`), and sending the callback first keeps the tail of a
    /// large command from being discarded with it.
    private func deliverPendingExitIfReady(sessionID: SessionID) {
        guard let output = outputStates[sessionID],
              output.exitPending,
              output.delivery == nil,
              output.pending.isEmpty else { return }
        let code = output.exitCode
        output.exitPending = false
        notifySessionExit(sessionID: sessionID, exit: SessionExit(code: code))
    }

    private func notifySessionExit(sessionID: SessionID, exit: SessionExit) {
        hopToMain { [weak self] in self?.onSessionExited?(sessionID, exit) }
    }

    private func diagnosticDuration(_ operation: String, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now).components
        diagnosticDuration(operation, seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }

    private func diagnosticDuration(_ operation: String, seconds: Double) {
        hopToMain { [weak self] in self?.onDiagnosticDuration?(operation, seconds) }
    }

    // MARK: - Queue plumbing

    /// Tests only: parks a block on the server queue until `release` is signalled, and returns
    /// once the queue is held. Never call it from the server queue.
    func holdQueue(until release: DispatchSemaphore) async {
        await withCheckedContinuation { (held: CheckedContinuation<Void, Never>) in
            queue.async {
                held.resume()
                release.wait()
            }
        }
    }

    /// Merge only the bindings belonging to PaneIDs that survive a structural
    /// replacement. Layout callers do not own session IDs, so the current
    /// server snapshot wins even when the incoming leaf carries a stale value.
    private static func preservingSessionBindings(from current: PaneNode, in requested: PaneNode) -> PaneNode {
        switch requested {
        case .leaf(var pane):
            pane.sessionID = current.leaf(withID: pane.id)?.sessionID
            return .leaf(pane)
        case .split(let axis, let ratio, let first, let second):
            return .split(
                axis: axis,
                ratio: ratio,
                first: preservingSessionBindings(from: current, in: first),
                second: preservingSessionBindings(from: current, in: second)
            )
        }
    }

    func requireStarted() throws {
        guard isStarted else { throw SessionServerError.conflict("session server is not started") }
    }

    /// Run on the server queue and resume the caller with the result.
    func enqueue<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try self.requireStarted()
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func enqueueValue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    /// Callbacks are delivered on the main actor, FIFO with respect to server
    /// queue order (the main queue preserves submission order).
    func hopToMain(_ body: @escaping () -> Void) {
        DispatchQueue.main.async(execute: body)
    }

    /// Server queue: the agent whose own pane runs this session. Streaming asks on every
    /// revision, so the lookup is rebuilt once per committed state rather than scanned.
    /// Server queue: this Mac's app hears that the agent whose pane holds `sessionID` no longer
    /// waits on `kept`'s start problem (`RemoteReply.agentStartProblem`).
    private func startProblemCleared(_ kept: KeptStart, sessionID: SessionID) {
        guard kept.problem != nil, !kept.retrying, let agent = agentID(forSession: sessionID) else { return }
        if setHarnessStopped(false, agentID: agent) {
            let committedState = store.state
            scheduleRemoteState()
            hopToMain { [weak self] in self?.onStateChanged?(committedState) }
        }
        sendToLocalApps(.agentStartProblem(agentID: agent, problem: nil))
    }

    /// Server queue: what every client's lists say of a thread whose harness stopped. Live, as a status is.
    private func setHarnessStopped(_ stopped: Bool, agentID: AgentID) -> Bool {
        guard let index = store.state.agents.firstIndex(where: { $0.id == agentID }),
              (store.state.agents[index].harnessStopped == true) != stopped else { return false }
        store.updateLive { $0.agents[index].harnessStopped = stopped ? true : nil }
        return true
    }

    /// Server queue: every agent's start problem, nil for the agents not waiting on one, for this
    /// Mac's app that just connected: what it knew from a host that restarted goes.
    private func sendStartProblems(to client: ExtensionConnection) {
        guard client.isLocal, client.clientCapabilities.contains(RemoteProtocol.localThreadsCapability) else { return }
        let waiting = Dictionary(keptStarts.compactMap { sessionID, kept -> (AgentID, NativeStartProblem)? in
            guard !kept.retrying, sessions[sessionID]?.isAlive != true, let problem = kept.problem,
                  let agent = agentID(forSession: sessionID) else { return nil }
            return (agent, problem)
        }, uniquingKeysWith: { first, _ in first })
        for agent in store.state.agents {
            send(.agentStartProblem(agentID: agent.id, problem: waiting[agent.id] ?? unboundStarts[agent.id]), to: client)
        }
    }

    /// Server queue: every app's run, for this Mac's app that just connected (`apps.v2`).
    private func sendAppProcesses(to client: ExtensionConnection) {
        guard client.isLocal, client.clientCapabilities.contains(RemoteProtocol.localThreadsCapability),
              client.clientCapabilities.contains(RemoteProtocol.appsV2Capability) else { return }
        apps.snapshots { [weak self] states in
            let processes = AppTools.processes(states)
            self?.queue.async { self?.send(.appsChanged(processes: processes), to: client) }
        }
    }

    /// Server queue: the agent's bound pi stopped and its thread waits for Retry (not yet starting again).
    private func agentWaitsForRetry(_ agentID: AgentID) -> Bool {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), let paneID = agent.paneID,
              let sessionID = store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID)?.sessionID,
              let kept = keptStarts[sessionID], !kept.retrying else { return false }
        return sessions[sessionID]?.isAlive != true
    }

    /// Server queue: takes the message `id` out of what the agent's stopped pi left unread, so Retry doesn't send it.
    func withdrawKeptPrompt(agentID: AgentID, id: UUID) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), let paneID = agent.paneID,
              let sessionID = store.state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: paneID)?.sessionID else { return }
        keptStarts[sessionID]?.openingPrompts.removeAll { $0.entry.id == id }
    }

    /// Server queue: withdraws an opening prompt from any unbound RPC session spawned for `agentID`.
    func withdrawUnboundOpenings(forAgent agentID: AgentID, opening: UUID) {
        for session in sessions.values {
            if case .rpc(let rpc, let thread) = session, rpc.launchAgentID == agentID {
                thread.withdrawOpeningPrompt(id: opening)
            }
        }
    }

    /// Server queue: bumps an automation's stop generation and withdraws all pending (not-yet-consumed)
    /// deliveries and unbound openings for that automation.
    func stopPendingAutomationWork(_ automationID: AutomationID) {
        automationStopGeneration[automationID, default: 0] &+= 1
        let pending = runLog.pendingDeliveries(forAutomation: automationID)
        for entry in pending {
            withdrawPendingAutomationDelivery(entry.operation, agentID: entry.agentID)
        }
        // Also withdraw any automation openings still held in live or unbound sessions.
        for session in sessions.values {
            guard case .rpc(let rpc, let thread) = session, let agentID = rpc.launchAgentID ?? agentID(forSession: rpc.id) else { continue }
            let owns = store.state.agents.first(where: { $0.id == agentID })?.automationOrigin?.automationID == automationID
                || store.state.automations.first(where: { $0.id == automationID })?.agentID == agentID
            if owns, let opening = thread.startup?.openingID ?? UUID(uuidString: agentID.rawValue) {
                thread.withdrawOpeningPrompt(id: opening)
            }
        }
    }

    /// Server queue: withdraws one pending automation delivery from peerDeliveries, thread queue,
    /// staging lanes, and run log.
    func withdrawPendingAutomationDelivery(_ operation: UUID, agentID: AgentID) {
        automationDeliveryScopes.removeValue(forKey: operation)
        for id in peerDeliveries.keys.sorted() where peerDeliveries[id]?.automationDelivery == operation && peerDeliveries[id]?.dispatched == false {
            peerDeliveries.removeValue(forKey: id)
        }
        if let thread = rpcThread(forAgent: agentID) {
            thread.withdrawAutomationDelivery(operation)
        }
        runLog.delivery(operation, agentID: agentID, status: .withdrawn)
    }

    /// Server queue: Stop on a destination thread cancels all not-yet-dispatched automation peer deliveries.
    func withdrawPendingAutomationPeerDeliveries(forAgent agentID: AgentID) {
        let doomed = peerDeliveries.filter { $0.value.agentID == agentID && $0.value.automationDelivery != nil && !$0.value.dispatched }
        for (id, pending) in doomed {
            peerDeliveries.removeValue(forKey: id)
            if let operation = pending.automationDelivery {
                automationDeliveryScopes.removeValue(forKey: operation)
                runLog.delivery(operation, agentID: agentID, status: .withdrawn)
            }
        }
    }

    func agentID(forSession sessionID: SessionID) -> AgentID? {
        if sessionAgents?.version != store.version {
            let tabs = Dictionary(store.state.tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var agents: [SessionID: AgentID] = [:]
            for agent in store.state.agents {
                guard let paneID = agent.paneID,
                      let bound = tabs[agent.tabID]?.layout.leaf(withID: paneID)?.sessionID,
                      agents[bound] == nil else { continue }
                agents[bound] = agent.id
            }
            sessionAgents = (store.version, agents)
        }
        return sessionAgents?.agents[sessionID]
    }

    private func recoveryAgentID(sessionID: SessionID) -> AgentID? {
        if let id = agentID(forSession: sessionID) { return id }
        if case .rpc(let session, _)? = sessions[sessionID] { return session.launchAgentID }
        return nil
    }

    /// Read durable recovery admission without spawning pi or consuming an attempt. Actual
    /// restoration still checks live history and commits its attempt before any continuation.
    public func agentsNeedingStartupRecovery() async -> Set<AgentID> {
        (try? await enqueue {
            Set(self.store.state.agents.compactMap { agent -> AgentID? in
                guard self.allowsAgentRecovery(agent.id),
                      let saved = try? self.agentRecovery.checkpoint(for: agent.id),
                      saved.sessionID == agent.effectivePiSessionID,
                      saved.attempts < AgentRecoveryStore.attemptLimit,
                      saved.active || saved.operationID != nil
                        || (!saved.paused && (!saved.items.isEmpty || !saved.pending.isEmpty))
                else { return nil }
                return agent.id
            })
        }) ?? []
    }

    /// Server queue: whether `agentID` may hold at its boundary for the update: the host is draining, and the turn is one the next
    /// build resumes (`restoreAgentRecovery`): an ordinary thread with recovery attempts left, no helper still running (helpers end
    /// with their parent's pi), and a checkpoint saved active for this pi session now, ahead of the stop.
    private func parksForUpdate(_ agentID: AgentID, piSessionID: String) -> Bool {
        guard drainingForUpdate, let agent = store.state.agents.first(where: { $0.id == agentID }),
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }),
              let paneID = agent.paneID, let sessionID = tab.layout.leaf(withID: paneID)?.sessionID,
              let thread = sessions[sessionID]?.thread, thread.piSessionID == piSessionID, thread.session.isAlive,
              !thread.stopRequested, !thread.recoveryHeld, !thread.restoringRecovery,
              !thread.subagents.contains(where: { !$0.isTerminal && $0.paused != true }),
              allowsAgentRecovery(agentID, thread: thread),
              checkpointAgentRecovery(sessionID: sessionID, thread: thread),
              // A turn recovery is resuming now parks once that settles: a restart mid-resume can't tell what was delivered.
              let saved = try? agentRecovery.checkpoint(for: agentID), saved.active, saved.operationID == nil,
              saved.sessionID == piSessionID, saved.attempts < AgentRecoveryStore.attemptLimit else { return false }
        return true
    }

    /// Server queue: the host drains for an update. Every agent's status extension hears it, and from then on offers each clean
    /// boundary (`parkForUpdate`); a status connection that opens later hears it with its first report.
    func beginParkingForUpdate() {
        guard !drainingForUpdate else { return }
        drainingForUpdate = true
        for client in clients.values where client.statusAgentID != nil { reply(.drainingForUpdate, to: client) }
    }

    /// Server queue: `agentID` no longer holds at a boundary.
    private func unpark(_ agentID: AgentID) {
        guard parkedForUpdate.removeValue(forKey: agentID) != nil else { return }
        publishParkedAgents()
    }

    /// Server queue: while draining, a busy agent that keeps the host from going quiet (`quietForDrain`) and won't park for it, so
    /// the host can't exit before it settles: one waiting on a question, or one working that the next build can't resume (a Project
    /// coordinator or worker, an unattended, design or goal agent, a turn with helpers running, an agent with no thread here). While
    /// one is busy, holding others gains nothing and could hold them for hours (a Project can work all afternoon), so none parks.
    /// `asking`: the agent asking to park, which doesn't count.
    func drainHeldOpen(asking: AgentID? = nil) -> Agent? {
        var threads: [AgentID: RPCThreadState] = [:]
        for (sessionID, session) in sessions {
            if let thread = session.thread, let id = agentID(forSession: sessionID) { threads[id] = thread }
        }
        let dormant = dormantGoalAgents
        return store.state.agents.first { agent in
            guard agent.id != asking, !dormant.contains(agent.id) else { return false }
            if agent.status == .blocked { return true }
            guard agent.status == .working, parkedForUpdate[agent.id] == nil else { return false }
            guard let thread = threads[agent.id] else { return true }
            return !allowsAgentRecovery(agent.id, thread: thread) || thread.subagents.contains { !$0.isTerminal && $0.paused != true }
        }
    }

    /// Server queue: while an agent holds the drain open (`drainHeldOpen`), the agents parked before it got busy go on: each park
    /// is answered, and the agent asks again at its next boundary. Run on every drain poll (`HostDrain`).
    func releaseParksWhileDrainHeldOpen() {
        guard drainingForUpdate, !parkedForUpdate.isEmpty, let holder = drainHeldOpen() else { return }
        let released = parkedForUpdate
        parkedForUpdate.removeAll()
        for (agentID, park) in released {
            if let client = clients[park.fd] { reply(.ok(id: park.id), to: client) }
            ShepherdLog.info("agent \(agentID) let go of its park: agent \(holder.id) (\(holder.status)) keeps the host from updating")
        }
        publishParkedAgents()
    }

    private func publishParkedAgents() {
        let parked = Set(parkedForUpdate.keys)
        // A parked thread says it waits for the update, not for the model, and its stall watch lets it wait.
        for (sessionID, session) in sessions {
            guard let thread = session.thread else { continue }
            thread.setParkedForUpdate(agentID(forSession: sessionID).map(parked.contains) ?? false)
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.parkedAgents = parked } }
    }

    private func allowsAgentRecovery(_ id: AgentID, thread: RPCThreadState) -> Bool {
        handingOff.contains(id) || (thread.goal == nil && allowsAgentRecovery(id))
    }

    // MARK: - Harness switching (`SessionServer+HarnessSwitch`)

    /// Server queue: asks the agent's pi to hold at its next clean boundary, as a draining host does: its status extension
    /// offers each one from now on (`parkForUpdate`). False when it has no status connection to ask.
    func askPiToHoldAtBoundary(_ agentID: AgentID) -> Bool {
        guard let client = clients.values.first(where: { $0.statusAgentID == agentID }) else { return false }
        reply(.drainingForUpdate, to: client)
        return true
    }

    /// Server queue: asks an idle agent's pi for the helper's results it can't wake for, as context (`deliverHeldResults`).
    func askPiForHeldResults(_ agentID: AgentID, inputWaiting: Bool) {
        guard let client = clients.values.first(where: { $0.childrenAgentID == agentID }) else { return }
        reply(.parentInput(waiting: inputWaiting, moving: true), to: client)
    }

    /// Server queue: lets a pi held at a boundary go on (its park answered).
    func releaseHandOffPark(_ park: (fd: Int32, id: Int)?) {
        guard let park, let client = clients[park.fd] else { return }
        reply(.ok(id: park.id), to: client)
    }

    /// Server queue: the RPC session and thread bound to `sessionID`.
    func rpcSession(_ sessionID: SessionID) -> (session: RPCSession, thread: RPCThreadState)? {
        guard case .rpc(let session, let thread)? = sessions[sessionID] else { return nil }
        return (session, thread)
    }

    /// Server queue: stops a thread's engine for a hand-off, as a stop Shepherd asked for, keeping the recovery checkpoint the
    /// hand-off saved (`stopKeepingAgent` clears it).
    func stopForHandOff(_ sessionID: SessionID) {
        guard case .rpc(let session, let thread)? = sessions[sessionID], session.isAlive else { return }
        startRecords[sessionID]?.requestStop()
        thread.pushRunArmed = false
        ShepherdLog.info("rpc session \(sessionID) stopped to hand its thread to another harness")
        session.kill()
    }

    /// Server queue: why the engine bound to `sessionID` stopped before it served, when it did: nil while it runs or when
    /// Shepherd stopped it.
    func startProblem(of sessionID: SessionID) -> NativeStartProblem? {
        keptStarts[sessionID]?.problem
    }

    /// Server queue: the agent's saved recovery checkpoint, and writing one.
    func handOffCheckpoint(for agentID: AgentID) -> AgentRecoveryStore.Checkpoint? {
        try? agentRecovery.checkpoint(for: agentID)
    }

    func saveHandOffCheckpoint(_ checkpoint: AgentRecoveryStore.Checkpoint?, for agentID: AgentID) -> Bool {
        do {
            try agentRecovery.save(checkpoint, for: agentID, force: true)
            return true
        } catch {
            ShepherdLog.warning("Could not save the hand-off's recovery checkpoint")
            return false
        }
    }

    /// StateStore's version covers extension/RPC session races and structural reordering.
    private func recoveryAgentIndex(_ id: AgentID) -> Int? {
        if recoveryAgentIndices?.version != store.version {
            recoveryAgentIndices = (store.version, Dictionary(uniqueKeysWithValues: store.state.agents.enumerated().map { ($0.element.id, $0.offset) }))
            recoveryAgentIndexBuildCount += 1
        }
        return recoveryAgentIndices?.indices[id]
    }

    private func allowsAgentRecovery(_ id: AgentID) -> Bool {
        if recoveryAllowance?.version != store.version { recoveryAllowance = (store.version, [:]) }
        if let cached = recoveryAllowance?.allowed[id] { return cached }
        var allowed = false
        if let index = recoveryAgentIndex(id),
           store.state.agents[index].coordinatorFor == nil, store.state.agents[index].designID == nil,
           !store.state.isProjectWorker(id),
           !store.state.projectExecutions.contains(where: { $0.assignment?.reservedWorkerID == id }),
           !Self.unattendedAgentIDs(in: store.state).contains(id) {
            allowed = true
        }
        recoveryAllowance?.allowed[id] = allowed
        return allowed
    }

    /// Routine checkpoints never encode image queues on the server queue. A changing producer
    /// retries at most eight times; a disk failure waits for a future explicit change, not a loop.
    private func checkpointAgentRecoveryAsync(sessionID: SessionID, thread: RPCThreadState) -> Bool {
        // A held checkpoint is final: it waits for Retry and nothing replaces it.
        guard !thread.recoveryHeld else { return true }
        // Explicit cancellation is a write-ahead fence, not a replaceable presentation update.
        if thread.stopRequested || (thread.restoringRecovery && !thread.unreadOpeningPrompts.isEmpty) {
            return checkpointAgentRecovery(sessionID: sessionID, thread: thread)
        }
        guard !thread.restoringRecovery, let id = recoveryAgentID(sessionID: sessionID),
              let index = recoveryAgentIndex(id) else { return true }
        let candidate = allowsAgentRecovery(id, thread: thread)
            ? thread.recoveryCheckpoint(sessionID: store.state.agents[index].effectivePiSessionID) : nil
        do {
            if try agentRecovery.checkpoint(for: id) == candidate { return true }
            // Clearing settled intent is a cheap cancellation fence, even while an older
            // image-bearing stage is held. Never publish idle while retaining active recovery.
            if candidate == nil { try agentRecovery.save(nil, for: id); return true }
        } catch { return false }
        guard !thread.recoveryWritePending, thread.recoveryWriteAttempts < 8 else { return false }
        thread.recoveryWritePending = true
        thread.recoveryWriteAttempts += 1
        stageAgentRecovery(sessionID: sessionID, thread: thread, candidate: candidate, authorized: { true }) { saved in
            thread.recoveryWritePending = false
            if saved { thread.recoveryWriteAttempts = 0; thread.commit() }
            else if thread.recoveryWriteAttempts < 8, thread.recoveryCheckpoint(sessionID: candidate?.sessionID ?? "") != candidate { thread.commit() }
            else {
                thread.recoveryWriteAttempts = 0
                // The commit this stage held back has no other follow-up: until pi's next event
                // (or Stop) the thread would keep showing old output. Write synchronously instead (#449).
                if self.sessions[sessionID]?.thread === thread, self.checkpointAgentRecovery(sessionID: sessionID, thread: thread) { thread.commit() }
            }
        }
        return false
    }

    /// A checkpoint is an ordinary version-fenced staging file, never a new persisted format.
    /// Admission callbacks run in the same queue turn as rename, before anything can supersede it.
    private func stageAgentRecovery(sessionID: SessionID, thread: RPCThreadState, candidate: AgentRecoveryStore.Checkpoint?,
                                    cancellation: Progress? = nil, authorized: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        guard !thread.recoveryHeld else { completion(false); return }
        guard let id = recoveryAgentID(sessionID: sessionID), allowsAgentRecovery(id, thread: thread) else { completion(authorized()); return }
        guard let index = recoveryAgentIndex(id), authorized(), isStarted else { completion(false); return }
        let baseline = thread.recoveryCheckpoint(sessionID: store.state.agents[index].effectivePiSessionID)
        let generation = thread.generation, epoch = thread.recoveryEpoch, lifecycle = logicalProjectEpoch
        do {
            // RPC identity may lead the extension socket. Persist that identity before admitting
            // a checkpoint for it, retaining the existing session reconciliation contract.
            if let candidate, store.state.agents[index].effectivePiSessionID != candidate.sessionID {
                try mutateState { $0.agents[index].piSessionID = candidate.sessionID; $0.agents[index].nameIsFinal = false }
            }
            if try agentRecovery.checkpoint(for: id) == candidate { completion(true); return }
            guard let candidate else { try agentRecovery.save(nil, for: id); completion(true); return }
            let retained = candidate.items + candidate.pending + (baseline?.items ?? []) + (baseline?.pending ?? [])
            let bytes = retained.reduce(0) { total, item in
                total + item.entry.text.utf8.count + item.images.reduce(0) { $0 + $1.data.count }
            }
            guard recoveryWritesInFlight < 8, bytes <= (32 << 20) - recoveryWriteBytes else { completion(false); return }
            recoveryWritesInFlight += 1
            recoveryWriteBytes += bytes
            let version = agentRecovery.revision(for: id), url = agentRecovery.file(for: id)
            recoveryFiles.async {
                let phase = Self.storageSignposter.beginInterval("Recovery staging", id: Self.storageSignposter.makeSignpostID())
                let result = Result {
                    if cancellation?.isCancelled == true { throw CancellationError() }
                    return try AgentRecoveryStore.stage(candidate, at: url)
                }
                Self.storageSignposter.endInterval("Recovery staging", phase)
                self.queue.async {
                    self.recoveryWritesInFlight -= 1
                    self.recoveryWriteBytes -= bytes
                    guard case .success(let staged) = result else { completion(false); return }
                    defer { _ = unlink(staged.url.path) }
                    guard self.isStarted, self.logicalProjectEpoch == lifecycle,
                          self.sessions[sessionID]?.thread === thread, self.recoveryAgentID(sessionID: sessionID) == id,
                          self.allowsAgentRecovery(id, thread: thread), !thread.recoveryHeld, thread.generation == generation,
                          thread.recoveryEpoch == epoch, authorized(),
                          thread.recoveryCheckpoint(sessionID: baseline?.sessionID ?? candidate.sessionID) == baseline else {
                        completion(false); return
                    }
                    do {
                        let existing = try self.agentRecovery.checkpoint(for: id)
                        if existing != candidate {
                            // A background save of the unchanged baseline may have completed
                            // first; that is not a competing intent and may be safely rebased.
                            guard self.agentRecovery.revision(for: id) == version || existing == baseline else {
                                completion(false); return
                            }
                            try self.agentRecovery.commit(staged, for: id, version: self.agentRecovery.revision(for: id))
                        }
                        completion(true)
                    } catch { completion(false) }
                }
            }
        } catch { completion(false) }
    }

    /// `holding`: pi stopped on its own. The checkpoint this writes is the one a Stop would, but
    /// the queue and pending sends stay and the turn is not continued: inactive, paused, without
    /// an operation, and `heldAfterExit`. The thread then writes nothing more (`recoveryHeld`),
    /// so a request that failed with the exit, or a staged write that lands late, can't put the
    /// live (still active) checkpoint back. Retry restores it paused. A held save that fails leaves
    /// the previous file, as a failed Stop's does: a later launch may then continue the turn.
    @discardableResult
    func checkpointAgentRecovery(sessionID: SessionID, thread: RPCThreadState, force: Bool = false, holding: Bool = false) -> Bool {
        defer { if holding { thread.recoveryHeld = true } }
        guard !thread.recoveryHeld, let id = recoveryAgentID(sessionID: sessionID) else { return true }
        do {
            // Bootstrap must not overwrite saved work with initial idle state. Stop is an
            // explicit cancellation even when the old history has not become readable yet.
            if thread.restoringRecovery, thread.unreadOpeningPrompts.isEmpty {
                guard thread.stopRequested || holding, var deferred = thread.recoveryAtLaunch else { return true }
                deferred.active = false
                deferred.paused = true
                if !holding { (deferred.pending, deferred.question) = ([], nil) }
                deferred.operationID = nil
                deferred.token = nil
                deferred.fence = nil
                if holding { deferred.heldAfterExit = true }
                try agentRecovery.save(deferred, for: id, force: force)
                thread.recoveryAtLaunch = deferred
                return true
            }
            let index = recoveryAgentIndex(id)
            let currentSession = index.map { store.state.agents[$0].effectivePiSessionID }
            var checkpoint = allowsAgentRecovery(id, thread: thread)
                ? thread.recoveryCheckpoint(sessionID: currentSession ?? id.rawValue) : nil
            if holding, checkpoint != nil {
                checkpoint?.active = false
                checkpoint?.paused = true
                checkpoint?.operationID = nil
                checkpoint?.token = nil
                checkpoint?.fence = nil
                checkpoint?.heldAfterExit = true
            }
            if let checkpoint, thread.piSessionID != nil, currentSession != checkpoint.sessionID {
                // Recovery cannot publish before state.json accepts the session identity.
                // Ordinary extension reports stage; this admission gate remains synchronous.
                guard let index else { return false }
                try mutateState {
                    $0.agents[index].piSessionID = checkpoint.sessionID
                    $0.agents[index].nameIsFinal = false
                }
                guard let updated = recoveryAgentIndex(id),
                      store.state.agents[updated].effectivePiSessionID == checkpoint.sessionID else { return false }
            }
            try agentRecovery.save(checkpoint, for: id, force: force)
            return true
        } catch {
            ShepherdLog.warning("Could not persist agent recovery checkpoint")
            return false
        }
    }

    private func restoreAgentRecovery(sessionID: SessionID) {
        guard let thread = sessions[sessionID]?.thread, !thread.recoveryHeld, thread.restoringRecovery,
              thread.isServable, !thread.historyUnread else { return }
        var restored = false
        defer {
            if restored {
                thread.restoringRecovery = false
                checkpointAgentRecovery(sessionID: sessionID, thread: thread)
            }
        }
        guard let id = recoveryAgentID(sessionID: sessionID) else { return }
        do {
            guard allowsAgentRecovery(id, thread: thread), var checkpoint = thread.recoveryAtLaunch,
                  checkpoint.sessionID == thread.piSessionID,
                  !handingOff.contains(id) || admitProjectHandOff(id, thread: thread) else {
                try agentRecovery.save(nil, for: id)
                restored = true
                return
            }
            if checkpoint.active || (!checkpoint.paused && (!checkpoint.items.isEmpty || !checkpoint.pending.isEmpty)) {
                // Commit the attempt before any model call, including a crash during recovery.
                checkpoint.attempts = min(checkpoint.attempts + 1, AgentRecoveryStore.attemptLimit + 1)
                try agentRecovery.save(checkpoint, for: id)
            }
            thread.restoringRecovery = false
            thread.restoreRecovery(checkpoint)
            restored = true
        } catch {
            // No continuation is sent when its durable attempt fence cannot be written/read.
            ShepherdLog.warning("Could not restore agent recovery checkpoint")
        }
    }

    private func clearAgentRecovery(sessionID: SessionID) {
        guard let thread = sessions[sessionID]?.thread else { return }
        thread.stopRequested = true
        thread.paused = true
        thread.restartRequestID = nil
        thread.recoveryResumePending = false
        thread.recoveryDispatchID = nil
        thread.recoveryToken = nil
        thread.recoveryFence = nil
        thread.recoveryAtLaunch = nil
        thread.restoringRecovery = false
        checkpointAgentRecovery(sessionID: sessionID, thread: thread)
    }

    /// An agent's provider account switched after a limit (the app's or the host's rotation): a
    /// turn that fails anyway (a limit pi doesn't retry, or its retries spent) continues once, from
    /// its failure checkpoint, as Retry does, on the new account. One pi's own retry carried on
    /// the new account settles without a failure and is left alone. Bounded: one continuation per
    /// switch, and switches are bounded by `PiAccounts.rotate`.
    public func continueAfterAccountSwitch(_ agentID: AgentID) {
        queue.async { [self] in
            guard let thread = rpcThread(forAgent: agentID) else { return }
            let wait = UUID()
            switchedTurnWaits.insert(wait)
            followSwitchedTurn(agentID, generation: thread.generation, wait: wait, until: .now + switchedCheckpointDelay)
        }
    }

    /// Server queue: a running turn is judged as it settles, a settled one now. A message on its way to pi is neither yet, and
    /// may still be refused.
    private func followSwitchedTurn(_ agentID: AgentID, generation: String, wait: UUID, until deadline: ContinuousClock.Instant) {
        let thread = rpcThread(forAgent: agentID).flatMap { $0.generation == generation ? $0 : nil }
        if let thread, !thread.running, thread.settleCapture == nil, thread.piBusy, ContinuousClock.now < deadline {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                self?.followSwitchedTurn(agentID, generation: generation, wait: wait, until: deadline)
            }
            return
        }
        switchedTurnWaits.remove(wait)
        guard let thread else { return }
        if thread.running || thread.settleCapture != nil {
            continueOnSwitchedAccount.insert(agentID)
        } else {
            continueSwitchedTurn(agentID, thread: thread)
        }
    }

    /// Server queue: the settled turn's Continue, when it failed. pi is asked for the checkpoint as it settles, and a busy
    /// Mac can take a while to answer. A turn stopped or followed by another meanwhile is left alone.
    func continueSwitchedTurn(_ agentID: AgentID, thread: RPCThreadState) {
        guard thread.turnFailure != nil else { return }
        let generation = thread.generation, turn = thread.turnSequence, wait = UUID()
        switchedTurnWaits.insert(wait)
        Task { [self] in
            let deadline = ContinuousClock.now + switchedCheckpointDelay
            while true {
                guard case .snapshot(let snapshot)? = try? await nativeThread(agentID: agentID, request: .snapshot()) else { break }
                let recovery = AgentBanners.recovery(in: snapshot)
                let stands = await enqueueValue { [self] in
                    guard let thread = rpcThread(forAgent: agentID), thread.generation == generation else { return false }
                    return thread.turnSequence == turn && !thread.running && thread.turnFailure != nil
                }
                guard stands else { break }
                if let recovery {
                    if case .failure(let code, _)? = try? await nativeThread(agentID: agentID, request: recovery) {
                        ShepherdLog.info("continuing \(agentID) on its switched account refused: \(code)")
                    }
                    break
                }
                guard AgentBanners.awaitsCheckpoint(snapshot), ContinuousClock.now < deadline else { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            _ = await enqueueValue { [self] in switchedTurnWaits.remove(wait) }
        }
    }

    /// Server queue: push an alert about `agentID`. An automation's failed run stacks under the
    /// automation's name; a thread stacks on its own under its name.
    func sendPush(agentID: AgentID, kind: PushNotifications.Kind, preview: String?, detail: PushDetail? = nil, eventID: UUID? = nil) {
        let line = switch kind {
        case .needsAnswer: "Question"
        case .error: "Turn failed"
        case .done: "Turn finished"
        }
        let agent = store.state.agents.first { $0.id == agentID }
        // A side chat (`/btw`) answers beside the thread it was asked from, which no phone shows.
        if agent?.sideChatOf != nil { return }
        if kind == .error, let automation = store.state.automations.first(where: {
            $0.agentID == agentID || $0.id == agent?.automationOrigin?.automationID }) {
            pushNotifications.send(agentID: agentID, kind: kind, title: automation.name, preview: preview,
                                   group: "automation:\(automation.id.rawValue)", subtitle: "Loop failed", detail: detail)
            return
        }
        pushNotifications.send(agentID: agentID, kind: kind, title: agent?.name,
                               preview: preview, subtitle: line, detail: detail, eventID: eventID ?? UUID())
    }

    private func pushIfSettled(agentID: AgentID, thread: RPCThreadState) {
        guard thread.pushRunArmed else { return }
        if thread.stopRequested { thread.pushRunArmed = false; return }
        guard !thread.pushAwaitingStart, thread.actualTurnSettled, !thread.piBusy else { return }
        guard !thread.continuesAfterSettle, thread.items.isEmpty || thread.paused, thread.dialogs.isEmpty,
              // A stopped goal is itself what the row waits on.
              thread.goal?.state == .needsYou || store.state.agents.first(where: { $0.id == agentID })?.waitingOn == nil,
              thread.goal?.isActive != true,
              !thread.hasUnfinishedSubagents else { return }
        thread.pushRunArmed = false
        thread.pushQuestion = nil
        if let failure = thread.turnFailure {
            sendPush(agentID: agentID, kind: .error, preview: failure.message)
        } else if let goal = thread.goal, goal.state == .needsYou {
            let agent = store.state.agents.first { $0.id == agentID }
            if agent?.sideChatOf != nil { return }
            // No dialog is open to take a question's Reply, so this goes as a kind with only Open.
            pushNotifications.send(agentID: agentID, kind: .error, title: agent?.name, preview: goal.notificationLabel,
                                   subtitle: "Goal needs you", topic: .questions)
        } else {
            sendPush(agentID: agentID, kind: .done, preview: thread.pushFinalText)
        }
    }

    /// Server queue: tell the app a watched agent's thread revised, coalescing everything up to a
    /// frame after the last delivery into one hop. The delivery is a hint to pull, so unlike
    /// `hopToMain` it need not keep its place among the other callbacks.
    private func threadRevised(sessionID: SessionID) {
        guard let agentID = agentID(forSession: sessionID) else { return }
        if let thread = sessions[sessionID]?.thread {
            thread.projectResultDeliveryID = projectResultDeliveryID(forAgent: agentID)
            if thread.pushRunArmed { pushIfSettled(agentID: agentID, thread: thread) }
        }
        for client in clients.values where client.isRemote && client.authenticated && client.watchedThreads.contains(agentID) {
            client.revisedThreads.insert(agentID)
            guard !client.threadHintScheduled else { continue }
            client.threadHintScheduled = true
            let delay = client.isLocal ? Self.localRevisionHintDelay : Self.pairedRevisionHintDelay
            queue.asyncAfter(deadline: .now() + delay) { [weak self, weak client] in
                guard let self, let client, self.clients[client.fd] === client else { return }
                client.threadHintScheduled = false
                let visible = Set(self.remoteState(self.store.state, for: client).agents.map(\.id))
                let revised = client.revisedThreads.intersection(client.watchedThreads).intersection(visible)
                client.revisedThreads.removeAll()
                for id in revised { self.send(.nativeThreadChanged(agentID: id), to: client) }
            }
        }
        guard let deadline = revisedThreads.insert(agentID) else { return }
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            for agentID in self.revisedThreads.drain() {
                self.onThreadRevision?(agentID)
            }
        }
    }

    /// The agents whose revisions `onThreadRevision` reports: the app's threads on screen (their
    /// stores' poll loops run). Replaces the last set; none are watched until the app says.
    public func watchThreadRevisions(of agentIDs: Set<AgentID>) {
        revisedThreads.watch(agentIDs)
    }

    /// The designs whose revisions `onDesignRevision` reports: the app's designs on screen.
    /// Replaces the last set; none are watched until the app says.
    public func watchDesignRevisions(of designIDs: Set<DesignID>) {
        revisedDesigns.watch(designIDs)
    }

    /// Server queue: tell the app a watched design's files changed, paced like a thread's
    /// revisions.
    private func designRevised(_ designID: DesignID) {
        guard let deadline = revisedDesigns.insert(designID) else { return }
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            for designID in self.revisedDesigns.drain() {
                self.onDesignRevision?(designID)
            }
        }
    }

    /// Server queue: the RPC thread state behind an agent's pane, if it is an RPC agent.
    /// The process on the other end of a connected Unix socket, as the kernel recorded it when
    /// the peer connected (`LOCAL_PEERPID`); nil when it cannot be read.
    static func peerProcessID(of fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }

    /// Server queue: whether `client` speaks for `agentID`: its process is the pi this server
    /// started for that agent (`extensionPeerCheck` replaces the question in tests). Asked per
    /// message, so a pi that restarted (Retry) is followed and one that is gone speaks for no one.
    private func connection(_ client: ExtensionConnection, speaksFor agentID: AgentID) -> Bool {
        // The host's own connection for a Kestrel thread's tools speaks for that thread alone, while its process lives.
        let allowed = client.hostTools.map { $0.agentID == agentID && hostToolsBindingLive(agentID: agentID, sessionID: $0.sessionID) }
            ?? extensionPeerCheck.map { $0(agentID, client.peerPID) } ?? isPiProcess(client.peerPID, ofAgent: agentID)
        if !allowed, !client.loggedRefusal {
            client.loggedRefusal = true
            ShepherdLog.warning("extension message for agent \(agentID) refused: process \(client.peerPID.map(String.init) ?? "unknown") is not its pi (later ones on this connection are refused silently)")
        }
        return allowed
    }

    /// Server queue: whether `pid` is a live pi this server started for `agentID`: the one bound
    /// to the agent's thread pane. In the moment between starting a pi and binding it to the pane
    /// (`updatePaneSession`), a pi that no pane holds yet is the agent's when it was launched for
    /// it (`SHEPHERD_AGENT_ID`, which the app sets on every agent's pi): an extension connects
    /// while the app is still binding, and its hello must not be lost to that order.
    private func isPiProcess(_ pid: pid_t?, ofAgent agentID: AgentID) -> Bool {
        guard let pid else { return false }
        if let session = rpcThread(forAgent: agentID)?.session, session.isAlive, session.processIdentifier == pid { return true }
        for case .rpc(let session, _) in sessions.values where session.isAlive && session.processIdentifier == pid {
            return session.launchAgentID == agentID && self.agentID(forSession: session.id) == nil
        }
        return false
    }

    /// Server queue: answers a refused message when it can be answered (a request), and drops it
    /// otherwise. A browser request keeps its own code.
    private func refuse(_ message: ExtensionMessage, on client: ExtensionConnection) {
        guard let id = message.replyID else { return }
        if case .browser = message {
            reply(.error(id: id, code: "not_registered", message: "This connection is not registered for that agent's browser."), to: client)
        } else {
            reply(.error(id: id, code: "wrong_process",
                         message: "This connection is not from the pi process Shepherd started for that agent."), to: client)
        }
    }

    /// Server queue only, even to look: it brings the thread's delivery up to date and caches it.
    func rpcThread(forAgent agentID: AgentID) -> RPCThreadState? {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(queue))
        #endif
        guard let agent = store.state.agents.first(where: { $0.id == agentID }),
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }),
              let paneID = agent.paneID, let sessionID = tab.layout.leaf(withID: paneID)?.sessionID else { return nil }
        let thread = sessions[sessionID]?.thread
        thread?.projectResultDeliveryID = projectResultDeliveryID(forAgent: agentID)
        return thread
    }

    /// The delivery whose result a project worker's next reply answers, cached per committed state:
    /// every revision asks, and the answer scans projects and executions.
    private func projectResultDeliveryID(forAgent agentID: AgentID) -> UUID? {
        if projectDeliveries?.version != store.version { projectDeliveries = (store.version, [:]) }
        if let cached = projectDeliveries?.byAgent[agentID] { return cached }
        let delivery: UUID?
        if let task = store.state.projects.lazy.flatMap(\.tasks).first(where: { $0.workerAgentID == agentID && $0.phase.occupiesSlot }) {
            delivery = task.nativeDeliveryID ?? task.operationID
        } else if let receipt = store.state.projectExecutions.first(where: { $0.assignment?.reservedWorkerID == agentID && ($0.phase.active || $0.phase == .unknown) }) {
            delivery = receipt.key.operationID
        } else { delivery = nil }
        projectDeliveries?.byAgent[agentID] = delivery
        return delivery
    }

    // MARK: - Socket helpers

    private func probeLiveSocket() -> Bool {
        guard var addr = try? Self.socketAddress(for: socketPath) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return r == 0
    }

    /// The `sockaddr_un` for `path`, rejecting paths longer than `sun_path` allows. Public for
    /// clients of the extension socket (and the test support module).
    public static func socketAddress(for path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = path.utf8CString
        guard bytes.count <= capacity else {
            throw SessionServerError.socketPathTooLong(path: path)
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            bytes.withUnsafeBytes { src in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress, count: src.count))
            }
        }
        return addr
    }
}

/// The id of a remote request the host could not decode, so it can refuse it.
private struct RemoteRequestID: Decodable {
    let id: Int
}

// MARK: - Changes

/// A value handed across a `@Sendable` boundary and used only back on the queue that owns it.
private struct ChangesUnchecked<Value>: @unchecked Sendable {
    let value: Value
}

extension SessionServer {
    /// Server queue, from the committed state: the agent's thread pane directory and branch base.
    static func reviewPath(_ cwd: String) -> String {
        URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath).standardized.path
    }

    fileprivate static func changesContext(_ state: ShepherdState, _ agentID: AgentID) -> ChangesService.AgentContext? {
        guard let agent = state.agents.first(where: { $0.id == agentID }),
              let tab = state.tabs.first(where: { $0.id == agent.tabID }) else { return nil }
        let cwd = agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.cwd } ?? tab.layout.firstLeaf.cwd
        return ChangesService.AgentContext(cwd: cwd, worktreeBase: agent.changesBase(in: state),
                                           isWorktree: agent.worktreePath != nil || agent.worktreeBranch != nil)
    }

    fileprivate func installChanges() {
        changes.agentContext = { [weak self] agentID in
            guard let self else { return nil }
            return Self.changesContext(self.state, agentID)
        }
        changes.agentName = { [weak self] agentID in
            self?.state.agents.first { $0.id == agentID }?.name
        }
        changes.turnStore.liveAgentIDs = { [weak self] in self?.state.agents.map(\.id) ?? [] }
        changes.onTurnsChanged = { [weak self] agentID, _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.setTurnChanges(self.changes.turns(agentID: agentID), for: agentID)
            }
        }
    }

    /// Server queue: hands an agent's turns to its thread, whose next snapshot carries them.
    fileprivate func setTurnChanges(_ turns: [ChangesTurn], for agentID: AgentID) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }),
              let tab = store.state.tabs.first(where: { $0.id == agent.tabID }),
              let paneID = agent.paneID, let sessionID = tab.layout.leaf(withID: paneID)?.sessionID,
              let thread = sessions[sessionID]?.thread else { return }
        thread.setTurnChanges(turns)
    }
}

/// True once, from whichever thread asks first.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func first() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

// MARK: - Becoming the next build

/// This server's half of `HostHandoff`: what it hands over, when it can, and taking it up. In this file because it reads and
/// rebuilds the server's private state.
extension SessionServer {
    /// How long a call an extension is waiting on holds an update back: past the longest a live request between threads takes,
    /// its caller has stopped waiting.
    private static let answerPatience: Duration = .seconds(135)

    /// Server queue: why the host can't become another build at this instant, nil when it can. Everything named here ends by
    /// itself: a request being answered, a launch, a save. Agents at work, open questions, running commands, terminals, helpers,
    /// goals and Projects are carried and never named, except a private Orchestrator team, whose calls run inside this process.
    var handoffBlocker: String? {
        guard isStarted, ownershipFD >= 0 else { return "starting" }
        if pendingAdoption != nil { return "taking over" }
        if !pendingReports.isEmpty || store.state.agents.contains(where: { $0.orchestrator?.work.contains { $0.reviewSending != nil } == true }) {
            return "saving review reports"
        }
        // Held in memory only: the next build would finish the deletion while Undo is still offered.
        if !pendingDesignDeletions.isEmpty || designFoldersMoving > 0 { return "keeping a deleted design for Undo" }
        if store.recoveryError != nil { return "repairing its workspace" }
        if let reason = fleet?.dispatch.handoffBlocker { return reason }
        if stateWritesInFlight > 0 || !pendingMetadata.isEmpty || projectRuntimeWriterBusy || projectInputWriteCount > 0 { return "saving" }
        if !movingThreads.isEmpty || !automationStarts.isEmpty || !projectLaunches.isEmpty
            || !publicationPending.isEmpty || !publicationTransfers.isEmpty || !publicationTransferQueue.isEmpty
            || !executionPending.isEmpty || !executionSending.isEmpty || !executionInterrupts.isEmpty || !executionCancelled.isEmpty
            || !projectPumps.isEmpty || !projectAnswersInFlight.isEmpty || !projectInterrupts.isEmpty || !projectChildDraining.isEmpty
            || projectFolderOperation {
            return "starting or moving work"
        }
        if harnessSwitches.values.contains(where: { $0.started || !$0.waiters.isEmpty }) { return "moving a thread to another harness" }
        if fleet?.dispatch.holdsHandoff == true { return "moving a thread" }
        if keptStarts.values.contains(where: \.retrying) { return "starting an agent" }
        if !switchedTurnWaits.isEmpty { return "continuing a turn on another account" }
        if peerDeliveries.values.contains(where: { $0.authorizationLead != nil }) { return "delivering orchestrator work" }
        if peerDeliveries.values.contains(where: { $0.receipt != nil }) { return "delivering orchestrator news" }
        // One inside this process takes a message at once.
        if peerDeliveries.values.contains(where: { $0.delivery == .task && !$0.received && $0.client?.hostTools != nil }) { return "delivering a message" }
        // Prepared and sent to its agent in moments; then it is the agent's turn, and carried.
        if designGitMerges.values.contains(where: { $0.merge.phase == .running && !$0.turnStarted }) { return "starting a design merge" }
        let now = ContinuousClock.now
        for client in clients.values where !client.isRemote && client.hostTools == nil {
            if client.outstanding.values.contains(where: { $0.duration(to: now) < Self.answerPatience }) || !client.projectMCPRequests.isEmpty
                || !client.directoryReads.isEmpty || client.pendingReplies.contains(where: { $0.revocation != nil }) {
                return "answering an agent"
            }
        }
        for (id, session) in sessions {
            guard case .rpc(let rpc, let thread) = session else {
                if outputStates[id]?.exitPending == true { return "ending a terminal" }
                continue
            }
            // One that ended keeps no process; its thread is as it was after any restart.
            guard rpc.isAlive else { continue }
            if let reason = rpc.handoffBlocker ?? thread.handoffBlocker ?? thread.kestrelFeatures?.handoffBlocker { return "an agent is \(reason)" }
            if thread.hostTools?.handoff() == nil, thread.hostTools != nil { return "an agent is running a tool" }
            if let agent = rpc.launchAgentID, let reason = HostChildren.runtime(for: agent.rawValue)?.handoffBlocker { return "an agent is \(reason)" }
        }
        return nil
    }

    /// Server queue: everything the next build needs, with this server's readers stopped where they are; nil when an app or a
    /// helper is in the middle of something. After a value nothing here may run again but `abandonHandoff`.
    func makeHandoff() -> HostHandoff? {
        guard handoffBlocker == nil else { return nil }
        var paused: [HostChildren] = []
        func give() -> HostHandoff? { paused.forEach { $0.resumeAfterHandoff() }; return nil }
        var agents: [HostHandoff.Agent] = []
        for case .rpc(let session, let thread) in sessions.values where session.isAlive {
            var agent = HostHandoff.Agent(session: session.handoff, thread: thread.handoff, environment: launchEnvironments[session.id]?.environment ?? [:],
                                          marker: launchEnvironments[session.id]?.marker, features: thread.kestrelFeatures?.handoff,
                                          toolCalls: thread.hostTools?.handoff())
            if let id = session.launchAgentID, thread.hostTools != nil, let children = HostChildren.runtime(for: id.rawValue) {
                guard let handed = children.handoff() else { return give() }
                paused.append(children)
                agent.children = handed
            }
            agents.append(agent)
        }
        guard let apps = apps.handoff() else { return give() }
        // Live statuses and completions are saved, and every recoverable turn has its checkpoint: what a take-over that failed starts from.
        try? store.update { _ in }
        for (id, session) in sessions { if let thread = session.thread { _ = checkpointAgentRecovery(sessionID: id, thread: thread, force: true) } }
        originStore.flush()
        runLog.flush()
        loopStore.flush()
        changes.turnStore.writeThrough()
        return HostHandoff(
            build: hostBuild, ownership: ownershipFD, agents: agents, terminals: sessions.values.compactMap { $0.pty?.handoff }, apps: apps.live,
            connections: clients.values.filter { !$0.isRemote && $0.hostTools == nil && !$0.closeAfterFlush }.map { client in
                HostHandoff.Connection(fd: client.fd, pid: client.peerPID, agentID: client.agentID, childrenAgentID: client.childrenAgentID,
                                       statusAgentID: client.statusAgentID, browserAgentID: client.browserAgentID,
                                       projectChildScopes: client.projectChildScopes, unread: client.lineBuffer.pending,
                                       unsent: client.pendingReplies.map(\.payload), unsentOffset: client.pendingReplyOffset)
            },
            held: heldForHandoff, loops: loopRuntime, markers: threadProcessMarkers, writers: changes.writers.withValue { $0 },
            endedApps: apps.ended)
    }

    /// Server queue: the process was not replaced after all; what `makeHandoff` stopped goes on.
    func abandonHandoff() {
        changes.turnStore.delayWrites()
        apps.resumeAfterHandoff()
        for case .rpc(let session, let thread) in sessions.values where session.isAlive && thread.hostTools != nil {
            session.launchAgentID.flatMap { HostChildren.runtime(for: $0.rawValue) }?.resumeAfterHandoff()
        }
    }

    /// Becomes the build at `bundle`, when this is an instant it can. Does not return when it did. Answers why not otherwise.
    /// Main actor, and the one place that waits there on the server queue: no launch may begin between the check and the end of
    /// this process, and only a queue already found free is waited for.
    @MainActor
    func becomeBuild(at bundle: URL, arguments: [String] = Array(CommandLine.arguments.dropFirst())) async -> String {
        if let reason = await enqueueValue({ self.handoffBlocker }) { return reason }
        // An agent being created waits on its checkout with its first message only in memory.
        guard spawningAgents == 0, creatingAgents.isEmpty, startingAutomationRuns.isEmpty, startingTerminals.isEmpty else { return "starting an agent" }
        if let reason = storageQueries?.handoffBlocker() { return reason }
        guard let executable = HostHandoff.executable(of: bundle), let build = BundleVersionWatch.version(of: bundle) else { return "waiting for the new build" }
        if checkedBuild?.build != build || checkedBuild?.starts == false && checkedBuild!.at.duration(to: .now) > .seconds(60) {
            checkedBuild = (build, await Task.detached { HostHandoff.starts(executable) }.value, .now)
            // Time has passed: ask everything again.
            return "checking that the new build starts"
        }
        guard checkedBuild?.starts == true else { return "the new build does not start" }
        return queue.sync {
            guard let handoff = makeHandoff() else { return handoffBlocker ?? "an app or a helper is busy" }
            ShepherdLog.info("host becoming build \(build) with \(handoff.agents.count) agents, "
                + "\(handoff.terminals.count) terminals and \(handoff.apps.count) apps running")
            let error = handoff.replaceProcess(with: executable, arguments: arguments, directory: supportDirectory)
            abandonHandoff()
            ShepherdLog.error("host could not become the new build: \(error)")
            return "the new build did not start: \(error)"
        }
    }

    /// Takes up what the build before this one was running. After the host's settings are in place (`SessionHost.serve`), and
    /// before anything may launch an agent or a client is let in.
    public func adoptHandoff() async {
        await enqueueValue {
            guard let handoff = self.pendingAdoption else { return }
            self.threadProcessMarkers = handoff.markers
            self.loopRuntime = handoff.loops
            self.pendingAdoption = nil
            let handed = Set(handoff.agents.compactMap { $0.session.launchAgentID ?? self.agentID(forSession: $0.session.id) })
            self.changes.writers.withValue { $0.endAgents(except: handed, at: ChangesService.nowMs()) }
            for connection in handoff.connections { self.adoptConnection(connection) }
            for terminal in handoff.terminals {
                let queue = DispatchQueue(label: "shepherd.pty", target: self.queue)
                self.serveTerminal(PTYSession(adopting: terminal, queue: queue))
            }
            for agent in handoff.agents {
                let params = CreateSessionParams(cwd: agent.session.cwd, command: agent.session.command, env: agent.environment, runtime: .rpc)
                do { _ = try self.makeSessionOnQueue(params: params, adopting: agent) } catch {
                    // Its pipes close with these, so it ends as it would with its host.
                    ShepherdLog.error("rpc session \(agent.session.id) not taken over: \(error)")
                    if let id = agent.session.launchAgentID { self.changes.agentEnded(id) }
                    kill(-agent.session.pid, SIGTERM)
                    for fd in agent.session.descriptors { close(fd) }
                }
                self.adoptedSessions.insert(agent.session.id)
            }
            for id in handed { self.resumeHelperHold(id) }
            // No agent output is read yet: these are the carried questions alone.
            self.adoptedQuestions = Dictionary(self.store.state.agents.compactMap { agent in agent.waitingOn.map { (agent.id, $0) } },
                                               uniquingKeysWith: { first, _ in first })
            self.adopt(handoff.held)
            self.apps.adopt(handoff.apps, ended: handoff.endedApps ?? [])
            ShepherdLog.info("host took over from build \(handoff.build ?? "?") in \(Int((ProcessInfo.processInfo.systemUptime - handoff.at) * 1000)) ms: "
                + "\(handoff.agents.count) agents, \(handoff.terminals.count) terminals, \(handoff.apps.count) apps")
        }
    }

    /// Moves each agent a previous build launched to this build's engine, once it can't be noticed: idle for a minute with nothing
    /// queued, asked, running or being watched. Its conversation is resumed as opening the thread would. One at a time.
    @MainActor
    public func refreshAdoptedEngines(every interval: Duration = .seconds(20), idleFor: Duration = .seconds(60),
                                      _ spawn: @escaping @MainActor (Agent) -> AgentSpawn) async {
        while !Task.isCancelled {
            let idle = await enqueueValue { () -> [(agent: AgentID, session: SessionID, markers: Set<String>)]? in
                self.adoptedSessions = self.adoptedSessions.filter { self.sessions[$0]?.isAlive == true }
                guard self.isStarted, !self.adoptedSessions.isEmpty else { return nil }
                return self.adoptedSessions.compactMap { id in
                    guard self.canRefreshEngine(id, idleFor: idleFor), let agent = self.agentID(forSession: id) else { return nil }
                    return (agent, id, self.threadProcessMarkers[agent] ?? [])
                }
            }
            guard let idle else { return }
            for candidate in idle {
                let busy = await Task.detached { ThreadProcessSweep.runsCommand(markers: candidate.markers) }.value
                guard !busy, let agent = state.agents.first(where: { $0.id == candidate.agent }) else { continue }
                // Decided and stopped in one queue turn: nothing can be sent to it in between.
                let stopped = await enqueueValue { () -> Bool in
                    guard self.canRefreshEngine(candidate.session, idleFor: idleFor), case .rpc(let session, _)? = self.sessions[candidate.session] else { return false }
                    self.adoptedSessions.remove(candidate.session)
                    self.startRecords[candidate.session]?.requestStop()
                    ShepherdLog.info("rpc session \(candidate.session) is idle; its agent moves to this build's engine")
                    session.kill()
                    return true
                }
                guard stopped else { continue }
                for _ in 0..<100 where await sessionInfo(sessionID: candidate.session)?.isAlive == true { try? await Task.sleep(for: .milliseconds(50)) }
                do { _ = try await respawnAgent(spawn(agent)) } catch { ShepherdLog.warning("engine refresh of \(agent.id) failed: \(error)") }
            }
            try? await Task.sleep(for: interval)
        }
    }

    /// Server queue: whether stopping this agent's engine now would lose or interrupt nothing.
    func canRefreshEngine(_ id: SessionID, idleFor: Duration) -> Bool {
        guard case .rpc(let session, let thread)? = sessions[id], session.isAlive, session.handoffBlocker == nil,
              let agentID = agentID(forSession: id), let agent = store.state.agents.first(where: { $0.id == agentID }),
              agent.status == .idle || agent.status == .done, !store.state.isProjectCoordinator(agentID), !store.state.isProjectWorker(agentID),
              !Self.unattendedAgentIDs(in: store.state).contains(agentID),
              thread.handoffBlocker == nil, !thread.piBusy, thread.retry == nil, thread.items.isEmpty, thread.dialogs.isEmpty,
              thread.goal?.isActive != true, !thread.subagents.contains(where: { !$0.isTerminal || $0.needsAttention }),
              thread.lastEventAt.duration(to: .now) >= idleFor,
              // Its replacement must be able to start: until then the engine it has goes on.
              harnessIsInstalled(agent.engine ?? .pi),
              !clients.values.contains(where: { $0.watchedThreads.contains(agentID) }) else { return false }
        return true
    }

    /// Server queue: what this server holds for its agents beside their threads.
    var heldForHandoff: HostHandoff.Held {
        HostHandoff.Held(
            deliveries: peerDeliveries.map { id, pending in
                HostHandoff.Delivery(id: id, agentID: pending.agentID, fd: pending.client.flatMap { $0.hostTools == nil ? $0.fd : nil },
                                     sessionID: pending.sessionID, text: pending.text, delivery: pending.delivery,
                                     fleetResultID: pending.fleetResultID, automationDelivery: pending.automationDelivery,
                                     scope: pending.scope, workReportBatch: pending.workReportBatch,
                                     received: pending.received, dispatched: pending.dispatched)
            },
            nextDeliveryID: nextPeerDeliveryID,
            kept: keptStarts.map { HostHandoff.Kept(session: $0.key, problem: $0.value.problem, openingPrompts: $0.value.openingPrompts,
                                                    revision: $0.value.revision) },
            retired: retiredRPCSessions, waitingForEngine: waitingForPi,
            moves: harnessSwitches.map {
                HostHandoff.Move(agentID: $0.key, operationID: $0.value.operationID, target: $0.value.target, model: $0.value.model,
                                 mcpRefreshAssignment: $0.value.mcpRefreshAssignment)
            },
            designMerges: designGitMerges, continueOnSwitchedAccount: continueOnSwitchedAccount,
            mcpRefreshes: pendingMCPRefreshes.map {
                HostHandoff.MCPRefresh(agentID: $0.key, sessionID: $0.value.sessionID, assignment: $0.value.assignment)
            }
                .sorted { $0.agentID.rawValue < $1.agentID.rawValue },
            automationDeliveryScopes: automationDeliveryScopes.isEmpty ? nil : automationDeliveryScopes,
            stagedPicks: stagedModelPicks.filter {
                keptStarts[$0.value.heldSession].map(\.revision) == $0.value.heldRevision
            },
            completedSwitches: harnessSwitchResults.map { HostHandoff.SwitchResult(id: $0.id, result: $0.result) })
    }

    /// Server queue, once the agents and their connections are back.
    private func adopt(_ held: HostHandoff.Held) {
        nextPeerDeliveryID = held.nextDeliveryID
        automationDeliveryScopes = held.automationDeliveryScopes ?? [:]
        for saved in held.deliveries {
            var pending = PendingPeerDelivery(agentID: saved.agentID, client: saved.fd.flatMap { clients[$0] }, sessionID: saved.sessionID,
                                              text: saved.text, delivery: saved.delivery, fleetResultID: saved.fleetResultID,
                                              automationDelivery: saved.automationDelivery, scope: saved.scope,
                                              workReportBatch: saved.workReportBatch, authorizationLead: nil, authorization: nil)
            pending.received = saved.received
            pending.dispatched = saved.dispatched
            peerDeliveries[saved.id] = pending
        }
        retiredRPCSessions = held.retired
        for kept in held.kept {
            // A stop the build before never followed with a start would read as starting for ever: the thread is one with
            // no engine, which its next read starts.
            if kept.problem == nil, let agent = agentID(forSession: kept.session), !held.moves.contains(where: { $0.agentID == agent }) {
                retiredRPCSessions[kept.session] = nil
                if !kept.openingPrompts.isEmpty { waitingForPi[agent, default: []] += kept.openingPrompts }
                continue
            }
            var restored = KeptStart(problem: kept.problem, openingPrompts: kept.openingPrompts)
            // The held set keeps its identity, so Retries reviewed before the update still authorize.
            if let revision = kept.revision { restored.revision = revision }
            keptStarts[kept.session] = restored
            if let problem = kept.problem, problem.kind != .stopped, let agent = agentID(forSession: kept.session) {
                announceStartPhase(.cantStart, agentID: agent)
            }
            // What lists say of a stopped thread is live state, which the state file drops.
            if kept.problem?.kind == .stopped, let agent = agentID(forSession: kept.session), setHarnessStopped(true, agentID: agent) {
                scheduleRemoteState()
            }
        }
        waitingForPi.merge(held.waitingForEngine) { $1 + $0 }
        // A staged pick comes over with the hold it reviewed; without it the agent record
        // still carries the choice, and Retry runs it as an unstaged one.
        for (agentID, staged) in held.stagedPicks ?? [:]
            where keptStarts[staged.heldSession].map(\.revision) == staged.heldRevision {
            stagedModelPicks[agentID] = staged
        }
        // A replay after the update answers as it did: a superseded operation stages nothing.
        for carried in held.completedSwitches ?? [] where !harnessSwitchResults.contains(where: { $0.id == carried.id }) {
            harnessSwitchResults.append((id: carried.id, result: carried.result))
        }
        for move in held.moves {
            guard let thread = rpcThread(forAgent: move.agentID) else { continue }
            if let assignment = move.mcpRefreshAssignment,
               !mcpRefreshAssignmentIsCurrent(move.agentID, expected: assignment, in: store.state) {
                thread.heldForHandOff = false
                thread.handOffBegan = false
                thread.drainIfReady()
                continue
            }
            let pending = HarnessSwitchPending(operationID: move.operationID, target: move.target, model: move.model, source: thread)
            pending.mcpRefreshAssignment = move.mcpRefreshAssignment
            pending.projectPick = projectModelPick(move.agentID, model: move.target.qualified(move.model))
            harnessSwitches[move.agentID] = pending
            // Its engine was already asked to hold at its next boundary.
            thread.heldForHandOff = true
            // With the thread at rest, nothing else may ask about its helpers again.
            recheckHeldMove(move.agentID)
        }
        designGitMerges = held.designMerges
        for (design, run) in held.designMerges where run.merge.phase == .running {
            if let operation = run.operationID {
                scheduleMergeDeadline(design, operation: operation, after: max(0, run.deadline?.timeIntervalSinceNow ?? designGitMergeTimeout))
            }
        }
        continueOnSwitchedAccount = held.continueOnSwitchedAccount
        for refresh in held.mcpRefreshes ?? [] {
            let assignment = refresh.assignment ?? mcpRefreshAssignment(for: refresh.agentID, in: store.state)
            // Older handoffs had no assignment fence. Keep their ordinary-thread behavior, but never infer authority
            // for a Project worker from whichever task happens to use its Agent now.
            guard refresh.assignment != nil || assignment == .ordinary,
                  mcpRefreshAssignmentIsCurrent(refresh.agentID, expected: assignment, in: store.state) else { continue }
            pendingMCPRefreshes[refresh.agentID] = PendingMCPRefresh(sessionID: refresh.sessionID, assignment: assignment)
        }
        if !pendingMCPRefreshes.isEmpty { retryMCPRefreshesLater() }
    }

    private func adoptConnection(_ saved: HostHandoff.Connection) {
        let fd = saved.fd
        let client = ExtensionConnection(fd: fd, peerPID: saved.pid)
        client.agentID = saved.agentID
        client.childrenAgentID = saved.childrenAgentID
        client.statusAgentID = saved.statusAgentID
        client.browserAgentID = saved.browserAgentID
        client.projectChildScopes = saved.projectChildScopes
        client.lineBuffer.restore(saved.unread)
        client.pendingReplies = saved.unsent.map { ExtensionConnection.PendingReply(payload: $0) }
        client.pendingReplyOffset = saved.unsentOffset
        client.queuedReplyBytes = saved.unsent.reduce(0) { $0 + $1.count } - saved.unsentOffset
        startReading(client)
        if !client.pendingReplies.isEmpty { drainReplies(for: client) }
    }
}
