import Darwin
import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

/// Who may join a harness's tool socket. The signature check is Shepherd's own (`LocalPeer`), so these pass their own.
@Suite("Shepherd's tools through a harness's relay", .integrationTimeLimit)
struct ToolChannelTests {
    /// Says the nonce, calls a tool and prints the reply, as the `--tools-mcp` helper and its MCP client do.
    private static let client = """
    import json, os, socket
    s = socket.socket(socket.AF_UNIX)
    s.connect(os.environ["SHEPHERD_MUSE_RELAY"])
    f = s.makefile("rw")
    for v in [{"nonce": os.environ["SHEPHERD_MUSE_RELAY_NONCE"]},
              {"id": 1, "method": "tools/call", "params": {"name": "helper", "arguments": {}}}]:
        f.write(json.dumps(v) + "\\n")
    f.flush()
    print(f.readline(), end="", flush=True)
    """

    private func start(_ channel: MuseToolChannel, under shell: Bool) throws -> (Process, Pipe) {
        let env = try #require(try channel.server()["env"] as? [String: String])
        let process = Process(), output = Pipe()
        // The trailing `true` keeps the shell from replacing itself, so the client is its child.
        process.executableURL = URL(fileURLWithPath: shell ? "/bin/sh" : "/usr/bin/env")
        process.arguments = shell ? ["-c", #"/usr/bin/env python3 -c "$1"; true"#, "sh", Self.client] : ["python3", "-c", Self.client]
        process.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        return (process, output)
    }

    private func connection(to descriptor: Int32) async throws {
        try await eventually("the helper to connect") {
            var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            return poll(&waiting, 1, 0) > 0
        }
    }

    /// A child of agy, and a grandchild (agy's MCP host starts the helper itself).
    @Test(arguments: [false, true]) func aToolCallCompletesFromBelowAgy(grandchild: Bool) async throws {
        let channel = try MuseToolChannel()
        var requests = [MuseFrame]()
        let relay = MuseToolRelay { requests.append($0) }
        relay.register([["name": "helper", "parameters": ["type": "object"]]])
        let listener = channel.descriptor
        let (process, output) = try start(channel, under: grandchild)
        defer { if process.isRunning { process.terminate() } }
        try await connection(to: listener)
        #expect(channel.acceptIfListening(parent: getpid(), depth: AntigravityAdapter.toolDepth, trusted: { _ in true }))
        try #require(channel.descriptor != listener, "the helper was refused")

        let peer = FileHandle(fileDescriptor: channel.descriptor, closeOnDealloc: false)
        var received = Data()
        while received.filter({ $0 == 0x0A }).count < 2 {
            let data = peer.availableData
            try #require(!data.isEmpty)
            received.append(data)
        }
        for line in received.split(separator: 0x0A) {
            try channel.receive(try #require(try JSONSerialization.jsonObject(with: Data(line)) as? MuseFrame), relay: relay)
        }
        let id = try #require(requests.last?["id"] as? String)
        try relay.answer(["id": id, "content": "done"])
        let reply = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(reply.contains("done"), "\(reply)")
    }

    @Test func anUnrelatedProcessAndMusesGrandchildAreRefused() async throws {
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["120"]
        try other.run()
        defer { other.terminate() }
        // Not below the engine at all, then a grandchild where only a direct child may join (Muse Code's default).
        for (parent, depth, nested) in [(other.processIdentifier, AntigravityAdapter.toolDepth, false), (getpid(), 1, true)] {
            let channel = try MuseToolChannel()
            let listener = channel.descriptor
            let (process, _) = try start(channel, under: nested)
            defer { if process.isRunning { process.terminate() } }
            try await connection(to: listener)
            #expect(channel.acceptIfListening(parent: parent, depth: depth, trusted: { _ in true }))
            #expect(channel.descriptor == listener, "refused at depth \(depth)")
        }
    }
}
