import Foundation

/// `Resources/stub-codex.py`: a scripted `codex app-server` for integration tests (no network, no account).
/// `install` puts a `codex` that runs it where Shepherd keeps its own (`HarnessRuntimeStore`), under one scratch folder.
public struct StubCodex: Sendable {
    /// The `codex` to run, as `realpath` spells it.
    public let binary: URL
    /// The only `CODEX_HOME` the stub accepts.
    public let home: URL
    /// The support folder it is installed in, which also holds what it saw.
    public let folder: URL
    public var runtimes: URL { folder.appendingPathComponent("harnesses", isDirectory: true) }

    /// `userHome` is the `HOME` Codex and its shells run with, for a test of the person's startup files.
    public static func install(in folder: URL, userHome: URL? = nil) throws -> StubCodex {
        guard let spelled = realpath(folder.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(spelled) }
        let folder = URL(fileURLWithPath: String(cString: spelled), isDirectory: true)
        let home = folder.appendingPathComponent("codex", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let script = Bundle.module.url(forResource: "stub-codex", withExtension: "py")!.path
        let installation = folder.appendingPathComponent("harnesses/codex", isDirectory: true)
        let binary = installation.appendingPathComponent("versions/0.154.0/bin/codex")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"active":"0.154.0"}"#.utf8).write(to: installation.appendingPathComponent("current.json"))
        try Data("""
        #!/bin/sh
        \(userHome.map { "export HOME='\($0.path)'" } ?? "")
        export STUB_CODEX_STATE='\(folder.path)' STUB_CODEX_HOME='\(home.path)'
        exec python3 '\(script)' "$@"

        """.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return StubCodex(binary: binary, home: home, folder: folder)
    }

    /// Stands in for the signed `Shepherd --tools-mcp` helper: it joins the adapter's socket with the nonce it is given
    /// and moves stdio to it, as `MuseToolChannel.forward` does.
    public func toolRelay() throws -> URL {
        let relay = folder.appendingPathComponent("shepherd")
        try Data(#"""
        #!/usr/bin/env python3
        import json, os, socket, sys, threading
        link = socket.socket(socket.AF_UNIX)
        link.connect(os.environ["SHEPHERD_MUSE_RELAY"])
        link.sendall((json.dumps({"nonce": os.environ["SHEPHERD_MUSE_RELAY_NONCE"]}) + "\n").encode())


        def up():
            for line in sys.stdin.buffer:
                link.sendall(line)
            os._exit(0)


        threading.Thread(target=up, daemon=True).start()
        while True:
            data = link.recv(65536)
            if not data:
                break
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()

        """#.utf8).write(to: relay)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: relay.path)
        return relay
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// Every frame the stub read, oldest first.
    public var received: [[String: Any]] {
        lines("received.jsonl").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    /// The parameters of every request for `method`.
    public func requests(_ method: String) -> [[String: Any]] {
        received.filter { $0["method"] as? String == method }.map { $0["params"] as? [String: Any] ?? [:] }
    }

    public var processIDs: [pid_t] { lines("pids").compactMap { pid_t($0) } }

    /// The commands its turns started, each a process of its own.
    public var commandIDs: [pid_t] { lines("commands").compactMap { pid_t($0) } }

    /// Lets every command end by itself.
    public func finishCommands() {
        FileManager.default.createFile(atPath: folder.appendingPathComponent("finish-commands").path, contents: nil)
    }

    /// Whether `command` ended by itself, not by a signal.
    public func finished(_ command: pid_t) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("finished-\(command)").path)
    }

    /// What the stub refused to run over; nil when nothing leaked.
    public var refused: String? { lines("refused").first }
}
