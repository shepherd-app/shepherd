import Foundation
import Darwin
import ShepherdProtocol

/// Stdio boundary for `Shepherd --muse-rpc`. Only this process speaks both protocols.
/// MSP v1: meta-models/muse-code-sdk/schema/msp/stable/msp.schema.json.
public enum MuseAdapter {
    static func run(environment: [String: String], hookExecutable: URL? = Bundle.main.executableURL) throws {
        let process = Process(), input = Pipe(), output = Pipe()
        do {
            var configuration = try MuseConfiguration(environment: environment)
            // A helper's calls run no hooks, as pi's subagents' don't.
            let hooks = try configuration.isHelper ? nil : ToolHookChannel()
            defer { hooks?.cleanup() }
            if let hooks, let hookExecutable { configuration.hookCommand = hooks.command(hookExecutable) }
            defer { if let config = configuration.skillConfig { try? FileManager.default.removeItem(at: config) } }
            process.executableURL = URL(fileURLWithPath: configuration.binary)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.environment = configuration.childEnvironment(environment)
            let bridge = try MuseBridge(configuration: configuration,
                                        host: { try AdapterLines.write($0, to: .standardOutput) },
                                        server: { try AdapterLines.write($0, to: input.fileHandleForWriting) })
            process.arguments = bridge.configuration.arguments
            try process.run()
            defer {
                try? input.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
            }
            signal(SIGPIPE, SIG_IGN)
            try bridge.initialize()
            try pump(bridge, hooks: hooks, output: output.fileHandleForReading, parent: process.processIdentifier)
        } catch {
            // Never print a frame, environment, or child diagnostics (MCP headers can contain secrets).
            let message = (error as? MuseFailure)?.message ?? "Could not communicate with Muse Code."
            throw MuseFailure(message)
        }
    }

    /// Own the translator on one thread, including while a prompt waits for human input.
    private static func pump(_ bridge: MuseBridge, hooks: ToolHookChannel?, output: FileHandle, parent: pid_t) throws {
        // Deliver changes on the same poll loop as MSP events, never interleave stdout writes.
        let changes = Pipe()
        let queue = DispatchQueue(label: "shepherd.muse.skills")
        let watcher = FleetWatcher(queue: queue) { try? changes.fileHandleForWriting.write(contentsOf: Data([1])) }
        let roots = bridge.configuration.skillRoots.filter { FileManager.default.fileExists(atPath: $0.path) }
        queue.sync { watcher.watch(trees: roots) }
        defer { queue.sync { watcher.stop() } }
        var buffers = [AdapterLines(), AdapterLines(), AdapterLines()]
        var bytes = [UInt8](repeating: 0, count: 65536)
        defer { try? bridge.disconnected() }
        while true {
            let channel = bridge.channel
            var fds = [STDIN_FILENO, output.fileDescriptor]
            if let channel { fds.append(channel.descriptor) }
            let skillsIndex = fds.count
            fds.append(changes.fileHandleForReading.fileDescriptor)
            let hookIndex = fds.count
            fds += hooks?.descriptors ?? []
            var descriptors = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            if let hooks {
                for i in hookIndex..<descriptors.count { descriptors[i].events = hooks.events(for: descriptors[i].fd) }
            }
            let wait = bridge.deadline.map { Int32(max(0, min(3_600, $0.timeIntervalSinceNow) * 1000).rounded(.up)) } ?? -1
            let count = poll(&descriptors, nfds_t(fds.count), wait)
            if count == -1 && errno == EINTR { continue }
            try bridge.tick()
            guard count >= 0 else { throw MuseFailure("Muse Code disconnected.") }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                if i >= hookIndex {
                    try hooks?.service(descriptors[i].fd, parent: parent, receive: { key, input in
                        try bridge.toolHook(key, input) { hooks?.answer(key, $0) }
                    }, closed: bridge.dropToolHook)
                    continue
                }
                if i == skillsIndex {
                    if read(descriptors[i].fd, &bytes, bytes.count) > 0 { try bridge.host(["type": "skills_changed"]) }
                    continue
                }
                if i == 2 {
                    guard let channel, channel === bridge.channel else { continue }
                    if channel.acceptIfListening(parent: parent) { buffers[i] = AdapterLines(); continue }
                }
                let n = read(descriptors[i].fd, &bytes, bytes.count)
                if n == -1 && errno == EINTR { continue }
                if i == 2, n <= 0 {
                    channel?.disconnect()
                    try bridge.relay.cancelAll()
                    continue
                }
                guard n > 0 else {
                    if i == 0 { return }
                    throw MuseFailure("Muse Code disconnected. Retry to resume the session.")
                }
                do {
                    try buffers[i].take(bytes.prefix(n)) { line in
                        guard let frame = try JSONSerialization.jsonObject(with: line) as? MuseFrame else {
                            throw MuseFailure("Invalid Muse Code response.")
                        }
                        switch i {
                        case 0: try bridge.receiveHost(frame)
                        case 1: try bridge.receiveServer(frame)
                        default: try channel?.receive(frame, relay: bridge.relay)
                        }
                    }
                } catch is AdapterLines.TooLong {
                    throw MuseFailure("Muse Code response too large.")
                }
            }
        }
    }
}

typealias MuseFrame = [String: Any]

struct MuseFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct MuseConfiguration {
    let binary: String
    let home: URL
    let historyHome: URL
    let readOnly: Bool
    /// Whether Shepherd's tools and the thread's MCP servers are given: a thread's, until `withholdTools`.
    private(set) var hostTools: Bool
    /// Why `withholdTools` took them.
    private(set) var withheld: String?
    private let shepherdSubagents: Bool
    let fullAccess: Bool
    /// Ask before acting made this thread ask: it asks the person, where other restricted work has a model review it.
    let asksPerson: Bool
    private let contributes: Bool
    private let webOff: Bool
    private let usageOff: Bool
    let session: String
    let model: String
    let thinking: String?
    let seed: URL?
    private(set) var config: MuseFrame
    let cwd: String
    let subscription: Bool
    let verifySubscription: Bool
    let skillRoots: [URL]
    let skillConfig: URL?

    /// Set by `ChildLauncher` alone.
    static let helperAccessKey = "SHEPHERD_MUSE_CHILD_FULL_ACCESS"

    private static let shareKey = "SHEPHERD_MUSE_SHARE", webKey = "SHEPHERD_MUSE_WEB_OFF",
        usageKey = "SHEPHERD_MUSE_USAGE_OFF", askKey = "SHEPHERD_MUSE_ASK"

    /// What the adapter is handed for Settings ▸ Muse Code: only what differs from today.
    static func optionEnvironment(_ values: HarnessSettings.Values, asks: Bool) -> [String: String] {
        func value(_ option: String) -> String { HarnessSettings.value("muse", option, in: values) }
        var env: [String: String] = [:]
        if value(HarnessSettings.Option.shareForTraining) == HarnessSetting.on { env[shareKey] = "1" }
        if value(HarnessSettings.Option.webAccess) == HarnessSetting.off { env[webKey] = "1" }
        if value(HarnessSettings.Option.usageData) == HarnessSetting.off { env[usageKey] = "1" }
        if asks { env[askKey] = "1" }
        return env
    }

    /// Sharing for training is said on every start of `muse serve`, off unless the person turned it on.
    static func contributorArguments(_ on: Bool) -> [String] { ["--contributor-mode", on ? "on" : "off"] }

    var arguments: [String] {
        var arguments = ["serve"]
        if readOnly { arguments += ["--disable-shell", "--disable-write"] }
        // Muse starts no MCP server, a session's own included, in a folder it isn't told to trust, and reports nothing.
        if hostTools { arguments.append("--trust-workspace") }
        arguments += Self.contributorArguments(contributes)
        if webOff { arguments += ["-c", #"tools.web_search.mode="off""#] }
        if usageOff { arguments += ["-c", "telemetry.enabled=false"] }
        // Shepherd's own, in place of any the person's Muse settings name. A repo's stay out (`privateFolder`).
        if let hookCommand {
            let settings = ToolHookHarness.muse.settings(hookCommand)
            let data = (try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            arguments += ["-c", "hooks=" + String(decoding: data, as: UTF8.self)]
        }
        // Its own subagents run where Shepherd can't show or stop them, so a thread with Shepherd's uses those. A helper starts none.
        if shepherdSubagents && (hostTools || isHelper) {
            arguments += ["-c", #"run.subagent_delegation_mode="off""#, "-c", #"run.workflow_trigger_mode="off""#]
        }
        return arguments
    }

    let isHelper: Bool
    /// What Muse Code runs before and after each tool (`ToolHookChannel`); nil for a helper.
    var hookCommand: String?

    mutating func withholdTools(_ why: String) {
        hostTools = false
        config["mcpServers"] = nil
        withheld = why
    }

    mutating func instruct(_ text: String) {
        config["developerPrompt"] = [config["developerPrompt"] as? String, text].compactMap { $0 }.joined(separator: "\n\n")
    }

    init(environment: [String: String], cwd: String = FileManager.default.currentDirectoryPath) throws {
        guard let binary = environment["SHEPHERD_MUSE_BINARY"], binary.hasPrefix("/"),
              let home = environment["SHEPHERD_MUSE_HOME"], home.hasPrefix("/"),
              let session = environment["SHEPHERD_MUSE_SESSION"], !session.isEmpty,
              session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              let model = environment["SHEPHERD_MUSE_MODEL"], !model.isEmpty else {
            throw MuseFailure("Incomplete Muse Code launch configuration.")
        }
        self.binary = binary
        readOnly = environment["SHEPHERD_MUSE_READ_ONLY"] == "1"
        isHelper = environment["SHEPHERD_MUSE_CHILD_DIR"] != nil
        // A helper never takes its parent's own grant, only the one its launcher made for it.
        let grant = isHelper ? Self.helperAccessKey : "SHEPHERD_MUSE_FULL_ACCESS"
        fullAccess = environment[grant] == "1" && !readOnly
        asksPerson = environment[Self.askKey] == "1" && !isHelper && !readOnly && !fullAccess
        contributes = environment[Self.shareKey] == "1"
        webOff = environment[Self.webKey] == "1"
        usageOff = environment[Self.usageKey] == "1"
        self.home = URL(fileURLWithPath: home, isDirectory: true)
        historyHome = environment["SHEPHERD_MUSE_CHILD_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? self.home
        hostTools = !readOnly && environment[KestrelLaunch.hostToolsKey] == "1" && !isHelper
        shepherdSubagents = isHelper || !HostChildren.tools(environment: environment).isEmpty
        self.session = session
        self.model = model
        self.cwd = cwd
        subscription = environment["META_API_KEY"]?.isEmpty != false
        verifySubscription = subscription && environment["SHEPHERD_MUSE_REQUIRE_LOGIN"] == "1"
        thinking = environment["SHEPHERD_MUSE_THINKING"]
        seed = environment["SHEPHERD_MUSE_SEED"].map { URL(fileURLWithPath: $0) }
        var config: MuseFrame = [:]
        if let path = environment["SHEPHERD_MUSE_INSTRUCTIONS"] {
            config["developerPrompt"] = try String(contentsOfFile: path, encoding: .utf8)
        }
        if !readOnly, !isHelper, let json = environment["SHEPHERD_MUSE_MCP"] {
            let value = try JSONSerialization.jsonObject(with: Data(json.utf8))
            var servers = [String: MuseFrame]()
            if let named = value as? [String: MuseFrame] {
                servers = named
            } else if let list = value as? [MuseFrame] {
                for var server in list {
                    guard let name = server.removeValue(forKey: "name") as? String, !name.isEmpty, servers[name] == nil else {
                        throw MuseFailure("Invalid Muse Code MCP server name.")
                    }
                    servers[name] = server
                }
            } else { throw MuseFailure("Invalid Muse Code MCP configuration.") }
            if !servers.isEmpty { config["mcpServers"] = servers }
        }
        if let raw = environment["SHEPHERD_MUSE_SKILLS"], environment["SHEPHERD_MUSE_CHILD_DIR"] == nil {
            skillRoots = try JSONDecoder().decode([String].self, from: Data(raw.utf8)).map { URL(fileURLWithPath: $0, isDirectory: true) }
        } else { skillRoots = [] }
        skillConfig = skillRoots.isEmpty ? nil : self.home.appendingPathComponent("skill-sessions/\(UUID())", isDirectory: true)
        let automatic = MuseSkills(skillRoots).automatic
        if !automatic.isEmpty {
            config["developerPrompt"] = [config["developerPrompt"] as? String,
                "For matching tasks, read these Shepherd SKILL.md files instead of similarly named built-in skills:\n" + automatic]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
        self.config = config
    }

    func childEnvironment(_ environment: [String: String]) -> [String: String] {
        let allowed = ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL", "META_API_KEY",
                       "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "TBH_CREDENTIAL_BACKEND"]
        var result = environment.filter { allowed.contains($0.key) }
        // Only a full-access launch carries the script (`CommandEnvironment`), and with it the agent and proxies.
        let commands = fullAccess ? CommandEnvironment.shellStartup(environment) : [:]
        if !commands.isEmpty {
            result.merge(environment.filter { HarnessConnections.names(fullAccess: true).contains($0.key) }) { $1 }
            result.merge(commands) { $1 }
        }
        // Muse keys subscription login to XDG_CONFIG_HOME. Its documented secondary
        // skill root can point at a private directory without redirecting that login.
        if let skillConfig { result["CODEX_HOME"] = skillConfig.path }
        result["MUSE_HOME"] = home.path
        result["MUSE_SHELL_DROP_META_API_KEY"] = "1"
        return result
    }
}
