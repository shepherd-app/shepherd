import Foundation
import ShepherdCore
import ShepherdProtocol

/// Google's Antigravity CLI as a harness: the `agy` Shepherd installed, served to the host by `Shepherd --antigravity-rpc`.
/// agy owns its sign-in, so its threads keep the person's `HOME`; Shepherd's own files are in `home`.
struct AntigravityHarness: AgentHarness {
    static let argument = "--antigravity-rpc"

    let home: URL
    var discovery: AntigravityDiscovery = .shared
    var catalog: AntigravityModelCache = .shared
    let id = AgentEngine.antigravity
    let name = "Antigravity"
    /// The adapter has no restart recovery.
    var continuesInterruptedTurns: Bool { false }
    var takesHistoryAsText: Bool { true }
    func pendingHandover(sessionID: String) -> (bytes: Int, refused: Bool, startsOver: Bool) {
        HarnessHistory.pending("handoff", in: home.appendingPathComponent("sessions/\(sessionID).acp.json"))
    }
    /// Antigravity's home, beside pi's.
    static func home(beside piHome: URL) -> URL {
        piHome.deletingLastPathComponent().appendingPathComponent("antigravity", isDirectory: true)
    }

    var note: String {
        switch discovery.snapshot {
        case nil: "Checking"
        case .missing?: "Not installed"
        case .tooOld(let version)?: "\(version), needs \(AntigravityInstallation.minimumVersion)"
        case .ready(let version, _)?: version
        case .unsigned?: "Not signed by Google"
        case .unreadable?: "Couldn’t read its version"
        }
    }

    /// Whether an agy that threads can run on is installed; nil until the first look at one finishes.
    var installed: Bool? { discovery.snapshot.map { $0.reason == nil } }

    struct Problem: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    /// Side chats and coordinators must not edit or run commands, and `agy acp` documents no way to stop it.
    func runs(_ config: NewAgentConfig) -> Bool { config.sideChatOf == nil && config.coordinatorFor == nil }

    func transcript(sessionID: String, cwd: String) -> URL? {
        guard MuseHarness.validID(sessionID) else { return nil }
        let file = home.appendingPathComponent("sessions/\(sessionID).harness-transcript")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// `MuseHarness.fork`: what Shepherd keeps of the thread, copied into a new Pi session.
    func fork(sessionID: String, cwd: String, sessionsRoot: URL) throws -> String? {
        guard let file = transcript(sessionID: sessionID, cwd: cwd), HarnessHistory.seed(transcript: file) != nil else { return nil }
        let child = UUID().uuidString.lowercased()
        guard try HarnessHistory.appendToPi(transcript: file, sessionID: child, cwd: cwd, sessionsRoot: sessionsRoot, model: nil) > 0 else { return nil }
        return child
    }

    static func validModel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.contains("..")
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/".contains($0)) }
    }

    func check(model: String) throws {
        guard model.hasPrefix("google/"), Self.validModel(String(model.dropFirst("google/".count))) else {
            throw Problem(description: "Choose an Antigravity model for this thread.")
        }
        if let reason = discovery.unavailableReason { throw Problem(description: reason) }
    }

    /// Google's documented switch for agy's updater: only Shepherd changes its copy.
    static let noUpdates = (name: "AGY_CLI_DISABLE_AUTO_UPDATE", value: "true")

    /// What agy and its adapter are started with: no API key variables, so a key in a shell can't change who pays.
    static func environment(inherited: [String: String], loginPath: String?, fullAccess: Bool = false) -> [String: String] {
        let allowed = ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL"]
            + HarnessConnections.names(fullAccess: fullAccess)
        var env = inherited.filter { allowed.contains($0.key) }
        if let loginPath { env["PATH"] = loginPath }
        env[noUpdates.name] = noUpdates.value
        return env
    }

    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        let model = launch.model ?? ""
        try check(model: model)
        guard agent.sideChatOf == nil, agent.coordinatorFor == nil else {
            throw Problem(description: "Antigravity can't run this kind of thread yet.")
        }
        let session = agent.effectivePiSessionID
        guard case .ready(_, let binary)? = discovery.snapshot, MuseHarness.validID(session),
              let executable = Bundle.main.executableURL else {
            throw Problem(description: "Antigravity couldn't open this session.")
        }
        // Muse Code's rule for who runs without asking, decided on every launch and never inherited from a parent.
        let fullAccess = MuseHarness.fullAccess(for: agent, environment: launch.toolEnvironment, engine: id, options: launch.options)
        var env = Self.environment(inherited: discovery.inherited(), loginPath: discovery.loginPath, fullAccess: fullAccess)
        env.merge(launch.toolEnvironment) { $1 }
        env["SHEPHERD_AGENT_ID"] = agent.id.rawValue
        env["SHEPHERD_HARNESS_ENGINE"] = id.rawValue
        env["SHEPHERD_DEFER_TOOLS"] = nil
        env["SHEPHERD_SOCKET"] = launch.socketPath
        env[SessionServer.harnessSessionKey] = session
        env["SHEPHERD_ANTIGRAVITY_FULL_ACCESS"] = fullAccess ? "1" : nil
        let share = HarnessSettings.value(id.rawValue, HarnessSettings.Option.compactAt, in: launch.options)
        env[AntigravityConfiguration.compactKey] = share == HarnessSetting.unset ? nil : share
        env["SHEPHERD_ANTIGRAVITY_BINARY"] = binary.path
        env["SHEPHERD_ANTIGRAVITY_HOME"] = home.path
        env["SHEPHERD_ANTIGRAVITY_SESSION"] = session
        env["SHEPHERD_ANTIGRAVITY_MODEL"] = String(model.dropFirst("google/".count))
        env["SHEPHERD_ANTIGRAVITY_THINKING"] = launch.thinking?.rawValue
        env["SHEPHERD_ANTIGRAVITY_SEED"] = launch.seedHistory?.path
        env[KestrelLaunch.hostToolsKey] = "1"
        if launch.threadsStartThreads { env["SHEPHERD_THREADS_START_THREADS"] = "1" }
        env["SHEPHERD_ANTIGRAVITY_MCP"] = try AntigravityTools.servers(agent: agent, cwd: cwd, launch: launch)
        if !launch.skillDirectories.isEmpty {
            env["SHEPHERD_ANTIGRAVITY_SKILLS"] = String(decoding: try JSONEncoder().encode(launch.skillDirectories.map(\.path)), as: UTF8.self)
        }
        var sections = [KestrelLaunch.instructions(cwd: cwd, instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome)]
        if env["SHEPHERD_PANES"] != "0" { sections.append(KestrelLaunch.threadRules) }
        sections.append(KestrelLaunch.subagentRules(launch.toolEnvironment))
        let prompt = sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
        if !prompt.isEmpty {
            guard let file = KestrelSessionFile.promptURL(sessionID: session, home: home) else {
                throw Problem(description: "This thread's conversation id can't name a file.")
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try PiHome.write(Data(prompt.utf8), to: file, mode: 0o600)
            env["SHEPHERD_ANTIGRAVITY_INSTRUCTIONS"] = file.path
        }
        return SessionCommand(argv: [executable.path, Self.argument], env: env)
    }

    /// Blocking: it may verify agy and start it.
    func models() throws -> ModelListing { try models(fresh: false) }

    /// Launches must bypass saved answers, but must still serialize access to probe/session.json.
    func models(fresh: Bool) throws -> ModelListing {
        guard case .ready(_, let binary) = discovery.refresh() else {
            throw Problem(description: discovery.unavailableReason ?? "Antigravity isn't available.")
        }
        let environment = Self.environment(inherited: discovery.inherited(), loginPath: discovery.loginPath)
        return try catalog.models(binary: binary, fresh: fresh) {
            do {
                return try AntigravityModels.probe(binary: binary, home: home, environment: environment)
            } catch let error where listingFailed(error) && AntigravityModels.signedIn(binary: binary, environment: environment, timeout: 3) == false {
                // agy needn't say that signing in is what it lacks.
                throw AntigravityModels.Failure.signedOut
            }
        }
    }

    func listingFailed(_ error: any Error) -> Bool { (error as? AntigravityModels.Failure) != .signedOut }
    var retriesFailedListing: Bool { true }

    func forgetFailedListing() { catalog.forgetFailure() }
}

/// An Antigravity thread's conversation for the Mac app, which reads its own threads' files.
public enum AntigravitySessionFile {
    public static func home(beside piHome: URL) -> URL { AntigravityHarness.home(beside: piHome) }

    public static func transcript(sessionID: String, cwd: String, home: URL) -> URL? {
        AntigravityHarness(home: home).transcript(sessionID: sessionID, cwd: cwd)
    }

    /// `AntigravityHarness.fork`.
    public static func fork(sessionID: String, cwd: String, sessionsRoot: URL, home: URL) throws -> String? {
        try AntigravityHarness(home: home).fork(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot)
    }
}
