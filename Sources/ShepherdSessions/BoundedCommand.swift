import Darwin
import Foundation

/// Host-owned catalog/git commands, not sessions. One deadline covers input, both output pipes
/// and exit. The leader stays unreaped until its group is killed, so its PID cannot be reused.
public enum BoundedCommand {
    public struct Result: Sendable {
        public var output: Data
        public var errors: Data
        public var status: Int32
    }

    enum Failure: Error, Equatable { case spawn(Int32), io(Int32), timedOut, outputTooLarge, terminating }

    private final class Processes: @unchecked Sendable {
        let lock = NSLock()
        var closing = false
        var pids = Set<pid_t>()
        func spawn(_ body: () -> (Int32, pid_t)) throws -> (Int32, pid_t) {
            lock.lock(); defer { lock.unlock() }
            guard !closing else { throw Failure.terminating }
            let result = body()
            if result.0 == 0 { pids.insert(result.1) }
            return result
        }
        func remove(_ pid: pid_t) { lock.lock(); defer { lock.unlock() }; pids.remove(pid) }
        func stop() {
            lock.lock(); defer { lock.unlock() }
            closing = true
            for pid in pids { kill(-pid, SIGKILL) }
        }
    }
    private static let processes = Processes()

    /// App termination only. Synchronous kill, then permanently refuse new commands in this process.
    /// Unlike cancelling a Swift task, this cannot lose its cleanup race against process exit.
    public static func stopForAppTermination() { processes.stop() }

    public static func run(_ argv: [String], directory: URL? = nil,
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    input: Data? = nil, timeout: TimeInterval, outputLimit: Int = 64 << 20) throws -> Result {
        try run(argv, directory: directory, directoryFD: nil, environment: environment, input: input,
                timeout: timeout, outputLimit: outputLimit)
    }

    /// Pin a checked working directory through spawn. The observer sees only the owned leader.
    static func run(_ argv: [String], directory: URL? = nil, directoryFD: Int32?, environment: [String: String],
                    input: Data? = nil, timeout: TimeInterval, outputLimit: Int,
                    exchange: ((_ stdoutChunk: Data) throws -> Data?)? = nil,
                    // Streaming mode: poll the owner's bounded mailbox, retain no stdout
                    // history and only keep the unwritten part of stdin. The exchange
                    // callback bounds each received record, rather than the whole session.
                    streamInput: (() throws -> Data)? = nil,
                    // Streaming mode: a non-blocking descriptor the owner writes to when
                    // the mailbox changes or the leader exits. With it the loop sleeps until
                    // there is news, or until `wakeBy`, the owner's next deadline.
                    wake: Int32? = nil,
                    wakeBy: (() -> ContinuousClock.Instant?)? = nil,
                    // The longest sleep without news, in milliseconds: how late a cancellation or
                    // the deadline may be noticed.
                    idle: Int32 = 20,
                    didSpawn: (@Sendable (pid_t) -> Void)? = nil,
                    // Opt-in, for an exchange that asked the command to save something, or that must
                    // see everything the command said before its answer counts: once the exchange
                    // ends, close stdin and give the leader this long to exit by itself before the
                    // usual kill. Not interrupted by cancellation, which could cut a write short,
                    // and not cut short by `timeout`: the deadline bounds the wait for the answer,
                    // the settle window bounds what follows it. The status is 0 if it did not exit in time.
                    settle: TimeInterval = 0,
                    // Lockstep RPC only: stdout must follow a fully written request. Retain
                    // bounded trailing output during settle so the caller can validate it.
                    strictExchange: Bool = false,
                    // Let cancellation interrupt the settle window. Only for exchanges with
                    // nothing left to save: a read draining trailing output. A change keeps
                    // the default, so cancelling cannot cut its write short.
                    settleCancellable: Bool = false,
                    // No controlling terminal. The leader still leads its process group, so the same kill ends it.
                    ownSession: Bool = false) throws -> Result {
        precondition(!argv.isEmpty && timeout.isFinite && timeout > 0 && timeout <= 86_400)
        precondition(outputLimit >= 0)
        precondition(settle >= 0 && (settle == 0 || streamInput == nil))
        try Task.checkCancellation()
        var pipes = [[Int32]](repeating: [-1, -1], count: 3)
        defer { for pair in pipes { for fd in pair where fd >= 0 { Darwin.close(fd) } } }
        for i in pipes.indices {
            guard pipe(&pipes[i]) == 0 else { throw Failure.spawn(errno) }
            for fd in pipes[i] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        }
        var args = argv.map { strdup($0) } + [nil]
        var env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { args.forEach { free($0) }; env.forEach { free($0) } }
        var actions: posix_spawn_file_actions_t?
        func checked(_ code: Int32) throws { if code != 0 { throw Failure.spawn(code) } }
        try checked(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try checked(posix_spawn_file_actions_adddup2(&actions, pipes[0][0], STDIN_FILENO))
        try checked(posix_spawn_file_actions_adddup2(&actions, pipes[1][1], STDOUT_FILENO))
        try checked(posix_spawn_file_actions_adddup2(&actions, pipes[2][1], STDERR_FILENO))
        if let directoryFD { try checked(posix_spawn_file_actions_addfchdir(&actions, directoryFD)) }
        else if let directory { try checked(posix_spawn_file_actions_addchdir(&actions, directory.path)) }
        // Same ownership and inherited-signal rules as RPCSession.spawn.
        var attr: posix_spawnattr_t?
        try checked(posix_spawnattr_init(&attr))
        defer { posix_spawnattr_destroy(&attr) }
        var defaults = sigset_t(), mask = sigset_t()
        sigfillset(&defaults); sigemptyset(&mask)
        try checked(posix_spawnattr_setsigdefault(&attr, &defaults))
        try checked(posix_spawnattr_setsigmask(&attr, &mask))
        if !ownSession { try checked(posix_spawnattr_setpgroup(&attr, 0)) }
        let group = ownSession ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP
        try checked(posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | group | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        let (code, pid) = try processes.spawn {
            var pid: pid_t = 0
            let code = args.withUnsafeMutableBufferPointer { args in
                env.withUnsafeMutableBufferPointer { env in
                    posix_spawn(&pid, argv[0], &actions, &attr, args.baseAddress, env.baseAddress)
                }
            }
            return (code, pid)
        }
        guard code == 0 else { throw Failure.spawn(code) }
        didSpawn?(pid)
        for (i, end) in [(0, 0), (1, 1), (2, 1)] { Darwin.close(pipes[i][end]); pipes[i][end] = -1 }
        let inputFD = pipes[0][1], outputFD = pipes[1][0], errorFD = pipes[2][0]
        var reaped = false
        defer {
            if !reaped {
                // Best effort graceful exit, then kill while the unreaped leader pins the PGID.
                kill(-pid, SIGTERM)
                let grace = DispatchTime.now().uptimeNanoseconds + 200_000_000
                while !exited(pid), DispatchTime.now().uptimeNanoseconds < grace { usleep(5_000) }
                kill(-pid, SIGKILL)
                processes.remove(pid) // Remove while the unreaped leader still pins the PID.
                // Usually already a zombie. Never hold the caller on an uninterruptible child.
                let reapDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
                var status: Int32 = 0
                while true {
                    let waited = waitpid(pid, &status, WNOHANG)
                    if waited == pid || (waited < 0 && errno != EINTR) { break }
                    if DispatchTime.now().uptimeNanoseconds >= reapDeadline {
                        reapOnExit(pid)
                        break
                    }
                    usleep(5_000)
                }
            }
        }
        for fd in [inputFD, outputFD, errorFD] {
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK) == 0 else { throw Failure.io(errno) }
        }
        guard fcntl(inputFD, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.io(errno) }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        var output = Data(), errors = Data(), buffer = [UInt8](repeating: 0, count: 64 << 10)
        // A request/reply command keeps stdin open between frames. Its consumer supplies the
        // next input (empty while waiting for a full reply), or nil when the exchange is done.
        var input = input ?? Data()
        var written = 0, inputOpen = true, outputOpen = true, errorsOpen = true, leaderExited = false
        let wakeFD = streamInput == nil ? -1 : wake ?? -1
        // The leader's exit wakes the loop too: once both outputs are closed it has nothing else to
        // wait on. An owner with a `wake` descriptor reports the exit itself.
        let exitFD = wakeFD < 0 ? kqueue() : -1
        defer { if exitFD >= 0 { Darwin.close(exitFD) } }
        var exiting = false, pause = idle
        var settleBy: UInt64?
        if exitFD >= 0 {
            _ = fcntl(exitFD, F_SETFD, FD_CLOEXEC)
            var exit = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD),
                              fflags: NOTE_EXIT, data: 0, udata: nil)
            // ESRCH: it is already gone. After any other failure the loop only looks every `idle`.
            if kevent(exitFD, &exit, 1, nil, 0, nil) != 0, errno == ESRCH { exiting = true; pause = 1 }
        }
        while true {
            if let settleBy {
                if settleCancellable { try Task.checkCancellation() }
                if DispatchTime.now().uptimeNanoseconds >= settleBy {
                    // The bound ends here, but what the leader already said is evidence: drain
                    // whatever is already in the pipes, without waiting, so the caller validates
                    // every byte from before the bound however the last poll lined up with it.
                    // Capped per pipe, like the loop: a leader still writing past its bound
                    // must not hold this return past it.
                    for i in [0, 1] {
                        guard i == 0 ? outputOpen : errorsOpen else { continue }
                        // Without strictExchange the loop discards stdout during settle; so does this.
                        guard i == 1 || strictExchange else { continue }
                        let fd = i == 0 ? outputFD : errorFD
                        var room = i == 0 ? outputLimit - output.count : 64 << 10
                        while room > 0 {
                            let count = Darwin.read(fd, &buffer, buffer.count)
                            if count > 0 {
                                let take = min(count, room)
                                if i == 0 {
                                    output.append(contentsOf: buffer.prefix(take))
                                    if take < count { throw Failure.outputTooLarge }
                                } else {
                                    errors.append(contentsOf: buffer.prefix(take))
                                    if errors.count > 64 << 10 { errors = errors.suffix(64 << 10) }
                                }
                                room -= take
                            } else if count == 0 || errno != EINTR {
                                break
                            }
                        }
                        if i == 0, room == 0 {
                            // Stdout already at its limit with more waiting is the same
                            // overflow the loop rejects.
                            if Darwin.read(fd, &buffer, 1) > 0 { throw Failure.outputTooLarge }
                        }
                    }
                    return Result(output: output, errors: errors, status: 0)
                }
            } else {
                try Task.checkCancellation()
                if let streamInput {
                    precondition(exchange != nil)
                    if written > 0 { input.removeFirst(written); written = 0 }
                    let next = try streamInput()
                    guard next.count <= outputLimit - input.count else { throw Failure.outputTooLarge }
                    input.append(next)
                } else if DispatchTime.now().uptimeNanoseconds >= deadline { throw Failure.timedOut }
            }
            if exchange == nil && inputOpen && written == input.count {
                Darwin.close(inputFD); pipes[0][1] = -1; inputOpen = false
            }
            if !leaderExited && exited(pid) {
                leaderExited = true
                exiting = true
                kill(-pid, SIGKILL) // Helpers must not outlive the command, even after a clean exit.
            }
            if leaderExited && !outputOpen && !errorsOpen { break }
            var fds = [pollfd(fd: outputOpen ? outputFD : -1, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: errorsOpen ? errorFD : -1, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: inputOpen && written < input.count ? inputFD : -1, events: Int16(POLLOUT), revents: 0),
                       pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: exiting ? -1 : exitFD, events: Int16(POLLIN), revents: 0)]
            var interval = pause
            if wakeFD >= 0 {
                interval = -1
                if let next = wakeBy?() {
                    let left = ContinuousClock.now.duration(to: next).components
                    // Rounded up, so a wait never ends just short of its deadline.
                    interval = Int32(clamping: max(0, left.seconds * 1_000 + left.attoseconds / 1_000_000_000_000_000 + 1))
                }
            }
            let ready = poll(&fds, nfds_t(fds.count), interval)
            if ready < 0 { if errno == EINTR { continue }; throw Failure.io(errno) }
            // The exit event can arrive just before the leader can be reaped: look again soon, then ever later.
            if fds[4].revents != 0 { exiting = true; pause = 1 } else if ready == 0 { pause = min(idle, pause * 2) }
            if fds[3].revents != 0 { while Darwin.read(wakeFD, &buffer, buffer.count) > 0 {} }
            // Errors first: what was logged before a reply is then in hand when the exchange reads it.
            for i in [1, 0] where fds[i].revents != 0 {
                let count = Darwin.read(fds[i].fd, &buffer, buffer.count)
                if count > 0 {
                    if i == 0 {
                        if strictExchange && written < input.count { throw Failure.io(EPROTO) }
                        if settleBy != nil && !strictExchange { continue }
                        if streamInput == nil {
                            guard count <= outputLimit - output.count else { throw Failure.outputTooLarge }
                            output.append(contentsOf: buffer.prefix(count))
                        }
                        if settleBy != nil { continue }
                        if let exchange {
                            guard let next = try exchange(Data(buffer.prefix(count))) else {
                                guard settle > 0 else { return Result(output: output, errors: errors, status: 0) }
                                settleBy = DispatchTime.now().uptimeNanoseconds + UInt64(settle * 1_000_000_000)
                                if inputOpen { Darwin.close(inputFD); pipes[0][1] = -1; inputOpen = false }
                                continue
                            }
                            if streamInput != nil, next.count > outputLimit - (input.count - written) { throw Failure.outputTooLarge }
                            input.append(next)
                            // Lockstep RPC only: a queued request goes out before the next poll,
                            // so bytes the next read finds arrived after it was written. Without
                            // this the write lags a full poll behind the queue, and any benign
                            // notification arriving in between would fail the EPROTO check above.
                            // Anything still unwritten stays for the write phase.
                            if strictExchange {
                                while inputOpen && written < input.count {
                                    let count = input.withUnsafeBytes { Darwin.write(inputFD, $0.baseAddress!.advanced(by: written), min(64 << 10, input.count - written)) }
                                    if count > 0 { written += count }
                                    else if count == 0 || errno == EAGAIN || errno == EINTR { break }
                                    else if errno == EPIPE {
                                        Darwin.close(inputFD); pipes[0][1] = -1; inputOpen = false
                                    } else { throw Failure.io(errno) }
                                }
                            }
                        }
                    } else {
                        errors.append(contentsOf: buffer.prefix(count))
                        if errors.count > 64 << 10 { errors = errors.suffix(64 << 10) }
                    }
                } else if count == 0 {
                    if i == 0 { outputOpen = false } else { errorsOpen = false }
                } else if errno != EAGAIN && errno != EINTR { throw Failure.io(errno) }
            }
            if inputOpen && fds[2].revents != 0 {
                let count = input.withUnsafeBytes { Darwin.write(inputFD, $0.baseAddress!.advanced(by: written), min(64 << 10, input.count - written)) }
                if count > 0 { written += count }
                else if count < 0 && errno != EAGAIN && errno != EINTR {
                    if errno != EPIPE { throw Failure.io(errno) }
                    Darwin.close(inputFD); pipes[0][1] = -1; inputOpen = false
                }
            }
        }
        processes.remove(pid)
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, WNOHANG) } while waited < 0 && errno == EINTR
        guard waited == pid else { throw Failure.io(errno) }
        reaped = true
        let signal = status & 0x7f
        return Result(output: output, errors: errors, status: signal == 0 ? (status >> 8) & 0xff : 128 + signal)
    }

    private static func exited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
    }

    private static func reapOnExit(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler {
            var status: Int32 = 0
            while waitpid(pid, &status, WNOHANG) < 0 && errno == EINTR {}
            source.cancel()
            source.setEventHandler {}
        }
        source.resume()
    }
}
