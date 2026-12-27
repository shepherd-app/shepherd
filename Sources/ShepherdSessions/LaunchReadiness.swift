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

    private func launchInventory(for config: NewAgentConfig?, engine: AgentEngine?, provider: String?, helpersOnly: Bool = false) async -> LaunchInventory {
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
            if helpersOnly, !HostChildren.helperEngines.contains(harness.id) { continue }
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

    /// Pi's extension owns its helpers. Give it only the route, not the account inventory.
    /// As in HostChildren, a thread-only harness cannot win or make a helper request ambiguous.
    func resolvePiChildModel(_ model: String, thinking: String?) async throws(LaunchInventory.Problem) -> String {
        guard model.utf8.count <= 1024 else { throw .invalidModel }
        let request = try LaunchInventory.request(model, engine: nil)
        if let engine = request.engine, !HostChildren.helperEngines.contains(engine) { throw .incompatible }
        let effort = thinking.flatMap(ThinkingLevel.init(rawValue:))
        if thinking != nil, effort == nil { throw .unsupportedThinking }
        let provider = String(request.model.prefix { $0 != "/" })
        for attempt in 0...1 {
            let inventory = await launchInventory(for: nil, engine: request.engine, provider: provider, helpersOnly: true)
            do throws(LaunchInventory.Problem) {
                return try inventory.resolve(request.model, engine: request.engine, thinking: effort, parent: .pi).choice.qualified
            } catch {
                if error == .checking && attempt == 0 { continue }
                // Configured local Kestrel endpoints may not be listed. Never infer effort support.
                if request.engine == .kestrel, effort == nil, error == .noModels || error == .unavailable,
                   (harnesses[.kestrel] as? KestrelHarness)?.engine.endpointProviders.contains(provider) == true {
                    return model
                }
                throw error
            }
        }
        throw .checking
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
