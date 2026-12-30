import Darwin
import Foundation

/// The private socket an adapter's harness hooks reach it on, one connection per hook run. Only this app's own code,
/// started below the harness, is served; the path is no secret.
final class ToolHookChannel {
    let path = "/tmp/shepherd-\(UUID().uuidString).sock"
    private let listener: FileHandle
    private let trusts: (Int32) -> Bool
    private struct Peer {
        /// Owns the fd; closing it is letting the hook go.
        var file: FileHandle
        var lines: AdapterLines
        var key: String
        /// Answer bytes still to flush; non-empty means the peer closes once flushed.
        var outbox = Data()
    }
    private var peers: [Int32: Peer] = [:]
    /// Below the harness: through a shell, or a process of its own that runs hooks.
    private static let depth = 4

    var descriptors: [Int32] { [listener.fileDescriptor] + peers.keys }

    /// What `poll` watches on `fd`: reads always, writes while an answer is queued for it.
    func events(for fd: Int32) -> Int16 {
        var events = POLLIN
        if peers[fd]?.outbox.isEmpty == false { events |= POLLOUT }
        return Int16(events)
    }

    init(trusts: @escaping (Int32) -> Bool = LocalPeer.isTrusted) throws {
        self.trusts = trusts
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuseFailure("Could not start Shepherd's hooks.") }
        listener = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Non-blocking, so the accept drain below never wedges the adapter's poll loop on a wakeup with nothing to take.
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw MuseFailure("Could not start Shepherd's hooks.")
        }
        var address = try SessionServer.socketAddress(for: path)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        // The whole backlog the kernel offers: a burst of simultaneous hooks must queue, never drop.
        guard status == 0, chmod(path, 0o600) == 0, listen(fd, SOMAXCONN) == 0 else {
            unlink(path)
            throw MuseFailure("Could not listen for Shepherd's hooks.")
        }
    }

    deinit { cleanup() }

    func cleanup() {
        unlink(path)
    }

    /// The shell command a harness runs as its hook.
    func command(_ executable: URL) -> String {
        return "\(shellQuoted(executable.path)) \(ShepherdToolHook.argument) \(shellQuoted(path))"
    }

    /// `fd` of `descriptors` is readable or writable. `receive` gets what a hook was handed; `closed` one that left
    /// before its answer. Accepted sockets inherit the listener's non-blocking mode, so transient `EAGAIN` (same as
    /// `EWOULDBLOCK` on Darwin) keeps the peer for the next event; only EOF or a hard error drops it.
    func service(_ fd: Int32, parent: pid_t, receive: (String, [String: Any]) throws -> Void, closed: (String) throws -> Void) throws {
        if fd == listener.fileDescriptor { return accept(parent: parent) }
        if var peer = peers[fd] {
            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                var inputs = [[String: Any]]()
                do {
                    try peer.lines.take(bytes.prefix(count)) { line in
                        if let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                           let input = frame["input"] as? [String: Any] { inputs.append(input) }
                    }
                } catch {
                    peers[fd] = nil
                    return try closed(peer.key)
                }
                peers[fd] = peer
                for input in inputs { try receive(peer.key, input) }
            } else if count == 0 || (count == -1 && errno != EINTR && errno != EAGAIN) {
                peers[fd] = nil
                return try closed(peer.key)
            }
        }
        try flush(fd, closed: closed)
    }

    /// Writes what `answer` queued for `fd`: one bounded write per poll event, so a slow reader neither spins the
    /// shared poll thread nor stalls other peers. Partial writes stay queued; a flushed peer is let go; one that
    /// left mid-flush is reported closed. Missing peers and empty queues are no-ops.
    private func flush(_ fd: Int32, closed: (String) throws -> Void) throws {
        guard var peer = peers[fd], !peer.outbox.isEmpty else { return }
        let written = peer.outbox.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return write(fd, base, buffer.count)
        }
        if written < 0 {
            if errno == EINTR || errno == EAGAIN { return }
            peers[fd] = nil
            return try closed(peer.key)
        }
        if written > 0 {
            peer.outbox.removeFirst(written)
            peers[fd] = peer
        }
        if peer.outbox.isEmpty { peers[fd] = nil }
    }

    /// Answers a hook and lets it go. What fits the buffer is written at once; the rest is queued and flushed as
    /// the hook reads, so a slow reader never stalls other peers. One that has left, or was already answered, is dropped.
    func answer(_ key: String, _ answer: ToolHookAnswer) {
        guard var data = try? JSONEncoder().encode(answer) else { return }
        data.append(10)
        guard let (fd, found) = peers.first(where: { $0.value.key == key }), found.outbox.isEmpty else { return }
        var peer = found
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return write(fd, base, buffer.count)
        }
        if written < 0, errno != EINTR, errno != EAGAIN { peers[fd] = nil; return }
        if written > 0 { data.removeFirst(written) }
        if data.isEmpty { peers[fd] = nil } else { peer.outbox = data; peers[fd] = peer }
    }

    private func accept(parent: pid_t) {
        // Drained one wakeup at a time: a burst of hooks all gets in together, and no single connection's
        // later reads or answers happen here — each peer is serviced on its own poll events, off this loop.
        while true {
            let fd = Darwin.accept(listener.fileDescriptor, nil, nil)
            guard fd >= 0 else {
                if errno == EINTR { continue }
                return
            }
            guard trusts(fd), let pid = SessionServer.peerProcessID(of: fd), MuseToolChannel.descends(pid, from: parent, within: Self.depth) else {
                close(fd)
                continue
            }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            peers[fd] = Peer(file: FileHandle(fileDescriptor: fd, closeOnDealloc: true), lines: AdapterLines(), key: UUID().uuidString)
        }
    }
}

/// `--tool-hook <socket>`: the command a harness runs as Shepherd's hook. It hands the event on stdin to its adapter and
/// prints what the host decided. A call it can't ask about is blocked: the harnesses let one run when a hook fails.
public enum ShepherdToolHook {
    public static let argument = "--tool-hook"

    public static var requested: Bool { CommandLine.arguments.dropFirst().first == argument }

    public static func main() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let data = (try? FileHandle.standardInput.readToEnd()) ?? Data()
        let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let reply = ask(CommandLine.arguments.dropFirst(2).first, input) ?? unreached(input?["hook_event_name"] as? String)
        try? FileHandle.standardOutput.write(contentsOf: Data(reply.stdout.utf8))
        try? FileHandle.standardError.write(contentsOf: Data(reply.stderr.utf8))
        exit(reply.exit)
    }

    /// A result already stands, so its event only says it went unreviewed.
    static func unreached(_ event: String?) -> ToolHookAnswer {
        guard let event, event.hasPrefix("PostToolUse") else {
            return .deny("Shepherd's internal hook connection is unavailable, so this call was blocked.")
        }
        return .json(event, ["additionalContext": "Shepherd's internal hook connection is unavailable, so this tool's result wasn't reviewed."])
    }

    /// How a hook asks before it fails closed and blocks the call: a burst of hooks, or a listener still binding,
    /// looks exactly like a dead one at first, so transient failures *before anything is written* are retried briefly
    /// with jittered backoff. Once writing begins the request may be delivered, so every failure after that — a write
    /// error, EOF, a partial or unreadable answer, a rejected peer — fails closed at once: a hook never replays a
    /// request the host may have acted on. Never retried past ~1s.
    static let attempts = 4
    static let retryDelays: [TimeInterval] = [0.1, 0.25, 0.5]

    /// - Parameter trusted: `LocalPeer.isTrusted`; a test stands in its own check.
    /// - Parameter onAttempt: told each attempt's 1-based number; a test coordinates on it.
    static func ask(_ path: String?, _ input: [String: Any]?, trusted: (Int32) -> Bool = LocalPeer.isTrusted,
                    onAttempt: ((Int) -> Void)? = nil) -> ToolHookAnswer? {
        guard let path, let input, (try? SessionServer.socketAddress(for: path)) != nil else { return nil }
        for attempt in 0..<attempts {
            onAttempt?(attempt + 1)
            if attempt > 0 {
                let delay = retryDelays[min(attempt - 1, retryDelays.count - 1)] * Double.random(in: 0.5...1.5)
                usleep(useconds_t(delay * 1_000_000))
            }
            switch askOnce(path: path, input: input, trusted: trusted) {
            case .answered(let answer): return answer
            case .refused: return nil
            case .retry: continue
            }
        }
        return nil
    }

    private enum Attempt {
        case answered(ToolHookAnswer)
        case refused
        case retry
    }

    private static func askOnce(path: String, input: [String: Any], trusted: (Int32) -> Bool) -> Attempt {
        guard var address = try? SessionServer.socketAddress(for: path) else { return .refused }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .retry }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0 else {
            // ENOENT is the listener binding a moment after its first hook runs.
            let transient = [EAGAIN, ECONNREFUSED, EINTR, ETIMEDOUT, ENOENT].contains(errno)
            close(fd)
            return transient ? .retry : .refused
        }
        guard trusted(fd) else { close(fd); return .refused }
        // Past this point the request may reach the host: any failure fails closed, never retried.
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard (try? AdapterLines.write(["input": input], to: socket)) != nil else { return .refused }
        var reply = Data()
        while !reply.contains(10) {
            let chunk = socket.availableData
            if chunk.isEmpty { return .refused }
            reply.append(chunk)
        }
        guard let answer = try? JSONDecoder().decode(ToolHookAnswer.self, from: reply.prefix(while: { $0 != 10 })) else { return .refused }
        return .answered(answer)
    }
}
