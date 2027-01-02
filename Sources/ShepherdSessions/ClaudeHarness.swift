import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import Synchronization

/// Shepherd starts the RPC adapter, never a `claude` found on the user's PATH. The adapter
/// owns the MCP endpoint so the host's existing thread/PID check still applies to every call.
public struct ClaudeHarness: AgentHarness {
    static let argument = "--claude-rpc"
    private static let proxy = "--claude-tools"
    struct Lookup: Sendable, Equatable {
        var account = 0
        var sequence = 0
    }

    struct Listed: Sendable {
        var kept: (key: String, at: Date, models: [ClaudeAccount.Model])?
        /// Counts invalidations, so a catalog downloaded for an earlier sign-in isn't kept.
        var generation = Lookup()
        // A background download may publish twice under one lookup.
        var publication = 0
        /// The generation whose catalog is being waited for.
        var downloading: Lookup?

        mutating func begin(key: String, account: Int, now: Date) -> Lookup? {
            guard account == generation.account else { return nil }
            if let kept, kept.key == key, now.timeIntervalSince(kept.at) < 600 { return generation }
            generation.sequence += 1
            return generation
        }

        mutating func publish(_ models: [ClaudeAccount.Model], key: String, lookup: Lookup) -> Bool {
            guard generation == lookup, !Task.isCancelled else { return false }
            publication += 1
            kept = (key, Date(), models)
            return true
        }

        mutating func invalidate() {
            kept = nil
            generation.account += 1
        }
    }
    static let listed = Mutex(Listed())
    static var accountGeneration: Int { listed.withLock { $0.generation.account } }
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

    /// Signed out is an empty list, so whatever `models()` throws leaves Claude Code possibly signed in.
    public func listingFailed(_ error: any Error) -> Bool { true }
    public var retriesFailedListing: Bool { true }

    func launchModels() throws -> ModelListing {
        guard let executable else { throw LaunchInventory.Problem.notInstalled }
        // This GCD read can outlive its last waiter. Never publish its rows into
        // the picker or the command cache, even if the CLI returns successfully.
        let account = ClaudeAccount(executable: executable, root: home)
        guard try account.signedIn() else { throw LaunchInventory.Problem.noModels }
        return Self.listing(try account.reportedModels())
    }

    public func models() throws -> ModelListing { try models { _ in } }

    /// Never waits for Claude Code to download the account's catalog: `revised` is given it, and later ones.
    public func models(revised: @escaping @Sendable (ModelListing) -> Void) throws -> ModelListing {
        let account = Self.accountGeneration
        guard let executable, try ClaudeAccount(executable: executable, root: home).signedIn() else {
            return ModelListing(models: [], defaultModel: nil)
        }
        return Self.listing(try available(executable, accountGeneration: account, revised: revised))
    }

    /// The adapter has no restart recovery.
    public var continuesInterruptedTurns: Bool { false }
    public var takesHistoryAsText: Bool { true }
    public func pendingHandover(sessionID: String) -> (bytes: Int, refused: Bool, startsOver: Bool) {
        HarnessHistory.pending("context", nativeKey: "id", in: directory(sessionID)?.appendingPathComponent("native.json"))
    }

    func handoffWindow(model: String) -> Int? {
        let alias = model.split(separator: "/").last.map(String.init) ?? model
        let known = ClaudeOptions.window(of: alias, root: home)
        return ClaudeOptions.read(root: home).compactWindow(modelWindow: known) ?? known
    }

    static func listing(_ models: [ClaudeAccount.Model]) -> ModelListing {
        let ids = models.map { "anthropic/" + $0.id }
        return ModelListing(models: ids, defaultModel: ids.first,
                            withoutThinking: models.filter { $0.effortKnown && $0.effortLevels.isEmpty }.map { "anthropic/" + $0.id },
                            thinkingLevels: Dictionary(models.map { ("anthropic/" + $0.id, $0.effortLevels) },
                                                       uniquingKeysWith: { first, _ in first }),
                            serviceTiers: tiers(models), withoutImages: [], names: ModelListing.names(models.map { ("anthropic/" + $0.id, $0.name) }))
    }

    /// The Fast switch, on the models Claude Code says support fast mode.
    static func tiers(_ models: [ClaudeAccount.Model]) -> [String: [String]]? {
        let fast = models.filter(\.fast).map { ("anthropic/" + $0.id, [ServiceTier.standard.rawValue, ServiceTier.fast.rawValue]) }
        return fast.isEmpty ? nil : Dictionary(fast, uniquingKeysWith: { first, _ in first })
    }

    /// Whether Claude Code offers fast mode for `model` ("anthropic/<id>"). Reads the cached listing
    /// only: asking Claude Code takes seconds, and a thread start must not wait for it. Before the
    /// first listing a thread whose Fast switch is on still asks for fast mode (`fast`).
    func supportsFast(_ model: String, fast: Bool) -> Bool {
        guard let executable, let hit = Self.listed.withLock({ $0.kept }), hit.key == executable.path else { return fast }
        return hit.models.contains { "anthropic/" + $0.id == model && $0.fast }
    }

    /// Like T3 Code, ask Claude Code which models this account offers (Fable, plan-specific
    /// models, and later ones) instead of keeping a list here. Cached per runtime for ten minutes.
    private func available(_ executable: URL, accountGeneration: Int, revised: @escaping @Sendable (ModelListing) -> Void) throws -> [ClaudeAccount.Model] {
        let key = executable.path
        let now = Date()
        let (hit, lookup) = Self.listed.withLock { state in
            (state.kept, state.begin(key: key, account: accountGeneration, now: now))
        }
        guard let generation = lookup, !Task.isCancelled else { throw LaunchInventory.Problem.checking }
        if let hit, hit.key == key, now.timeIntervalSince(hit.at) < 600 { return hit.models }
        let account = ClaudeAccount(executable: executable, root: home)
        if try account.hasKey() {
            let models = try account.reportedModels()
            guard Self.keep(models, key: key, generation: generation) else { throw LaunchInventory.Problem.checking }
            Self.saveEffortModels(models, root: home)
            return models
        }
        let (models, downloading) = try account.availableModels()
        guard !models.isEmpty else { throw AgentStartFailure(message: "Claude Code listed no models.") }
        guard downloading ? Self.listed.withLock({ $0.generation == generation })
                          : Self.keep(models, key: key, generation: generation) else { throw LaunchInventory.Problem.checking }
        // Keep names visible during download without authorizing stale or shipped effort.
        let suggestions = hit?.key == key ? hit?.models ?? models : models
        let shown = downloading ? suggestions.map {
            ClaudeAccount.Model(id: $0.id, effortLevels: [], name: $0.name, fast: $0.fast, effortKnown: false)
        } : models
        // Before the download, whose own list must not be written over.
        Self.saveEffortModels(shown, root: home)
        // Behind an answer that is already given: the first catalog, or one with models released since.
        Self.download(account, key: key, generation: generation, revised: revised)
        return shown
    }

    /// The adapter is another process: this is how it knows which models take thinking summaries.
    private static func saveEffortModels(_ models: [ClaudeAccount.Model], root: URL) {
        ClaudeOptions.saveEffortModels(models.filter { !$0.effortLevels.isEmpty }.map(\.id), root: root)
    }

    @discardableResult
    private static func keep(_ models: [ClaudeAccount.Model], key: String, generation: Lookup) -> Bool {
        listed.withLock { $0.publish(models, key: key, lookup: generation) }
    }

    /// Waits for the account's catalog off the caller's thread, once at a time.
    private static func download(_ account: ClaudeAccount, key: String, generation: Lookup, revised: @escaping @Sendable (ModelListing) -> Void) {
        let starts = listed.withLock {
            guard $0.generation == generation, $0.downloading != generation else { return false }
            $0.downloading = generation
            return true
        }
        guard starts else { return }
        Thread.detachNewThread {
            let models = (try? account.downloadedModels()) ?? nil
            listed.withLock { if $0.downloading == generation { $0.downloading = nil } }
            guard let models, !models.isEmpty, keep(models, key: key, generation: generation) else { return }
            saveEffortModels(models, root: account.root)
            revised(listing(models))
        }
    }

    /// Settings ▸ Claude Code, which a running thread's adapter reads before each turn.
    func writeOptions(_ values: HarnessSettings.Values) throws { try ClaudeOptions.write(values, root: home) }

    /// Sign-in, sign-out and key changes can change which models the account offers.
    static func invalidateModels() {
        listed.withLock { $0.invalidate() }
    }

    public func check(model: String) throws {
        guard model.hasPrefix("anthropic/"), ClaudeAccount.validModel(String(model.dropFirst("anthropic/".count))) else {
            throw AgentStartFailure(message: "Choose a Claude Code model.")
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

    /// Removes what launching `sessionID` wrote beside its conversation: its instructions, and an MCP config that holds expanded secrets.
    func removeLaunchFiles(sessionID: String) {
        guard let folder = directory(sessionID) else { return }
        for name in ["instructions.md", "system.md", "mcp.json"] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    static func requireSignIn(_ account: ClaudeAccount) throws {
        let signedIn: Bool
        do { signedIn = try account.signedIn() }
        catch { throw AgentStartFailure(message: "Couldn’t check the Claude Code sign-in. Retry to check again.") }
        guard signedIn else {
            throw AgentStartFailure(message: "Sign in to Claude Code or add an API key in Settings ▸ Claude Code, then retry.")
        }
    }

    public func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        guard let executable else { throw AgentStartFailure(message: "Install Claude Code in Settings ▸ Claude Code, then retry.") }
        let account = ClaudeAccount(executable: executable, root: home)
        let generation = Self.accountGeneration
        // Before the environment is built, which reads them.
        try writeOptions(launch.options)
        try Self.requireSignIn(account)
        // Do not put a key into SessionCommand: that also feeds the host's tool environment.
        let environment = try account.isolatedEnvironment().merging(ClaudeCommandShell.hostLocations) { $1 }
        return try command(for: agent, cwd: cwd, launch: launch, executable: executable, environment: environment,
                           accountGeneration: generation, refresh: account.reportedModels)
    }

    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch, executable: URL,
                 environment: [String: String], now: Date = Date(),
                 accountGeneration: Int = Self.accountGeneration, refresh: () throws -> [ClaudeAccount.Model] = { [] }) throws -> SessionCommand {
        let model = launch.model ?? "anthropic/default"
        try check(model: model)
        let session = agent.effectivePiSessionID
        guard let folder = directory(session), let app = Bundle.main.executablePath else {
            throw AgentStartFailure(message: "Could not start this Claude Code thread.")
        }
        try writeOptions(launch.options)
        var env = environment.merging(launch.toolEnvironment.filter { [CommandEnvironment.key, CommandEnvironment.pathKey].contains($0.key) }) { $1 }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let coordinator = agent.coordinatorFor != nil, readOnly = agent.sideChatOf != nil
        let instructions = folder.appendingPathComponent("instructions.md")
        var sections = [String]()
        if !coordinator {
            env["SHEPHERD_CLAUDE_SKILLS"] = String(decoding: try JSONEncoder().encode(launch.skillDirectories.map(\.path)), as: UTF8.self)
            sections.append("Your working directory is \(cwd).")
            if !readOnly {
                sections.append(KestrelLaunch.threadRules)
                sections.append("Shepherd tools have the mcp__shepherd__ prefix. Use them for the thread's terminals, browser, designs and other Shepherd actions when available.")
                sections.append("Long-running background Bash commands (run_in_background) default to 30 minutes; pass an explicit timeout up to 7200000 ms (2 hours) when a job may run longer, and use Shepherd terminals for indefinite dev servers or watchers.")
                let subagents = KestrelLaunch.subagentRules(launch.toolEnvironment)
                if !subagents.isEmpty { sections.append(subagents) }
                if launch.toolEnvironment["SHEPHERD_COMPUTER_USE"] != nil {
                    sections.append("Use the computer use tools to operate Mac apps, not shell commands, AppleScript or scripts.")
                }
            }
        }
        try PiHome.write(Data(sections.joined(separator: "\n\n").utf8), to: instructions, mode: 0o600)
        // Like Pi and Kestrel: every tool, no permission prompts. A side chat reads; a coordinator has none.
        let tools = coordinator ? "" : readOnly ? "Read,Glob,Grep" : "default"
        var args = [app, Self.argument, "--executable", executable.path, "--session", folder.appendingPathComponent("messages.jsonl").path,
                    "--model", String(model.dropFirst("anthropic/".count)), "--instructions", instructions.path,
                    "--workspace", cwd, "--tools", tools]
        // The person's and the project's AGENTS.md, which the adapter reads for each turn.
        if !coordinator { args += ["--agents-directory", launch.instructionsDirectory.path, "--user-home", launch.userHome] }
        // Claude relaunches on model changes. Give this adapter only its own CLI row,
        // never shipped suggestions or the set of levels understood by the parser.
        // spawnHarnessAgent builds this command on a detached task. Refresh outside
        // the lock and discard the result if the catalog moved under it.
        let (hit, generation, publication) = Self.listed.withLock { ($0.kept, $0.generation, $0.publication) }
        let matches: (ClaudeAccount.Model) -> Bool = { "anthropic/" + $0.id == model }
        var row: ClaudeAccount.Model?
        if let hit, hit.key == executable.path, now.timeIntervalSince(hit.at) < 600 {
            row = hit.models.first(where: matches)
        }
        // A command is not a catalog publisher either. A later refresh may have
        // won while the command was being prepared; never reinstall stale rows.
        if row == nil { row = try? refresh().first(where: matches) }
        // The refresh can outlive the catalog it read: refuse when the account
        // changed or a newer listing won the sequence since this lookup began.
        let current = Self.listed.withLock { $0.generation == generation && $0.publication == publication }
        guard current, generation.account == accountGeneration,
              !Task.isCancelled else { throw LaunchInventory.Problem.checking }
        if let row {
            args += ["--effort-levels", row.effortLevels.joined(separator: ",")]
        }
        if let level = launch.thinking {
            guard let row, row.effortKnown else { throw LaunchInventory.Problem.unknownThinking }
            guard row.effortLevels.contains(level.rawValue) || (level == .off && row.effortLevels.isEmpty) else {
                throw LaunchInventory.Problem.unsupportedThinking
            }
            args += ["--thinking", level.rawValue]
        }
        if let seed = launch.seedHistory { args += ["--seed-history", seed.path] }
        if supportsFast(model, fast: agent.serviceTier == .fast) {
            // The adapter offers the switch for this model and starts the turn in fast mode when it's on.
            args += ["--fast-mode", agent.serviceTier == .fast ? "on" : "off"]
        }
        if !readOnly {
            env.merge(launch.toolEnvironment.filter { $0.key.hasPrefix("SHEPHERD_") }) { $1 }
            env[KestrelLaunch.hostToolsKey] = "1"
            env["SHEPHERD_DEFER_TOOLS"] = nil
            if launch.threadsStartThreads { env["SHEPHERD_THREADS_START_THREADS"] = "1" }
        }
        env["SHEPHERD_HARNESS_ENGINE"] = id.rawValue
        env["SHEPHERD_AGENT_ID"] = agent.id.rawValue
        env[SessionServer.harnessSessionKey] = session
        let servers = try ClaudeMCP.servers(agent: agent, cwd: cwd, launch: launch)
        try Self.writeMCP(servers, folder: folder, app: app, environment: &env)
        return SessionCommand(argv: args, env: env)
    }

    private static func writeMCP(_ external: [String: Any], folder: URL, app: String, environment: inout [String: String]) throws {
        var servers = external
        if environment[KestrelLaunch.hostToolsKey] == "1" {
            let id = UUID()
            environment[ClaudeToolRelay.idKey] = id.uuidString
            // Claude Code gives up on a tool that is silent for 30 minutes, and ask_user waits for a person.
            servers["shepherd"] = ["command": app, "args": [proxy, ClaudeToolRelay.directory(for: id) + "/tools"],
                                   "timeout": KestrelLaunch.hostToolTimeout * 1000,
                                   "env": ["ANTHROPIC_API_KEY": "", "CLAUDE_CODE_OAUTH_TOKEN": ""]] as [String: Any]
        }
        try PiHome.write(JSONSerialization.data(withJSONObject: ["mcpServers": servers]),
                         to: folder.appendingPathComponent("mcp.json"), mode: 0o600)
    }

    static let helperTools = ["read": "Read", "edit": "Edit", "write": "Write", "bash": "Bash",
                              "grep": "Grep", "find": "Glob", "ls": "Glob"]

    /// A Pi parent starts the same adapter. Only paths and the tool map cross into Pi;
    /// the adapter verifies the runtime and opens the isolated account itself.
    var childSetup: String? {
        guard let command = Bundle.main.executablePath, let binary = executable else { return nil }
        let setup: [String: Any] = ["command": command, "binary": binary.path, "home": home.path, "tools": Self.helperTools]
        guard let data = try? JSONSerialization.data(withJSONObject: setup) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func helper(_ run: ChildLauncher.Run, instructions: URL, userHome: String, commands: [String: String] = [:]) throws -> ChildLauncher.Command {
        guard let executable, let app = Bundle.main.executablePath else { throw AgentStartFailure(message: "Install Claude Code first.") }
        try check(model: run.model)
        let account = ClaudeAccount(executable: executable, root: home)
        var env = try account.isolatedEnvironment().merging(ClaudeCommandShell.hostLocations) { $1 }
        guard run.extensions.isEmpty else { throw AgentStartFailure(message: "Claude Code helpers cannot load Pi extensions.") }
        env.merge(commands) { $1 }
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
        prompt += "\n" + ClaudeSkills(run.skills.map {
            let source = URL(fileURLWithPath: $0)
            return source.lastPathComponent == "SKILL.md" ? source.deletingLastPathComponent() : source
        }).automatic
        prompt += "\nWork in \(run.cwd) using absolute paths. Use mcp__shepherd__shepherd_parent_message to ask the parent."
        let path = run.dir.appendingPathComponent("instructions.md")
        try PiHome.write(Data(prompt.utf8), to: path, mode: 0o600)
        var argv = [app, Self.argument, "--executable", executable.path, "--session", ChildLauncher.sessionFile(dir: run.dir, engine: .claude).path,
                    "--model", String(run.model.dropFirst("anthropic/".count)), "--instructions", path.path,
                    "--workspace", run.cwd, "--tools", native, "--helper", selected.joined(separator: ",")]
        if let seed = run.seed { argv += ["--seed-history", seed.path] }
        let effort = run.thinking == "minimal" ? "low" : run.thinking
        if let effort, effort == "off" || ClaudeAdapter.effortLevels.contains(effort) { argv += ["--thinking", effort] }
        // Helpers (including read-only profiles) only get the parent relay, never external servers.
        try Self.writeMCP([:], folder: run.dir, app: app, environment: &env)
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
            guard let index = args.firstIndex(of: "--session"), index + 1 < args.count else { exit(64) }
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
            // The host writes a thread's config before launch. A helper a Pi thread starts has none yet:
            // it gets only the relay to its parent, as a host-started helper does.
            if !FileManager.default.fileExists(atPath: config.path), child {
                var servers = [String: Any]()
                if let relay, let app = Bundle.main.executablePath {
                    servers["shepherd"] = ["command": app, "args": [proxy, relay.path],
                                           "env": ["ANTHROPIC_API_KEY": "", "CLAUDE_CODE_OAUTH_TOKEN": ""]] as [String: Any]
                }
                try PiHome.write(JSONSerialization.data(withJSONObject: ["mcpServers": servers]), to: config, mode: 0o600)
            }
            args += ["--mcp-config", config.path]
            try ClaudeAdapter.run(arguments: args, account: account, onCLILost: child ? nil : {
                relay?.stop()
                FileHandle.standardError.write(Data("Claude Code stopped unexpectedly.\n".utf8))
                exit(69)
            })
            relay?.stop()
            exit(0)
        } catch {
            ClaudeToolRelay.shared.stop()
            let said = error is ClaudeAdapter.ServingFailure ? "Claude Code stopped unexpectedly."
                : "Claude Code could not start. Check its installation and sign-in in Settings ▸ Claude Code."
            FileHandle.standardError.write(Data((said + "\n").utf8))
            exit(1)
        }
    }
}
