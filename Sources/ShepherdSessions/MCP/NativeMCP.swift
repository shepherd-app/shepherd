import Foundation

/// Host-only MCP operations. Keep the complete CallToolResult: a loop may address structuredContent
/// even when the server also supplied a human-readable summary.
public enum NativeMCP {
    typealias Failure = LoopMCP.Failure
    struct Server: Sendable {
        enum Endpoint: Sendable {
            case stdio([String], URL, [String: String])
            case http(URL, [String: String], KestrelMCP.SignIn?)
        }
        var endpoint: Endpoint
        var timeout: TimeInterval
    }

    static func entries(_ file: URL) throws -> [String: [String: Any]] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = (root["mcpServers"] ?? [:]) as? [String: [String: Any]] else {
            throw Failure("Invalid MCP server configuration.", permanent: true)
        }
        return entries
    }

    /// Translate only the selected server. In particular, a project's configuration cannot read the
    /// Keychain variables carried for Settings' servers. No other server's secrets reach a child.
    static func server(_ candidate: KestrelMCP.Candidate, home: PiHome, cwd: String,
                       environment: [String: String], timeout: TimeInterval,
                       inherited: [String: String] = ProcessInfo.processInfo.environment) throws -> Server {
        // Check raw configuration, before translation hides literals behind variable references.
        let commandValue = ["env", "headers"].contains { field in
            (candidate.entry[field] as? [String: Any])?.values.contains { ($0 as? String)?.hasPrefix("!") == true } == true
        }
        let secret = (candidate.entry["oauth"] as? [String: Any])?["clientSecret"] as? String
        guard !commandValue, secret?.hasPrefix("!") != true else {
            throw Failure("Command configuration values are not supported. Use an environment variable or Keychain reference.", permanent: true)
        }
        var values: [String: String] = [:]
        let object: [String: Any]
        switch KestrelMCP.translate(candidate, userHome: home.userHome, values: &values) {
        case .none: throw Failure("This MCP server is disabled or has no valid command or URL.", permanent: true)
        case .refused(let reason): throw Failure(reason, permanent: true)
        case .server(let translated): object = translated
        }
        guard candidate.entry["auth"] == nil else {
            throw Failure("Provider-managed MCP authentication needs pi. Configure an Authorization header or OAuth instead.", permanent: true)
        }
        var base = inherited.filter { !$0.key.hasPrefix("SHEPHERD_") && !$0.key.hasPrefix("PI_") }
        base["HOME"] = home.userHome
        var expansion = base
        if case .settings = candidate.source { expansion.merge(environment) { _, new in new } }
        expansion.merge(values) { _, new in new }
        func expand(_ text: String) -> String { KestrelMCP.expanded(text, from: expansion) }
        func configured(_ text: String, field: String) throws -> String {
            try KestrelMCP.pieces(text).map { literal, reference in
                if reference.isEmpty { return literal }
                let name = String(reference.dropFirst(2).dropLast())
                if name.contains(":-") {
                    // Settings stores shell defaults literally. Repository registrations
                    // also accept fallback expressions in the project's MCP format.
                    if case .settings = candidate.source { return literal + reference }
                    return literal + expand(reference)
                }
                guard let value = expansion[name] else {
                    // A Keychain value reaches a thread only as it starts, so a secret saved since isn't here.
                    if name.hasPrefix(MCPPiConfig.secretPrefix) {
                        throw Failure("The Keychain secret for \(field) isn't loaded. Restart the thread, or enter the secret in Settings ▸ MCP servers.", permanent: true)
                    }
                    throw Failure("Couldn't load \(field) from environment variable: \(name)", permanent: true)
                }
                return literal + value
            }.joined()
        }
        let limit = min(timeout, object["timeout"] as? Double ?? timeout, 86_400)
        if let address = object["url"] as? String {
            guard let url = URL(string: expand(address)), ["http", "https"].contains(url.scheme?.lowercased()),
                  url.host != nil, url.user == nil, url.password == nil else { throw Failure("Invalid MCP server URL.", permanent: true) }
            var headers: [String: String] = [:]
            for (key, value) in object["headers"] as? [String: String] ?? [:] {
                headers[key] = try configured(value, field: "header \"\(key)\"")
            }
            var signIn: KestrelMCP.SignIn?
            if object["auth"] as? String == "host" {
                signIn = KestrelMCP.signIn(candidate, environment: environment)
                signIn?.url = url.absoluteString
            }
            return Server(endpoint: .http(url, headers, signIn), timeout: limit)
        }
        guard var command = object["command"] as? [String], !command.isEmpty else { throw Failure("Missing MCP server command.") }
        func path(_ word: String) -> String { word.hasPrefix("~/") ? home.userHome + word.dropFirst() : word }
        command[0] = path(command[0])
        let folder = URL(fileURLWithPath: path(object["cwd"] as? String ?? cwd), relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL
        // Only the generated wrapper needs the command's own Keychain variables; it unsets them before exec.
        if case .settings = candidate.source, command.first == "/bin/zsh" {
            let words = command.joined(separator: " ")
            for (key, value) in environment where key.hasPrefix(MCPPiConfig.secretPrefix) && words.contains("${\(key)}") { base[key] = value }
        }
        for (key, value) in object["env"] as? [String: String] ?? [:] where !key.hasPrefix("SHEPHERD_") {
            base[key] = try configured(value, field: "env \"\(key)\"")
        }
        return Server(endpoint: .stdio(["/usr/bin/env", "--"] + command, folder, base), timeout: limit)
    }

    /// Resolve only this Settings server, using the same endpoint, credentials and authorization rules as list.
    public static func signIn(name: String, home: PiHome, environment: [String: String]) throws -> KestrelMCP.SignIn {
        guard let entry = try entries(home.mcpConfig)[name] else { throw Failure("MCP server not found.") }
        let server = try server(.init(name: name, entry: entry, source: .settings), home: home,
                                cwd: home.directory.path, environment: environment, timeout: 0)
        guard case .http(_, _, let signIn?) = server.endpoint else { throw Failure("This MCP server doesn't use OAuth.") }
        return signIn
    }

    /// `inherited` is what local servers start with; nil reads the login shell's, as the app's own
    /// environment has neither the person's PATH nor their variables.
    public static func list(home: PiHome, environment: [String: String], timeout: TimeInterval,
                            inherited: [String: String]? = nil) async throws -> String {
        let entries = try entries(home.mcpConfig)
        let base: [String: String]
        if let inherited { base = inherited } else { base = await LoginShell.environment() }
        var rows = [[String: Any]](), errors = [String]()
        let deadline = Date().addingTimeInterval(timeout)
        for name in entries.keys.sorted() {
            try Task.checkCancellation()
            let entry = entries[name]!
            let enabled = entry["enabled"] as? Bool != false && entry["disabled"] as? Bool != true
            if (entry["type"] as? String)?.lowercased() == "sse" {
                errors.append("server \"\(name)\": legacy SSE transport is not supported; use the streamable HTTP URL")
                continue
            }
            var row: [String: Any] = ["name": name, "enabled": enabled, "state": "disabled",
                                      "exposure": entry["exposure"] as? String ?? "codemode",
                                      "transport": entry["url"] as? String ?? entry["command"] as? String ?? "stdio"]
            if enabled {
                do {
                    let server = try server(.init(name: name, entry: entry, source: .settings), home: home, cwd: home.directory.path,
                                            environment: environment, timeout: deadline.timeIntervalSinceNow, inherited: base)
                    if case .stdio(let arguments, _, _) = server.endpoint, let command = arguments.dropFirst(2).first {
                        let program = MCPPiConfig.program(command: command, args: Array(arguments.dropFirst(3)))
                        if program.hasPrefix("/"), !FileManager.default.fileExists(atPath: program) {
                            throw Failure("ENOENT: MCP server command not found.")
                        }
                    }
                    let data = try await execute(server, home: home, call: nil)
                    row["tools"] = try JSONDecoder().decode([String].self, from: data)
                    row["state"] = "connected"
                } catch let failure as Failure {
                    row["state"] = failure == needsSignIn ? "needs-auth" : "failed"
                    row["error"] = failure.description
                } catch {
                    row["state"] = "failed"; row["error"] = "The MCP server didn't answer."
                }
            }
            rows.append(row)
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["servers": rows, "errors": errors] as [String: Any]), as: UTF8.self)
    }

    static func call(_ request: LoopMCP.Request, context: LoopMCP.Context, home: PiHome) async throws(Failure) -> Data {
        do {
            let cwd = (context.directory as NSString).expandingTildeInPath
            let name = KestrelMCP.namespace(request.server)
            let inherited = await LoginShell.environment()
            var environment = context.environment
            if context.space.hasPrefix("/") { environment["SHEPHERD_MCP_SPACE"] = context.space }
            var sources: [(URL, KestrelMCP.Candidate.Source)] = [(home.mcpConfig, .settings)]
            if !PiLaunch.isHomeFolder(cwd, userHome: home.userHome) {
                sources.insert((URL(fileURLWithPath: cwd).appendingPathComponent(".shepherd/mcp.json"), .space), at: 0)
            }
            for (file, source) in sources {
                let entries = try entries(file)
                guard let key = entries.keys.sorted().first(where: { KestrelMCP.namespace($0) == name }) else { continue }
                let server = try server(.init(name: key, entry: entries[key]!, source: source), home: home, cwd: cwd,
                                        environment: environment, timeout: LoopMCP.timeout, inherited: inherited)
                return try await execute(server, home: home, call: request)
            }
            throw Failure("No MCP server named \(request.server) is set up for this folder.", permanent: true)
        } catch let failure as Failure { throw failure }
        catch { throw Failure("The MCP call couldn't run. Check the server configuration and connection.") }
    }

    static let needsSignIn = Failure("This MCP server needs a sign-in in Settings ▸ MCP servers.", permanent: true)
    static let timedOut = Failure("The MCP server didn't answer in time.")

    static func execute(_ server: Server, home: PiHome, call: LoopMCP.Request?, catalog: Bool = false) async throws -> Data {
        guard server.timeout > 0 else { throw timedOut }
        switch server.endpoint {
        case .stdio(let command, let folder, let environment):
            let task = Task.detached {
                var exchange = Exchange(call: call, catalog: catalog)
                var pending = Data()
                do {
                    _ = try BoundedCommand.run(command, directory: folder, directoryFD: nil, environment: environment,
                                               input: try exchange.initialize(), timeout: server.timeout, outputLimit: LoopMCP.outputLimit,
                                               exchange: { chunk in
                        pending.append(chunk)
                        var input = Data()
                        while let newline = pending.firstIndex(of: 10) {
                            let line = pending.prefix(upTo: newline)
                            pending.removeSubrange(...newline)
                            for frame in try exchange.receive(line) { input.append(frame) }
                            if exchange.result != nil { return nil }
                        }
                        return input
                    })
                } catch BoundedCommand.Failure.timedOut { throw timedOut }
                catch BoundedCommand.Failure.outputTooLarge { throw Failure("The MCP reply exceeded the output limit.") }
                guard let result = exchange.result else { throw Failure("The MCP server stopped before replying.") }
                return result
            }
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        case .http(let url, let headers, let signIn):
            return try await http(url, headers: headers, signIn: signIn, home: home, call: call, timeout: server.timeout, catalog: catalog)
        }
    }

    /// A JSON-RPC error, in the server's words so the agent can correct its call. Bounded to one line:
    /// it also shows in Settings and in a loop's error.
    static func refusal(_ reply: [String: Any]) -> LoopMCP.Failure {
        let message = (reply["error"] as? [String: Any])?["message"] as? String ?? ""
        let line = message.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return LoopMCP.Failure("The MCP server rejected the request.") }
        return LoopMCP.Failure("The MCP server refused: " + line.prefix(500))
    }

    /// Each transport advances the same request sequence. Notifications and server requests are not replies.
    struct Exchange {
        var call: LoopMCP.Request?
        var catalog = false
        var definitions = [[String: Any]]()
        var result: Data?
        var version = "2025-06-18"
        var id = 1
        var tools: [String] = []
        var cursors = Set<String>()

        func frame(_ method: String, _ params: [String: Any], notification: Bool = false) throws -> Data {
            var message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
            if !notification { message["id"] = id }
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(10)
            return line
        }

        func initialize() throws -> Data {
            try frame("initialize", ["protocolVersion": version, "capabilities": [:], "clientInfo": ["name": "Shepherd", "version": "1"]])
        }

        mutating func receive(_ line: Data) throws -> [Data] {
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any], message["method"] == nil,
                  message["id"] as? Int == id else { return [] }
            guard let reply = message["result"] as? [String: Any], message["error"] == nil else { throw NativeMCP.refusal(message) }
            id += 1
            if id == 2 {
                guard let negotiated = reply["protocolVersion"] as? String, negotiated.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil else {
                    throw Failure("Invalid MCP initialization reply.")
                }
                version = negotiated
                let initialized = try frame("notifications/initialized", [:], notification: true)
                if let call {
                    guard let arguments = try JSONSerialization.jsonObject(with: call.arguments) as? [String: Any] else { throw Failure("Invalid MCP tool arguments.") }
                    return [initialized, try frame("tools/call", ["name": call.tool, "arguments": arguments])]
                }
                if let capabilities = reply["capabilities"] as? [String: Any],
                   capabilities["resources"] != nil, capabilities["tools"] == nil {
                    result = Data("[]".utf8)
                    return [initialized]
                }
                return [initialized, try frame("tools/list", [:])]
            }
            if call != nil { result = try JSONSerialization.data(withJSONObject: reply); return [] }
            guard let page = reply["tools"] as? [[String: Any]] else { throw Failure("Invalid MCP tools list.") }
            for tool in page {
                guard let name = tool["name"] as? String else { throw Failure("Invalid MCP tool name.") }
                tools.append(name)
                if catalog { definitions.append(tool) }
            }
            if let cursor = reply["nextCursor"] as? String, !cursor.isEmpty {
                guard cursors.insert(cursor).inserted else { throw Failure("The MCP server repeated a page of tools.") }
                return [try frame("tools/list", ["cursor": cursor])]
            }
            result = try catalog ? JSONSerialization.data(withJSONObject: definitions) : JSONEncoder().encode(tools)
            return []
        }
    }
}
