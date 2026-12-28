import Foundation
import os
import ShepherdCore
import ShepherdProtocol

/// In-flight only, owned by one host. Waiters never occupy worker threads. Invalidation
/// starts a separate flight; a completed answer is never authorization for the next call.
final class LaunchProbes: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let engine: AgentEngine
        let revision: Int
        let runtime: URL?
    }

    typealias Answer = Result<[LaunchInventory.Choice], LaunchInventory.Problem>
    typealias Reply = @Sendable (Answer) -> Void
    private let lock = NSLock()
    private var pending: [Key: [Reply]] = [:]

    func join(_ key: Key, reply: @escaping Reply) -> Bool {
        lock.withLock {
            pending[key, default: []].append(reply)
            return pending[key]?.count == 1
        }
    }

    func finish(_ key: Key, with answer: Answer) {
        let waiters = lock.withLock { pending.removeValue(forKey: key) ?? [] }
        for reply in waiters { reply(answer) }
    }
}

/// A current, account-scoped listing, never the combined picker catalog (which can contain
/// remembered rows, disabled Pi models and automatic defaults). Blocking work stays on GCD.
struct LaunchSource: Sendable {
    typealias Problem = LaunchInventory.Problem
    let engine: AgentEngine
    let read: @Sendable () throws -> ModelListing
    var accepts: @Sendable (String) -> Bool = { _ in true }

    var providers: Set<String>?
    var host: HarnessOffer?
    var compatible = true

    private func start(_ reply: @escaping @Sendable (LaunchProbes.Answer, LaunchProbes.Key?) -> Void) {
        guard compatible else { return reply(.failure(.incompatible), nil) }
        guard let host else { return reply(probe(), nil) }
        guard host.enabled(engine) else { return reply(.failure(.disabled), nil) }
        let store = host.runtimeStore(for: engine)
        let runtime = store?.active(engine.rawValue)
        if store != nil, runtime == nil { return reply(.failure(.notInstalled), nil) }
        // First discovery may itself invalidate a previously unknown Codex installation.
        if engine == .codex, host.codex.snapshot == nil { host.codex.refresh() }
        let key = LaunchProbes.Key(engine: engine, revision: host.revision(of: engine), runtime: runtime)
        guard host.launchProbes.join(key, reply: { reply($0, key) }) else { return }
        host.launchProbes.finish(key, with: probe())
    }

    /// Check at assembly, not when an individual probe finishes: another harness can
    /// take seconds to answer, during which this account or installation can change.
    private func current(_ key: LaunchProbes.Key?) -> Bool {
        guard let key, let host else { return true }
        return host.enabled(engine) && key.revision == host.revision(of: engine)
            && key.runtime == host.runtimeStore(for: engine)?.active(engine.rawValue)
    }

    func probe() -> Result<[LaunchInventory.Choice], Problem> {
        do {
            let listing = try read()
            guard listing.failedHarnesses?.contains(engine.rawValue) != true else { return .failure(.checking) }
            let plain = Set(listing.withoutThinking ?? [])
            var seen = Set<String>()
            let rows = listing.models.compactMap { id -> LaunchInventory.Choice? in
                guard seen.insert(id).inserted, accepts(id) else { return nil }
                let levels: [ThinkingLevel]?
                if plain.contains(id) {
                    levels = [.off]
                } else if let names = listing.thinkingLevels?[id] {
                    levels = names.compactMap(ThinkingLevel.init(rawValue:))
                } else {
                    // In particular, agy only reports the current model's levels.
                    levels = nil
                }
                return .init(engine: engine, model: id, levels: levels)
            }
            return rows.isEmpty ? .failure(.noModels) : .success(rows)
        } catch let problem as Problem {
            return .failure(problem)
        } catch {
            // A probe error can contain account data. Never return or log it.
            return .failure(.checking)
        }
    }

    static func inventory(_ sources: [Self]) async -> LaunchInventory {
        await withCheckedContinuation { continuation in
            let answers = OSAllocatedUnfairLock(initialState: [AgentEngine: (LaunchProbes.Answer, LaunchProbes.Key?)]())
            let group = DispatchGroup()
            for source in sources {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    source.start { result, key in
                        answers.withLock { $0[source.engine] = (result, key) }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                let results = answers.withLock { $0 }
                var choices: [LaunchInventory.Choice] = []
                var problems: [AgentEngine: Problem] = [:]
                var providers: [AgentEngine: Set<String>] = [:]
                for source in sources {
                    providers[source.engine] = source.providers
                    guard let (answer, key) = results[source.engine], source.current(key) else {
                        problems[source.engine] = .checking
                        continue
                    }
                    switch answer {
                    case .success(let rows): choices += rows
                    case .failure(let problem): problems[source.engine] = problem
                    }
                }
                continuation.resume(returning: LaunchInventory(choices: choices, problems: problems, providers: providers))
            }
        }
    }
}

extension HarnessOffer {
    func launchSource(_ engine: AgentEngine, compatible: Bool, read: @escaping @Sendable () throws -> ModelListing,
                      accepts: @escaping @Sendable (String) -> Bool = { _ in true }) -> LaunchSource {
        LaunchSource(engine: engine, read: read, accepts: accepts, host: self, compatible: compatible)
    }
}

private extension AgentHarness {
    /// Mirrors each adapter's check(model:). Never infer a provider from a model name.
    var launchProviders: Set<String>? {
        switch self {
        case is ClaudeHarness: ["anthropic"]
        case is MuseHarness: ["meta"]
        case is CodexHarness: ["openai"]
        case is AntigravityHarness: ["google"]
        case let kestrel as KestrelHarness: Set(KestrelLaunch.providers.keys).union(kestrel.engine.endpointProviders)
        default: nil
        }
    }

    func currentLaunchModels() throws -> ModelListing {
        if let claude = self as? ClaudeHarness { return try claude.launchModels() }
        if let muse = self as? MuseHarness {
            guard muse.binary != nil else { throw LaunchInventory.Problem.notInstalled }
            return try muse.models(revised: nil, forLaunch: true)
        }
        if let kestrel = self as? KestrelHarness {
            guard let path = kestrel.engine.command.first, FileManager.default.isExecutableFile(atPath: path) else {
                throw LaunchInventory.Problem.notInstalled
            }
        }
        if let codex = self as? CodexHarness {
            try requireReady(codex.discovery.refresh())
            return try codex.models(forLaunch: true)
        }
        if let agy = self as? AntigravityHarness {
            try requireReady(agy.discovery.refresh())
            do { return try agy.models(fresh: true) }
            catch AntigravityModels.Failure.signedOut { throw LaunchInventory.Problem.noModels }
        }
        // Kestrel lists authenticated providers and configured endpoints. Codex and Muse
        // check their own account before listing. Local harnesses need no Pi credentials.
        return try models()
    }

    func requireReady<P>(_ status: HarnessProgramStatus<P>) throws {
        switch status {
        case .ready: return
        case .unreadable: throw LaunchInventory.Problem.checking
        case .missing, .unsigned, .tooOld: throw LaunchInventory.Problem.notInstalled
        }
    }
}

extension SessionServer {
    /// For a new launch only. Capture thread-kind restrictions before crossing queues.
    /// No prompt, account material or working directory goes to discovery.
    public func launchInventory(for config: NewAgentConfig? = nil) async -> LaunchInventory {
        await launchInventory(for: config, engine: nil, provider: nil)
    }

    /// The whole inventory but for `skipping`: harnesses the caller will not have looked at (Fleet's report, which never starts a
    /// managed harness's first look).
    func launchInventory(skipping: Set<AgentEngine>) async -> LaunchInventory {
        await launchInventory(for: nil, engine: nil, provider: nil, skipping: skipping)
    }

    private func launchInventory(for config: NewAgentConfig?, engine: AgentEngine?, provider: String?,
                                 skipping: Set<AgentEngine> = []) async -> LaunchInventory {
        var sources: [LaunchSource] = []
        if engine == nil || engine == .pi {
            sources.append(harnessOffer.launchSource(.pi, compatible: true, read: { [pi] in
                guard let path = pi.engine.command.first, FileManager.default.isExecutableFile(atPath: path) else {
                    throw LaunchInventory.Problem.notInstalled
                }
                return try pi.catalog.launchListing()
            }))
        }
        for harness in harnesses.values where (engine == nil || engine == harness.id) && !skipping.contains(harness.id) {
            if engine == nil, let provider, harness.launchProviders?.contains(provider) == false { continue }
            let compatible = config.map(harness.runs) ?? true
            var source = harnessOffer.launchSource(harness.id, compatible: compatible, read: {
                try harness.currentLaunchModels()
            }, accepts: { (try? harness.check(model: $0)) != nil })
            source.providers = harness.launchProviders
            sources.append(source)
        }
        return await LaunchSource.inventory(sources.sorted { $0.engine.rawValue < $1.engine.rawValue })
    }

    /// Common host boundary. Only a real conversation, not just a client-supplied
    /// ID or a seeded header, may resume on Pi without a live model selection.
    func admittedLaunch(_ input: NewAgentConfig) async throws -> (NewAgentConfig, AgentEngine) {
        var config = input
        if let id = config.sideChatOf {
            guard let parent = state.agents.first(where: { $0.id == id }) else {
                throw AgentStartFailure(message: "The side chat’s parent is no longer available.")
            }
            config.launchEngine = parent.engine ?? .pi
            config.model = parent.model
        }
        let parsed = config.model.map(AgentEngine.parseLaunch)
        let engine = config.launchEngine ?? parsed?.engine
        if let engine, let prefix = parsed?.engine, engine != prefix {
            throw AgentStartFailure(message: LaunchInventory.Problem.conflictingHarness.localizedDescription)
        }
        if engine == nil || engine == .pi {
            // A moved thread's resume was proven by its install (`resumesMovedPi`): the file on
            // disk already carries this Mac's move note, which must never prove a resume itself.
            var resumes = config.resumesMovedPi
            if config.movedFrom == nil, let session = config.piSessionID, !session.isEmpty {
                let cwd = (config.workingDirectory as NSString).expandingTildeInPath
                resumes = await Task.detached { [pi] in
                    PiSessionFile.hasRuntimeState(sessionID: session, cwd: cwd, sessionsRoot: pi.sessionsRoot)
                }.value
            }
            if resumes {
                if harnessOffer.runtimeStore(for: .pi) != nil, !harnessOffer.isOn(.pi) {
                    throw AgentStartFailure(message: "Install or enable Pi to resume this thread.", kind: .harnessMissing)
                }
                config.model = parsed?.model.isEmpty == false ? parsed?.model : nil
                return (config, .pi)
            }
        }
        let required = engine ?? config.launchPreference
        let bare = parsed?.model ?? ""
        let legacy = !bare.isEmpty && !bare.contains("/") && !bare.contains(":")
            && bare.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        do {
            let resolution: LaunchInventory.Resolution
            if legacy {
                // Old clients sent provider-less IDs. Match the whole ID, not a substring
                // or a provider's default. An incomplete probe cannot prove uniqueness.
                let inventory = await launchInventory(for: config, engine: required, provider: nil)
                if let required, let problem = inventory.problems[required] { throw problem }
                if inventory.problems.values.contains(.checking) { throw LaunchInventory.Problem.checking }
                let candidates = Set(inventory.choices.map(\.model).filter {
                    $0.split(separator: "/", maxSplits: 1).last.map(String.init) == bare
                })
                guard candidates.count <= 1 else { throw LaunchInventory.Problem.ambiguous }
                guard let model = candidates.first else { throw LaunchInventory.Problem.unavailable }
                resolution = try inventory.resolve(model, engine: engine, thinking: config.requestedThinking,
                                                   preference: config.launchPreference, parent: config.launchParent)
            } else {
                resolution = try await resolveLaunch(config.model, engine: engine, thinking: config.requestedThinking,
                                                     preference: config.launchPreference, parent: config.launchParent, for: config)
            }
            let choice = resolution.choice
            config.model = legacy && choice.engine == .pi ? bare : choice.model
            config.thinking = resolution.thinking ?? config.thinking.clamped(to: choice.levels ?? [])
            return (config, choice.engine)
        } catch let problem as LaunchInventory.Problem {
            guard let engine = required else { throw AgentStartFailure(message: problem.localizedDescription, launchProblem: problem) }
            let name = harnessName(engine)
            switch problem {
            case .disabled:
                throw AgentStartFailure(message: "\(name) is off in Settings ▸ \(name). Enable it or choose another harness.", launchProblem: problem)
            case .incompatible:
                throw AgentStartFailure(message: "\(name) can't run this kind of thread. Choose a compatible harness.", launchProblem: problem)
            case .notInstalled, .checking:
                let reason = (harnesses[engine] as? CodexHarness)?.discovery.snapshot?.reason
                    ?? (harnesses[engine] as? AntigravityHarness)?.discovery.snapshot?.reason
                if let reason { throw AgentStartFailure(message: reason, launchProblem: problem) }
            default: break
            }
            throw AgentStartFailure(message: "\(name): \(problem.localizedDescription)", launchProblem: problem)
        }
    }

    /// An explicit choice probes only its own harness. Pass the user's requested thinking
    /// level, not a UI fallback, and a parent/preference only when it was actually supplied.
    public func resolveLaunch(_ model: String?, engine: AgentEngine? = nil, thinking: ThinkingLevel? = nil,
                              preference: AgentEngine? = nil, parent: AgentEngine? = nil,
                              for config: NewAgentConfig? = nil) async throws(LaunchInventory.Problem) -> LaunchInventory.Resolution {
        let request = try LaunchInventory.request(model, engine: engine)
        let provider = String(request.model.prefix { $0 != "/" })
        let inventory = await launchInventory(for: config, engine: request.engine ?? preference, provider: provider)
        return try inventory.resolve(request.model, engine: request.engine, thinking: thinking, preference: preference, parent: parent)
    }
}

extension SessionServer {
    /// A start `problem` refused, for the thread or client that hears of it: the harness by name and the cause, never what a
    /// probe said.
    func refusal(of problem: LaunchInventory.Problem, model: String?) -> AgentStartFailure {
        let request = model.map(AgentEngine.parseLaunch)
        guard let engine = request?.engine, let reason = NativeStartCause.Reason(problem) else {
            return AgentStartFailure(message: problem.localizedDescription, launchProblem: problem)
        }
        let name = harnessName(engine)
        let message = switch reason {
        case .off: "\(name) is off. Turn it on in Settings, or choose another model."
        case .notInstalled: "\(name) isn’t installed. Install it in Settings, or choose another model."
        case .signedOut: "\(name) isn’t signed in. Sign in to it, or choose another model."
        case .modelGone: "\(name) no longer offers \(request?.model ?? "this model"). Choose another."
        default: problem.localizedDescription
        }
        return AgentStartFailure(message: message, kind: reason == .notInstalled ? .harnessMissing : .refused,
                                 cause: NativeStartCause(reason: reason, harness: engine.rawValue, model: request?.model),
                                 launchProblem: problem)
    }

    /// Retry of a thread whose first message was never read: its harness has to be able to run it now. A probe that can't tell
    /// doesn't stand in the way: the harness says for itself.
    @MainActor
    func checkRetry(_ agent: Agent, model: String?) async throws {
        guard let (_, pane) = try? threadPane(of: agent.id), let session = pane.sessionID, await heldOpening(sessionID: session) != nil,
              let picked = model ?? agent.model else { return }
        let engine = agent.engine ?? .pi
        do {
            _ = try await resolveLaunch(picked, engine: engine, for: Self.config(of: agent))
        } catch {
            guard let reason = NativeStartCause.Reason(error), reason != .unreadable else { return }
            let failure = refusal(of: error, model: engine.rawValue + ":" + AgentEngine.parse(picked).model)
            await keepRefusedStart(agent.id, error: failure)
            throw failure
        }
    }

    /// Why each harness here can't run a new thread (`ModelListing.harnessProblems`), given the models it lists.
    func harnessProblems(_ listing: ModelListing) -> [String: String] {
        var problems: [String: String] = [:]
        for engine in [AgentEngine.pi] + harnesses.keys {
            let listed = (listing.newThreadModels ?? listing.models).contains { AgentEngine.parse($0).engine == engine }
            problems[engine.rawValue] = harnessOffer.problem(of: engine, listed: listed,
                                                             failed: listing.failedHarnesses?.contains(engine.rawValue) == true)?.rawValue
        }
        return problems
    }
}

extension HarnessOffer {
    /// `listed`: it has models to offer; `failed`: its list couldn't be read.
    func problem(of engine: AgentEngine, listed: Bool, failed: Bool) -> ShepherdProtocol.HarnessProblem? {
        if let store = runtimeStore(for: engine), store.active(engine.rawValue) == nil { return .notInstalled }
        guard enabled(engine) else { return .off }
        // On in Settings, but not a build Shepherd can run.
        guard isOn(engine) else { return .notInstalled }
        return listed ? nil : failed ? .unreadable : .signedOut
    }
}

extension NativeStartCause.Reason {
    /// nil for what the request got wrong, which a harness's state doesn't change.
    init?(_ problem: LaunchInventory.Problem) {
        switch problem {
        case .disabled: self = .off
        case .notInstalled: self = .notInstalled
        case .noModels: self = .signedOut
        case .unavailable: self = .modelGone
        case .checking: self = .unreadable
        case .invalidModel, .conflictingHarness, .unknownHarness, .incompatible, .unknownThinking, .unsupportedThinking, .ambiguous: return nil
        }
    }
}
