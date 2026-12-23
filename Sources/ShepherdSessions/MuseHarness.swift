import Foundation
import ShepherdCore
import ShepherdProtocol

extension MuseAdapter {
    /// Both thread and helper launches resolve the selected key in the adapter itself.
    /// Never give a parent agent the key or send it to a path supplied by a helper.
    public static func runManaged() throws {
        var environment = ProcessInfo.processInfo.environment
        guard let path = environment["SHEPHERD_MUSE_HOME"], path.hasPrefix("/") else {
            throw MuseHarness.Problem(description: "Missing Muse Code home.")
        }
        let home = URL(fileURLWithPath: path, isDirectory: true)
        let harness = MuseHarness(home: home)
        guard let binary = harness.binary, binary.path == environment["SHEPHERD_MUSE_BINARY"] else {
            throw MuseHarness.Problem(description: "The installed Muse Code version has changed.")
        }
        // The adapter can be invoked independently. Never release the selected key to
        // an executable based on its path or an installation pointer alone.
        try MuseDistribution.verify(binary)
        environment["META_API_KEY"] = nil
        environment.merge(try harness.environment()) { _, selected in selected }
        environment["SHEPHERD_MUSE_REQUIRE_LOGIN"] = "1"
        do { try run(environment: environment) }
        catch let error as MuseFailure { throw MuseHarness.Problem(description: error.message) }
    }
}

/// A Muse Code thread's conversation for the Mac app, which reads its own threads' files.
public enum MuseSessionFile {
    /// Muse's home, beside pi's.
    public static func home(beside piHome: URL) -> URL {
        piHome.deletingLastPathComponent().appendingPathComponent("muse", isDirectory: true)
    }

    public static func transcript(sessionID: String, cwd: String, home: URL) -> URL? {
        MuseHarness(home: home).transcript(sessionID: sessionID, cwd: cwd)
    }

    /// `MuseHarness.fork`.
    public static func fork(sessionID: String, cwd: String, sessionsRoot: URL, home: URL) throws -> String? {
        try MuseHarness(home: home).fork(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot)
    }
}

/// Muse always uses a managed installation. The MSP server owns the subscription credential;
/// Shepherd supplies a key only for an explicit pay-as-you-go selection.
struct MuseHarness: AgentHarness {
    let home: URL
    let id = AgentEngine.muse
    let name = "Muse Code"
    var note: String { runtime?.lastPathComponent ?? "Not installed" }
    private var runtime: URL? {
        HarnessRuntimeStore(root: home.deletingLastPathComponent().appendingPathComponent("harnesses")).active(id.rawValue)
    }
    var binary: URL? { runtime?.appendingPathComponent("Helpers/muse") }
    /// The adapter has no restart recovery.
    var continuesInterruptedTurns: Bool { false }
    var keepsGoals: Bool { false }

    struct Problem: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    func runs(_ config: NewAgentConfig) -> Bool { true }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
    }

    func check(model: String) throws {
        guard model.hasPrefix("meta/"), Self.validID(String(model.dropFirst(5))) else {
            throw Problem(description: "Choose a Muse Code model for this thread.")
        }
        guard binary != nil else { throw Problem(description: "Install Muse Code in Settings ▸ Muse Code.") }
    }

    func transcript(sessionID: String, cwd: String) -> URL? {
        guard Self.validID(sessionID) else { return nil }
        let file = home.appendingPathComponent("sessions/\(sessionID).harness-transcript")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// A fork's or side chat's conversation: what Muse keeps of the thread, copied into a new Pi session, which the new
    /// thread's Muse takes as its history at its first start. Nil when Muse has nothing said.
    func fork(sessionID: String, cwd: String, sessionsRoot: URL) throws -> String? {
        guard let file = transcript(sessionID: sessionID, cwd: cwd), HarnessHistory.seed(transcript: file) != nil else { return nil }
        let child = UUID().uuidString.lowercased()
        guard try HarnessHistory.appendToPi(transcript: file, sessionID: child, cwd: cwd, sessionsRoot: sessionsRoot, model: nil) > 0 else { return nil }
        return child
    }

    static func environment(home: URL, inherited: [String: String]) -> [String: String] {
        let allowed = ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL"]
        var env = inherited.filter { allowed.contains($0.key) }
        for kind in ["CONFIG", "STATE", "DATA", "CACHE"] {
            env["XDG_\(kind)_HOME"] = home.appendingPathComponent(kind.lowercased()).path
        }
        env["MUSE_HOME"] = home.path
        env["MUSE_SHELL_DROP_META_API_KEY"] = "1"
        return env
    }

    fileprivate func environment() throws -> [String: String] {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try Self.environment(home: home, inherited: ProcessInfo.processInfo.environment)
            .merging(MuseAccounts(home: home).environment()) { $1 }
    }

    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        let model = launch.model ?? ""
        try check(model: model)
        let session = agent.effectivePiSessionID
        guard let binary, Self.validID(session), let executable = Bundle.main.executableURL else {
            throw Problem(description: "Muse Code couldn't open this session.")
        }
        // The adapter resolves account access outside the server queue and the main actor.
        var env = Self.environment(home: home, inherited: ProcessInfo.processInfo.environment)
        env.merge(launch.toolEnvironment) { $1 }
        env["SHEPHERD_AGENT_ID"] = agent.id.rawValue
        // A goal runs on a gate the Muse adapter doesn't have, so its threads get no goal controller.
        env[GoalExtension.environmentKey] = nil
        env["SHEPHERD_GOALS_ENABLED"] = "0"
        env["SHEPHERD_HARNESS_ENGINE"] = id.rawValue
        env["SHEPHERD_DEFER_TOOLS"] = nil
        env["SHEPHERD_SOCKET"] = launch.socketPath
        env[SessionServer.harnessSessionKey] = session
        // Only interactive, unscoped threads opt in. Never inherit this grant from a parent.
        env["SHEPHERD_MUSE_FULL_ACCESS"] = Self.fullAccess(for: agent, environment: env) ? "1" : nil
        env["SHEPHERD_MUSE_BINARY"] = binary.path
        env["SHEPHERD_MUSE_HOME"] = home.path
        env["SHEPHERD_MUSE_SESSION"] = session
        env["SHEPHERD_MUSE_MODEL"] = String(model.dropFirst(5))
        env["SHEPHERD_MUSE_THINKING"] = launch.thinking?.rawValue
        env["SHEPHERD_MUSE_SEED"] = launch.seedHistory?.path
        if agent.sideChatOf != nil {
            env["SHEPHERD_MUSE_READ_ONLY"] = "1"
        } else {
            env[KestrelLaunch.hostToolsKey] = "1"
            if launch.threadsStartThreads { env["SHEPHERD_THREADS_START_THREADS"] = "1" }
            env["SHEPHERD_MUSE_MCP"] = try MuseTools.servers(agent: agent, cwd: cwd, launch: launch)
        }
        if agent.coordinatorFor == nil {
            var sections = [KestrelLaunch.instructions(cwd: cwd, instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome)]
            if agent.sideChatOf == nil && env["SHEPHERD_PANES"] != "0" { sections.append(KestrelLaunch.threadRules) }
            if !launch.skillDirectories.isEmpty {
                env["SHEPHERD_MUSE_SKILLS"] = String(decoding: try JSONEncoder().encode(launch.skillDirectories.map(\.path)), as: UTF8.self)
            }
            let prompt = sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
            if !prompt.isEmpty {
                let file = home.appendingPathComponent("prompts/\(session).md")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try PiHome.write(Data(prompt.utf8), to: file, mode: 0o600)
                env["SHEPHERD_MUSE_INSTRUCTIONS"] = file.path
            }
        }
        return SessionCommand(argv: [executable.path, "--muse-rpc"], env: env)
    }

    func models() throws -> ModelListing {
        guard let binary else { return ModelListing(models: [], defaultModel: nil) }
        if MuseAccounts.supportsApp(Bundle.main.bundleIdentifier) { try MuseDistribution.verify(binary) }
        return try Self.catalog(binary: binary, home: home, environment: environment())
    }

    /// A model list can be cached by Muse even when signed out. Never treat it as proof of login.
    static func catalog(binary: URL, home: URL, environment: [String: String]) throws -> ModelListing {
        var pending = Data(), initialized = false, listing: ModelListing?
        let hello = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"shepherd","version":"1"}}}"#
        _ = try BoundedCommand.run([binary.path, "serve", "--disable-shell", "--disable-write", "--no-session-log"],
            directory: home, directoryFD: nil, environment: environment, input: Data((hello + "\n").utf8),
            timeout: 10, outputLimit: 2 << 20, exchange: { chunk in
                pending.append(chunk)
                var reply = Data()
                while let end = pending.firstIndex(of: 10) {
                    let line = pending[..<end]
                    pending.removeSubrange(...end)
                    guard let frame = try JSONSerialization.jsonObject(with: line) as? [String: Any], let id = frame["id"] as? Int else { continue }
                    guard let result = frame["result"] as? [String: Any] else { return nil }
                    if id == 1 && !initialized {
                        initialized = true
                        reply.append(Data((#"{"jsonrpc":"2.0","method":"initialized"}"# + "\n" +
                            #"{"jsonrpc":"2.0","id":2,"method":"model/list","params":{}}"# + "\n").utf8))
                    } else if id == 2 && initialized, let rows = result["models"] as? [[String: Any]] {
                        listing = Self.listing(rows)
                        return nil
                    }
                }
                return reply
            })
        guard let listing else { throw Problem(description: "Muse Code didn't return its models.") }
        return listing
    }

    static func fullAccess(for agent: Agent, environment: [String: String]) -> Bool {
        agent.sideChatOf == nil && agent.coordinatorFor == nil && agent.projectWorkerFor == nil
            && agent.executionFor == nil && agent.automationOrigin == nil && agent.startedBy == nil
            && agent.dispatchedFrom == nil && agent.designID == nil
            && environment["SHEPHERD_AUTOMATION"] == nil && environment["SHEPHERD_LOOP_STEP"] == nil
    }

    static func listing(_ rows: [[String: Any]]) -> ModelListing {
        var models = [String](), levels = [String: [String]](), contexts = [String: String](), preferred: String?
        var named: [(id: String, name: String?)] = []
        for row in rows {
            guard let model = row["modelId"] as? String, validID(model) else { continue }
            let id = "meta/" + model
            guard !models.contains(id) else { continue }
            models.append(id)
            named.append((id, row["displayLabel"] as? String))
            if row["isDefault"] as? Bool == true { preferred = id }
            if let variants = row["variants"] as? [String] {
                levels[id] = variants.map { $0 == "none" ? "off" : $0 }.filter { ThinkingLevel(rawValue: $0) != nil }
            }
            if let limit = row["contextLimit"] as? Int, limit >= 1000 { contexts[id] = "\(limit / 1000)K" }
        }
        return ModelListing(models: models, defaultModel: preferred ?? models.first,
                            withoutThinking: models.filter { levels[$0]?.isEmpty == true },
                            thinkingLevels: levels.isEmpty ? nil : levels, contexts: contexts.isEmpty ? nil : contexts,
                            names: ModelListing.names(named))
    }
}
