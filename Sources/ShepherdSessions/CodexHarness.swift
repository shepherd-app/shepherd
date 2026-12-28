import Foundation
import ShepherdCore
import ShepherdProtocol

/// What a Codex thread may do without asking, decided by the host on every launch.
enum CodexAccess: String, Sendable {
    /// Every file and command, with no approval prompts.
    case full
    /// Codex's workspace sandbox, asking the person past it.
    case restricted
    /// A side chat: reads, changes nothing.
    case readOnly

    /// Muse Code's rule for who runs without asking (`MuseHarness.fullAccess`), so the two cannot drift.
    static func of(_ agent: Agent, environment: [String: String], options: HarnessSettings.Values = [:]) -> CodexAccess {
        if agent.sideChatOf != nil { return .readOnly }
        return MuseHarness.fullAccess(for: agent, environment: environment, engine: .codex, options: options) ? .full : .restricted
    }

    /// As the adapter reads it: a missing or unknown value never widens access.
    init(value: String?) { self = value.flatMap(CodexAccess.init(rawValue:)) ?? .restricted }
}

/// A Codex thread's conversation for the Mac app, which reads its own threads' files.
public enum CodexSessionFile {
    /// Codex's home, beside pi's: Shepherd's own `CODEX_HOME`, never the person's `~/.codex`.
    public static func home(beside piHome: URL) -> URL {
        piHome.deletingLastPathComponent().appendingPathComponent("codex", isDirectory: true)
    }

    public static func transcript(sessionID: String, home: URL) -> URL? {
        AdapterSession.transcript(sessionID: sessionID, home: home)
    }

    /// `AdapterSession.fork`.
    public static func fork(sessionID: String, cwd: String, sessionsRoot: URL, home: URL) throws -> String? {
        try AdapterSession.fork(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot, home: home)
    }
}

/// OpenAI's Codex CLI as a harness: the `codex` Shepherd installed, served to the host by `Shepherd --codex-rpc`, which runs
/// `codex app-server` with Shepherd's own `CODEX_HOME`.
struct CodexHarness: AgentHarness {
    static let argument = "--codex-rpc"
    /// Keys and an outside home that would change who a thread runs as, or who pays.
    static let withheld = ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "CODEX_HOME"]

    let home: URL
    var discovery: CodexDiscovery = .shared
    /// What serves `--codex-rpc`: Shepherd itself. Tests stand their built adapter in.
    var executable: URL? = Bundle.main.executableURL
    let id = AgentEngine.codex
    let name = "Codex"
    /// The adapter has no restart recovery.
    var continuesInterruptedTurns: Bool { false }
    var takesHistoryAsText: Bool { true }
    func pendingHandover(sessionID: String) -> (bytes: Int, refused: Bool, startsOver: Bool) {
        let file = home.appendingPathComponent("sessions/\(sessionID).codex.json")
        do {
            let binding = try CodexConversation.load(file)
            let bytes = try binding.unreadQuote.utf8.count + binding.attachmentBytes + (binding.pending?.utf8.count ?? 0)
            return (bytes, false, !binding.canResume)
        } catch {
            // The adapter rejects corrupt bindings before changing the transcript.
            return (0, false, true)
        }
    }
    var note: String {
        switch discovery.snapshot {
        case nil: "Checking"
        case .missing?: "Not installed"
        case .tooOld(let version)?: "\(version), needs \(CodexInstallation.minimumVersion)"
        case .ready(let version, _)?: version
        case .unsigned?: "Not signed by OpenAI"
        case .unreadable?: "Couldn’t read its version"
        }
    }

    /// Whether a codex that threads can run on is installed; nil until the first look at one finishes.
    var installed: Bool? { discovery.snapshot.map { $0.reason == nil } }

    typealias Problem = HarnessProblem

    func runs(_ config: NewAgentConfig) -> Bool { true }

    func check(model: String) throws {
        guard model.hasPrefix("openai/"), MuseHarness.validID(String(model.dropFirst("openai/".count))) else {
            throw Problem(description: "Choose a Codex model for this thread.")
        }
        if let reason = discovery.unavailableReason { throw Problem(description: reason) }
    }

    func transcript(sessionID: String, cwd: String) -> URL? {
        CodexSessionFile.transcript(sessionID: sessionID, home: home)
    }

    static func makeHome(_ home: URL) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    static func environment(inherited: [String: String], loginPath: String?, fullAccess: Bool = false) -> [String: String] {
        let allowed = ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL"]
            + HarnessConnections.names(fullAccess: fullAccess)
        var env = inherited.filter { allowed.contains($0.key) }
        if let loginPath { env["PATH"] = loginPath }
        return env
    }

    /// What a `codex` process is started with.
    static func processEnvironment(inherited: [String: String], loginPath: String?, home: URL,
                                   fullAccess: Bool = false) -> [String: String] {
        var env = environment(inherited: inherited, loginPath: loginPath, fullAccess: fullAccess)
        env["CODEX_HOME"] = home.path
        return env
    }

    /// A thread with no model of its own takes Codex's default.
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        let model = launch.model.flatMap { $0.isEmpty ? nil : $0 }
        if let model { try check(model: model) }
        if let reason = discovery.unavailableReason { throw Problem(description: reason) }
        let session = agent.effectivePiSessionID
        guard case .ready(let version, let binary)? = discovery.snapshot, MuseHarness.validID(session), let executable else {
            throw Problem(description: "Codex couldn't open this session.")
        }
        // Decided on every launch, so a parent's is never inherited.
        let access = CodexAccess.of(agent, environment: launch.toolEnvironment, options: launch.options)
        var env = Self.environment(inherited: discovery.inherited(), loginPath: discovery.loginPath, fullAccess: access == .full)
        env.merge(launch.toolEnvironment) { $1 }
        for key in Self.withheld { env[key] = nil }
        env["SHEPHERD_AGENT_ID"] = agent.id.rawValue
        env["SHEPHERD_HARNESS_ENGINE"] = id.rawValue
        env["SHEPHERD_DEFER_TOOLS"] = nil
        env["SHEPHERD_SOCKET"] = launch.socketPath
        env[SessionServer.harnessSessionKey] = session
        env["SHEPHERD_CODEX_ACCESS"] = access.rawValue
        env[CodexConfiguration.optionsKey] = CodexConfiguration.optionsValue(launch.options)
        env["SHEPHERD_CODEX_BINARY"] = binary.path
        env["SHEPHERD_CODEX_VERSION"] = version
        env["SHEPHERD_CODEX_HOME"] = home.path
        env["SHEPHERD_CODEX_SESSION"] = session
        env["SHEPHERD_CODEX_MODEL"] = model.map { String($0.dropFirst("openai/".count)) }
        env["SHEPHERD_CODEX_THINKING"] = launch.thinking?.rawValue
        env["SHEPHERD_CODEX_SERVICE_TIER"] = agent.serviceTier.rawValue
        env["SHEPHERD_CODEX_REQUIRE_FAST"] = launch.requiresFast ? "1" : nil
        env["SHEPHERD_CODEX_SEED"] = launch.seedHistory?.path
        if agent.sideChatOf == nil {
            env[KestrelLaunch.hostToolsKey] = "1"
            if launch.threadsStartThreads { env["SHEPHERD_THREADS_START_THREADS"] = "1" }
            env["SHEPHERD_CODEX_MCP"] = try CodexTools.servers(agent: agent, cwd: cwd, launch: launch)
        }
        try Self.makeHome(home)
        if agent.coordinatorFor == nil {
            if !launch.skillDirectories.isEmpty {
                env["SHEPHERD_CODEX_SKILLS"] = String(decoding: try JSONEncoder().encode(launch.skillDirectories.map(\.path)), as: UTF8.self)
            }
            if let file = try AdapterSession.instructionsFile(cwd: cwd, launch: launch,
                                                              threadRules: agent.sideChatOf == nil && env["SHEPHERD_PANES"] != "0",
                                                              home: home, session: session) {
                env["SHEPHERD_CODEX_INSTRUCTIONS"] = file.path
            }
        }
        return SessionCommand(argv: [executable.path, Self.argument], env: env)
    }

    /// Blocking: it may verify codex and starts it. Signed out, it offers none, so the picker offers sign-in.
    func models() throws -> ModelListing { try models(forLaunch: false) }

    func models(forLaunch: Bool) throws -> ModelListing {
        guard case .ready(_, let binary) = discovery.refresh() else {
            throw Problem(description: discovery.unavailableReason ?? "Codex isn't available.")
        }
        try Self.makeHome(home)
        let environment = Self.processEnvironment(inherited: discovery.inherited(), loginPath: discovery.loginPath, home: home)
        return try Self.catalog(binary: binary, home: home, environment: environment, forLaunch: forLaunch)
    }

    /// Signed out is an answer, not a failure (`catalog`), so whatever is thrown leaves Codex possibly signed in.
    func listingFailed(_ error: any Error) -> Bool { true }
    var retriesFailedListing: Bool { true }

    /// A local backend can explicitly waive OpenAI auth. A missing reply cannot.
    static func accountReady(_ result: [String: Any]) throws -> Bool {
        if CodexAccounts.hasSupportedAccount(result) { return true }
        // NSNumber also bridges JSON 0 and 1 to Bool.
        if let required = result["requiresOpenaiAuth"] as? NSNumber, CFGetTypeID(required) == CFBooleanGetTypeID() {
            if !required.boolValue { return true }
            if result["account"] is NSNull { return false }
        }
        throw Problem(description: "Codex didn’t report its sign-in status.")
    }

    /// Asks a short-lived `codex app-server` whether it is signed in, then for every page of its models.
    static func catalog(binary: URL, home: URL, environment: [String: String], timeout: TimeInterval = 30, forLaunch: Bool = false) throws -> ModelListing {
        func line(_ frame: [String: Any]) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: frame, options: .withoutEscapingSlashes)
            data.append(10)
            return data
        }
        let hello = try line(["id": 1, "method": "initialize", "params": [
            "clientInfo": ["name": "shepherd", "title": "Shepherd", "version": "1"],
            "capabilities": ["experimentalApi": false, "requestAttestation": false],
        ] as [String: Any]])
        var cursors = Set<String>()
        var pending = Data(), asked = 1, rows: [[String: Any]] = [], listing: ModelListing?
        _ = try BoundedCommand.run([binary.path] + CodexConfiguration.serviceArguments,
            directory: home, directoryFD: nil, environment: environment, input: hello,
            timeout: timeout, outputLimit: 2 << 20, exchange: { chunk in
                pending.append(chunk)
                var reply = Data()
                while let end = pending.firstIndex(of: 10) {
                    let data = Data(pending[..<end])
                    pending.removeSubrange(...end)
                    // Notifications and the server's own requests carry a method; only answers are read.
                    guard let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          frame["method"] == nil, frame["id"] as? Int == asked else { continue }
                    guard let result = frame["result"] as? [String: Any] else { return nil }
                    asked += 1
                    switch asked {
                    case 2:
                        reply.append(try line(["method": "initialized"]))
                        reply.append(try line(["id": asked, "method": "account/read", "params": ["refreshToken": false]]))
                    case 3:
                        // Picker discovery follows the adapter's sign-out test. New launches
                        // need affirmative evidence that the account is ready or unnecessary.
                        let signedOut = !(result["account"] is [String: Any]) && result["requiresOpenaiAuth"] as? Bool == true
                        if forLaunch ? try !accountReady(result) : signedOut {
                            listing = ModelListing(models: [], defaultModel: nil)
                            return nil
                        }
                        reply.append(try line(["id": asked, "method": "model/list", "params": [String: Any]()]))
                    default:
                        guard let page = result["data"] as? [[String: Any]] else { return nil }
                        rows += page
                        // The picker can offer partial results. Launch routing needs proof
                        // that no later page could offer the same model as another harness.
                        let next = result["nextCursor"]
                        if let cursor = next as? String, asked < 24 {
                            if forLaunch, cursor.isEmpty || !cursors.insert(cursor).inserted { return nil }
                            reply.append(try line(["id": asked, "method": "model/list", "params": ["cursor": cursor]]))
                        } else {
                            if forLaunch, let next, !(next is NSNull) { return nil }
                            listing = Self.listing(rows)
                            return nil
                        }
                    }
                }
                return reply
            })
        guard let listing else { throw Problem(description: "Codex didn't return its models.") }
        return listing
    }

    /// `model/list`'s rows as Shepherd's catalog names them. Hidden models are left out, and efforts Shepherd has no
    /// level for ("ultra"). None lists "off", so it is not offered.
    static func listing(_ rows: [[String: Any]]) -> ModelListing {
        var models = [String](), plain = [String](), blind = [String](), preferred: String?
        var levels = [String: [String]](), tiers = [String: [String]]()
        var named = [(id: String, name: String?)]()
        for row in rows {
            guard row["hidden"] as? Bool != true, let model = row["model"] as? String, MuseHarness.validID(model) else { continue }
            let id = "openai/" + model
            guard !models.contains(id) else { continue }
            models.append(id)
            named.append((id, row["displayName"] as? String))
            if row["isDefault"] as? Bool == true { preferred = id }
            if let efforts = row["supportedReasoningEfforts"] as? [[String: Any]] {
                levels[id] = efforts.compactMap { $0["reasoningEffort"] as? String }.filter { ThinkingLevel(rawValue: $0) != nil }
                if levels[id]?.isEmpty == true { plain.append(id) }
            }
            if let offered = row["serviceTiers"] as? [[String: Any]], offered.contains(where: { $0["id"] as? String == "priority" }) {
                tiers[id] = [ServiceTier.standard.rawValue, ServiceTier.fast.rawValue]
            }
            if let kinds = row["inputModalities"] as? [String], !kinds.contains("image") { blind.append(id) }
        }
        return ModelListing(models: models, defaultModel: preferred ?? models.first, withoutThinking: plain,
                            thinkingLevels: levels.isEmpty ? nil : levels, serviceTiers: tiers.isEmpty ? nil : tiers,
                            withoutImages: blind, names: ModelListing.names(named))
    }
}
