import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol

/// An update can retire the app while Codex is still running, even before host handoff. A fresh
/// --tool-hook (or reconnecting tool server) checks the adapter by audit token, but Security also
/// needs a path to its running executable and the signed Info.plist. Keep the inode reachable until
/// the adapter exits. Nothing launches from this directory. Both peers still use LocalPeer as usual.
private struct AdapterIdentity {
    private let root: URL
    private let binary: URL
    private let contents: URL?

    init?(_ executable: URL) {
        // A read-only or different volume may not permit a hard link. Leave ordinary verification
        // and the host's safe idle refresh in place there. A failed check still blocks the call.
        var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent(".shepherd-XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { return nil }
        root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        let parent = executable.deletingLastPathComponent()
        let bundled = parent.lastPathComponent == "MacOS" && parent.deletingLastPathComponent().lastPathComponent == "Contents"
        contents = bundled ? root.appendingPathComponent("Adapter.app/Contents") : nil
        binary = (contents?.appendingPathComponent("MacOS") ?? root).appendingPathComponent(executable.lastPathComponent)
        do {
            if let contents {
                try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
                let info = parent.deletingLastPathComponent().appendingPathComponent("Info.plist")
                try Data(contentsOf: info).write(to: contents.appendingPathComponent("Info.plist"), options: .withoutOverwriting)
            }
            guard link(executable.path, binary.path) == 0 else { remove(); return nil }
        } catch {
            remove()
            return nil
        }
    }

    func remove() {
        unlink(binary.path)
        if let contents {
            unlink(contents.appendingPathComponent("Info.plist").path)
            rmdir(binary.deletingLastPathComponent().path)
            rmdir(contents.path)
            rmdir(contents.deletingLastPathComponent().path)
        }
        rmdir(root.path)
    }
}

/// Stdio boundary for `Shepherd --codex-rpc`. Only this process speaks both protocols: the host's RPC on its own
/// pipes, and `codex app-server`'s (one JSON object a line) on a child's.
public enum CodexAdapter {
    public static func runManaged() throws {
        try run(environment: ProcessInfo.processInfo.environment)
    }

    static func run(environment: [String: String], cwd: String = FileManager.default.currentDirectoryPath,
                    input: FileHandle = .standardInput, output: FileHandle = .standardOutput,
                    verify: (URL) throws -> Void = { try CodexInstallation.verify($0) },
                    makeChannel: @escaping () throws -> MuseToolChannel = { try MuseToolChannel() },
                    hookExecutable: URL? = Bundle.main.executableURL) throws {
        do {
            // A helper's calls run no hooks, as pi's subagents' don't.
            let hooks = try environment["SHEPHERD_CODEX_CHILD_DIR"] == nil ? ToolHookChannel() : nil
            defer { hooks?.cleanup() }
            let identity = hooks == nil ? nil : hookExecutable.flatMap { AdapterIdentity($0) }
            defer { identity?.remove() }
            let configuration = try CodexConfiguration(environment: environment, cwd: cwd,
                                                       hookCommand: hookExecutable.flatMap { hooks?.command($0) })
            try configuration.checkBinary(verify)
            try configuration.writeShellStartup()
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
                try pump(bridge, hooks: hooks, input: input, output: fromServer.fileHandleForReading, parent: process.processIdentifier,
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
        guard tree.hasLiveDescendants else { return }
        tree.signalDescendants(SIGTERM)
        let limit = Date(timeIntervalSinceNow: 1)
        while tree.hasLiveDescendants {
            guard Date() < limit else { return tree.signalDescendants(SIGKILL) }
            usleep(20_000)
        }
    }

    /// Own the translator on one thread, including while a question waits on a person; `poll` also wakes it for a
    /// request's time limit.
    private static func pump(_ bridge: CodexBridge, hooks: ToolHookChannel?, input: FileHandle, output: FileHandle, parent: pid_t,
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
            let hookIndex = fds.count
            fds += hooks?.descriptors ?? []
            var descriptors = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            if let hooks {
                for i in hookIndex..<descriptors.count { descriptors[i].events = hooks.events(for: descriptors[i].fd) }
            }
            var wait = bridge.deadline.map { Int32(max(0, min(3_600, $0.timeIntervalSinceNow) * 1000).rounded(.up)) } ?? -1
            if running { wait = wait < 0 ? 1000 : min(wait, 1000) }
            let count = poll(&descriptors, nfds_t(fds.count), wait)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw CodexFailure(.exited) }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                if i >= hookIndex {
                    try hooks?.service(descriptors[i].fd, parent: parent, receive: { key, input in
                        try bridge.toolHook(key, input) { hooks?.answer(key, $0) }
                    }, closed: bridge.dropToolHook)
                    continue
                }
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
                        if i == 1 { return try bridge.receiveServerLine(line) }
                        guard let frame = (try? JSONSerialization.jsonObject(with: line)) as? CodexFrame else {
                            throw CodexFailure(.unreadable)
                        }
                        if i == 0 { try bridge.receiveHost(frame) }
                        else { try channel?.receive(frame, relay: bridge.relay) }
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
        case "serverOverloaded", "internalServerError": return .overloaded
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

    /// The app-servers that only list models or keep the sign-in run no thread, so they send no usage data whatever
    /// Send usage data says.
    static let serviceArguments = arguments + ["-c", "analytics.enabled=false"]

    static let optionsKey = "SHEPHERD_CODEX_OPTIONS"

    /// What a person changed on Settings ▸ Codex, as the adapter is handed it; nil when nothing is.
    static func optionsValue(_ values: HarnessSettings.Values) -> String? {
        let changed = Dictionary(uniqueKeysWithValues: HarnessSettings.settings(of: "codex")
            .filter { $0.value(in: values) != $0.defaultValue }.map { ($0.option, $0.value(in: values)) })
        guard !changed.isEmpty, let data = try? JSONSerialization.data(withJSONObject: changed, options: .sortedKeys) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Settings ▸ Codex, only what differs from its default.
    let options: HarnessSettings.Values
    /// `arguments`, and this thread's marks for the commands Codex runs.
    let launchArguments: [String]
    /// What Codex runs before and after each tool (`ToolHookChannel`); nil for a helper.
    let hookCommand: String?
    /// `CommandEnvironment.shellStartup` for a full-access thread; empty for any other.
    private let commandStartup: [String: String]
    /// Codex 0.174 on blocks a call whose hook leaves without an answer (`onFailure`); an older one runs it.
    let blocksFailedHooks: Bool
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
    let requiresFast: Bool
    let seed: URL?
    /// The launch's developer instructions and the list of Shepherd's skills.
    let instructions: String
    let cwd: String
    /// Shepherd's own tools are offered: never to a side chat or a helper.
    let hostTools: Bool
    /// The person's MCP servers (`CodexTools.servers`), by name: none for a side chat or a helper.
    let mcpServers: [String: CodexFrame]
    let skillRoots: [URL]
    /// The list of models the binary ships with (`codex debug models --bundled`: no account, no network). Blocks.
    var bundledModels: () -> Data?

    init(environment: [String: String], cwd: String, hookCommand: String? = nil) throws {
        guard let binary = environment["SHEPHERD_CODEX_BINARY"], binary.hasPrefix("/"),
              let home = environment["SHEPHERD_CODEX_HOME"], home.hasPrefix("/"),
              let session = environment["SHEPHERD_CODEX_SESSION"], MuseHarness.validID(session) else {
            throw CodexFailure("Incomplete Codex launch configuration.")
        }
        commandStartup = CodexAccess(value: environment["SHEPHERD_CODEX_ACCESS"]) == .full
            ? CommandEnvironment.shellStartup(environment) : [:]
        self.hookCommand = environment["SHEPHERD_CODEX_CHILD_DIR"] == nil ? hookCommand : nil
        var launch = Self.arguments
        // A thread with Shepherd's hooks has the feature on for the whole process, over a config.toml in its home that switches
        // it off: with it off `hooks/list` names nothing, so the others there couldn't be switched off (`threadParams`).
        if self.hookCommand != nil, let off = launch.firstIndex(of: "features.hooks=false") { launch[off] = "features.hooks=true" }
        let chosen = environment[Self.optionsKey].flatMap {
            try? JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        } ?? [:]
        options = ["codex": chosen]
        // Codex reads analytics as it starts, not with a thread.
        let quiet = HarnessSettings.value("codex", HarnessSettings.Option.usageData, in: options) == HarnessSetting.off
        launchArguments = launch + (quiet ? ["-c", "analytics.enabled=false"] : []) + Self.commandMarks(environment)
        let version = environment["SHEPHERD_CODEX_VERSION"].flatMap(HarnessRelease.versionNumbers) ?? []
        blocksFailedHooks = !version.lexicographicallyPrecedes([0, 174, 0])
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
        requiresFast = environment["SHEPHERD_CODEX_REQUIRE_FAST"] == "1"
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
        let plain = CodexHarness.processEnvironment(inherited: environment, loginPath: nil, home: self.home, fullAccess: false)
        bundledModels = { [binary = self.binary, home = self.home] in
            let listed = try? BoundedCommand.run([binary, "debug", "models", "--bundled"], directory: home, environment: plain,
                                                 timeout: 10, outputLimit: 8 << 20)
            return listed.flatMap { $0.status == 0 ? $0.output : nil }
        }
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

    /// Under `never` Codex declines an MCP server's questions itself, so a full-access thread asks to be asked: those
    /// reach the person, and what it would have run unasked the adapter approves. A helper has nobody to ask.
    var approvalPolicy: Any {
        if access == .restricted && !helper { return "on-request" }
        // Nobody to ask for a helper, and a read-only thread is refused anything broader.
        if access != .full || helper { return "never" }
        // `rules: false`: a command one of the person's rules says to ask about stays refused, as under `never`.
        return ["granular": ["sandbox_approval": true, "rules": false, "mcp_elicitations": true]]
    }

    /// Whether `echoed`, what Codex says of a thread, is what was asked: every switch asked for, as asked.
    func approvalPolicyIs(_ echoed: Any?) -> Bool {
        guard let asked = (approvalPolicy as? [String: [String: Bool]])?["granular"] else {
            return echoed as? String == approvalPolicy as? String
        }
        guard let granular = (echoed as? [String: Any])?["granular"] as? [String: Any] else { return false }
        return asked.allSatisfy { granular[$0.key] as? Bool == $0.value }
    }

    /// The thread config's keys for what a person changed (Codex's `config.toml` names).
    var chosenConfig: CodexFrame {
        var config = CodexFrame()
        func chosen(_ option: String) -> String? {
            let value = HarnessSettings.value("codex", option, in: options)
            return value == HarnessSetting.unset ? nil : value
        }
        config["model_verbosity"] = chosen(HarnessSettings.Option.answerStyle)
        config["model_reasoning_summary"] = chosen(HarnessSettings.Option.thinkingSummaries)
        config["web_search"] = chosen(HarnessSettings.Option.webAccess)
        if let share = chosen(HarnessSettings.Option.compactAt).flatMap(Int.init), let window = modelWindow() {
            config["model_auto_compact_token_limit"] = window * share / 100
        }
        return config
    }

    /// Codex's memories: the person's choice, never in a side chat or a helper.
    var memory: Bool {
        !helper && access != .readOnly && HarnessSettings.value("codex", HarnessSettings.Option.memory, in: options) == HarnessSetting.on
    }

    /// The thread's model's window from the list Codex keeps in Shepherd's home, else from the one its binary ships with:
    /// an older Codex keeps none for an API key sign-in. Nil leaves Codex's own limit.
    private func modelWindow() -> Int? {
        guard let model else { return nil }
        return Self.window(of: model, in: try? Data(contentsOf: home.appendingPathComponent("models_cache.json")))
            ?? Self.window(of: model, in: bundledModels())
    }

    private static func window(of model: String, in catalog: Data?) -> Int? {
        guard let data = catalog,
              let list = (try? JSONSerialization.jsonObject(with: data) as? CodexFrame)?["models"] as? [CodexFrame],
              let entry = list.first(where: { $0["slug"] as? String == model }) else { return nil }
        let window = entry["context_window"] as? Int ?? entry["max_context_window"] as? Int
        return window.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The binary the host checked, still there and still OpenAI's.
    func checkBinary(_ verify: (URL) throws -> Void) throws {
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw CodexFailure("The installed Codex has changed. Retry the thread.") }
        do { try verify(URL(fileURLWithPath: binary)) }
        catch { throw CodexFailure(CodexInstallation.Status.unsigned.reason ?? "") }
    }

    /// Codex's own environment, which its commands inherit: the allowlist and its home, nothing of Shepherd's.
    func childEnvironment(_ environment: [String: String]) -> [String: String] {
        var environment = CodexHarness.processEnvironment(inherited: environment, loginPath: nil, home: home, fullAccess: access == .full)
        environment.merge(commandStartup) { $1 }
        environment["ZDOTDIR"] = shellStartup?.path
        return environment
    }

    /// With tool hooks, a folder of Codex's own whose `.zshenv` keeps the person's startup files away from a hook; else
    /// a full-access thread's `CommandEnvironment` one, which holds the same file. (`bash -c`, the other shell Codex picks,
    /// reads none.)
    var shellStartup: URL? {
        if hookCommand != nil { return home.appendingPathComponent("zsh", isDirectory: true) }
        return commandStartup["ZDOTDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static var shellStartupFile: String { CommandEnvironment.zshenv }

    func writeShellStartup() throws {
        // The host wrote the folder of a thread with no hooks.
        guard hookCommand != nil, let folder = shellStartup else { return }
        let file = folder.appendingPathComponent(".zshenv")
        if (try? String(contentsOf: file, encoding: .utf8)) == Self.shellStartupFile { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(Self.shellStartupFile.utf8).write(to: file, options: .atomic)
        } catch {
            throw CodexFailure("Couldn't prepare the shell for Codex's hooks. Retry the thread.")
        }
    }
}
