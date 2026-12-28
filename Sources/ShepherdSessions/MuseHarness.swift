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
    var takesHistoryAsText: Bool { true }
    func pendingHandover(sessionID: String) -> (bytes: Int, refused: Bool, startsOver: Bool) {
        HarnessHistory.pending("handoff", in: home.appendingPathComponent("sessions/\(sessionID).msp.json"))
    }
    typealias Problem = HarnessProblem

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
        AdapterSession.transcript(sessionID: sessionID, home: home)
    }

    /// `AdapterSession.fork`.
    func fork(sessionID: String, cwd: String, sessionsRoot: URL) throws -> String? {
        try AdapterSession.fork(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot, home: home)
    }

    static func environment(home: URL, inherited: [String: String]) -> [String: String] {
        let allowed = ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL"]
        var env = inherited.filter { allowed.contains($0.key) }
        for kind in ["CONFIG", "STATE", "DATA", "CACHE"] {
            env["XDG_\(kind)_HOME"] = home.appendingPathComponent(kind.lowercased()).path
        }
        env["MUSE_HOME"] = home.path
        env["MUSE_SHELL_DROP_META_API_KEY"] = "1"
        // Keep Muse's subscription login in Shepherd's isolated XDG_CONFIG_HOME/muse/auth.json so Fleet can sync it cleanly.
        env["TBH_CREDENTIAL_BACKEND"] = "file"
        return env
    }

    /// What a full-access launch adds: the script its commands run, and the login PATH, SSH agent and proxies, which
    /// Muse Code's commands get from its own process when they start no zsh or bash. No key is among them.
    static func commandAccess(_ commands: [String: String]) -> [String: String] {
        guard commands[CommandEnvironment.key]?.isEmpty == false else { return [:] }
        let names = HarnessConnections.names(fullAccess: true)
        var env = (LoginShell.exported ?? [:]).filter { names.contains($0.key) }
        env["PATH"] = LoginShell.path
        return env.merging(commands) { $1 }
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
        env["SHEPHERD_HARNESS_ENGINE"] = id.rawValue
        env["SHEPHERD_DEFER_TOOLS"] = nil
        env["SHEPHERD_SOCKET"] = launch.socketPath
        env[SessionServer.harnessSessionKey] = session
        // Only interactive, unscoped threads opt in. Never inherit this grant from a parent.
        env["SHEPHERD_MUSE_FULL_ACCESS"] = nil
        env.merge(Self.settingsEnvironment(for: agent, environment: env, launch: launch)) { $1 }
        env.merge(Self.commandAccess(launch.toolEnvironment)) { $1 }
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
            if !launch.skillDirectories.isEmpty {
                env["SHEPHERD_MUSE_SKILLS"] = String(decoding: try JSONEncoder().encode(launch.skillDirectories.map(\.path)), as: UTF8.self)
            }
            if let file = try AdapterSession.instructionsFile(cwd: cwd, launch: launch,
                                                              threadRules: agent.sideChatOf == nil && env["SHEPHERD_PANES"] != "0",
                                                              home: home, session: session) {
                env["SHEPHERD_MUSE_INSTRUCTIONS"] = file.path
            }
        }
        return SessionCommand(argv: [executable.path, "--muse-rpc"], env: env)
    }

    func models() throws -> ModelListing { try models(revised: nil) }

    func models(revised: @escaping @Sendable (ModelListing) -> Void) throws -> ModelListing { try models(revised: Optional(revised)) }

    func models(revised: (@Sendable (ModelListing) -> Void)?, forLaunch: Bool = false) throws -> ModelListing {
        guard let binary else { return ModelListing(models: [], defaultModel: nil) }
        if MuseAccounts.supportsApp(Bundle.main.bundleIdentifier) { try MuseDistribution.verify(binary) }
        return try Self.catalog(binary: binary, home: home, environment: environment(), forLaunch: forLaunch, revised: revised)
    }

    /// Signed out, or refused by Meta, is an empty list (`catalog`), so whatever is thrown leaves Muse possibly signed in.
    func listingFailed(_ error: any Error) -> Bool { true }
    var retriesFailedListing: Bool { true }

    /// An unrecognized reply cannot authorize a saved model list.
    static func accountReady(_ state: String?, usingKey: Bool) throws -> Bool {
        switch state {
        case "accountLogin" where !usingKey: return true
        case "envKey" where usingKey, "apiKey" where usingKey: return true
        case "loggedOut": return false
        default: throw Problem(description: "Muse Code didn’t confirm the selected account.")
        }
    }

    /// Asks `muse serve` whether it is signed in, then for its models: it lists what it saved even when signed out, and none
    /// where it couldn't fetch any. A login or key Meta refuses still reads as signed in; with no saved list, only Muse's log
    /// tells that from the other failures, and it lists none as signed out does. Muse answers with a saved list at once and
    /// fetches the current one behind it, so with `revised` it is kept `refreshWait` longer and asked once more, after the
    /// caller has the first answer.
    static func catalog(binary: URL, home: URL, environment: [String: String], refreshWait: Duration = .seconds(3), forLaunch: Bool = false,
                        revised: (@Sendable (ModelListing) -> Void)? = nil) throws -> ModelListing {
        let first = FirstListing()
        @Sendable func ask() {
            do {
                // MSP can return a previous account's saved list immediately. Keep the
                // selected credential backend, but never reuse its model cache on launch.
                var env = environment
                var directory = home
                if forLaunch {
                    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    env["MUSE_HOME"] = directory.path
                    env["HOME"] = directory.path
                    for kind in ["CACHE", "DATA", "STATE"] {
                        env["XDG_\(kind)_HOME"] = directory.appendingPathComponent(kind.lowercased()).path
                    }
                }
                defer { if forLaunch { try? FileManager.default.removeItem(at: directory) } }
                try converse(binary: binary, home: directory, environment: env, forLaunch: forLaunch,
                             refreshWait: forLaunch || revised != nil ? refreshWait : nil,
                             answered: { first.give(.success($0)) }, revised: revised)
                first.give(.failure(Problem(description: "Muse Code didn't return its models.")))
            } catch { first.give(.failure(error)) }
        }
        if revised == nil { ask() } else { Thread.detachNewThread { ask() } }
        return try first.wait()
    }

    /// One `muse serve`. Never pass it `--no-session-log`: Muse then saves no list, and lists none until one is saved.
    private static func converse(binary: URL, home: URL, environment: [String: String], forLaunch: Bool, refreshWait: Duration?,
                                 answered: @escaping (ModelListing) -> Void, revised: ((ModelListing) -> Void)?) throws {
        let hello = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"shepherd","version":"1"},"capabilities":{"experimentalApi":true}}}"#
        func request(_ id: Int, _ method: String) -> Data {
            Data((#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{}}"# + "\n").utf8)
        }
        // A list not yet saved is fetched before it is answered, so this waits on the network.
        let timeout: TimeInterval = 30
        let deadline = ContinuousClock.now + .seconds(timeout)
        var pending = Data(), expected = 1, saved: ModelListing?, askAgain: ContinuousClock.Instant?, empty = false
        let deliver = answered
        var unconfirmed = false
        var accountState: String?
        var refreshed: ModelListing?
        var confirmed = false
        func discovered(_ rows: [[String: Any]]) -> ModelListing {
            var listing = Self.listing(rows)
            if unconfirmed { listing.failedHarnesses = [AgentEngine.muse.rawValue] }
            return listing
        }
        let exchange: (Data) throws -> Data? = { chunk in
            pending.append(chunk)
            var reply = Data()
            while let end = pending.firstIndex(of: 10) {
                let line = pending[..<end]
                pending.removeSubrange(...end)
                guard let frame = try JSONSerialization.jsonObject(with: line) as? [String: Any], frame["method"] == nil,
                      frame["id"] as? Int == expected else { continue }
                guard frame["jsonrpc"] as? String == "2.0" else { return nil }
                let result = frame["error"] == nil ? frame["result"] as? [String: Any] : nil
                // Only account/read can establish logout. Never infer it from
                // the number of rows in a model/list response.
                let accountReply = expected == 2
                func answered(_ listing: ModelListing) {
                    var listing = listing
                    if accountReply, result?["state"] as? String == "loggedOut" { listing.museEmptyReason = .loggedOut }
                    deliver(listing)
                }
                expected += 1
                switch expected - 1 {
                case 1:
                    guard result != nil else { return nil }
                    if forLaunch, environment["META_API_KEY"]?.isEmpty != false, result?["experimentalApi"] as? Bool != true {
                        throw Problem(description: "Muse Code cannot verify the subscription.")
                    }
                    reply.append(Data((#"{"jsonrpc":"2.0","method":"initialized"}"# + "\n").utf8))
                    reply.append(request(2, "account/read"))
                case 2:
                    let state = result?["state"] as? String
                    let usingKey = environment["META_API_KEY"]?.isEmpty == false
                    if forLaunch ? try !accountReady(state, usingKey: usingKey) : state == "loggedOut" {
                        answered(ModelListing(models: [], defaultModel: nil))
                        return nil
                    }
                    // Discovery may display a saved list. It must not become
                    // evidence that the selected account can launch a model.
                    accountState = state
                    unconfirmed = !forLaunch && (try? accountReady(state, usingKey: usingKey)) != true
                    reply.append(request(3, "model/list"))
                case 3:
                    guard let rows = result?["models"] as? [[String: Any]] else { return nil }
                    if forLaunch, let refreshWait {
                        // Only the subsequent read can authorize a launch. Do not
                        // complete FirstListing with the provisional answer.
                        askAgain = .now + refreshWait
                        continue
                    }
                    let found = discovered(rows)
                    guard !found.models.isEmpty else {
                        empty = true
                        return nil
                    }
                    answered(found)
                    guard let refreshWait else { return nil }
                    saved = found
                    askAgain = .now + refreshWait
                case 4 where forLaunch:
                    guard let rows = result?["models"] as? [[String: Any]] else { return nil }
                    refreshed = Self.listing(rows)
                    reply.append(request(5, "account/read"))
                case 5 where forLaunch:
                    confirmed = result?["state"] as? String == accountState
                    return nil
                default:
                    if let rows = result?["models"] as? [[String: Any]] {
                        let found = discovered(rows)
                        if !found.models.isEmpty, found != saved { revised?(found) }
                    }
                    return nil
                }
            }
            return reply
        }
        // Only the streaming mode can send on a timer, and it leaves the deadline to its owner.
        let timer: (() throws -> Data)? = refreshWait == nil ? nil : {
            guard ContinuousClock.now < deadline else { throw Problem(description: "Muse Code didn't answer in time.") }
            guard let due = askAgain, ContinuousClock.now >= due else { return Data() }
            askAgain = nil
            return request(4, "model/list")
        }
        let ran = try BoundedCommand.run([binary.path, "serve", "--disable-shell", "--disable-write"]
                                            + MuseConfiguration.contributorArguments(false), directory: home, directoryFD: nil,
                                         environment: environment, input: Data((hello + "\n").utf8), timeout: timeout,
                                         outputLimit: 2 << 20, exchange: exchange, streamInput: timer)
        let diagnostics = String(decoding: ran.errors, as: UTF8.self)
        if forLaunch, let refreshed {
            guard confirmed, !diagnostics.contains("model-catalog fetch failed") else {
                throw Problem(description: "Muse Code couldn’t verify the refreshed catalog.")
            }
            if !refreshed.models.isEmpty && !diagnostics.contains("model-catalog fetch rejected the credential") {
                return answered(refreshed)
            }
            empty = true
        }
        guard empty else { return }
        guard diagnostics.contains("model-catalog fetch rejected the credential") else {
            throw Problem(description: "Muse Code has no models to list yet.")
        }
        answered(ModelListing(models: [], defaultModel: nil, museEmptyReason: .rejected))
    }

    /// The first thing an ask said, for a caller that doesn't wait for the rest.
    private final class FirstListing: @unchecked Sendable {
        private let lock = NSLock()
        private let given = DispatchSemaphore(value: 0)
        private var result: Result<ModelListing, any Error>?

        func give(_ next: Result<ModelListing, any Error>) {
            lock.withLock {
                guard result == nil else { return }
                result = next
                given.signal()
            }
        }

        func wait() throws -> ModelListing {
            given.wait()
            return try lock.withLock { result! }.get()
        }
    }

    /// Every thread on this Mac that a person can watch, one another thread started and a design's included. Work that
    /// runs unattended or comes from another Mac asks first, and so does a thread it starts, or one whose starter isn't known.
    static func fullAccess(for agent: Agent, environment: [String: String] = [:]) -> Bool {
        agent.sideChatOf == nil && agent.coordinatorFor == nil && agent.projectWorkerFor == nil
            && agent.executionFor == nil && agent.automationOrigin == nil && agent.dispatchedFrom == nil
            && (agent.startedBy == nil || agent.startedBy?.asksFirst == false)
            && environment["SHEPHERD_AUTOMATION"] == nil && environment["SHEPHERD_LOOP_STEP"] == nil
    }

    /// What a thread on `engine` gets: what already asks always does, and Ask before acting can only make more of them ask.
    static func fullAccess(for agent: Agent, environment: [String: String], engine: AgentEngine,
                           options: HarnessSettings.Values) -> Bool {
        fullAccess(for: agent, environment: environment) && !HarnessSettings.asksFirst(engine.rawValue, in: options)
    }

    /// A thread's access grant and its page's settings, for the adapter.
    static func settingsEnvironment(for agent: Agent, environment: [String: String], launch: AgentHarnessLaunch) -> [String: String] {
        // Threads that already ask stay as they are; one a switch made ask, and what it starts, asks the person.
        let asks = launch.askedByStarter && HarnessSettings.anyAsksFirst(in: launch.options)
            || HarnessSettings.asksFirst("muse", in: launch.options) && fullAccess(for: agent, environment: environment)
        var env = MuseConfiguration.optionEnvironment(launch.options, asks: asks)
        if fullAccess(for: agent, environment: environment, engine: .muse, options: launch.options) { env["SHEPHERD_MUSE_FULL_ACCESS"] = "1" }
        return env
    }

    static func listing(_ rows: [[String: Any]]) -> ModelListing {
        var models = [String](), plain = [String](), levels = [String: [String]](), contexts = [String: String](), preferred: String?
        var named: [(id: String, name: String?)] = []
        for row in rows {
            guard let model = row["modelId"] as? String, validID(model) else { continue }
            let id = "meta/" + model
            guard !models.contains(id) else { continue }
            models.append(id)
            named.append((id, row["displayLabel"] as? String))
            if row["isDefault"] as? Bool == true { preferred = id }
            let variants = row["variants"] as? [String]
            if variants?.isEmpty == true { plain.append(id) }
            levels[id] = (variants ?? []).map { $0 == "none" ? "off" : $0 }.filter { ThinkingLevel(rawValue: $0) != nil }
            if let limit = row["contextLimit"] as? Int, limit >= 1000 { contexts[id] = "\(limit / 1000)K" }
        }
        return ModelListing(models: models, defaultModel: preferred ?? models.first,
                            withoutThinking: plain,
                            thinkingLevels: levels.isEmpty ? nil : levels, contexts: contexts.isEmpty ? nil : contexts,
                            names: ModelListing.names(named))
    }
}
