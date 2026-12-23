import Darwin
import Foundation
import ShepherdCore

/// Stdio boundary for `Shepherd --codex-rpc`. Only this process speaks both protocols: the host's RPC on its own
/// pipes, and `codex app-server`'s (one JSON object a line) on a child's.
public enum CodexAdapter {
    public static func runManaged() throws {
        try run(environment: ProcessInfo.processInfo.environment)
    }

    static func run(environment: [String: String], cwd: String = FileManager.default.currentDirectoryPath,
                    input: FileHandle = .standardInput, output: FileHandle = .standardOutput,
                    verify: (URL) throws -> Void = { try CodexInstallation.verify($0) },
                    makeChannel: @escaping () throws -> MuseToolChannel = { try MuseToolChannel() }) throws {
        do {
            let configuration = try CodexConfiguration(environment: environment, cwd: cwd)
            try configuration.checkBinary(verify)
            let process = Process(), toServer = Pipe(), fromServer = Pipe()
            process.executableURL = URL(fileURLWithPath: configuration.binary)
            process.arguments = configuration.launchArguments
            process.currentDirectoryURL = URL(fileURLWithPath: configuration.cwd, isDirectory: true)
            process.standardInput = toServer
            process.standardOutput = fromServer
            process.standardError = FileHandle.nullDevice
            process.environment = configuration.childEnvironment(environment)
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            let bridge = try CodexBridge(configuration: configuration,
                                         host: { try AdapterLines.write($0, to: output) },
                                         server: { try AdapterLines.write($0, to: toServer.fileHandleForWriting) },
                                         makeChannel: makeChannel)
            signal(SIGPIPE, SIG_IGN)
            try process.run()
            let tree = OwnedProcessTree(root: process.processIdentifier)
            defer {
                tree.capture()
                bridge.interruptForShutdown()
                try? toServer.fileHandleForWriting.close()
                stop(process, exited: exited)
                end(tree)
            }
            do {
                try bridge.initialize()
                try pump(bridge, input: input, output: fromServer.fileHandleForReading, parent: process.processIdentifier,
                         tree: tree)
            } catch {
                // A turn cut off says why before the adapter goes.
                try? bridge.disconnected(failure(error).message)
                throw error
            }
        } catch {
            // Never print a frame, environment, or child diagnostics (MCP headers can contain secrets).
            throw failure(error)
        }
    }

    private static func failure(_ error: any Error) -> CodexFailure {
        // The tool channel is Muse Code's, and so are its words.
        error as? CodexFailure ?? CodexFailure((error as? MuseFailure)?.message ?? "Could not communicate with Codex.")
    }

    /// Only our own child: a moment to leave once its input closed, then asked, then killed.
    private static func stop(_ process: Process, exited: DispatchSemaphore) {
        if exited.wait(timeout: .now() + 2) == .success { return }
        process.terminate()
        if exited.wait(timeout: .now() + 1) == .success { return }
        kill(process.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + 1)
    }

    /// What codex left running: it can end, or crash, before the commands it started, each in a group of its own.
    private static func end(_ tree: OwnedProcessTree) {
        guard tree.hasLiving else { return }
        tree.signalDescendants(SIGTERM)
        let limit = Date(timeIntervalSinceNow: 1)
        while tree.hasLiving {
            guard Date() < limit else { return tree.signalDescendants(SIGKILL) }
            usleep(20_000)
        }
    }

    /// Own the translator on one thread, including while a question waits on a person; `poll` also wakes it for a
    /// request's time limit.
    private static func pump(_ bridge: CodexBridge, input: FileHandle, output: FileHandle, parent: pid_t,
                             tree: OwnedProcessTree) throws {
        // Skill changes are told on the same loop, never interleaved with another write.
        let changes = Pipe()
        let queue = DispatchQueue(label: "shepherd.codex.skills")
        let watcher = FleetWatcher(queue: queue) { try? changes.fileHandleForWriting.write(contentsOf: Data([1])) }
        let roots = bridge.configuration.skillRoots.filter { FileManager.default.fileExists(atPath: $0.path) }
        queue.sync { watcher.watch(trees: roots) }
        defer { queue.sync { watcher.stop() } }
        var buffers = [AdapterLines(), AdapterLines(), AdapterLines()]
        var bytes = [UInt8](repeating: 0, count: 65536)
        // A crash leaves nothing to find a command's processes by, so they are noted as it starts and while it runs.
        var captured = Date.distantPast
        func capture() {
            tree.forgetExited()
            tree.capture()
            captured = Date()
        }
        bridge.commandStarted = capture
        defer { bridge.commandStarted = {} }
        while true {
            let running = bridge.calls.contains { $0.name == "bash" }
            if running, Date().timeIntervalSince(captured) >= 1 { capture() }
            let channel = bridge.channel
            var fds = [input.fileDescriptor, output.fileDescriptor, changes.fileHandleForReading.fileDescriptor]
            if let channel { fds.append(channel.descriptor) }
            var descriptors = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            var wait = bridge.deadline.map { Int32(max(0, min(3_600, $0.timeIntervalSinceNow) * 1000).rounded(.up)) } ?? -1
            if running { wait = wait < 0 ? 1000 : min(wait, 1000) }
            let count = poll(&descriptors, nfds_t(fds.count), wait)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw CodexFailure(.exited) }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                if i == 2 {
                    if read(descriptors[i].fd, &bytes, bytes.count) > 0 { try bridge.host(["type": "skills_changed"]) }
                    continue
                }
                // The tool channel: index 2 of the line buffers.
                let source = i == 3 ? 2 : i
                if i == 3 {
                    guard let channel, channel === bridge.channel else { continue }
                    if channel.acceptIfListening(parent: parent) { buffers[source] = AdapterLines(); continue }
                }
                let n = read(descriptors[i].fd, &bytes, bytes.count)
                if n == -1 && errno == EINTR { continue }
                if i == 3, n <= 0 {
                    channel?.disconnect()
                    try bridge.relay.cancelAll()
                    continue
                }
                guard n > 0 else {
                    // The host closed the thread; Codex closing first is a failure.
                    if i == 0 { return }
                    throw CodexFailure(.exited)
                }
                do {
                    try buffers[source].take(bytes.prefix(n)) { line in
                        guard let frame = (try? JSONSerialization.jsonObject(with: line)) as? CodexFrame else {
                            throw CodexFailure(.unreadable)
                        }
                        switch i {
                        case 0: try bridge.receiveHost(frame)
                        case 1: try bridge.receiveServer(frame)
                        default: try channel?.receive(frame, relay: bridge.relay)
                        }
                    }
                } catch is AdapterLines.TooLong {
                    throw CodexFailure(.unreadable)
                }
            }
            try bridge.tick()
        }
    }
}

typealias CodexFrame = [String: Any]

/// Why a thread or a turn could not go on, as one sentence a person reads. Never Codex's own words.
enum CodexProblem: Sendable {
    case signedOut, usageLimit, rateLimit, contextFull, overloaded, network, incompatible, exited, unreadable, timedOut,
         inputTooLarge, other

    var message: String {
        switch self {
        case .signedOut: "Sign in to Codex in Shepherd Settings, then retry."
        case .usageLimit: "Codex reached your usage limit. Try again when it resets."
        case .rateLimit: "Codex is being rate limited. Try again shortly."
        case .contextFull: "Codex ran out of context. Compact the conversation, then send your message again."
        case .overloaded: "Codex is busy. Try again shortly."
        case .network: "Codex lost its connection to OpenAI. Check the network, then send your message again."
        case .incompatible: "This version of Codex doesn't work with Shepherd. Update Codex, then try again."
        case .exited: "Codex stopped unexpectedly. Retry to resume the conversation."
        case .unreadable: "Codex sent a response Shepherd couldn't read. Retry to resume the conversation."
        case .timedOut: "Codex didn't respond in time. Retry to resume the conversation."
        case .inputTooLarge: "The message is too long for Codex. Shorten it or remove an attachment."
        case .other: "Codex couldn't finish the request. Try again, or check your account in Settings."
        }
    }

    /// From `codexErrorInfo`: a name, or one name holding the HTTP status. Nil when it says nothing.
    static func of(info: Any?) -> CodexProblem? {
        let detail = info as? CodexFrame
        guard let name = info as? String ?? detail?.keys.first else { return nil }
        switch (detail?[name] as? CodexFrame)?["httpStatusCode"] as? Int {
        case 401?: return .signedOut
        case 429?: return .rateLimit
        default: break
        }
        switch name {
        case "unauthorized": return .signedOut
        case "usageLimitExceeded", "sessionBudgetExceeded": return .usageLimit
        case "rateLimitExceeded": return .rateLimit
        case "contextWindowExceeded": return .contextFull
        case "serverOverloaded": return .overloaded
        case "httpConnectionFailed", "responseStreamConnectionFailed", "responseStreamDisconnected",
             "responseTooManyFailedAttempts": return .network
        default: return .other
        }
    }
}

/// A JSON-RPC error. `detail` is matched, never shown or logged.
struct CodexError {
    let code: Int
    let detail: String
    let info: Any?
    let inputTooLarge: Bool

    init(_ error: CodexFrame) {
        code = error["code"] as? Int ?? 0
        detail = error["message"] as? String ?? ""
        let data = error["data"] as? CodexFrame
        info = data?["codexErrorInfo"]
        inputTooLarge = data?["input_error_code"] as? String == "input_too_large"
    }

    var problem: CodexProblem {
        if inputTooLarge { return .inputTooLarge }
        if code == -32001 { return .overloaded }
        if code == -32601 { return .incompatible }
        return CodexProblem.of(info: info) ?? .other
    }
}

struct CodexFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    init(_ problem: CodexProblem) { message = problem.message }
    var errorDescription: String? { message }
}

struct CodexConfiguration {
    /// What Shepherd does itself, or doesn't offer.
    static let featuresOff = ["multi_agent", "multi_agent_v2", "hooks", "apps", "plugins", "goals", "browser_use", "computer_use",
                              "in_app_browser", "tool_suggest", "skill_mcp_dependency_install"]

    /// Every `codex app-server` Shepherd starts. Codex keeps its sign-in and its MCP servers' in its home, never the
    /// Keychain, where the person's own Codex has theirs. The features are off for the process too: with plugins on it
    /// starts downloading OpenAI's as it launches. Only Shepherd updates its copy (`HarnessInstaller`).
    static let arguments: [String] = {
        let settings = ["cli_auth_credentials_store=\"file\"", "mcp_oauth_credentials_store=\"file\"", "check_for_update_on_startup=false"]
            + featuresOff.map { "features.\($0)=false" }
        return ["app-server"] + settings.flatMap { ["-c", $0] }
    }()

    /// `arguments`, and this thread's marks for the commands Codex runs.
    let launchArguments: [String]
    let binary: String
    let home: URL
    /// Where this thread's transcript and binding live: a helper's own folder.
    let historyHome: URL
    let session: String
    let access: CodexAccess
    /// A native helper: never asks, because the host stops a helper at its first question.
    let helper: Bool
    let model: String?
    let thinking: String?
    let serviceTier: ServiceTier
    let seed: URL?
    /// The launch's developer instructions and the list of Shepherd's skills.
    let instructions: String
    let cwd: String
    /// Shepherd's own tools are offered: never to a side chat or a helper.
    let hostTools: Bool
    /// The person's MCP servers (`CodexTools.servers`), by name: none for a side chat or a helper.
    let mcpServers: [String: CodexFrame]
    let skillRoots: [URL]

    init(environment: [String: String], cwd: String) throws {
        guard let binary = environment["SHEPHERD_CODEX_BINARY"], binary.hasPrefix("/"),
              let home = environment["SHEPHERD_CODEX_HOME"], home.hasPrefix("/"),
              let session = environment["SHEPHERD_CODEX_SESSION"], MuseHarness.validID(session) else {
            throw CodexFailure("Incomplete Codex launch configuration.")
        }
        launchArguments = Self.arguments + Self.commandMarks(environment)
        self.binary = binary
        self.home = URL(fileURLWithPath: home, isDirectory: true)
        let child = environment["SHEPHERD_CODEX_CHILD_DIR"]
        historyHome = child.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? self.home
        helper = child != nil
        let asked = CodexAccess(value: environment["SHEPHERD_CODEX_ACCESS"])
        access = child != nil && asked == .full ? .restricted : asked
        self.session = session
        self.cwd = cwd
        model = environment["SHEPHERD_CODEX_MODEL"].flatMap { $0.isEmpty ? nil : $0 }
        thinking = environment["SHEPHERD_CODEX_THINKING"]
        serviceTier = environment["SHEPHERD_CODEX_SERVICE_TIER"].flatMap(ServiceTier.init(rawValue:)) ?? .standard
        seed = environment["SHEPHERD_CODEX_SEED"].map { URL(fileURLWithPath: $0) }
        let shared = child == nil && access != .readOnly
        hostTools = shared && environment[KestrelLaunch.hostToolsKey] == "1"
        if shared, let json = environment["SHEPHERD_CODEX_MCP"] {
            guard let servers = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: CodexFrame] else {
                throw CodexFailure("Invalid Codex MCP configuration.")
            }
            mcpServers = servers.filter { $0.key.lowercased() != "shepherd" }
        } else {
            mcpServers = [:]
        }
        if child == nil, let json = environment["SHEPHERD_CODEX_SKILLS"] {
            skillRoots = try JSONDecoder().decode([String].self, from: Data(json.utf8))
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
        } else {
            skillRoots = []
        }
        var instructions = try environment["SHEPHERD_CODEX_INSTRUCTIONS"].map { try String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        let automatic = MuseSkills(skillRoots).automatic
        if !automatic.isEmpty {
            instructions = [instructions, "For matching tasks, read these Shepherd SKILL.md files:\n" + automatic]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        self.instructions = instructions
    }

    /// What `ThreadProcessSweep` knows a thread's commands by, set for Codex's commands alone: codex and the MCP servers it
    /// starts get neither. A helper's commands carry its attempt, another thread's a scope of this launch.
    private static func commandMarks(_ environment: [String: String]) -> [String] {
        // The values go into TOML strings.
        guard let thread = environment[ThreadProcessSweep.threadKey], MuseHarness.validID(thread) else { return [] }
        let scope = environment[ThreadProcessSweep.bashKey].flatMap { MuseHarness.validID($0) ? $0 : nil }
            ?? UUID().uuidString.lowercased()
        return ["-c", "shell_environment_policy.set={\(ThreadProcessSweep.threadKey)=\"\(thread)\",\(ThreadProcessSweep.bashKey)=\"\(scope)\"}"]
    }

    var sandbox: String {
        switch access {
        case .full: "danger-full-access"
        case .restricted: "workspace-write"
        case .readOnly: "read-only"
        }
    }

    var approvalPolicy: String { access == .restricted && !helper ? "on-request" : "never" }

    /// The binary the host checked, still there and still OpenAI's.
    func checkBinary(_ verify: (URL) throws -> Void) throws {
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw CodexFailure("The installed Codex has changed. Retry the thread.") }
        do { try verify(URL(fileURLWithPath: binary)) }
        catch { throw CodexFailure(CodexInstallation.Status.unsigned.reason ?? "") }
    }

    /// Codex's own environment, which its commands inherit: the allowlist and its home, nothing of Shepherd's.
    func childEnvironment(_ environment: [String: String]) -> [String: String] {
        CodexHarness.processEnvironment(inherited: environment, loginPath: nil, home: home, fullAccess: access == .full)
    }
}
