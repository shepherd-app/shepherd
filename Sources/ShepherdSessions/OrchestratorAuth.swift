import Darwin
import Foundation

/// One private, full-duplex channel between pi and a host-owned instance of its
/// provider runtime. No credential in argv, environment, RPC, a file copy or a
/// remotely reachable socket. EOF lets a refresh already in flight finish.
enum OrchestratorAuth {
    static func open(home: PiHome, model: String?) throws -> FileHandle? {
        // The standalone test engine has no SDK or credential store.
        guard let package = home.engine.packageDirectory else { return nil }
        guard let model, let slash = model.firstIndex(of: "/"), slash != model.startIndex,
              model.index(after: slash) != model.endIndex else {
            throw OrchestrationError("Choose a configured provider and model before starting this turn.")
        }
        let script = try PiSignInScript.install(in: home.directory, name: "shepherd-orchestrator-auth.mjs")
        let sdk = URL(fileURLWithPath: package).appendingPathComponent("dist/bundle/index.js")
        // Process passes the socket as stdin; move it to fd 3 before Node starts
        // so SDK code reading process.stdin cannot consume the private channel.
        let line = PiLaunch.Line(script: PiLaunch.clearedEnvironment(home: home)
            + home.pins.map { "export \($0.0)=\(PiLaunch.quoted($0.1)); " }.joined()
            + "cd -- \(PiLaunch.quoted(home.directory.path)) && exec \(PiLaunch.word(home.engine.node)) \"$0\" \"$@\" 3<&0 </dev/null",
            positional: [script.path, sdk.path, home.directory.path, model])
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw OrchestrationError("Could not prepare private provider authentication.")
        }
        let host = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let worker = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { try? host.close() }
        guard pair.allSatisfy({ fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }) else {
            throw OrchestrationError("Could not isolate provider authentication.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: line.argv[0])
        process.arguments = Array(line.argv.dropFirst())
        process.currentDirectoryURL = home.directory
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("SHEPHERD_") }
        process.standardInput = host
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return worker
    }
}
