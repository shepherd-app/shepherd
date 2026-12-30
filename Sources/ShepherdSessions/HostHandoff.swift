import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The background host becoming the build an update installed, without stopping what it runs.
///
/// The host writes what it holds in memory to an unlinked, owner-only file, leaves its agents' pipes, its terminals, its apps'
/// output and its ownership lock open, and replaces its own program with `execve`. The process stays the same one: its pid, its
/// children and those descriptors are unchanged, so an agent's turn, a running command and an open question go on, and no agent
/// is told anything. The next build takes the descriptors and the state up in `SessionServer.adoptHandoff`. Clients' connections
/// close and dial back in, as they do after any lost link.
///
/// A build hands over only to one that says it can take over (`acceptsKey` in its Info.plist), and only at an instant when
/// nothing is in the middle of an answer this process owes (`SessionServer.handoffBlocker`). A take-over that fails exits:
/// launchd starts the host again and interrupted turns resume from their checkpoints, as after a crash.
public struct HostHandoff: Codable, @unchecked Sendable {
    /// In the app's Info.plist: the hand-over versions its host takes. Raise `version` when an older build's state can't be read.
    static let acceptsKey = "ShepherdHostHandoffVersion"
    static let version = 1
    static let environmentKey = "SHEPHERD_HOST_HANDOFF_FD"

    /// An agent's process with its thread, or the harness side the host runs for it.
    struct Agent: Codable {
        var session: RPCSession.Handoff
        var thread: RPCThreadState.Handoff
        var environment: [String: String]
        /// This launch's process marker (`SHEPHERD_OWNED_THREAD`).
        var marker: String?
        var features: KestrelFeatures.Handoff?
        var toolCalls: [ShepherdHostTools.Handoff]?
        var children: HostChildren.Handoff?
    }

    /// An extension's connection to `s.sock`: kept, so the agent never sees its host go.
    struct Connection: Codable {
        var fd: Int32
        var pid: pid_t?
        var agentID: AgentID?
        var childrenAgentID: AgentID?
        var statusAgentID: AgentID?
        var browserAgentID: AgentID?
        var projectChildScopes: Bool
        var unread: Data
        var unsent: [Data]
        var unsentOffset: Int
    }

    /// A message from another thread its agent hasn't taken yet.
    struct Delivery: Codable {
        var id: Int
        var agentID: AgentID
        /// The extension connection it went out on; nil for one inside this process, which has taken it already.
        var fd: Int32?
        var sessionID: SessionID?
        var text: String
        var delivery: AgentMessageDelivery
        var fleetResultID: UUID?
        var automationDelivery: UUID?
        var scope: AutomationDeliveryScope?
        var workReportBatch: NativeWorkReportBatch?
        /// Another agent's message, when the delivery is one. Nil from older builds.
        var agentMessage: NativeAgentMessage? = nil
        /// Into the running turn (agent_steer), not after it. Nil (no) from older builds.
        var asSteer: Bool? = nil
        var received: Bool
        var dispatched: Bool
        var expectedPiSessionID: String? = nil
        var expectedGeneration: String? = nil
        var expectedEngine: AgentEngine? = nil
        var expectedModel: String? = nil
    }

    /// An agent whose engine stopped, with the messages it never read: they go to the engine Retry starts.
    struct Kept: Codable {
        var session: SessionID
        var problem: NativeStartProblem?
        var openingPrompts: [RPCThreadState.QueueItem]
        /// The held set's identity revision. Nil from a build that hands none over: the hold
        /// reads as new, and Retries reviewed before the update read as stale.
        var revision: UUID?
        /// The thread's owner, when a newer host recorded it; absent in older hand-offs.
        var agentID: AgentID? = nil
    }

    /// A move to another harness that waits for its run's next boundary.
    struct Move: Codable {
        var agentID: AgentID
        var operationID: UUID
        var target: AgentEngine
        var model: String
        var mcpRefreshAssignment: MCPRefreshAssignmentFence? = nil
    }

    /// An MCP refresh that must remain attached to the engine session and Project assignment that requested it.
    struct MCPRefresh: Codable {
        var agentID: AgentID
        var sessionID: SessionID
        var assignment: MCPRefreshAssignmentFence?
    }

    /// A hand-off's answer by its operation.
    struct SwitchResult: Codable {
        var id: UUID
        var result: NativeThreadResult
    }

    /// What the server itself holds for its agents, beside their threads.
    struct Held: Codable {
        var deliveries: [Delivery] = []
        var nextDeliveryID = 0
        var kept: [Kept] = []
        /// Sessions that ended, with their exit codes (nil: a signal).
        var retired: [SessionID: Int32?] = [:]
        var waitingForEngine: [AgentID: [RPCThreadState.QueueItem]] = [:]
        var moves: [Move] = []
        var designMerges: [DesignID: DesignGitMergeRun] = [:]
        var continueOnSwitchedAccount: Set<AgentID> = []
        /// Optional so a host built before MCP refresh handoff can still be adopted.
        var mcpRefreshes: [MCPRefresh]?
        var automationDeliveryScopes: [UUID: AutomationDeliveryScope]? = nil
        /// A stopped card's staged model picks, by agent. Nil from a build that hands
        /// none over: the agent record still carries the choice, without its operation.
        var stagedPicks: [AgentID: StagedModelPick]?
        /// A hand-off's answer by its operation, so a replay after the update answers the
        /// same instead of moving or staging again. Nil from a build that hands none over.
        var completedSwitches: [SwitchResult]?
        /// Held messages sent by remote clients: their checks can't cross, so the next build
        /// fails them closed. Nil from a build that hands none over.
        var remoteHeld: Set<UUID>?
        /// New-format held-send identity, scoped to a thread and payload. The UUID-only marker above
        /// remains for older builds; an absent value here means the hand-off has no exact provenance.
        var remoteHeldByThread: Set<RemoteHeldSend>?

        struct RemoteHeldSend: Codable, Hashable {
            var agentID: AgentID
            var operationID: UUID
            var fingerprint: Data
        }
    }

    var version = HostHandoff.version
    var build: String?
    /// When the old build stopped serving (uptime), for the log.
    var at = ProcessInfo.processInfo.systemUptime
    var ownership: Int32
    var agents: [Agent] = []
    var terminals: [PTYSession.Handoff] = []
    var apps: [AppProcesses.Handoff] = []
    var connections: [Connection] = []
    var held = Held()
    var loops: LoopRuntime
    var markers: [AgentID: Set<String>]
    /// Who wrote in which working tree, for the turns still running. Nil from a build that hands none over.
    var writers: WriterLog?
    /// The apps that had ended or couldn't start. Nil from a build that hands none over.
    var endedApps: [AppProcesses.Ended]?

    /// Every descriptor the next build needs open.
    var descriptors: [Int32] {
        [ownership] + agents.flatMap { $0.session.descriptors + ($0.children?.descriptors ?? []) }
            + terminals.map(\.master) + apps.compactMap(\.reader) + connections.map(\.fd)
    }

    // MARK: Leaving

    /// The app's executable run with only this exits at once: it starts.
    public static let checkArgument = "--can-take-over"

    /// Whether `executable` starts at all, asked before this host becomes it: a build that can't is never switched to. macOS also
    /// inspects a program the first time it runs, for seconds, and here that passes while this build still serves. Blocking.
    static func starts(_ executable: URL) -> Bool {
        do { return try BoundedCommand.run([executable.path, checkArgument], timeout: 120, outputLimit: 1 << 16).status == 0 }
        catch { return false }
    }

    /// Whether the app at `bundle` can take over from this build.
    static func accepts(_ bundle: URL) -> Bool {
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        let accepted = (info?[acceptsKey] as? Int) ?? (info?[acceptsKey] as? String).flatMap(Int.init)
        return accepted == version
    }

    static func executable(of bundle: URL) -> URL? {
        guard let name = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String else { return nil }
        let url = bundle.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
        return access(url.path, X_OK) == 0 ? url : nil
    }

    /// Replaces this process with `executable`. Returns only when it could not: nothing has been given up then but the
    /// descriptors' close-on-exec flags.
    func replaceProcess(with executable: URL, arguments: [String], directory: URL) -> Error {
        do {
            let state = try write(in: directory)
            // Everything else this process has open is its own and closes.
            let kept = Set(descriptors + [state])
            for fd in Self.openDescriptors() where fd > STDERR_FILENO {
                _ = fcntl(fd, F_SETFD, kept.contains(fd) ? 0 : FD_CLOEXEC)
            }
            setenv(Self.environmentKey, String(state), 1)
            // A dispatch thread blocks signals, and `execve` would leave the next build's main thread that way.
            var none = sigset_t()
            sigemptyset(&none)
            pthread_sigmask(SIG_SETMASK, &none, nil)
            let hurried = Self.hurryThreads()
            var argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
            execv(executable.path, &argv)
            let failure = errno
            unsetenv(Self.environmentKey)
            hurried.forEach { pthread_override_qos_class_end_np($0) }
            argv.forEach { free($0) }
            for fd in kept { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            close(state)
            return SessionServerError.system(call: "execv", errno: failure)
        } catch { return error }
    }

    /// The new program runs its first instruction only once every thread of the old one has ended, and each needs the CPU to end.
    /// This host's background threads can wait minutes for that on a busy Mac (measured: 20 s and more against 10 ms), so they
    /// all run at the front of the line for their last moment.
    private static func hurryThreads() -> [pthread_override_t] {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)) }
        return (0..<Int(count)).compactMap { index in
            defer { mach_port_deallocate(mach_task_self_, threads[index]) }
            guard let thread = pthread_from_mach_thread_np(threads[index]), pthread_equal(thread, pthread_self()) == 0 else { return nil }
            return pthread_override_qos_class_start_np(thread, QOS_CLASS_USER_INTERACTIVE, 0)
        }
    }

    /// The state in a file with no name: it holds agents' launch environments, so it never outlives the two builds.
    func write(in directory: URL) throws -> Int32 {
        let data = try JSONEncoder().encode(self)
        var path = Array(directory.appendingPathComponent(".handoff.XXXXXX").path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw SessionServerError.system(call: "mkstemp", errno: errno) }
        unlink(path)
        var written = 0
        while written < data.count {
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + written, data.count - written) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else {
                let failure = errno
                close(fd)
                throw SessionServerError.system(call: "write", errno: failure)
            }
            written += n
        }
        lseek(fd, 0, SEEK_SET)
        return fd
    }

    static func openDescriptors() -> [Int32] {
        let size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 32)
        let read = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &list, Int32(list.count * MemoryLayout<proc_fdinfo>.stride))
        return list.prefix(Int(max(read, 0)) / MemoryLayout<proc_fdinfo>.stride).map(\.proc_fd)
    }

    // MARK: Arriving

    /// What the build before this one handed over, read once per process; nil for an ordinary start. State that can't be read
    /// ends the process: its children see their pipes close, and launchd starts a host that recovers.
    public static let received: HostHandoff? = {
        guard let raw = getenv(environmentKey), let fd = Int32(String(cString: raw)) else { return nil }
        unsetenv(environmentKey)
        do {
            let handoff = try read(fd)
            // Before this build starts children of its own.
            handoff.reapStrangers()
            return handoff
        } catch {
            ShepherdLog.error("host could not take over from the build before it: \(error)")
            _exit(EXIT_FAILURE)
        }
    }()

    static func read(_ fd: Int32) throws -> HostHandoff {
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let handoff = try JSONDecoder().decode(HostHandoff.self, from: file.readToEnd() ?? Data())
        guard handoff.version == version else { throw SessionServerError.conflict("hand-over version \(handoff.version)") }
        for fd in handoff.descriptors { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return handoff
    }

    /// Children the old build started and hadn't waited for (a git it was running): nothing here will, so they are reaped now.
    func reapStrangers() {
        let known = Set(agents.flatMap { [$0.session.pid] + ($0.children?.children.compactMap { $0.process?.pid } ?? []) }
            + terminals.map(\.pid) + apps.map(\.pid))
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        for pid in pids.prefix(Int(max(count, 0))) where pid > 0 && !known.contains(pid) {
            DispatchQueue.global(qos: .utility).async { var status: Int32 = 0; waitpid(pid, &status, 0) }
        }
    }
}
