import Darwin
import Foundation

/// The private socket an adapter's harness hooks reach it on, one connection per hook run. Only this app's own code,
/// started below the harness, is served; the path is no secret.
final class ToolHookChannel {
    let path = "/tmp/shepherd-\(UUID().uuidString).sock"
    private let listener: FileHandle
    private let trusts: (Int32) -> Bool
    private var peers: [Int32: (file: FileHandle, lines: AdapterLines, key: String)] = [:]
    /// Below the harness: through a shell, or a process of its own that runs hooks.
    private static let depth = 4

    var descriptors: [Int32] { [listener.fileDescriptor] + peers.keys }

    init(trusts: @escaping (Int32) -> Bool = LocalPeer.isTrusted) throws {
        self.trusts = trusts
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuseFailure("Could not start Shepherd's hooks.") }
        listener = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = try SessionServer.socketAddress(for: path)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0, chmod(path, 0o600) == 0, listen(fd, 64) == 0 else {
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
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        return "\(quoted(executable.path)) \(ShepherdToolHook.argument) \(quoted(path))"
    }

    /// `fd` of `descriptors` is readable. `receive` gets what a hook was handed; `closed` one that left before its answer.
    func service(_ fd: Int32, parent: pid_t, receive: (String, [String: Any]) throws -> Void, closed: (String) throws -> Void) throws {
        if fd == listener.fileDescriptor { return accept(parent: parent) }
        guard var peer = peers[fd] else { return }
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = read(fd, &bytes, bytes.count)
        if count == -1 && errno == EINTR { return }
        guard count > 0 else {
            peers[fd] = nil
            return try closed(peer.key)
        }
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
    }

    /// Answers a hook and lets it go. One that has left is dropped.
    func answer(_ key: String, _ answer: ToolHookAnswer) {
        guard let (fd, peer) = peers.first(where: { $0.value.key == key }) else { return }
        peers[fd] = nil
        guard var data = try? JSONEncoder().encode(answer) else { return }
        data.append(10)
        try? peer.file.write(contentsOf: data)
    }

    private func accept(parent: pid_t) {
        let fd = Darwin.accept(listener.fileDescriptor, nil, nil)
        guard fd >= 0 else { return }
        guard trusts(fd), let pid = SessionServer.peerProcessID(of: fd), MuseToolChannel.descends(pid, from: parent, within: Self.depth) else {
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        peers[fd] = (FileHandle(fileDescriptor: fd, closeOnDealloc: true), AdapterLines(), UUID().uuidString)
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
            return .deny("Shepherd's hooks couldn't be reached, so this call was blocked.")
        }
        return .json(event, ["additionalContext": "Shepherd's hooks couldn't be reached, so this tool's result wasn't reviewed."])
    }

    private static func ask(_ path: String?, _ input: [String: Any]?) -> ToolHookAnswer? {
        guard let path, let input, var address = try? SessionServer.socketAddress(for: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0, LocalPeer.isTrusted(fd) else { return nil }
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard (try? AdapterLines.write(["input": input], to: socket)) != nil else { return nil }
        var reply = Data()
        while !reply.contains(10) {
            let chunk = socket.availableData
            if chunk.isEmpty { return nil }
            reply.append(chunk)
        }
        return try? JSONDecoder().decode(ToolHookAnswer.self, from: reply.prefix(while: { $0 != 10 }))
    }
}
