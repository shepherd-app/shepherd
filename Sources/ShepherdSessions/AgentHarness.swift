import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What a harness's launch reads, resolved by the host: the thread's model and thinking level (its own, else its
/// space's or the host's default), and where Shepherd's things are.
public struct AgentHarnessLaunch: Sendable {
    /// `provider/model`, as Shepherd's catalog names it; nil when nothing names one.
    public var model: String?
    public var thinking: ThinkingLevel?
    /// The user's home folder, which is no project.
    public var userHome: String
    /// The host's extension socket.
    public var socketPath: String
    /// The host’s shared AGENTS.md lives here. APPEND_SYSTEM.md is for Pi only.
    public var instructionsDirectory: URL
    /// Folders of skills (`<name>/SKILL.md`) and of prompt templates (`<name>.md`) the thread is offered, the earlier
    /// overriding the later: the space's own, then Settings ▸ Skills'.
    public var skillDirectories: [URL] = []
    public var promptDirectories: [URL] = []
    /// Settings ▸ Agents ▸ Threads can start threads.
    public var threadsStartThreads = false
    /// Settings ▸ a harness's page: what a person changed for it.
    public var options: HarnessSettings.Values = [:]
    /// Only the thread that started it keeps this one from full access, and that thread asks because of Ask before acting.
    public var askedByStarter = false
    var requiresFast = false
    public var toolEnvironment: [String: String] = [:]
    /// Settings ▸ Tools ▸ MCP servers that a pi thread in the same folder would get (`KestrelMCP`). Shepherd's own
    /// tools are not among them.
    public var mcp = KestrelMCP.Servers()
    /// Shepherd's Pi home directory (holds `mcp-auth.json` for OAuth MCP sign-ins). Nil in unit tests without one.
    public var piHome: URL? = nil
    /// Trimming, compaction, the model's window and who describes pictures (`KestrelLaunch.Context`).
    public var context = KestrelLaunch.Context()
    /// Another harness's conversation the thread takes before it serves (`HarnessHistory.seed`): a thread that changed
    /// harness, or one that starts here on a conversation pi had. Nil for none.
    public var seedHistory: URL?

    /// Resolve access in the host. Native tools need the same policy as Pi, but no extension scripts.
    static func tools(for agent: Agent, settings: AgentLaunchSettings, isAutomation: Bool,
                      driver: String? = ComputerUseExtension.driver()) -> [String: String] {
        var env = [
            "SHEPHERD_PANES": AgentLaunch.wantsPanes(for: agent, enabled: settings.panes) ? "1" : "0",
            "SHEPHERD_REVIEW": AgentLaunch.wantsReview(for: agent, enabled: settings.review) ? "1" : "0",
        ]
        if AgentLaunch.wantsBrowser(for: agent, enabled: settings.browser) { env["SHEPHERD_EXT_BROWSER"] = "1" }
        if AgentLaunch.wantsComputerUse(for: agent, enabled: settings.computerUse, isAutomation: isAutomation), let driver {
            env["SHEPHERD_COMPUTER_USE"] = driver
            env["SHEPHERD_COMPUTER_USE_HOME"] = ComputerUseExtension.home()
        }
        // A design's agent draws its own design (`SHEPHERD_DESIGN_ID`), as pi's design extension is given it; an ordinary thread
        // may target designs while Settings ▸ Experiments ▸ Design tool is on.
        if let design = agent.designID {
            env["SHEPHERD_DESIGN_ID"] = design.rawValue
        } else if settings.designTool && agent.coordinatorFor == nil
            && (!isAutomation || agent.automationOrigin?.loopStep?.step == .solutions) {
            env["SHEPHERD_DESIGN_TOOLS"] = "1"
        }
        if AgentLaunch.wantsDesignReferences(for: agent, enabled: settings.designReferences, designTool: settings.designTool),
           !agent.designGrants.isEmpty { env["SHEPHERD_DESIGN_REFS"] = "granted" }
        if isAutomation { env["SHEPHERD_AUTOMATION"] = "1" }
        if agent.orchestrator != nil, agent.sideChatOf == nil { env[OrchestratorExtension.environmentKey] = "1" }
        if (agent.startedBy?.orchestratorWork != nil || agent.dispatchedFrom?.orchestratorWork != nil), agent.sideChatOf == nil, agent.orchestrator == nil {
            env[OrchestratorExtension.environmentKey] = "worker"
        }
        // What pi's extensions give a thread, which the host gives a Kestrel thread itself (`KestrelFeatures`): ask_user
        // where a person watches, the goal controller, and a title while the thread's name is open.
        // A side chat (`/btw`) asks nothing, keeps no goal and runs no hook, as pi's read-only one doesn't; nor does a Project's
        // coordinator, which pi starts with its status and Project extensions only and which works through the Project's tools.
        let sideChat = agent.sideChatOf != nil
        let coordinator = agent.coordinatorFor != nil
        if !isAutomation, !sideChat, !coordinator { env[AskExtension.environmentKey] = "1" }
        env[GoalExtension.environmentKey] = sideChat || coordinator ? "" : "1"
        // Settings ▸ Agents ▸ Load rarely used tools on demand (`KestrelDeferred`); a design's agent works from all of them.
        if settings.deferTools, agent.designID == nil, !coordinator { env["SHEPHERD_DEFER_TOOLS"] = "1" }
        // Settings ▸ Agents ▸ Image reading model, for when the thread switches to a model that can't view pictures.
        if !settings.visionModel.isEmpty { env["SHEPHERD_VISION_MODELS"] = settings.visionModel }
        env["SHEPHERD_GOALS_ENABLED"] = settings.goals && !sideChat && !coordinator ? "1" : "0"
        if !agent.nameIsFinal, !coordinator {
            env["SHEPHERD_NEEDS_NAME"] = "1"
            if !settings.textGenerationModel.isEmpty { env["SHEPHERD_TEXT_GENERATION_MODELS"] = settings.textGenerationModel }
        }
        // Settings ▸ Agents ▸ Subagents: the host runs this thread's helpers (`HostChildren`), as pi's children extension does a
        // pi thread's, with the same switches and defaults. A side chat starts none, as pi's read-only one can't.
        if agent.coordinatorFor == nil, !sideChat {
            env[HostChildren.environmentKey] = "1"
            env["SHEPHERD_NATIVE_CHILDREN"] = settings.nativeSubagents ? "1" : "0"
            env["SHEPHERD_SUBAGENT_DISPLAY"] = settings.subagentDisplay ? "1" : "0"
            env.merge(settings.childEnvironment) { $1 }
        }
        if let origin = agent.automationOrigin, let step = origin.loopStep {
            env["SHEPHERD_LOOP_STEP"] = "\(origin.automationID.rawValue):\(step.cycleID.uuidString):\(step.step.rawValue)"
        }
        return env
    }

    public init(model: String?, thinking: ThinkingLevel?, userHome: String, socketPath: String,
                instructionsDirectory: URL = ShepherdPaths.instructionsDirectory()) {
        self.model = model
        self.thinking = thinking
        self.userHome = userHome
        self.socketPath = socketPath
        self.instructionsDirectory = instructionsDirectory
    }
}

/// An agent harness other than pi that can run a thread (`SessionServer.harnesses`). Kestrel is the first.
///
/// The contract is the process its command starts: it serves one thread on stdin and stdout in the RPC wire pi speaks
/// (`RPCWire`: `get_state`, `get_messages` with a millisecond `timestamp` on every message, `prompt`, `abort`, and the
/// `agent_start` … `agent_settled` events), and reopens the same conversation when started again with the same session
/// id. A harness that speaks another protocol plugs in as an adapter process that translates to this one.
///
/// What pi's extensions do for a pi thread the host does for these from the wire alone: the thread's status is the
/// engine's runs, it wears its first message as its name, and its model and thinking level are kept in its agent record
/// and handed to each launch.
public protocol AgentHarness: Sendable {
    var id: AgentEngine { get }
    /// As the person reads it: "Kestrel".
    var name: String { get }
    /// One or two words under the name in Settings ▸ Harnesses: "Experimental".
    var note: String { get }
    /// The models it can run now, as "provider/id" in the names Shepherd's catalog uses, for the pickers. Blocking (it
    /// may start a process or ask a provider): never called on the server queue or main. Empty when it has none; throws
    /// when it couldn't find out.
    func models() throws -> ModelListing
    /// `models()`, for a harness that may have a newer list just behind its answer: `revised` is then given it, later and
    /// from another thread.
    func models(revised: @escaping @Sendable (ModelListing) -> Void) throws -> ModelListing
    /// Whether an ask that failed and left nothing to show is made again without anyone asking.
    var retriesFailedListing: Bool { get }
    /// Whether `error`, which `models()` threw, leaves the harness possibly signed in: its pickers then offer to ask again,
    /// not to sign in.
    func listingFailed(_ error: any Error) -> Bool
    /// Drops a failure `models()` would throw again without asking. Blocking, as `models()` is.
    func forgetFailedListing()
    /// Whether a new agent can start on this harness. One that can't starts on pi.
    func runs(_ config: NewAgentConfig) -> Bool
    /// The command that serves `agent`'s thread in `cwd`. What it throws is said in the thread as why it can't start.
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand
    /// Throws why it can't run `model` ("provider/id"), before a thread moves to it.
    func check(model: String) throws
    /// Whether changing a running thread from `current` to `model` needs its engine started again (a provider it can't
    /// change in place), which the host does as it moves a thread between harnesses.
    func relaunches(from current: String?, to model: String) -> Bool
    /// The conversation it keeps for `sessionID` in `cwd`, as a file of RPC messages one per line (what `get_messages`
    /// answers), when there is one: what the host gives another harness when the thread moves there.
    func transcript(sessionID: String, cwd: String) -> URL?
    /// Whether it can take over a turn another harness held part way (`get_restart_recovery`, `resume_session`). A thread
    /// moving to one that can't moves when its run ends.
    var continuesInterruptedTurns: Bool { get }
    /// Whether another harness's conversation reaches its model as text in one message, which has to fit: a longer one is
    /// compacted before the thread moves here.
    var takesHistoryAsText: Bool { get }
    /// The conversation it was handed for `sessionID` and hasn't got through to its model yet,
    /// whether that model refused its last turn as too long, so its own session is no use either, and whether the harness
    /// starts over with all of the conversation anyway (its session may or may not have taken what it was handed).
    func pendingHandover(sessionID: String) -> (bytes: Int, refused: Bool, startsOver: Bool)
    /// Whether its threads can have a goal. A thread whose goal is working never moves to one that can't.
    var keepsGoals: Bool { get }
}

extension AgentHarness {
    public func listingFailed(_ error: any Error) -> Bool { false }
    public func forgetFailedListing() {}
    public func models(revised: @escaping @Sendable (ModelListing) -> Void) throws -> ModelListing { try models() }
    public var retriesFailedListing: Bool { false }
    public func check(model: String) throws {}
    public func relaunches(from current: String?, to model: String) -> Bool { false }
    public func transcript(sessionID: String, cwd: String) -> URL? { nil }
    public var continuesInterruptedTurns: Bool { true }
    public var takesHistoryAsText: Bool { false }
    public func pendingHandover(sessionID: String) -> (bytes: Int, refused: Bool, startsOver: Bool) { (0, false, false) }
    public var keepsGoals: Bool { true }
}

public enum AgentHarnessLaunchLine {
    /// A line that starts nothing and says why, so the thread keeps its place with the reason
    /// (`NativeStartProblem.Kind.exited`, whose lines are the reason).
    public static func refused(_ reason: String) -> PiLaunch.Line {
        PiLaunch.Line(script: "print -r -u2 -- \(PiLaunch.quoted(reason)); exit \(PiLaunch.refusedExitCode)")
    }
}

/// Kestrel as a harness (`KestrelLaunch`).
public struct KestrelHarness: AgentHarness {
    public var engine: KestrelEngine

    public init(_ engine: KestrelEngine = .app) { self.engine = engine }

    public var id: AgentEngine { .kestrel }
    public var name: String { "Kestrel" }
    public var note: String { KestrelEngine.version }
    /// Signed out is an empty list, so whatever `models()` throws leaves Kestrel possibly signed in.
    public func listingFailed(_ error: any Error) -> Bool { true }
    public var retriesFailedListing: Bool { true }

    /// What Kestrel's own `--list-models` prints: the models of each provider signed in or keyed on this Mac.
    public func models() throws -> ModelListing {
        struct Listed: Decodable {
            struct Model: Decodable {
                var provider: String
                var id: String
                var name: String?
                var reasoning: Bool?
                var thinkingLevels: [String]?
                var images: Bool?
                var contextWindow: Int?
                var serviceTiers: [String]?
            }
            var models: [Model]
        }
        let process = Process(), output = Pipe()
        let command = engine.command
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst()) + ["--list-models"]
        process.environment = ProcessInfo.processInfo.environment.merging(engine.environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // It may ask a provider for its list: one that never answers is stopped, and fails this time.
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        // Read to the end before waiting: a list longer than the pipe's buffer would otherwise never finish.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let listed = try JSONDecoder().decode(Listed.self, from: data)
        // Kestrel's provider, as the catalog names it.
        let names = ["openai": "openai-codex", "openai-api": "openai", "kimi": "kimi-coding", "gemini": "google"]
        var ids: [String] = [], plain: [String] = [], blind: [String] = [], levels: [String: [String]] = [:], contexts: [String: String] = [:]
        var tiers: [String: [String]] = [:], named: [(id: String, name: String?)] = []
        for model in listed.models {
            let id = (names[model.provider] ?? model.provider) + "/" + model.id
            ids.append(id)
            named.append((id, model.name))
            if model.reasoning == false { plain.append(id) } else if let offered = model.thinkingLevels, !offered.isEmpty { levels[id] = ["off"] + offered }
            if model.images == false { blind.append(id) }
            if let offered = model.serviceTiers?.filter({ ServiceTier(rawValue: $0) != nil }), offered.count > 1 { tiers[id] = offered }
            if let window = model.contextWindow { contexts[id] = window >= 1_000_000 ? "\(window / 1_000_000)M" : "\(window / 1000)K" }
        }
        return ModelListing(models: ids, defaultModel: ids.first, withoutThinking: plain, thinkingLevels: levels.isEmpty ? nil : levels,
                            serviceTiers: tiers.isEmpty ? nil : tiers, contexts: contexts.isEmpty ? nil : contexts, withoutImages: blind,
                            names: ModelListing.names(named))
    }
    /// A fork, a side chat or a thread another Mac moved here continues a Kestrel conversation its caller copied (`KestrelSessionFile`).
    public func runs(_ config: NewAgentConfig) -> Bool { true }

    public func check(model: String) throws { _ = try KestrelLaunch.model(model, endpointProviders: engine.endpointProviders) }

    /// Kestrel changes a model in place, but not its provider.
    public func relaunches(from current: String?, to model: String) -> Bool {
        let endpoints = engine.endpointProviders
        guard let next = try? KestrelLaunch.model(model, endpointProviders: endpoints) else { return false }
        guard let current, let now = try? KestrelLaunch.model(current, endpointProviders: endpoints) else { return true }
        return now.provider != next.provider || now.label != next.label
    }

    public func transcript(sessionID: String, cwd: String) -> URL? {
        let url = engine.sessionFile(sessionID: sessionID, cwd: cwd).deletingPathExtension().appendingPathExtension("harness-transcript")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        try KestrelLaunch.command(for: agent, cwd: cwd, engine: engine, model: launch.model, thinking: launch.thinking,
                                  instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome,
                                  socketPath: launch.socketPath, skillDirectories: launch.skillDirectories,
                                  promptDirectories: launch.promptDirectories, threadsStartThreads: launch.threadsStartThreads,
                                  toolEnvironment: launch.toolEnvironment, mcp: launch.mcp, context: launch.context,
                                  seedHistory: launch.seedHistory)
    }
}

/// Which harnesses are on and what they offer New thread, read off the server queue (`SessionServer.offeredModels`).
final class HarnessOffer: @unchecked Sendable {
    private let lock = NSLock()
    private var switched: [String: Bool] = [:]
    let launchProbes = LaunchProbes()
    let piCatalog: PiModelCatalog
    private var switchRevision = 0
    private var generation = 0
    /// What the last listing sent to a picker called its models (`ModelListing.names`).
    private var names: [String: String] = [:]
    private var cache: [AgentEngine: (runtime: URL?, until: Date, listing: ModelListing, failed: Bool)] = [:]
    /// Counts each harness's own invalidations, so an answer asked for before one isn't kept.
    private var versions: [AgentEngine: Int] = [:]
    /// One ask of a harness at a time: whoever waited reads its answer instead of starting another process.
    private var asking: [AgentEngine: NSLock] = [:]
    private var refreshing: Set<AgentEngine> = []
    /// What a harness listed before its models may have changed (`invalidate`), or before this host started (`saved`): what a
    /// picker is given until the harness answers again. Never empty, and never for whoever needs the current list.
    private var earlier: [AgentEngine: ModelListing] = [:]
    private let saved: HarnessListingStore
    private var recalled: Set<AgentEngine> = []
    private var toldOfModels: (@Sendable () -> Void)?
    /// How long to wait before each ask made on its own after a failed one (`AgentHarness.retriesFailedListing`).
    private let retryDelays: [TimeInterval]
    private let after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    private var retried: [AgentEngine: Int] = [:]
    /// The version each harness's pending wait was made under.
    private var waiting: [AgentEngine: Int] = [:]

    /// Runs when asking a harness again found its models had changed, whoever asked: what clients hold is then old.
    var modelsChanged: (@Sendable () -> Void)? {
        get { lock.withLock { toldOfModels } }
        set { lock.withLock { toldOfModels = newValue } }
    }

    private var codexFound: CodexDiscovery
    private var toldOfCodex: (@Sendable () -> Void)?
    /// What says whether this Mac's codex can run (`SessionServer.harnesses`' Codex).
    var codex: CodexDiscovery {
        get { lock.withLock { codexFound } }
        set {
            let old = lock.withLock { () -> CodexDiscovery in
                let old = codexFound
                codexFound = newValue
                return old
            }
            guard old !== newValue else { return }
            old.unwatch(self)
            follow(newValue)
        }
    }

    /// Runs once a look finds another codex, its models already invalidated. A thread's start or a model listing can be
    /// the first to look after an update.
    var codexChanged: (@Sendable () -> Void)? {
        get { lock.withLock { toldOfCodex } }
        set { lock.withLock { toldOfCodex = newValue } }
    }

    private var discovery: AntigravityDiscovery
    /// What says whether this Mac's agy can run (`SessionServer.harnesses`' Antigravity).
    var antigravity: AntigravityDiscovery {
        get { lock.withLock { discovery } }
        set { lock.withLock { discovery = newValue } }
    }
    let piAuthFile: URL
    /// Codex's sign-in file in Shepherd's own `CODEX_HOME`: stamped, never read.
    let codexAuthFile: URL
    let runtimes: HarnessRuntimeStore?
    private let downloadedRuntime: HarnessRuntimeStore

    /// `saved` is where the lists are kept between launches of the host; nil keeps none.
    init(pi: PiSetup, saved: URL? = nil, retryDelays: [TimeInterval] = [2, 5, 15, 30, 60],
         after: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = {
             DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + $0, execute: $1)
         }) {
        piAuthFile = pi.files.directory.appendingPathComponent("auth.json")
        codexAuthFile = CodexSessionFile.home(beside: pi.files.directory).appendingPathComponent("auth.json")
        piCatalog = pi.catalog
        self.saved = HarnessListingStore(directory: saved)
        self.retryDelays = retryDelays
        self.after = after
        #if SHEPHERD_MANAGED_ENGINES
        runtimes = pi.engine.managedRoot.map(HarnessRuntimeStore.init(root:))
        #else
        runtimes = nil
        #endif
        downloadedRuntime = runtimes ?? HarnessRuntimeStore(root: pi.home.deletingLastPathComponent().appendingPathComponent("harnesses"))
        discovery = .of(downloadedRuntime)
        codexFound = .of(downloadedRuntime)
        follow(codexFound)
    }

    deinit { codexFound.unwatch(self) }

    private func follow(_ discovery: CodexDiscovery) {
        discovery.watch(self) { [weak self] in
            guard let self else { return }
            self.invalidate(.codex)
            self.codexChanged?()
        }
    }

    func runtimeStore(for engine: AgentEngine) -> HarnessRuntimeStore? {
        if engine == .codex { return codex.runtimes }
        if engine == .antigravity { return antigravity.runtimes }
        return engine == .muse || engine == .claude ? downloadedRuntime : runtimes
    }

    /// Installation is opt-in for managed engines. A bundled build still ships with only Pi on.
    func isOn(_ engine: AgentEngine) -> Bool {
        let store = runtimeStore(for: engine)
        if let store, store.active(engine.rawValue) == nil { return false }
        // Installed isn't enough: it must also be signed and new enough.
        if engine == .codex {
            guard case .ready? = codex.snapshot else { return false }
        }
        if engine == .antigravity {
            guard case .ready? = antigravity.snapshot else { return false }
        }
        return enabled(engine)
    }

    /// Setting only. Launch discovery distinguishes switched off from missing or still checking.
    func enabled(_ engine: AgentEngine) -> Bool {
        let managed = runtimeStore(for: engine) != nil
        return lock.withLock { switched[engine.rawValue] ?? (managed || engine == .pi) }
    }

    func set(_ switched: [String: Bool]) -> Bool {
        lock.withLock {
            guard self.switched != switched else { return false }
            self.switched = switched
            switchRevision += 1
            return true
        }
    }

    /// Rises when a harness's models may have changed (`invalidate`).
    var invalidations: Int { lock.withLock { generation } }

    func revision(of id: AgentEngine) -> Int { lock.withLock { switchRevision + (versions[id] ?? 0) } }

    func invalidate(_ id: AgentEngine) {
        lock.withLock {
            generation += 1
            versions[id, default: 0] += 1
            if let kept = cache[id], !kept.failed { earlier[id] = kept.listing.models.isEmpty ? nil : kept.listing }
            cache[id] = nil
            retried[id] = nil
        }
    }

    /// Has the next look at each harness whose list failed ask it again. Blocking, as `offer` is.
    func retryFailed(_ harnesses: [any AgentHarness]) {
        for harness in harnesses {
            harness.forgetFailedListing()
            if lock.withLock({ cache[harness.id]?.failed == true }) { invalidate(harness.id) }
        }
    }

    func models(of harness: any AgentHarness, clock: @escaping () -> Date = { Date() }) -> ModelListing { offer(of: harness, clock: clock).listing }

    func remember(names: [String: String]?) { lock.withLock { self.names = names ?? [:] } }

    /// The name a picker was last given for `model` (`AgentEngine.qualified`). Never asks a harness, so a thread's move
    /// doesn't wait on one; nil when no picker has read the models since the host started.
    func name(of model: String) -> String? { lock.withLock { names[model] } }

    /// A harness's models, asked for at most once a minute: the ask starts a process and may reach a provider. An ask that
    /// fails leaves the list this runtime gave last, and is tried again sooner. `failed`: the ask failed
    /// (`AgentHarness.listingFailed`) and there's no list, or Muse has only a stale list.
    ///
    /// `refreshing`: a picker's read, which can reuse an earlier list, even from before a sign-in, an update or the host's
    /// start, but not an expired Muse account answer. Background refresh calls `modelsChanged` when it found
    /// something else. Whoever decides on the answer once (a loop's run, a thread's start) waits for a current one instead.
    func offer(of harness: any AgentHarness, refreshing inBackground: Bool = false,
               clock: @escaping () -> Date = { Date() }) -> (listing: ModelListing, failed: Bool) {
        // An install can precede its notification. Never ask a missing executable or reuse a different version's reply.
        let store = runtimeStore(for: harness.id)
        let runtime = store?.active(harness.id.rawValue)
        if store != nil, runtime == nil { return (ModelListing(models: [], defaultModel: nil), false) }
        // Keep cached Claude names during refresh, but only current rows can offer effort.
        func stale(_ listing: ModelListing) -> ModelListing {
            guard harness.id == .claude else { return listing }
            var result = listing
            result.withoutThinking = []
            result.thinkingLevels = Dictionary(listing.models.map { ($0, [String]()) }, uniquingKeysWith: { first, _ in first })
            return result
        }
        let kept = lock.withLock { cache[harness.id] }
        if let kept, kept.runtime == runtime {
            if clock() < kept.until { return (kept.listing, kept.failed) }
            // Don't return an expired logout/rejection while rechecking it. With
            // no models to show this is the same as a cold read.
            if inBackground, kept.listing.museEmptyReason == nil {
                refresh(harness, clock: clock)
                return (stale(kept.listing), kept.failed)
            }
        }
        recall(harness.id)
        if inBackground {
            // An updated harness lists what the last version did until it answers.
            let old = kept.flatMap { $0.failed || $0.listing.models.isEmpty ? nil : $0.listing } ?? lock.withLock { earlier[harness.id] }
            if let old {
                refresh(harness, clock: clock)
                return (stale(old), false)
            }
        }
        let turn = lock.withLock { () -> NSLock in
            let turn = asking[harness.id] ?? NSLock()
            asking[harness.id] = turn
            return turn
        }
        turn.lock()
        defer { turn.unlock() }
        let (cached, request) = lock.withLock { (cache[harness.id], versions[harness.id, default: 0]) }
        if let cached, cached.runtime == runtime, clock() < cached.until { return (cached.listing, cached.failed) }
        let listing: ModelListing, lifetime: TimeInterval, failed: Bool, answered: Bool
        do {
            listing = try harness.models { [weak self] in self?.revise(harness, to: $0, runtime: runtime, version: request) }
            // Muse discovery may return saved rows alongside an inconclusive
            // account check. Show the rows with retry, not as a fresh answer.
            failed = listing.failedHarnesses?.contains(harness.id.rawValue) == true
            lifetime = failed ? 10 : 60
            answered = !failed
        } catch {
            ShepherdLog.warning("\(harness.name) didn't list its models: \(error)")
            // The list from before the host started stands in too, but never for a harness that is signed out, or since an account change.
            let unread = harness.listingFailed(error)
            let (last, before) = lock.withLock {
                (cache[harness.id], unread && versions[harness.id, default: 0] == 0 ? earlier[harness.id] : nil)
            }
            let previous = last.flatMap { $0.runtime == runtime && $0.listing.museEmptyReason == nil ? $0.listing : nil } ?? before
                ?? ModelListing(models: [], defaultModel: nil)
            listing = stale(previous)
            // Short, but kept: a thread's start asks too, and must not wait out the same failure again.
            lifetime = 10
            // Muse can return saved models even without a usable account. Keep them
            // available, but surface the failed check beside them and allow retry.
            failed = unread && (listing.models.isEmpty || harness.id == .muse)
            // Signed out is an answer, whichever way a harness says it.
            answered = listing.models.isEmpty && !failed
        }
        // Counted from the answer: a failure can take longer to arrive than it is kept.
        let until = clock().addingTimeInterval(lifetime)
        var wait: TimeInterval?
        let changed = lock.withLock { () -> Bool in
            guard versions[harness.id, default: 0] == request else { return false }
            let last = cache[harness.id].map { ($0.listing, $0.failed) } ?? earlier[harness.id].map { ($0, false) }
            cache[harness.id] = (runtime, until, listing, failed)
            earlier[harness.id] = nil
            if answered { saved.save(listing, of: harness.id) }
            let count = retried[harness.id, default: 0]
            if !failed {
                retried[harness.id] = nil
            } else if harness.retriesFailedListing, waiting[harness.id] != request, count < retryDelays.count {
                waiting[harness.id] = request
                retried[harness.id] = count + 1
                wait = retryDelays[count]
            }
            guard let last else { return false }
            let displayed = refreshing.contains(harness.id) ? stale(last.0) : last.0
            guard displayed != listing || last.1 != failed else { return false }
            generation += 1
            return true
        }
        if changed { modelsChanged?() }
        if let wait {
            nonisolated(unsafe) let clock = clock
            after(wait) { [weak self] in self?.askAgain(harness, version: request, clock: clock) }
        }
        return (listing, failed)
    }

    /// The wait after a failed ask is over: ask again, unless something else has since.
    private func askAgain(_ harness: any AgentHarness, version: Int, clock: @escaping () -> Date) {
        let still = lock.withLock { () -> Bool in
            if waiting[harness.id] == version { waiting[harness.id] = nil }
            return versions[harness.id, default: 0] == version && cache[harness.id]?.failed == true
        }
        guard still, isOn(harness.id) else { return }
        lock.withLock { cache[harness.id]?.until = .distantPast }
        harness.forgetFailedListing()
        _ = offer(of: harness, clock: clock)
    }

    /// The list behind the one `harness` answered with (`AgentHarness.models(revised:)`).
    private func revise(_ harness: any AgentHarness, to listing: ModelListing, runtime: URL?, version: Int) {
        // Held until the answer it revises is kept.
        guard let turn = lock.withLock({ asking[harness.id] }) else { return }
        turn.lock()
        let changed = lock.withLock { () -> Bool in
            guard versions[harness.id, default: 0] == version, var entry = cache[harness.id],
                  entry.runtime == runtime, !entry.failed, entry.listing != listing else { return false }
            entry.listing = listing
            cache[harness.id] = entry
            saved.save(listing, of: harness.id)
            generation += 1
            return true
        }
        turn.unlock()
        if changed { modelsChanged?() }
    }

    private func refresh(_ harness: any AgentHarness, clock: @escaping () -> Date) {
        guard lock.withLock({ refreshing.insert(harness.id).inserted }) else { return }
        nonisolated(unsafe) let clock = clock
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                let version = lock.withLock { versions[harness.id, default: 0] }
                _ = offer(of: harness, clock: clock)
                // A sign-in while it was asked made that answer old: pickers still hold the list from before it.
                let current = lock.withLock { () -> Bool in
                    guard versions[harness.id, default: 0] == version else { return false }
                    refreshing.remove(harness.id)
                    return true
                }
                if current { return }
            }
        }
    }

    /// Reads what `id` listed before the host started, once.
    private func recall(_ id: AgentEngine) {
        guard lock.withLock({ !recalled.contains(id) }) else { return }
        let listing = saved.load(id)
        lock.withLock {
            guard recalled.insert(id).inserted, cache[id] == nil, versions[id, default: 0] == 0 else { return }
            earlier[id] = listing
        }
    }

    /// pi's models for a picker, given like another harness's: what pi listed last, at once, while `ask` runs behind it. `current`:
    /// `ask` answers without starting pi.
    func piListing(current: @escaping @Sendable () -> Bool, ask: @escaping @Sendable () -> ModelListing) -> ModelListing {
        if !current() {
            recall(.pi)
            if let old = lock.withLock({ earlier[.pi] }) {
                if lock.withLock({ refreshing.insert(.pi).inserted }) {
                    DispatchQueue.global(qos: .utility).async { [self] in
                        var answer = ask()
                        // A sign-in while pi was asked made that answer old. Bounded: pi's files can change under every ask.
                        for _ in 0..<2 where answer.failedHarnesses == nil && !current() { answer = ask() }
                        let changed = lock.withLock { [answer] () -> Bool in
                            refreshing.remove(.pi)
                            // pi couldn't be asked: the last list stays, and the next read asks again.
                            guard answer.failedHarnesses == nil, answer != old else { return false }
                            generation += 1
                            return true
                        }
                        keepPi(answer)
                        if changed { modelsChanged?() }
                    }
                }
                return old
            }
        }
        let answer = ask()
        keepPi(answer)
        return answer
    }

    private func keepPi(_ listing: ModelListing) {
        guard listing.failedHarnesses == nil else { return }
        lock.withLock {
            recalled.insert(.pi)
            guard earlier[.pi] != listing else { return }
            earlier[.pi] = listing.models.isEmpty ? nil : listing
            saved.save(listing, of: .pi)
        }
    }
}

extension ModelListing {
    /// Offers New thread another harness's models after the ones it has, each led by the harness's id
    /// (`AgentEngine.qualified`), with what the pickers show of them.
    mutating func add(_ other: ModelListing, of engine: AgentEngine) {
        func ids(_ list: [String]?) -> [String] { (list ?? []).map(engine.qualified) }
        func merged<Value>(_ mine: [String: Value]?, _ theirs: [String: Value]?) -> [String: Value]? {
            var all = mine ?? [:]
            for (id, value) in theirs ?? [:] { all[engine.qualified(id)] = value }
            return all.isEmpty ? nil : all
        }
        if engine == .muse { museEmptyReason = other.museEmptyReason }
        newThreadModels = (newThreadModels ?? []) + ids(other.models)
        // nil is "the host does not say", which keeps every control: only add to what is said.
        if let plain = other.withoutThinking, !plain.isEmpty { withoutThinking = (withoutThinking ?? []) + ids(plain) }
        if let blind = other.withoutImages, !blind.isEmpty, withoutImages != nil { withoutImages = (withoutImages ?? []) + ids(blind) }
        thinkingLevels = merged(thinkingLevels, other.thinkingLevels)
        serviceTiers = merged(serviceTiers, other.serviceTiers)
        contexts = merged(contexts, other.contexts)
        names = merged(names, other.names)
    }
}

public enum AgentHarnesses {
    /// Under the rows of Settings ▸ Harnesses: what switching does, and what a harness other than pi lacks for now.
    public static let footnote = "Turning one off hides its models. Threads already on it keep working, "
        + "and any thread can switch harness from its model picker."

    /// pi's own row in Settings ▸ Harnesses.
    public static let pi = HostSettings.Harness(id: AgentEngine.pi.rawValue, name: "Pi", note: "Built in", on: true)

    /// The rows of Settings ▸ Harnesses for this build: pi, then the others by name, each as `switched` or as it ships.
    public static func rows(switched: [String: Bool], includeUninstalledMuse: Bool = false) -> [HostSettings.Harness] {
        let support = ShepherdPaths.supportDirectory()
        var harnesses: [any AgentHarness] = [
            KestrelHarness(), ClaudeHarness(), CodexHarness(home: support.appendingPathComponent("codex", isDirectory: true)),
            AntigravityHarness(home: support.appendingPathComponent("antigravity", isDirectory: true)),
        ]
        let muse = MuseHarness(home: support.appendingPathComponent("muse", isDirectory: true))
        if includeUninstalledMuse || muse.binary != nil { harnesses.append(muse) }
        return rows(harnesses, switched: switched)
    }

    public static func rows(_ harnesses: [any AgentHarness], switched: [String: Bool]) -> [HostSettings.Harness] {
        let offer = HarnessOffer(pi: .app)
        _ = offer.set(switched)
        if let codex = harnesses.lazy.compactMap({ $0 as? CodexHarness }).first { offer.codex = codex.discovery }
        if let antigravity = harnesses.lazy.compactMap({ $0 as? AntigravityHarness }).first { offer.antigravity = antigravity.discovery }
        var rows = [pi]
        rows[0].on = offer.isOn(.pi)
        rows += harnesses.sorted { $0.name < $1.name }.map {
            let installed = ($0 as? ClaudeHarness)?.installed ?? ($0 as? CodexHarness)?.installed ?? ($0 as? AntigravityHarness)?.installed
            return HostSettings.Harness(id: $0.id.rawValue, name: $0.name, note: $0.note, on: installed != false && offer.isOn($0.id),
                                        installed: installed)
        }
        return rows
    }
}

/// Why a harness can't start or list its models, in words for the person.
struct HarnessProblem: LocalizedError, CustomStringConvertible {
    let description: String
    var errorDescription: String? { description }
}
