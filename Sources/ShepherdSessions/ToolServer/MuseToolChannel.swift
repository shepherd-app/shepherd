import Foundation
import Darwin

/// A fresh local endpoint per harness session. Only the signed Shepherd helper spawned under this
/// adapter's own engine can join, and it must present this session's nonce before any MCP frame.
final class MuseToolChannel {
    static let pathKey = "SHEPHERD_MUSE_RELAY"
    private static let nonceKey = "SHEPHERD_MUSE_RELAY_NONCE"
    private let nonce = UUID().uuidString
    private let path = "/tmp/shepherd-\(UUID().uuidString).sock"
    private let listener: FileHandle
    private var peer: FileHandle?
    private var authenticated = false
    var descriptor: Int32 { (peer ?? listener).fileDescriptor }
    private let executable: URL?
    private let trusts: (Int32) -> Bool

    /// Tests stand a script in for the signed helper, and for the check that it is one.
    init(executable: URL? = Bundle.main.executableURL, trusts: @escaping (Int32) -> Bool = LocalPeer.isTrusted) throws {
        self.executable = executable
        self.trusts = trusts
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuseFailure("Could not start Shepherd's tools.") }
        listener = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var address = try SessionServer.socketAddress(for: path)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0 else { throw MuseFailure("Could not bind Shepherd's tools.") }
        guard chmod(path, 0o600) == 0, listen(fd, 4) == 0 else {
            unlink(path)
            throw MuseFailure("Could not listen for Shepherd's tools.")
        }
    }

    deinit { cleanup() }

    func cleanup() {
        unlink(path)
    }

    func server() throws -> MuseFrame {
        guard let executable else { throw MuseFailure("Could not locate Shepherd's tools.") }
        return ["transport": "stdio", "command": executable.path, "args": [ShepherdToolServer.argument],
                "framing": "lineDelimitedJson", "env": [Self.pathKey: path, Self.nonceKey: nonce]]
    }

    /// Called on the adapter's poll thread only. A refused peer never displaces a live connection.
    /// `depth` is how far below `parent` the helper may be: 1 is a direct child. A test may pass its own `trusted`.
    func acceptIfListening(parent: pid_t, depth: Int = 1, trusted: ((Int32) -> Bool)? = nil) -> Bool {
        guard peer == nil else { return false }
        let fd = accept(listener.fileDescriptor, nil, nil)
        guard fd >= 0 else { return true }
        guard (trusted ?? trusts)(fd), let pid = SessionServer.peerProcessID(of: fd), Self.descends(pid, from: parent, within: depth) else {
            close(fd)
            return true
        }
        peer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return true
    }

    static func descends(_ pid: pid_t, from ancestor: pid_t, within depth: Int) -> Bool {
        var current = pid
        for _ in 0..<depth {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1 else { return false }
            if info.pbi_ppid == UInt32(ancestor) { return true }
            current = pid_t(info.pbi_ppid)
        }
        return false
    }

    func receive(_ frame: MuseFrame, relay: MuseToolRelay) throws {
        guard peer != nil else { return }
        if authenticated { return try relay.receive(frame) }
        guard frame["nonce"] as? String == nonce else { disconnect(); return }
        authenticated = true
        relay.reply = { [weak self] in
            guard let self, authenticated, let peer else { return }
            try AdapterLines.write($0, to: peer)
        }
    }

    func disconnect() {
        authenticated = false
        peer = nil
    }

    /// The `--tools-mcp` subprocess. No protocol dispatch or host credentials here: stdio simply
    /// moves to the adapter. Closing either end terminates the copy in the opposite direction.
    static func forward(path: String, environment: [String: String]) -> Never {
        guard let nonce = environment[nonceKey], var address = try? SessionServer.socketAddress(for: path) else { exit(1) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0, LocalPeer.isTrusted(fd) else { exit(1) }
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do { try AdapterLines.write(["nonce": nonce], to: socket) } catch { exit(1) }
        @Sendable func copy(_ source: FileHandle, _ destination: FileHandle) -> Never {
            do {
                while true {
                    let data = source.availableData
                    if data.isEmpty { exit(0) }
                    try destination.write(contentsOf: data)
                }
            } catch { exit(1) }
        }
        DispatchQueue.global().async { copy(.standardInput, socket) }
        copy(socket, .standardOutput)
    }
}
