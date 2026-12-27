import Foundation
import ShepherdCore
import ShepherdProtocol

/// How the host starts a helper on the harness its model names. Keep in step with `childLaunch` in shepherd-children.ts.
struct ChildLauncher: Sendable {
    /// Shepherd's pi: its launcher, home and the children extension a pi helper loads as its bridge.
    var pi: PiSetup?
    var bridge: String?
    /// Kestrel as this host starts it, when it is there.
    var kestrel: KestrelEngine?
    var claude: ClaudeHarness? = nil
    var muse: MuseHarness?
    /// The parent is a Muse thread with full access, as Muse's own subagents would have had from it.
    var museFullAccess = false
    var codex: CodexHarness?
    /// Settings ▸ a harness's page, as a helper of this parent gets it.
    var options: HarnessSettings.Values = [:]
    /// Settings ▸ Instructions, which a Kestrel helper gets as a Kestrel thread does (pi reads its own).
    var instructionsDirectory: URL = ShepherdPaths.instructionsDirectory()
    var userHome: String = NSHomeDirectory()
    /// What every helper's environment starts from (the host's, without its own Shepherd variables).
    var environment: [String: String] = ProcessInfo.processInfo.environment
    /// The parent's `CommandEnvironment`, for a helper with full access; empty for a restricted parent.
    var commandEnvironment: [String: String] = [:]

    /// The parts of a helper's run its command reads.
    struct Run {
        var id: String
        var dir: URL
        var cwd: String
        var engine: AgentEngine
        /// As that harness names it: `provider/id`.
        var model: String
        var thinking: String
        var tools: [String]
        var systemPromptMode: String?
        var inheritProjectContext: Bool?
        var skills: [String]
        var extensions: [String]
        var attempt: String?
        var seed: URL?
        var ownedThread: String?
        /// The design tools a pi helper's bridge proxies to its design agent (`HostChildren.relaySpecs`), as JSON; nil for none.
        var relay: String? = nil
        var speed: ServiceTier? = nil
    }

    struct Command {
        var argv: [String]
        var environment: [String: String]
    }

    struct Unavailable: Error, CustomStringConvertible { var description: String }

    static let waitTool = "wait"

    /// The helper's own tools beside its profile's: its parent's channel, and `wait` when it can start jobs.
    static func own(_ tools: [String]) -> [String] {
        ["shepherd_parent_message"] + (tools.contains("bash") ? [waitTool] : [])
    }

    /// Where a helper's conversation is kept, as the inspector reads it.
    static func sessionFile(dir: URL, engine: AgentEngine) -> URL {
        switch engine {
        case .claude: dir.appendingPathComponent("messages.jsonl")
        case .muse, .codex: dir.appendingPathComponent("sessions/session.harness-transcript")
        case .kestrel: dir.appendingPathComponent("session.harness-transcript")
        default: dir.appendingPathComponent("session.jsonl")
        }
    }

    private func baseEnvironment(_ run: Run) -> [String: String] {
        var env = environment.filter { key, _ in
            !key.hasPrefix("SHEPHERD_") && !["PI_SESSION_ID", "PI_SESSION_FILE", "PI_PROVIDER", "PI_MODEL", "PI_REASONING_LEVEL"].contains(key)
        }
        if let owned = run.ownedThread, let attempt = run.attempt {
            env["SHEPHERD_OWNED_THREAD"] = owned
            env["SHEPHERD_OWNED_BASH"] = attempt
        }
        env["SHEPHERD_CHILD"] = "1"
        env[CommandEnvironment.key] = nil
        env[CommandEnvironment.pathKey] = nil
        return env.merging(commandEnvironment) { $1 }
    }

    func command(_ run: Run) throws -> Command {
        if run.speed == .fast && run.engine != .kestrel && run.engine != .codex {
            throw Unavailable(description: "Fast isn't supported on this helper harness.")
        }
        switch run.engine {
        case .claude:
            guard let claude else { throw Unavailable(description: "Install and enable Claude Code to use it for helpers.") }
            return try claude.helper(run, instructions: instructionsDirectory, userHome: userHome, commands: commandEnvironment)
        case .kestrel: return try kestrelCommand(run)
        case .pi: return try piCommand(run)
        case .muse: return try museCommand(run)
        case .codex: return try codexCommand(run)
        default: throw Unavailable(description: "This Shepherd can't start helpers on \(run.engine.rawValue).")
        }
    }

    /// Pi receives launch paths only. The adapter, not the parent, resolves the Muse account.
    /// What a Pi parent's children extension starts a Muse helper with; `env` is the page's settings, as `museCommand` adds them,
    /// and `current` the file that holds them as they are now (`writeOptions`).
    static func museSetup(_ muse: MuseHarness, options: HarnessSettings.Values = [:], current: URL? = nil) -> String? {
        guard let executable = Bundle.main.executableURL, let binary = muse.binary else { return nil }
        return setup(command: executable.path, binary: binary.path, home: muse.home.path,
                     env: museOptions(options), current: current)
    }

    static func optionsFile(in home: PiHome) -> URL { home.directory.appendingPathComponent("helper-options.json") }

    /// The pages' settings for a Pi parent's adapter helpers, rewritten as they change: a running thread's children
    /// extension reads them as it starts one, so a helper never shares or reports what was since turned off.
    static func writeOptions(_ values: HarnessSettings.Values, in home: PiHome) throws {
        let file = optionsFile(in: home)
        guard home.contains(file.path) else { throw PiHomeError("\(file.path) leads outside Shepherd's pi home") }
        try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let chosen = ["muse": museOptions(values), "codex": codexOptions(values)]
        try PiHome.write(JSONSerialization.data(withJSONObject: chosen, options: .sortedKeys), to: file, mode: 0o600)
    }

    private static func museOptions(_ values: HarnessSettings.Values) -> [String: String] {
        MuseConfiguration.optionEnvironment(values, asks: false)
    }

    private static func codexOptions(_ values: HarnessSettings.Values) -> [String: String] {
        CodexConfiguration.optionsValue(values).map { [CodexConfiguration.optionsKey: $0] } ?? [:]
    }

    private static func setup(command: String, binary: String, home: String, env: [String: String], current: URL?) -> String? {
        var setup: [String: Any] = ["command": command, "binary": binary, "home": home]
        if !env.isEmpty { setup["env"] = env }
        if let current { setup["options"] = current.path }
        return (try? JSONSerialization.data(withJSONObject: setup, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) }
    }

    static func codexSetup(_ codex: CodexHarness, options: HarnessSettings.Values = [:], current: URL? = nil) -> String? {
        guard let executable = codex.executable, case .ready(_, let binary)? = codex.discovery.snapshot else { return nil }
        return setup(command: executable.path, binary: binary.path, home: codex.home.path, env: codexOptions(options), current: current)
    }

    /// MSP provides these two permission modes, not a per-tool allowlist. Never widen a narrower profile.
    static func museReadOnly(_ run: Run) throws -> Bool { try adapterReadOnly(run, harness: "Muse Code") }

    /// Codex's sandbox has the same two: reads only, or the workspace.
    static func codexReadOnly(_ run: Run) throws -> Bool { try adapterReadOnly(run, harness: "Codex") }

    private static func adapterReadOnly(_ run: Run, harness: String) throws -> Bool {
        let tools = Set(run.tools)
        let readOnly = tools == Set(["read"] + ChildProfiles.readLevelBuiltins)
        guard (readOnly || tools == Set(ChildProfiles.workerTools)), run.extensions.isEmpty, run.skills.isEmpty,
              run.inheritProjectContext != false, run.systemPromptMode != "replace" else {
            throw Unavailable(description: "\(harness) requires the standard read-only or worker tools, project context and an appended prompt, without Pi extensions or skills. Choose a built-in profile or another harness.")
        }
        return readOnly
    }

    private func museCommand(_ run: Run) throws -> Command {
        guard let muse, let binary = muse.binary, let executable = Bundle.main.executableURL else {
            throw Unavailable(description: "Enable and install Muse Code before starting a Muse helper.")
        }
        try muse.check(model: run.model)
        let readOnly = try Self.museReadOnly(run)
        var env = MuseHarness.environment(home: muse.home, inherited: environment)
        env["SHEPHERD_CHILD"] = "1"
        env["SHEPHERD_MUSE_BINARY"] = binary.path
        env["SHEPHERD_MUSE_HOME"] = muse.home.path
        env["SHEPHERD_MUSE_CHILD_DIR"] = run.dir.path
        env["SHEPHERD_MUSE_SESSION"] = "session"
        env["SHEPHERD_MUSE_MODEL"] = String(run.model.dropFirst("meta/".count))
        env["SHEPHERD_MUSE_THINKING"] = run.thinking
        env["SHEPHERD_MUSE_SEED"] = run.seed?.path
        // A helper asks nothing, since the host stops one at its first question: Ask before acting only takes its full access.
        env.merge(MuseConfiguration.optionEnvironment(options, asks: false)) { $1 }
        if readOnly { env["SHEPHERD_MUSE_READ_ONLY"] = "1" }
        else if museFullAccess && !HarnessSettings.asksFirst("muse", in: options) {
            env[MuseConfiguration.helperAccessKey] = "1"
            env.merge(MuseHarness.commandAccess(commandEnvironment)) { $1 }
        }
        if let owned = run.ownedThread, let attempt = run.attempt {
            env["SHEPHERD_OWNED_THREAD"] = owned
            env["SHEPHERD_OWNED_BASH"] = attempt
        }
        env["SHEPHERD_MUSE_INSTRUCTIONS"] = try adapterInstructions(run, file: "muse-prompt.md").path
        return Command(argv: [executable.path, "--muse-rpc"], environment: env)
    }

    /// Never full access: a helper asks nothing (`CodexConfiguration.approvalPolicy`), so what its sandbox blocks fails.
    private func codexCommand(_ run: Run) throws -> Command {
        guard let codex, case .ready(_, let binary)? = codex.discovery.snapshot, let executable = codex.executable else {
            throw Unavailable(description: "Enable and install Codex before starting a Codex helper.")
        }
        try codex.check(model: run.model)
        let readOnly = try Self.codexReadOnly(run)
        var env = CodexHarness.environment(inherited: codex.discovery.inherited(environment), loginPath: codex.discovery.loginPath)
        env["SHEPHERD_CHILD"] = "1"
        env["SHEPHERD_CODEX_ACCESS"] = (readOnly ? CodexAccess.readOnly : .restricted).rawValue
        env[CodexConfiguration.optionsKey] = CodexConfiguration.optionsValue(options)
        env["SHEPHERD_CODEX_BINARY"] = binary.path
        env["SHEPHERD_CODEX_HOME"] = codex.home.path
        env["SHEPHERD_CODEX_CHILD_DIR"] = run.dir.path
        env["SHEPHERD_CODEX_SESSION"] = "session"
        env["SHEPHERD_CODEX_MODEL"] = String(run.model.dropFirst("openai/".count))
        env["SHEPHERD_CODEX_THINKING"] = run.thinking
        env["SHEPHERD_CODEX_SERVICE_TIER"] = run.speed?.rawValue
        env["SHEPHERD_CODEX_REQUIRE_FAST"] = run.speed == .fast ? "1" : nil
        env["SHEPHERD_CODEX_SEED"] = run.seed?.path
        if let owned = run.ownedThread, let attempt = run.attempt {
            env["SHEPHERD_OWNED_THREAD"] = owned
            env["SHEPHERD_OWNED_BASH"] = attempt
        }
        env["SHEPHERD_CODEX_INSTRUCTIONS"] = try adapterInstructions(run, file: "codex-prompt.md").path
        return Command(argv: [executable.path, CodexHarness.argument], environment: env)
    }

    /// An adapter helper's instructions: its profile's prompt, then the files a thread on it reads.
    private func adapterInstructions(_ run: Run, file name: String) throws -> URL {
        let prompt = try String(contentsOf: run.dir.appendingPathComponent("prompt.md"), encoding: .utf8)
        let context = KestrelLaunch.instructions(cwd: run.cwd, instructionsDirectory: instructionsDirectory, userHome: userHome)
        let file = run.dir.appendingPathComponent(name)
        try PiHome.write(Data((prompt + "\n\n" + context).utf8), to: file, mode: 0o600)
        return file
    }

    private func piCommand(_ run: Run) throws -> Command {
        guard let pi, let bridge else { throw Unavailable(description: "Shepherd child extension path is missing") }
        var env = baseEnvironment(run)
        env["PI_OFFLINE"] = "1"
        env.merge(AgentLaunch.piCommandLimit(options)) { $1 }
        let own = Self.own(run.tools)
        if own.contains(Self.waitTool) { env["SHEPHERD_CHILD_WAIT"] = "1" }
        env["SHEPHERD_CHILD_TOOLS"] = String(decoding: try JSONSerialization.data(withJSONObject: run.tools + own), as: UTF8.self)
        if let relay = run.relay { env["SHEPHERD_CHILD_RELAY"] = relay }
        let trusted = PiHome.canonical(run.cwd) != PiHome.canonical(userHome)
        var words = ["--mode", "rpc", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", trusted ? "--approve" : "--no-approve",
                     "-e", bridge, "--session", Self.sessionFile(dir: run.dir, engine: .pi).path, "--model", run.model, "--thinking", run.thinking,
                     "--tools", (run.tools + own).joined(separator: ","),
                     run.systemPromptMode == "replace" ? "--system-prompt" : "--append-system-prompt", run.dir.appendingPathComponent("prompt.md").path]
        if run.inheritProjectContext == false { words.append("--no-context-files") }
        for skill in run.skills { words += ["--skill", skill] }
        var loaded: Set<String> = [PiHome.canonical(bridge)]
        for file in run.extensions where loaded.insert(PiHome.canonical(file)).inserted { words += ["-e", file] }
        let script = "cd -- \(PiLaunch.quoted(run.cwd)) && exec \(PiLaunch.quoted(pi.launcher.path))" + words.map { " " + PiLaunch.quoted($0) }.joined()
        return Command(argv: PiLaunch.Line(script: script).argv, environment: env)
    }

    private func kestrelCommand(_ run: Run) throws -> Command {
        guard let kestrel else { throw Unavailable(description: "Kestrel isn't on this Shepherd, so a kestrel: model can't run a helper here.") }
        let model: KestrelLaunch.Model
        do { model = try KestrelLaunch.model(run.model, endpointProviders: kestrel.endpointProviders) }
        catch { throw Unavailable(description: String(describing: error)) }
        var env = baseEnvironment(run).merging(kestrel.environment) { $1 }
        env.removeValue(forKey: KestrelLaunch.hostToolsKey)
        // A helper's instructions: its profile's prompt, then the files a Kestrel thread reads, unless the profile says not to.
        var prompt = (try? String(contentsOf: run.dir.appendingPathComponent("prompt.md"), encoding: .utf8)) ?? ""
        if run.inheritProjectContext != false {
            let context = KestrelLaunch.instructions(cwd: run.cwd, instructionsDirectory: instructionsDirectory, userHome: userHome)
            if !context.isEmpty { prompt += "\n\n" + context }
        }
        let promptFile = run.dir.appendingPathComponent("kestrel-prompt.md")
        try PiHome.write(Data(prompt.utf8), to: promptFile, mode: 0o600)
        var skillsFolder: URL?
        if !run.skills.isEmpty {
            // Kestrel reads folders of skills: one holding just the helper's.
            let folder = run.dir.appendingPathComponent("skills", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for skill in run.skills {
                let source = URL(fileURLWithPath: skill)
                let directory = source.lastPathComponent == "SKILL.md" ? source.deletingLastPathComponent() : source
                try? FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(directory.lastPathComponent), withDestinationURL: directory)
            }
            skillsFolder = folder
        }
        var words = kestrel.command + ["--provider", model.provider, "--provider-label", model.label, "--model", model.id,
                                       "--session-dir", run.dir.path, "--session-id", "session", "--cwd", run.cwd, "--max-turns", "100000",
                                       "--child", "--tools", (run.tools + Self.own(run.tools)).joined(separator: ","),
                                       run.systemPromptMode == "replace" ? "--system-prompt-file" : "--append-system-prompt-file", promptFile.path]
        if run.speed == .fast {
            guard KestrelLaunch.speedProviders.contains(model.provider) else { throw Unavailable(description: "Fast isn't supported on this provider.") }
            words += ["--speed", "fast"]
        }
        if run.thinking != "off" { words += ["--thinking", run.thinking] }
        if let seed = run.seed { words += ["--seed-messages", seed.path] }
        if let skillsFolder { words += ["--skills", skillsFolder.path] }
        let script = KestrelLaunch.commandStartup(env) + "cd -- \(PiLaunch.quoted(run.cwd)) && exec" + words.map { " " + PiLaunch.quoted($0) }.joined()
        return Command(argv: PiLaunch.Line(script: script).argv, environment: env)
    }
}

extension AgentEngine {
    /// A helper on it runs behind Shepherd's adapter (`--muse-rpc`, `--codex-rpc`): no pi tools, and nothing it asks.
    var helperUsesAdapter: Bool { self == .muse || self == .codex }
}

/// A helper that starts from its parent's conversation (`context: "fork"`): the parent's messages through its last complete
/// tool batch, in the form the helper's harness reads: a pi session file, or Kestrel's seed (wire messages, one a line).
enum ChildFork {
    /// The parent's model context as wire messages: what follows its last compaction, led by that summary.
    static func context(_ messages: [[String: Any]]) -> [[String: Any]] {
        // A compaction Codex keeps to itself stands for nothing: the history before it stays.
        let messages = messages.filter { !HarnessHistory.isPrivateSummary($0) }
        guard let last = messages.lastIndex(where: { $0["role"] as? String == "compactionSummary" }) else { return messages }
        return Array(messages[last...])
    }

    /// Cut before the first call without its result, as the pi runtime's fork omits in-flight calls; returns the kept
    /// messages and how many were left out.
    static func complete(_ messages: [[String: Any]]) -> (kept: [[String: Any]], omitted: Int) {
        var open: [String: Int] = [:]
        for (index, message) in messages.enumerated() {
            switch message["role"] as? String {
            case "assistant":
                for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "toolCall" {
                    if let id = block["id"] as? String { open[id] = index }
                }
            case "toolResult":
                if let id = message["toolCallId"] as? String { open[id] = nil }
            default: break
            }
        }
        let cut = open.values.min() ?? messages.count
        return (Array(messages[..<cut]), messages.count - cut)
    }

    /// A Kestrel transcript file's messages (`<session>.harness-transcript`).
    static func transcript(_ file: URL) -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: file.path) else { return [] }
        return data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    /// Kestrel's seed: one message a line.
    static func writeSeed(_ messages: [[String: Any]], to file: URL) throws {
        var data = Data()
        for message in messages where JSONSerialization.isValidJSONObject(message) {
            data += try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) + Data([10])
        }
        try PiHome.write(data, to: file, mode: 0o600)
    }

    /// A pi session file: its header, then each message as an entry on one branch. Notes (`custom`) stay notes; a compaction's
    /// summary is a note the model reads.
    static func writePiSession(_ messages: [[String: Any]], cwd: String, parentSession: String?, to file: URL) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = formatter.string(from: Date())
        var header: [String: Any] = ["type": "session", "version": 3, "id": UUID().uuidString.lowercased(), "timestamp": now, "cwd": PiHome.canonical(cwd)]
        if let parentSession { header["parentSession"] = parentSession }
        var lines: [[String: Any]] = [header]
        var parent: String?
        for message in messages {
            let id = String(UUID().uuidString.lowercased().prefix(8))
            var entry: [String: Any] = ["id": id, "parentId": parent ?? NSNull(), "timestamp": now]
            switch message["role"] as? String {
            case "custom":
                entry["type"] = "custom_message"
                entry["customType"] = message["customType"] as? String ?? "note"
                entry["content"] = message["content"] ?? ""
                entry["display"] = message["display"] as? Bool ?? false
            case "compactionSummary":
                entry["type"] = "custom_message"
                entry["customType"] = "shepherd-fork-summary"
                entry["content"] = "The conversation so far, summarized:\n\n" + (message["summary"] as? String ?? "")
                entry["display"] = false
            case "user", "assistant", "toolResult":
                entry["type"] = "message"
                entry["message"] = message
            default:
                continue
            }
            lines.append(entry)
            parent = id
        }
        var data = Data()
        for line in lines where JSONSerialization.isValidJSONObject(line) {
            data += try JSONSerialization.data(withJSONObject: line, options: [.withoutEscapingSlashes]) + Data([10])
        }
        try PiHome.write(data, to: file, mode: 0o600)
    }
}
