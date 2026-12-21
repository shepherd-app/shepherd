import Foundation
import Darwin

/// A fresh local endpoint per MSP session. Only the signed Shepherd helper spawned by this
/// adapter's `muse serve` can join, and it must present this session's nonce before any MCP frame.
final class MuseToolChannel {
    static let pathKey = "SHEPHERD_MUSE_RELAY"
    private static let nonceKey = "SHEPHERD_MUSE_RELAY_NONCE"
    private let nonce = UUID().uuidString
    private let path = "/tmp/shepherd-\(UUID().uuidString).sock"
    private let listener: FileHandle
    private var peer: FileHandle?
    private var authenticated = false
    var descriptor: Int32 { (peer ?? listener).fileDescriptor }

    init() throws {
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

    deinit { unlink(path) }

    func server() throws -> MuseFrame {
        guard let executable = Bundle.main.executableURL else { throw MuseFailure("Could not locate Shepherd's tools.") }
        return ["transport": "stdio", "command": executable.path, "args": [ShepherdToolServer.argument],
                "framing": "lineDelimitedJson", "env": [Self.pathKey: path, Self.nonceKey: nonce]]
    }

    /// Called on the adapter's poll thread only. A refused peer never displaces a live connection.
    func acceptIfListening(parent: pid_t) -> Bool {
        guard peer == nil else { return false }
        let fd = accept(listener.fileDescriptor, nil, nil)
        guard fd >= 0 else { return true }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard LocalPeer.isTrusted(fd), let pid = SessionServer.peerProcessID(of: fd),
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid == UInt32(parent) else {
            close(fd)
            return true
        }
        peer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return true
    }

    func receive(_ frame: MuseFrame, relay: MuseToolRelay) throws {
        guard peer != nil else { return }
        if authenticated { return try relay.receive(frame) }
        guard frame["nonce"] as? String == nonce else { disconnect(); return }
        authenticated = true
        relay.reply = { [weak self] in
            guard let self, authenticated, let peer else { return }
            try MuseAdapter.write($0, to: peer)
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
        do { try MuseAdapter.write(["nonce": nonce], to: socket) } catch { exit(1) }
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
