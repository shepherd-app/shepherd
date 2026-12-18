import Foundation
import ShepherdCore
import ShepherdProtocol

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
    /// Settings ▸ Instructions' files.
    public var instructionsDirectory: URL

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
    /// may start a process or ask a provider): never called on the server queue or main. Empty when it has none.
    func models() -> ModelListing
    /// Whether a new agent can start on this harness. One that can't starts on pi.
    func runs(_ config: NewAgentConfig) -> Bool
    /// The command that serves `agent`'s thread in `cwd`. What it throws is said in the thread as why it can't start.
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand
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
    public var note: String { "Experimental" }

    /// What Kestrel's own `--list-models` prints: the models of each provider signed in or keyed on this Mac.
    public func models() -> ModelListing {
        struct Listed: Decodable {
            struct Model: Decodable {
                var provider: String
                var id: String
                var reasoning: Bool?
                var thinkingLevels: [String]?
                var images: Bool?
                var contextWindow: Int?
            }
            var models: [Model]
        }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: engine.command[0])
        process.arguments = Array(engine.command.dropFirst()) + ["--list-models"]
        process.environment = ProcessInfo.processInfo.environment.merging(engine.environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return ModelListing(models: [], defaultModel: nil) }
        // Read to the end before waiting: a list longer than the pipe's buffer would otherwise never finish.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let listed = try? JSONDecoder().decode(Listed.self, from: data) else { return ModelListing(models: [], defaultModel: nil) }
        // Kestrel's provider, as the catalog names it.
        let names = ["openai": "openai-codex", "openai-api": "openai", "kimi": "kimi-coding"]
        var ids: [String] = [], plain: [String] = [], blind: [String] = [], levels: [String: [String]] = [:], contexts: [String: String] = [:]
        for model in listed.models {
            let id = (names[model.provider] ?? model.provider) + "/" + model.id
            ids.append(id)
            if model.reasoning == false { plain.append(id) } else if let offered = model.thinkingLevels, !offered.isEmpty { levels[id] = ["off"] + offered }
            if model.images == false { blind.append(id) }
            if let window = model.contextWindow { contexts[id] = window >= 1_000_000 ? "\(window / 1_000_000)M" : "\(window / 1000)K" }
        }
        return ModelListing(models: ids, defaultModel: ids.first, withoutThinking: plain, thinkingLevels: levels.isEmpty ? nil : levels,
                            contexts: contexts.isEmpty ? nil : contexts, withoutImages: blind)
    }
    public func runs(_ config: NewAgentConfig) -> Bool { KestrelLaunch.runs(config) }

    public func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        try KestrelLaunch.command(for: agent, cwd: cwd, engine: engine, model: launch.model, thinking: launch.thinking,
                                  instructionsDirectory: launch.instructionsDirectory, userHome: launch.userHome,
                                  socketPath: launch.socketPath)
    }
}

/// Which harnesses are on and what they offer, read off the server queue by the model listing (`SessionServer.offeredModels`).
final class HarnessOffer: @unchecked Sendable {
    private let lock = NSLock()
    private var switched: [String: Bool] = [:]
    private var cache: [AgentEngine: (at: Date, listing: ModelListing)] = [:]

    /// As a harness ships: pi on, every other off.
    func isOn(_ engine: AgentEngine) -> Bool { lock.withLock { switched[engine.rawValue] ?? (engine == .pi) } }

    func set(_ switched: [String: Bool]) { lock.withLock { self.switched = switched } }

    /// A harness's models, asked for at most once a minute: the ask starts a process and may reach a provider.
    func models(of harness: any AgentHarness, now: Date = Date()) -> ModelListing {
        if let cached = lock.withLock({ cache[harness.id] }), now.timeIntervalSince(cached.at) < 60 { return cached.listing }
        let listing = harness.models()
        lock.withLock { cache[harness.id] = (now, listing) }
        return listing
    }
}

extension ModelListing {
    /// This listing with another harness's models after it, each led by the harness's id (`AgentEngine.qualified`).
    func adding(_ other: ModelListing, of engine: AgentEngine) -> ModelListing {
        func ids(_ list: [String]?) -> [String] { (list ?? []).map(engine.qualified) }
        func keyed<Value>(_ map: [String: Value]?) -> [String: Value] {
            Dictionary((map ?? [:]).map { (engine.qualified($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        }
        func merged<Value>(_ mine: [String: Value]?, _ theirs: [String: Value]?) -> [String: Value]? {
            let all = (mine ?? [:]).merging(keyed(theirs)) { first, _ in first }
            return all.isEmpty ? nil : all
        }
        var result = self
        result.models += ids(other.models)
        result.defaultModel = defaultModel ?? other.defaultModel.map(engine.qualified)
        // nil is "the host does not say", which keeps every control: only say what is known.
        if withoutThinking != nil || !(other.withoutThinking ?? []).isEmpty || models.isEmpty { result.withoutThinking = (withoutThinking ?? []) + ids(other.withoutThinking) }
        if withoutImages != nil || models.isEmpty { result.withoutImages = (withoutImages ?? []) + ids(other.withoutImages) }
        result.thinkingLevels = merged(thinkingLevels, other.thinkingLevels)
        result.serviceTiers = merged(serviceTiers, other.serviceTiers)
        result.contexts = merged(contexts, other.contexts)
        return result
    }
}

public enum AgentHarnesses {
    /// pi's own row in Settings ▸ Harnesses.
    public static let pi = HostSettings.Harness(id: AgentEngine.pi.rawValue, name: "Pi", note: "Built in", on: true)

    /// The rows of Settings ▸ Harnesses for this build: pi, then the others by name, each as `switched` or as it ships.
    public static func rows(_ harnesses: [any AgentHarness] = [KestrelHarness()], switched: [String: Bool]) -> [HostSettings.Harness] {
        var rows = [pi]
        rows[0].on = switched[pi.id] ?? true
        rows += harnesses.sorted { $0.name < $1.name }.map {
            HostSettings.Harness(id: $0.id.rawValue, name: $0.name, note: $0.note, on: switched[$0.id.rawValue] ?? false)
        }
        return rows
    }
}
