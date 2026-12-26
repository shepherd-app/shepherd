import CryptoKit
import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol

/// Stdio-to-StreamableHTTP MCP bridge for non-Pi harnesses (Codex, Claude Code, Muse Code, Antigravity).
/// Uses Shepherd's own `ThreadMCPHTTP` + `NativeMCP.HTTP` + `MCPOAuth` so remote servers with web sign-in
/// work the same way as in Kestrel and Pi, without ever placing an OAuth token in argv, logs, or env vars.
public enum MCPBridge {
    static let argument = "--mcp-bridge"

    public static var requested: Bool { CommandLine.arguments.dropFirst().first == argument }

    /// Persisted in a private `0600` file under `<piHome>/mcp-bridge/`. Holds server metadata only —
    /// never OAuth access or refresh tokens (those stay in `<piHome>/mcp-auth.json`).
    struct Config: Codable, Equatable, Sendable {
        var name: String
        var url: String
        var headers: [String: String]
        var piHome: String
        var space: String?
        var oauth: String?
        var oauthEnvironment: [String: String]
        var timeout: TimeInterval

        var signIn: KestrelMCP.SignIn {
            KestrelMCP.SignIn(name: name, url: url, oauth: oauth, environment: oauthEnvironment, space: space)
        }
    }

    struct Spec: Equatable, Sendable {
        var command: String
        var args: [String]
    }

    /// Writes the server's bridge config (`0600`) and returns the stdio command + args for a harness.
    /// Returns nil when no executable or `piHome` is available (e.g. unit tests without a host bundle).
    static func serverSpec(
        agentID: AgentID,
        name: String,
        url: String,
        headers: [String: String],
        signIn: KestrelMCP.SignIn,
        piHome: URL?,
        timeout: TimeInterval = 60,
        executable: String? = Bundle.main.executablePath
    ) throws -> Spec? {
        guard let piHome, let executable, !executable.isEmpty else { return nil }
        let directory = piHome.appendingPathComponent("mcp-bridge", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let digest = SHA256.hash(data: Data("\(agentID.rawValue)|\(name)".utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(32)
        let configURL = directory.appendingPathComponent("\(digest).json")
        let config = Config(
            name: signIn.name,
            url: url,
            headers: headers,
            piHome: piHome.path,
            space: signIn.space,
            oauth: signIn.oauth,
            oauthEnvironment: signIn.environment,
            timeout: timeout
        )
        try PiHome.write(JSONEncoder().encode(config), to: configURL, mode: 0o600)
        return Spec(command: executable, args: [argument, configURL.path])
    }

    /// Runs `Shepherd --mcp-bridge <config-path>` until stdin closes or SIGTERM arrives.
    @MainActor
    public static func main() -> Never {
        let args = Array(CommandLine.arguments.dropFirst(2))
        guard args.count == 1, args[0].hasPrefix("/"),
              let data = try? Data(contentsOf: URL(fileURLWithPath: args[0])),
              let config = try? JSONDecoder().decode(Config.self, from: data) else {
            exit(64)
        }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let session = Session(config: config) { line in
            var payload = line
            payload.append(10)
            try? FileHandle.standardOutput.write(contentsOf: payload)
        }
        let stop = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        stop.setEventHandler {
            session.close()
            exit(0)
        }
        stop.activate()
        DispatchQueue.global().async {
            while let line = readLine() {
                guard !line.isEmpty else { continue }
                let requestData = Data(line.utf8)
                Task { await session.handle(line: requestData) }
            }
            Task { @MainActor in
                session.close()
                exit(0)
            }
        }
        dispatchMain()
    }

    /// Stateful MCP stdio server forwarding JSON-RPC requests to a remote Streamable HTTP server
    /// through `ThreadMCPHTTP` + `NativeMCP.HTTP` + `MCPOAuth`.
    final class Session: @unchecked Sendable {
        private let config: Config
        private let emit: @Sendable (Data) -> Void
        private let lock = NSLock()
        private var connection: ThreadMCPHTTP?
        private var runner: Task<Void, Never>?
        private var catalog: ThreadMCPCatalog?
        private var discoveryError: String?
        private var initialWaiters: [CheckedContinuation<Void, Never>] = []
        private var initialSettled = false
        private var closed = false

        init(config: Config, emit: @escaping @Sendable (Data) -> Void) {
            self.config = config
            self.emit = emit
        }

        func close() {
            let (conn, task, waiters) = lock.withLock { () -> (ThreadMCPHTTP?, Task<Void, Never>?, [CheckedContinuation<Void, Never>]) in
                closed = true
                let c = connection
                let t = runner
                let w = initialWaiters
                connection = nil
                runner = nil
                initialWaiters = []
                initialSettled = true
                return (c, t, w)
            }
            conn?.close()
            task?.cancel()
            for waiter in waiters { waiter.resume() }
        }

        func handle(line: Data) async {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let method = object["method"] as? String else { return }
            let id = object["id"]
            // Notifications have no `id` and expect no reply.
            guard let id else { return }

            switch method {
            case "initialize":
                let requested = (object["params"] as? [String: Any])?["protocolVersion"] as? String
                startDiscoveryIfNeeded()
                let result: [String: Any] = [
                    "protocolVersion": requested ?? "2025-03-26",
                    "capabilities": [
                        "tools": ["listChanged": true],
                        "resources": [:] as [String: Any]
                    ] as [String: Any],
                    "serverInfo": ["name": "shepherd-mcp-bridge", "version": "1.0"]
                ]
                sendResult(id: id, result: result)
            case "ping":
                sendResult(id: id, result: [:] as [String: Any])
            case "tools/list":
                startDiscoveryIfNeeded()
                await waitForInitialDiscovery()
                if let toolsData = lock.withLock({ catalog?.tools }),
                   let tools = try? JSONSerialization.jsonObject(with: toolsData) {
                    sendResult(id: id, result: ["tools": tools])
                    return
                }
                // Retry once directly (e.g. if the user signed in via Settings after launch).
                do {
                    let reply = try await directHTTP().perform(call: nil, catalog: true)
                    let tools = (try? JSONSerialization.jsonObject(with: reply.result)) ?? []
                    lock.withLock {
                        catalog = ThreadMCPCatalog(tools: reply.result, hasResources: reply.connection.hasResources,
                                                   instructions: reply.connection.instructions)
                        discoveryError = nil
                    }
                    sendResult(id: id, result: ["tools": tools])
                } catch {
                    sendError(id: id, message: safeErrorMessage(error))
                }
            default:
                startDiscoveryIfNeeded()
                await waitForInitialDiscovery()
                let paramsObj = object["params"] ?? [:] as [String: Any]
                let paramsData = (try? JSONSerialization.data(withJSONObject: paramsObj)) ?? Data("{}".utf8)
                do {
                    let resultData: Data
                    if let conn = lock.withLock({ connection }), lock.withLock({ catalog != nil }) {
                        resultData = try await conn.request(method: method, params: paramsData)
                    } else {
                        let http = try directHTTP()
                        defer { http.session.invalidateAndCancel() }
                        let initReply = try await http.perform(call: nil, catalog: true)
                        resultData = try await http.request(method: method, params: paramsData,
                                                            connection: initReply.connection, id: initReply.nextID) {}
                    }
                    let parsed = (try? JSONSerialization.jsonObject(with: resultData)) ?? [:] as [String: Any]
                    sendResult(id: id, result: parsed)
                } catch {
                    sendError(id: id, message: safeErrorMessage(error))
                }
            }
        }

        private func directHTTP() throws -> NativeMCP.HTTP {
            guard let url = URL(string: config.url) else {
                throw LoopMCP.Failure("Invalid MCP server URL.")
            }
            let home = PiHome(directory: URL(fileURLWithPath: config.piHome, isDirectory: true),
                              engine: .missing(app: Bundle.main.bundleURL))
            return NativeMCP.HTTP(url: url, headers: config.headers, signIn: config.signIn,
                                  home: home, timeout: config.timeout, providerToken: nil)
        }

        private func startDiscoveryIfNeeded() {
            guard let url = URL(string: config.url) else {
                settleInitial(error: "Invalid MCP server URL.")
                return
            }
            let started = lock.withLock { () -> ThreadMCPHTTP? in
                guard !closed, connection == nil else { return nil }
                let home = PiHome(directory: URL(fileURLWithPath: config.piHome, isDirectory: true),
                                  engine: .missing(app: Bundle.main.bundleURL))
                let conn = ThreadMCPHTTP(url: url, headers: config.headers, signIn: config.signIn,
                                         home: home, timeout: config.timeout)
                connection = conn
                return conn
            }
            guard let conn = started else { return }
            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    try await conn.run { [weak self] nextCatalog in
                        guard let self else { return }
                        let notify = self.lock.withLock { () -> Bool in
                            let hadCatalog = self.catalog != nil
                            self.catalog = nextCatalog
                            self.discoveryError = nil
                            return hadCatalog
                        }
                        self.settleInitial(error: nil)
                        if notify {
                            self.sendNotification(method: "notifications/tools/list_changed")
                        }
                    }
                    self.settleInitial(error: nil)
                } catch {
                    self.settleInitial(error: self.safeErrorMessage(error))
                }
            }
            lock.withLock { runner = task }
        }

        private func settleInitial(error: String?) {
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                if let error { discoveryError = error }
                guard !initialSettled else { return [] }
                initialSettled = true
                let w = initialWaiters
                initialWaiters = []
                return w
            }
            for waiter in waiters { waiter.resume() }
        }

        private func waitForInitialDiscovery() async {
            let alreadySettled = lock.withLock { initialSettled }
            if alreadySettled { return }
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    if initialSettled { return true }
                    initialWaiters.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        private func safeErrorMessage(_ error: any Error) -> String {
            if let failure = error as? LoopMCP.Failure { return failure.localizedDescription }
            if let failure = error as? MCPOAuth.Failure { return failure.localizedDescription }
            return "MCP server \"\(config.name)\" request failed."
        }

        private func sendResult(id: Any, result: Any) {
            let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            // Sorted, so a restarted bridge lists the same tools in the same bytes.
            if let data = try? JSONSerialization.data(withJSONObject: frame, options: .sortedKeys) { emit(data) }
        }

        private func sendError(id: Any, message: String) {
            let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": message]]
            if let data = try? JSONSerialization.data(withJSONObject: frame) { emit(data) }
        }

        private func sendNotification(method: String) {
            let frame: [String: Any] = ["jsonrpc": "2.0", "method": method]
            if let data = try? JSONSerialization.data(withJSONObject: frame) { emit(data) }
        }
    }
}
