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
