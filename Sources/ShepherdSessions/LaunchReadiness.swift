import Foundation
import os
import ShepherdCore
import ShepherdProtocol

/// A current, account-scoped listing, never the combined picker catalog (which can contain
/// remembered rows, disabled Pi models and automatic defaults). Blocking work stays on GCD.
struct LaunchSource: Sendable {
    typealias Problem = LaunchInventory.Problem
    let engine: AgentEngine
    let read: @Sendable () throws -> ModelListing
    var accepts: @Sendable (String) -> Bool = { _ in true }

    var providers: Set<String>?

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
            let answers = OSAllocatedUnfairLock(initialState: [AgentEngine: Result<[LaunchInventory.Choice], Problem>]())
            let group = DispatchGroup()
            for source in sources {
                DispatchQueue.global(qos: .userInitiated).async(group: group) {
                    let result = source.probe()
                    answers.withLock { $0[source.engine] = result }
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                let results = answers.withLock { $0 }
                var choices: [LaunchInventory.Choice] = []
                var problems: [AgentEngine: Problem] = [:]
                for source in sources {
                    switch results[source.engine] {
                    case .success(let rows): choices += rows
                    case .failure(let problem): problems[source.engine] = problem
                    case nil: problems[source.engine] = .checking
                    }
                }
                var providers: [AgentEngine: Set<String>] = [:]
                for source in sources { providers[source.engine] = source.providers }
                continuation.resume(returning: LaunchInventory(choices: choices, problems: problems, providers: providers))
            }
        }
    }
}

extension HarnessOffer {
    func launchSource(_ engine: AgentEngine, compatible: Bool, read: @escaping @Sendable () throws -> ModelListing,
                      accepts: @escaping @Sendable (String) -> Bool = { _ in true }) -> LaunchSource {
        LaunchSource(engine: engine, read: { [self] in
            guard compatible else { throw LaunchInventory.Problem.incompatible }
            guard enabled(engine) else { throw LaunchInventory.Problem.disabled }
            let store = runtimeStore(for: engine)
            let runtime = store?.active(engine.rawValue)
            if store != nil, runtime == nil { throw LaunchInventory.Problem.notInstalled }
            // First discovery can itself invalidate a previously unknown Codex installation.
            if engine == .codex { codex.refresh() }
            let version = revision(of: engine)
            let listing = try read()
            guard enabled(engine), version == revision(of: engine), runtime == store?.active(engine.rawValue) else {
                throw LaunchInventory.Problem.checking
            }
            return listing
        }, accepts: accepts)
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
        if let muse = self as? MuseHarness, muse.binary == nil { throw LaunchInventory.Problem.notInstalled }
        if let kestrel = self as? KestrelHarness {
            guard let path = kestrel.engine.command.first, FileManager.default.isExecutableFile(atPath: path) else {
                throw LaunchInventory.Problem.notInstalled
            }
        }
        if let codex = self as? CodexHarness, let status = codex.discovery.snapshot { try requireReady(status) }
        if var agy = self as? AntigravityHarness {
            try requireReady(agy.discovery.refresh())
            // Do not authorize against the hour-long picker cache.
            agy.catalog = AntigravityModelCache()
            do { return try agy.models() }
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

    private func launchInventory(for config: NewAgentConfig?, engine: AgentEngine?, provider: String?) async -> LaunchInventory {
        var sources: [LaunchSource] = []
        if engine == nil || engine == .pi {
            sources.append(harnessOffer.launchSource(.pi, compatible: true, read: { [pi] in
                guard let path = pi.engine.command.first, FileManager.default.isExecutableFile(atPath: path) else {
                    throw LaunchInventory.Problem.notInstalled
                }
                return try pi.catalog.launchListing()
            }))
        }
        for harness in harnesses.values where engine == nil || engine == harness.id {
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
        if let session = config.piSessionID, !session.isEmpty, engine == nil || engine == .pi {
            let cwd = (config.workingDirectory as NSString).expandingTildeInPath
            let resumes = await Task.detached { [pi] in
                PiSessionFile.hasRuntimeState(sessionID: session, cwd: cwd, sessionsRoot: pi.sessionsRoot)
            }.value
            if resumes {
                if harnessOffer.runtimeStore(for: .pi) != nil, !harnessOffer.isOn(.pi) {
                    throw AgentStartFailure(message: "Install or enable Pi to resume this thread.", kind: .harnessMissing)
                }
                config.model = parsed?.model.isEmpty == false ? parsed?.model : nil
                return (config, .pi)
            }
        }
        let bare = parsed?.model ?? ""
        let legacy = !bare.isEmpty && !bare.contains("/") && !bare.contains(":")
            && bare.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        do {
            let resolution: LaunchInventory.Resolution
            if legacy {
                // Old clients sent provider-less IDs. Match the whole ID, not a substring
                // or a provider's default. An incomplete probe cannot prove uniqueness.
                let inventory = await launchInventory(for: config, engine: engine, provider: nil)
                if let engine, let problem = inventory.problems[engine] { throw problem }
                if inventory.problems.values.contains(.checking) { throw LaunchInventory.Problem.checking }
                let candidates = inventory.choices.filter { $0.model.split(separator: "/", maxSplits: 1).last.map(String.init) == bare }
                guard candidates.count <= 1 else { throw LaunchInventory.Problem.ambiguous }
                guard let match = candidates.first else { throw LaunchInventory.Problem.unavailable }
                resolution = try inventory.resolve(match.qualified, thinking: config.requestedThinking)
            } else {
                resolution = try await resolveLaunch(config.model, engine: engine, thinking: config.requestedThinking, for: config)
            }
            let choice = resolution.choice
            config.model = legacy && choice.engine == .pi ? bare : choice.model
            config.thinking = resolution.thinking ?? config.thinking.clamped(to: choice.levels ?? [])
            return (config, choice.engine)
        } catch let problem as LaunchInventory.Problem {
            guard let engine else { throw AgentStartFailure(message: problem.localizedDescription) }
            let name = harnessName(engine)
            switch problem {
            case .disabled:
                throw AgentStartFailure(message: "\(name) is off in Settings ▸ \(name). Enable it or choose another harness.")
            case .incompatible:
                throw AgentStartFailure(message: "\(name) can't run this kind of thread. Choose a compatible harness.")
            case .notInstalled, .checking:
                let reason = (harnesses[engine] as? CodexHarness)?.discovery.snapshot?.reason
                    ?? (harnesses[engine] as? AntigravityHarness)?.discovery.snapshot?.reason
                if let reason { throw AgentStartFailure(message: reason) }
            default: break
            }
            throw AgentStartFailure(message: "\(name): \(problem.localizedDescription)")
        }
    }

    /// An explicit choice probes only its own harness. Pass the user's requested thinking
    /// level, not a UI fallback, and a parent/preference only when it was actually supplied.
    public func resolveLaunch(_ model: String?, engine: AgentEngine? = nil, thinking: ThinkingLevel? = nil,
                              preference: AgentEngine? = nil, parent: AgentEngine? = nil,
                              for config: NewAgentConfig? = nil) async throws(LaunchInventory.Problem) -> LaunchInventory.Resolution {
        let request = try LaunchInventory.request(model, engine: engine)
        let provider = String(request.model.prefix { $0 != "/" })
        let inventory = await launchInventory(for: config, engine: request.engine, provider: provider)
        return try inventory.resolve(request.model, engine: request.engine, thinking: thinking, preference: preference, parent: parent)
    }
}

extension SessionServer {
    /// A start `problem` refused, for the thread or client that hears of it: the harness by name and the cause, never what a
    /// probe said.
    func refusal(of problem: LaunchInventory.Problem, model: String?) -> AgentStartFailure {
        let request = model.map(AgentEngine.parseLaunch)
        guard let engine = request?.engine, let reason = NativeStartCause.Reason(problem) else {
            return AgentStartFailure(message: problem.localizedDescription)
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
                                 cause: NativeStartCause(reason: reason, harness: engine.rawValue, model: request?.model))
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
    func problem(of engine: AgentEngine, listed: Bool, failed: Bool) -> HarnessProblem? {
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
