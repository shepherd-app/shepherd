import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Shepherd starts the RPC adapter, never a `claude` found on the user's PATH. The adapter
/// owns the MCP endpoint so the host's existing thread/PID check still applies to every call.
public struct ClaudeHarness: AgentHarness {
    static let argument = "--claude-rpc"
    private static let proxy = "--claude-tools"
    private static let models = ["anthropic/sonnet", "anthropic/opus", "anthropic/haiku"]
    private let support: URL
    private let runtimes: HarnessRuntimeStore
    private var home: URL { support.appendingPathComponent("ClaudeCode", isDirectory: true) }
    private var executable: URL? { runtimes.active(id.rawValue)?.appendingPathComponent("claude") }
    public var id: AgentEngine { .claude }
    public var name: String { "Claude Code" }
    var installed: Bool { executable != nil }
    public var note: String { executable?.deletingLastPathComponent().lastPathComponent ?? "Not installed" }

    public init(support: URL = ShepherdPaths.supportDirectory()) {
        self.support = support
        runtimes = HarnessRuntimeStore(root: support.appendingPathComponent("harnesses"))
    }

    public func models() -> ModelListing {
        guard let executable, ClaudeAccount(executable: executable, root: home).isSignedIn() else {
            return ModelListing(models: [], defaultModel: nil)
        }
        let levels = ["low", "medium", "high"]
        return ModelListing(models: Self.models, defaultModel: Self.models.first, withoutThinking: ["anthropic/haiku"],
                            thinkingLevels: ["anthropic/sonnet": levels, "anthropic/opus": levels], withoutImages: [])
    }

    public func check(model: String) throws {
        guard Self.models.contains(model) else {
            throw AgentStartFailure(message: "Choose Sonnet, Opus or Haiku for Claude Code.")
        }
    }

    public func runs(_ config: NewAgentConfig) -> Bool { true }
    public func relaunches(from current: String?, to model: String) -> Bool { current != model }

    // A checkout move does not change the thread's identity. Never use an unchecked wire ID as a path.
    private func directory(_ sessionID: String) -> URL? {
        guard !sessionID.isEmpty, sessionID.utf8.count <= 128,
              sessionID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return home.appendingPathComponent("threads", isDirectory: true).appendingPathComponent(sessionID, isDirectory: true)
    }

    public func transcript(sessionID: String, cwd: String) -> URL? {
        guard let url = directory(sessionID)?.appendingPathComponent("messages.jsonl"),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    /// A fork imports the portable messages once, never the parent's Claude resume ID.
    package func fork(sessionID: String, cwd: String, sessionsRoot: URL) throws -> String? {
        guard let file = transcript(sessionID: sessionID, cwd: cwd) else { return nil }
        let child = UUID().uuidString.lowercased()
        guard try HarnessHistory.appendToPi(transcript: file, sessionID: child, cwd: cwd, sessionsRoot: sessionsRoot, model: nil) > 0 else { return nil }
        return child
    }

    static func skills(in directories: [URL]) -> String {
        var seen = Set<String>(), entries = [String]()
        for root in directories {
            let folders = FileManager.default.fileExists(atPath: root.appendingPathComponent("SKILL.md").path)
                ? [root] : ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            for folder in folders.sorted(by: { $0.path < $1.path }) {
                let manifest = folder.appendingPathComponent("SKILL.md")
                guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { continue }
                let fields = SkillsText.frontmatter(text)
                let name = fields.name ?? folder.lastPathComponent
                guard seen.insert(name).inserted, fields.invocation == .automatic, let detail = fields.description else { continue }
                entries.append("- \(name): \(detail)\n  \(manifest.path)")
            }
        }
        return entries.isEmpty ? "" : "Read the matching Shepherd skill before working on its task:\n" + entries.joined(separator: "\n")
    }

    public func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        guard let executable else { throw AgentStartFailure(message: "Install Claude Code in Settings ▸ Claude Code, then retry.") }
        let model = launch.model ?? Self.models[0]
        try check(model: model)
        let session = agent.effectivePiSessionID
        guard let folder = directory(session), let app = Bundle.main.executablePath else {
            throw AgentStartFailure(message: "Could not start this Claude Code thread.")
        }
        let account = ClaudeAccount(executable: executable, root: home)
        guard account.isSignedIn() else {
            throw AgentStartFailure(message: "Sign in to Claude Code or add an API key in Settings ▸ Claude Code, then retry.")
        }
        // Do not put a key into SessionCommand: that also feeds the host's tool environment.
        var env = try account.isolatedEnvironment()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let coordinator = agent.coordinatorFor != nil, readOnly = agent.sideChatOf != nil
        let instructions = folder.appendingPathComponent("instructions.md")
        var sections = [String]()
        if !coordinator {
            sections.append(KestrelLaunch.instructions(cwd: cwd, instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome))
            sections.append(Self.skills(in: launch.skillDirectories))
            sections.append("Your working directory is \(cwd). Use absolute paths there and cd there for shell commands. The CLI's private starting folder is not the project.")
            if !readOnly {
                sections.append(KestrelLaunch.threadRules)
                sections.append("Shepherd tools have the mcp__shepherd__ prefix. Use them for the thread's terminals, browser, designs and other Shepherd actions when available.")
                if launch.toolEnvironment["SHEPHERD_COMPUTER_USE"] != nil {
                    sections.append("Use the computer use tools to operate Mac apps, not shell commands, AppleScript or scripts.")
                }
            }
        }
        try PiHome.write(Data(sections.joined(separator: "\n\n").utf8), to: instructions, mode: 0o600)
        let tools = coordinator ? "" : readOnly ? "Read,Glob,Grep" : "Read,Glob,Grep,Edit,Write,Bash"
        var args = [app, Self.argument, "--executable", executable.path, "--session", folder.appendingPathComponent("messages.jsonl").path,
                    "--model", String(model.dropFirst("anthropic/".count)), "--instructions", instructions.path,
                    "--workspace", cwd, "--tools", tools]
        if let level = launch.thinking, model != "anthropic/haiku", level != .off {
            args += ["--thinking", level == .minimal ? "low" : level == .max || level == .xhigh ? "high" : level.rawValue]
        }
        if let seed = launch.seedHistory { args += ["--seed-history", seed.path] }
        if !readOnly {
            env.merge(launch.toolEnvironment.filter { $0.key.hasPrefix("SHEPHERD_") }) { $1 }
            env[KestrelLaunch.hostToolsKey] = "1"
            env["SHEPHERD_DEFER_TOOLS"] = nil
            env[HooksExtension.environmentKey] = nil
            env[GoalExtension.environmentKey] = nil
            if launch.threadsStartThreads { env["SHEPHERD_THREADS_START_THREADS"] = "1" }
        }
        env["SHEPHERD_AGENT_ID"] = agent.id.rawValue
        env[SessionServer.harnessSessionKey] = session
        return SessionCommand(argv: args, env: env)
    }

    static let helperTools = ["read": "Read", "edit": "Edit", "write": "Write", "bash": "Bash",
                              "grep": "Grep", "find": "Glob", "ls": "Glob"]

    func helper(_ run: ChildLauncher.Run, instructions: URL, userHome: String) throws -> ChildLauncher.Command {
        guard let executable, let app = Bundle.main.executablePath else { throw AgentStartFailure(message: "Install Claude Code first.") }
        try check(model: run.model)
        let account = ClaudeAccount(executable: executable, root: home)
        var env = try account.isolatedEnvironment()
        guard run.extensions.isEmpty else { throw AgentStartFailure(message: "Claude Code helpers cannot load Pi extensions.") }
        env["SHEPHERD_CHILD"] = "1"
        env[KestrelLaunch.hostToolsKey] = "1"
        env[ThreadProcessSweep.threadKey] = run.ownedThread
        env[ThreadProcessSweep.bashKey] = run.attempt
        let selected = run.tools.filter { Self.helperTools[$0] != nil }
        let native = Set(selected.compactMap { Self.helperTools[$0] }).sorted().joined(separator: ",")
        var prompt = try String(contentsOf: run.dir.appendingPathComponent("prompt.md"), encoding: .utf8)
        if run.inheritProjectContext != false {
            prompt += "\n" + KestrelLaunch.instructions(cwd: run.cwd, instructionsDirectory: instructions, userHome: userHome)
        }
        prompt += "\n" + Self.skills(in: run.skills.map {
            let source = URL(fileURLWithPath: $0)
            return source.lastPathComponent == "SKILL.md" ? source.deletingLastPathComponent() : source
        })
        prompt += "\nWork in \(run.cwd) using absolute paths. Use mcp__shepherd__shepherd_parent_message to ask the parent."
        let path = run.dir.appendingPathComponent("instructions.md")
        try PiHome.write(Data(prompt.utf8), to: path, mode: 0o600)
        var argv = [app, Self.argument, "--executable", executable.path, "--session", ChildLauncher.sessionFile(dir: run.dir, engine: .claude).path,
                    "--model", String(run.model.dropFirst("anthropic/".count)), "--instructions", path.path,
                    "--workspace", run.cwd, "--tools", native, "--helper", selected.joined(separator: ",")]
        if let seed = run.seed { argv += ["--seed-history", seed.path] }
        if run.model != "anthropic/haiku", ["low", "medium", "high"].contains(run.thinking) { argv += ["--thinking", run.thinking] }
        return .init(argv: argv, environment: env)
    }

    public static var requested: Bool {
        let mode = CommandLine.arguments.dropFirst().first
        return mode == argument || mode == proxy
    }

    public static func main() -> Never {
        do {
            var args = Array(CommandLine.arguments.dropFirst(2))
            if CommandLine.arguments[1] == proxy, args.count == 1 {
                try ClaudeToolRelay.proxy(path: args[0])
                exit(0)
            }
            guard let index = args.firstIndex(of: "--session"), index + 1 < args.count,
                  let app = Bundle.main.executablePath else { exit(64) }
            let folder = URL(fileURLWithPath: args[index + 1]).deletingLastPathComponent()
            guard let root = ProcessInfo.processInfo.environment["HOME"],
                  let runtime = args.firstIndex(of: "--executable"), runtime + 1 < args.count else { exit(64) }
            let home = URL(fileURLWithPath: root, isDirectory: true)
            let child = getenv("SHEPHERD_CHILD") != nil
            let parent = child ? home.deletingLastPathComponent().appendingPathComponent("children") : home.appendingPathComponent("threads")
            // Reject duplicate options: the parser must run the exact binary verified
            // by the account, never an alternate command appended to the launch.
            guard args.count.isMultiple(of: 2),
                  Set(stride(from: 0, to: args.count, by: 2).map { args[$0] }).count == args.count / 2,
                  args[runtime + 1] == ClaudeHarness(support: home.deletingLastPathComponent()).executable?.path,
                  folder.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path,
                  args[index + 1] == folder.appendingPathComponent("messages.jsonl").path else { exit(64) }
            let account = ClaudeAccount(executable: URL(fileURLWithPath: args[runtime + 1]), root: home)
            guard chdir(folder.path) == 0 else { exit(72) }
            let config = folder.appendingPathComponent("mcp.json")
            let relay = ProcessInfo.processInfo.environment[KestrelLaunch.hostToolsKey] == "1" ? ClaudeToolRelay.shared : nil
            try relay?.start()
            var servers: [String: Any] = [:]
            if let relay { servers["shepherd"] = ["command": app, "args": [proxy, relay.path]] as [String: Any] }
            try PiHome.write(JSONSerialization.data(withJSONObject: ["mcpServers": servers]), to: config, mode: 0o600)
            args += ["--mcp-config", config.path]
            try ClaudeAdapter.run(arguments: args, account: account)
            relay?.stop()
            exit(0)
        } catch {
            ClaudeToolRelay.shared.stop()
            FileHandle.standardError.write(Data("Claude Code could not start. Check its installation and sign-in in Settings ▸ Claude Code.\n".utf8))
            exit(1)
        }
    }
}
