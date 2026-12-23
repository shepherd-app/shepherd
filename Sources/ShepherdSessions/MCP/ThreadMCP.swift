import CryptoKit
import Darwin
import Foundation
import ShepherdProtocol

/// Private child mode, not a socket service. Only the launching thread owns the pipes.
/// Extension registrations travel on stdin, never argv, and cannot override host files.
/// A call names an opaque revision and a tool, never an arbitrary endpoint or RPC method.
@MainActor public final class ThreadMCP {
    nonisolated static var executablePath: String? {
        #if DEBUG
        // A test process is not a host. Use the companion built beside the test bundle.
        // `Bundle.allBundles` lists that bundle only once something has asked for it.
        let tests = Bundle(for: ThreadMCP.self)
        if tests.bundleURL.pathExtension == "xctest" {
            let helper = tests.bundleURL.deletingLastPathComponent().appendingPathComponent("shepherd-kestrel-engine")
            return FileManager.default.isExecutableFile(atPath: helper.path) ? helper.path : nil
        }
        #endif
        return Bundle.main.executableURL?.path
    }

    public static var requested: Bool { CommandLine.arguments.dropFirst().first == "--thread-mcp" }

    public static func main() -> Never {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PI_CODING_AGENT_DIR"], path.hasPrefix("/"), env["SHEPHERD_MCP_EXECUTABLE"] != nil else { exit(64) }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let stop = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        stop.setEventHandler { BoundedCommand.stopForAppTermination(); exit(0) }
        stop.activate()
        let service = ThreadMCP(home: PiHome(directory: URL(fileURLWithPath: path), engine: .missing(app: Bundle.main.bundleURL)), environment: env)
        service.termination = stop
        let arguments = Array(CommandLine.arguments.dropFirst(2))
        if !arguments.isEmpty {
            Task { exit(await service.command(arguments)) }
            dispatchMain()
        }
        DispatchQueue.global().async {
            while let line = readLine() {
                guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { continue }
                DispatchQueue.main.async { service.receive(message) }
            }
            BoundedCommand.stopForAppTermination()
            exit(0)
        }
        // The adapter's first registration snapshot starts discovery atomically with file sources.
        dispatchMain()
    }

    /// The managed launcher allows these read and sign-in operations, not configuration writes.
    private func command(_ arguments: [String]) async -> Int32 {
        do {
            switch arguments.first {
            case "list":
                guard arguments == ["list", "--json"] || arguments == ["list"] else { return 2 }
                // A thread already runs under the login shell.
                let report = try await NativeMCP.list(home: home, environment: environment, timeout: 120,
                                                      inherited: ProcessInfo.processInfo.environment)
                let listing = try JSONDecoder().decode(JSONValue.self, from: Data(report.utf8))
                let servers = listing["servers"]?.arrayValue ?? []
                if arguments.count == 2 { print(report) }
                else {
                    for row in servers { print("\(row["name"]?.stringValue ?? ""): \(row["state"]?.stringValue ?? "failed")") }
                }
                let failed = servers.contains { $0["state"] == .string("failed") || $0["state"] == .string("needs-auth") }
                return failed || listing["errors"]?.arrayValue?.isEmpty == false ? 1 : 0
            case "login", "logout":
                guard arguments.count >= 2, MCPPiConfig.isPiName(arguments[1]) else { return 2 }
                let name = arguments[1]
                let signIn = try NativeMCP.signIn(name: name, home: home, environment: environment)
                if arguments[0] == "logout" {
                    guard arguments.count == 2 else { return 2 }
                    try MCPOAuth.logout(signIn, piHome: home.directory)
                    return 0
                }
                var timeout: TimeInterval = 300
                if arguments.count != 2 {
                    guard arguments.count == 4, arguments[2] == "--timeout", let seconds = Double(arguments[3]),
                          seconds > 0, seconds <= 86_400 else { return 2 }
                    timeout = seconds
                }
                let browserEnvironment = environment.filter { !$0.key.hasPrefix("SHEPHERD_") && !$0.key.hasPrefix("PI_") }
                try await MCPOAuth.login(signIn, piHome: home.directory, timeout: timeout) { url in
                    let notice = "Sign in to MCP server \"\(name)\" in your browser:\n\(url.absoluteString)\n"
                    try? FileHandle.standardOutput.write(contentsOf: Data(notice.utf8))
                    let browser = Process()
                    browser.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    browser.arguments = ["open", url.absoluteString]
                    browser.environment = browserEnvironment
                    browser.standardInput = FileHandle.nullDevice
                    browser.standardOutput = FileHandle.nullDevice
                    browser.standardError = FileHandle.nullDevice
                    try? browser.run()
                }
                return 0
            default: return 2
            }
        } catch {
            let reason = (error as? MCPOAuth.Failure)?.localizedDescription ?? Self.reason(error)
            try? FileHandle.standardError.write(contentsOf: Data((reason + "\n").utf8))
            return 1
        }
    }

    private let home: PiHome
    private let environment: [String: String]
    private let cwd = FileManager.default.currentDirectoryPath
    private var watcher: FleetWatcher?
    private var termination: DispatchSourceSignal?
    private var sessions: [String: Session] = [:]
    private var registrations: [String: Any] = [:]
    private var projectTrusted = false
    private var credentials: [String: CheckedContinuation<String, Error>] = [:]
    private var calls: [Int: (revision: String, task: Task<Void, Never>)] = [:]

    init(home: PiHome, environment: [String: String]) {
        self.home = home
        self.environment = environment
    }

    @MainActor private final class Session {
        let revision = UUID().uuidString
        let config: Data
        let name: String
        let exposure: String
        let configuredBy: String?
        let overrides: [String: String]
        let description: String?
        var server: NativeMCP.Server?
        var connection: (any ThreadMCPConnection)?
        var hasResources = false
        var instructions: String?
        var provider: String?
        var discovery: Task<Void, Never>?
        /// Set once `discover` gives up, with the sign-ins as they were then.
        var gaveUp = false
        var signIns: Data?
        var signInRestarts = 0
        var failure: String?
        var tools: [JSONValue] = []
        var connected = false
        var connectedSince: ContinuousClock.Instant?
        var namespace: String { "mcp__" + KestrelMCP.namespace(name) }

        init(_ candidate: KestrelMCP.Candidate, config: Data) {
            self.config = config
            name = candidate.name
            switch candidate.source {
            case .space: configuredBy = ".shepherd/mcp.json"
            case .settings: configuredBy = "Settings (mcp.json)"
            default: configuredBy = nil
            }
            if case .repo = candidate.source {
                exposure = "deferred"
                overrides = [:]
            } else {
                exposure = candidate.entry["exposure"] as? String ?? "codemode"
                overrides = candidate.entry["toolExposure"] as? [String: String] ?? [:]
            }
            description = candidate.entry["description"] as? String
        }

        var usesSignIn: Bool {
            guard provider == nil, case .http(_, _, _?)? = server?.endpoint else { return false }
            return true
        }

        var row: JSONValue {
            var group: [String: JSONValue] = ["name": .string(namespace), "aliases": .array([.string(name)])]
            if let instructions { group["instructions"] = .string(instructions) }
            if let summary = (description ?? instructions)?.split(whereSeparator: \.isNewline).first {
                group["description"] = .string(String(summary.prefix(300)))
            }
            let state = failure.map { "failed: " + $0 } ?? (connected ? "connected, \(tools.count) tools" : "connecting")
            var row: [String: JSONValue] = ["name": .string(name), "namespace": .object(group), "revision": .string(revision),
                "tools": .array(tools), "status": .string("\(name): \(state) (\(exposure))")]
            if let configuredBy { row["configuredBy"] = .string(configuredBy) }
            if !connected && failure == nil {
                row["connecting"] = .bool(true)
                row["direct"] = .bool(exposure == "direct" || overrides.values.contains("direct"))
            }
            if exposure != "direct" && exposure != "hidden" || tools.contains(where: { $0["exposure"] == .string("deferred") }) {
                // A deferred server whose tools all fell back to codemode has nothing for tool_search.
                let searched = tools.contains { $0["exposure"] == .string("deferred") }
                let scripted = tools.contains { $0["exposure"] == .string("codemode") }
                let route = searched ? "tool_search" : exposure != "deferred" ? exposure : scripted ? "codemode" : "tool_search"
                row["prompt"] = .string("- \(namespace) (\(route))")
            }
            return .object(row)
        }
    }

    private func watch() {
        let monitor = FleetWatcher(queue: .main) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        watcher = monitor
        // No directories created in a user's repository. Watch the existing ancestor too,
        // so creating a previously absent .shepherd folder is an event.
        func add(_ file: URL) {
            var url = file
            while true {
                monitor.watch(file: url, folder: false)
                if url != file && FileManager.default.fileExists(atPath: url.path) { return }
                let parent = url.deletingLastPathComponent()
                if parent.path == url.path { return }
                url = parent
            }
        }
        add(home.mcpConfig)
        add(home.directory.appendingPathComponent("mcp-auth.json"))
        let owner = environment["SHEPHERD_MCP_OWNING_SPACE"], checkout = environment["SHEPHERD_MCP_WORKTREE_CWD"]
        var roots = projectTrusted ? [cwd] : []
        if let owner, let root = KestrelMCP.owningRoot(owner, checkout: checkout, cwd: cwd, userHome: home.userHome) { roots.append(root) }
        if let parent = environment["SHEPHERD_PARENT_PROJECT"],
           let root = KestrelMCP.parentRoot(parent, standsIn: KestrelMCP.standsIn(owner: owner, checkout: checkout, cwd: cwd)) { roots.append(root) }
        for root in roots where !PiLaunch.isHomeFolder(root, userHome: home.userHome) {
            add(URL(fileURLWithPath: root).appendingPathComponent(".shepherd/mcp.json"))
        }
        if environment["SHEPHERD_EXT_MCP_PROJECT"] == "1" {
            add(KestrelMCP.repoConfig(cwd) ?? URL(fileURLWithPath: cwd).appendingPathComponent(".mcp.json"))
        }
    }

    private func refresh() {
        var old = sessions
        sessions = [:]
        let signIns = signInContents()
        let candidates = KestrelMCP.candidates(environment: environment, piHome: home.directory, cwd: cwd, userHome: home.userHome,
                                               registrations: registrations, projectTrusted: projectTrusted)
        for var candidate in candidates {
            // Repo imports omit unsupported entries; an invalid Settings server still reports a failure.
            if case .repo = candidate.source {
                var values: [String: String] = [:]
                if case .none = KestrelMCP.translate(candidate, userHome: home.userHome, values: &values) { continue }
            }
            let name = candidate.name
            guard MCPPiConfig.isPiName(name), candidate.entry["enabled"] as? Bool != false, candidate.entry["disabled"] as? Bool != true,
                  let key = try? JSONSerialization.data(withJSONObject: [String(describing: candidate.source), candidate.entry], options: .sortedKeys) else { continue }
            // Any file beside the watched ones lands here, so an unchanged server keeps its retry count. One
            // that gave up starts again only for a changed sign-in.
            if let prior = old[name], prior.config == key {
                sessions[name] = old.removeValue(forKey: name)
                if prior.gaveUp && prior.usesSignIn && prior.signIns != signIns { restart(prior) }
                continue
            }
            let session = Session(candidate, config: key)
            sessions[name] = session
            do {
                if case .settings = candidate.source, let auth = candidate.entry["auth"] as? [String: String],
                   let provider = auth["provider"], !provider.isEmpty, candidate.entry["url"] != nil {
                    session.provider = provider
                    candidate.entry["auth"] = nil
                }
                session.server = try NativeMCP.server(candidate, home: home, cwd: cwd, environment: environment, timeout: 86_400)
                session.discovery = Task { [weak self] in await self?.discover(session) }
            } catch { session.failure = Self.reason(error) }
        }
        for session in old.values {
            session.discovery?.cancel()
            session.connection?.close()
            for call in calls.values where call.revision == session.revision { call.task.cancel() }
        }
        publish()
    }

    private func signInContents() -> Data? { try? Data(contentsOf: home.directory.appendingPathComponent("mcp-auth.json")) }

    private func restart(_ session: Session) {
        session.gaveUp = false
        let wait = Self.signInRestartDelay(session.signInRestarts)
        session.signInRestarts += 1
        session.discovery = Task { [weak self] in
            do { try await Task.sleep(for: wait) } catch { return }
            await self?.discover(session)
        }
    }

    /// Another thread's token renewal changes the sign-in file too, so a server that refuses every
    /// token would otherwise be restarted as fast as threads renew for it.
    nonisolated static func signInRestartDelay(_ restarts: Int) -> Duration {
        .seconds([0, 1, 5, 30, 60][min(restarts, 4)])
    }

    /// Connects, and connects again after a failure for as long as the thread has this session. Only the
    /// connection is retried: a tool call is never sent twice.
    private func discover(_ session: Session) async {
        var failures = 0
        while !Task.isCancelled && sessions[session.name] === session {
            var local = false
            do {
                try Task.checkCancellation()
                guard let server = session.server else { throw NativeMCP.needsSignIn }
                let connection: any ThreadMCPConnection
                switch server.endpoint {
                case .stdio(let command, let folder, let environment):
                    local = true
                    connection = ThreadMCPStdio(command: command, folder: folder, environment: environment, timeout: server.timeout)
                case .http(let url, let headers, let signIn):
                    var providerToken: (@Sendable () async throws -> String)?
                    if let provider = session.provider { providerToken = { try await self.token(provider) } }
                    connection = ThreadMCPHTTP(url: url, headers: headers, signIn: providerToken == nil ? signIn : nil,
                                               home: home, timeout: server.timeout, providerToken: providerToken)
                }
                session.connection = connection
                let catalogs = AsyncStream<ThreadMCPCatalog>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let updates = Task {
                    // An ended connection's buffered catalog must not clear its failure.
                    for await catalog in catalogs.stream where !Task.isCancelled { self.catalog(catalog, session: session) }
                }
                defer { catalogs.continuation.finish(); updates.cancel(); connection.close() }
                try await connection.run { catalogs.continuation.yield($0) }
                throw LoopMCP.Failure("The MCP server stopped.")
            } catch {
                guard sessions[session.name] === session else { return }
                let before = session.row
                session.failure = Self.reason(error)
                session.connection = nil
                session.connected = false
                session.hasResources = false
                session.tools = []
                if let since = session.connectedSince, ContinuousClock.now - since >= .seconds(60) {
                    failures = 0
                    session.signInRestarts = 0
                }
                session.connectedSince = nil
                failures += 1
                let delay = Self.retryDelay(after: error, failures: failures, local: local)
                // Read before publishing: a sign-in made in answer to this failure must count as new.
                if delay == nil {
                    session.gaveUp = true
                    session.signIns = signInContents()
                }
                if session.row != before { publish() }
                guard let delay else { return }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    /// The wait before connecting again after `failures` in a row; nil gives up. A refused sign-in or a
    /// bad configuration never heals, and a broken local command would otherwise respawn forever.
    nonisolated static func retryDelay(after error: Error, failures: Int, local: Bool) -> Duration? {
        if (error as? LoopMCP.Failure)?.permanent == true || local && failures >= 3 { return nil }
        return .seconds([1, 5, 30, 60][min(failures, 4) - 1])
    }

    private func catalog(_ catalog: ThreadMCPCatalog, session: Session) {
        guard sessions[session.name] === session else { return }
        do {
            session.tools = try Self.definitions(catalog.tools, namespace: session.namespace, exposure: session.exposure, overrides: session.overrides)
            session.hasResources = catalog.hasResources
            session.instructions = catalog.instructions
            session.failure = nil
            session.connected = true
            if session.connectedSince == nil { session.connectedSince = .now }
        } catch { session.failure = Self.reason(error); session.tools = [] }
        publish()
    }

    nonisolated static func definitions(_ data: Data, namespace: String, exposure: String, overrides: [String: String]) throws -> [JSONValue] {
        var names = Set<String>(), originals = Set<String>()
        return try JSONDecoder().decode([JSONValue].self, from: data).compactMap { raw in
            guard let original = raw["name"]?.stringValue, !original.isEmpty else { return nil }
            let wildcard = overrides.keys.filter { $0.contains("*") }.sorted().first { pattern in
                let regex = pattern.components(separatedBy: "*").map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: ".*")
                return original.range(of: "^" + regex + "$", options: .regularExpression) != nil
            }
            var route = overrides[original] ?? wildcard.flatMap { overrides[$0] } ?? exposure
            if route == "codemode-deferred" { route = "codemode" }
            // Providers reject an object schema without these, and MCP servers may leave them out.
            var schema: [String: JSONValue] = [:]
            if case .object(let fields) = raw["inputSchema"] { schema = fields }
            if schema["type"] ?? .null == .null { schema["type"] = .string("object") }
            if schema["properties"] ?? .null == .null { schema["properties"] = .object([:]) }
            if route == "direct" || route == "deferred", !declarable(.object(schema)) { route = "codemode" }
            guard ["direct", "deferred", "codemode"].contains(route), originals.insert(original).inserted else { return nil }
            // Providers limit tool names to 64 characters. A name too long, or taken by another tool, ends in a hash.
            let full = namespace + "__" + original.replacingOccurrences(of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression)
            var name = full
            if name.count > 64 || names.contains(name) {
                let hash = SHA256.hash(data: Data("\(namespace)\u{0}\(original)".utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
                name = String(full.prefix(55)) + "_" + hash
            }
            guard names.insert(name).inserted else { return nil }
            var tool: [String: JSONValue] = ["name": .string(name), "label": .string(original), "original": .string(original),
                "description": raw["description"] ?? .string(original), "exposure": .string(route),
                "inputSchema": .object(schema)]
            // Write rules name the whole tool. Annotations are what another extension can read of a tool.
            var annotations: [String: JSONValue] = [:]
            if case .object(let fields) = raw["annotations"] { annotations = fields }
            annotations["shepherdFullName"] = name == full ? nil : .string(full)
            if !annotations.isEmpty { tool["annotations"] = .object(annotations) }
            tool["outputSchema"] = raw["outputSchema"]
            return .object(tool)
        }
    }

    /// Whether a loop's write rules name a published tool; with no patterns, any tool not marked read-only.
    nonisolated static func writes(_ tool: JSONValue, patterns: [String]) -> Bool {
        guard !patterns.isEmpty else { return tool["annotations"]?["readOnlyHint"] != .bool(true) }
        guard let name = (tool["annotations"]?["shepherdFullName"] ?? tool["name"])?.stringValue else { return false }
        return patterns.contains {
            name.range(of: "^" + $0.replacingOccurrences(of: "*", with: ".*") + "$", options: .regularExpression) != nil
        }
    }

    /// Whether every property name in a schema, at any depth, is one a model provider accepts.
    nonisolated private static func declarable(_ schema: JSONValue) -> Bool {
        switch schema {
        case .array(let items):
            return items.allSatisfy { declarable($0) }
        case .object(let fields):
            return fields.allSatisfy { key, value in
                if key == "properties", case .object(let properties) = value {
                    return properties.allSatisfy { $0.key.wholeMatch(of: #/[a-zA-Z0-9_.-]{1,64}/#) != nil && declarable($0.value) }
                }
                return ["const", "enum", "default", "examples"].contains(key) || declarable(value)
            }
        default:
            return true
        }
    }

    private var resources: ThreadMCPResources {
        let sources = sessions.values.sorted { $0.name < $1.name }.compactMap { session -> ThreadMCPResources.Source? in
            guard session.hasResources, session.failure == nil, let connection = session.connection,
                  ["direct", "deferred", "codemode"].contains(session.exposure) else { return nil }
            return .init(name: session.name, revision: session.revision, exposure: session.exposure, connection: connection)
        }
        return ThreadMCPResources(sources: sources, requiresServer: environment[LoopScopeExtension.environmentKey] != nil)
    }

    private func token(_ provider: String) async throws -> String {
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                credentials[id] = continuation
                send(["credential": .string(id), "provider": .string(provider)])
            }
        } onCancel: {
            Task { @MainActor in self.credentials.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    private func receive(_ message: JSONValue) {
        if case .object(let entries) = message["registrations"], let data = try? JSONEncoder().encode(entries),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            registrations = config
            if watcher == nil {
                // The SDK resolves launch overrides and ancestor trust once for this session.
                projectTrusted = message["projectTrusted"] == .bool(true)
                watch()
            }
            refresh()
            return
        }
        if let id = message["credential"]?.stringValue, let continuation = credentials.removeValue(forKey: id) {
            if let token = message["token"]?.stringValue, !token.isEmpty { continuation.resume(returning: token) }
            // pi also answers with no token when it can't refresh one, as when offline, so this is retried.
            else { continuation.resume(throwing: LoopMCP.Failure(NativeMCP.needsSignIn.description)) }
            return
        }
        if let id = message["cancel"]?.countValue { calls[id]?.task.cancel(); return }
        guard let id = message["id"]?.countValue, let revision = message["revision"]?.stringValue, calls[id] == nil else { return }
        let task = Task {
            defer { calls[id] = nil }
            do {
                guard let name = message["name"]?.stringValue, case .object(let args) = message["arguments"] else {
                    throw LoopMCP.Failure("Invalid MCP tool request.")
                }
                if revision.hasPrefix("resources:"), resources.revision == revision {
                    let result = try await resources.call(name, arguments: args)
                    guard resources.revision == revision else { throw CancellationError() }
                    send(["id": .number(Double(id)), "result": result])
                    return
                }
                guard let session = sessions.values.first(where: { $0.revision == revision }), let connection = session.connection,
                      let tool = session.tools.first(where: { $0["name"] == message["name"] }), let original = tool["original"]?.stringValue
                else { throw LoopMCP.Failure("MCP tool unavailable. Search again.") }
                if let scope = KestrelMCP.loopScope(environment[LoopScopeExtension.environmentKey]),
                   !scope.writes(environment["SHEPHERD_LOOP_STEP"]?.split(separator: ":").last.map(String.init)),
                   let name = tool["name"]?.stringValue {
                    let rules = scope.readOnly
                    let patterns = rules["writes"] as? [String] ?? []
                    if Self.writes(tool, patterns: patterns) { throw LoopMCP.Failure((rules["reason"] as? String ?? "Write refused.").replacingOccurrences(of: "{tool}", with: name)) }
                }
                let params: [String: JSONValue] = ["name": .string(original), "arguments": .object(args)]
                let data = try await connection.request(method: "tools/call", params: JSONEncoder().encode(params))
                try Task.checkCancellation()
                send(["id": .number(Double(id)), "result": try JSONDecoder().decode(JSONValue.self, from: data)])
            } catch { send(["id": .number(Double(id)), "error": .string(Self.reason(error))]) }
        }
        calls[id] = (revision, task)
    }

    private static func reason(_ error: Error) -> String {
        (error as? LoopMCP.Failure)?.description ?? "The MCP server didn't answer."
    }

    private func publish() {
        let rows = sessions.values.sorted { $0.name < $1.name }
        let resourceTools = resources
        for call in calls.values where call.revision.hasPrefix("resources:") && call.revision != resourceTools.revision { call.task.cancel() }
        var snapshot: [String: JSONValue] = ["servers": .array(rows.map(\.row))]
        snapshot["resources"] = resourceTools.row
        send(snapshot)
    }

    private func send(_ message: [String: JSONValue]) {
        guard var data = try? JSONEncoder().encode(message) else { return }
        data.append(10)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
}
