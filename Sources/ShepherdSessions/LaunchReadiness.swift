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
        var catalog: PiModelCatalog.LaunchIdentity? = nil
        var claudeGeneration: Int?
        var museAccount: PiModelCatalog.FileIdentity?

        static func museIdentity(_ host: HarnessOffer) throws -> PiModelCatalog.FileIdentity? {
            let home = MuseSessionFile.home(beside: host.piCatalog.home)
            return try PiModelCatalog.FileIdentity.read(home.appendingPathComponent("config/muse/auth.json"))
        }

        /// Reuse the *observed* key at admission and at commitment. Never stamp
        /// an old answer with the host's revision after the lookup completed.
        func current(on host: HarnessOffer, pi: PiModelCatalog? = nil) -> Bool {
            guard host.enabled(engine), revision == host.revision(of: engine),
                  runtime == host.runtimeStore(for: engine)?.active(engine.rawValue) else { return false }
            switch engine {
            case .pi: return catalog != nil && catalog == (pi ?? host.piCatalog).launchIdentity
            case .claude: return claudeGeneration == ClaudeHarness.accountGeneration
            case .muse:
                do { return try museAccount == Self.museIdentity(host) }
                catch { return false }
            default: return true
            }
        }
    }

    typealias Answer = Result<[LaunchInventory.Choice], LaunchInventory.Problem>
    typealias Reply = @Sendable (Answer) -> Void
    private struct Flight {
        let leader: UUID
        var replies: [UUID: Reply] = [:]
    }

    private let lock = NSLock()
    private var pending: [Key: Flight] = [:]

    /// One per source per inventory. The host lock serializes cancellation with
    /// registration, including cancellation while the source is still preparing.
    final class Waiter: @unchecked Sendable {
        private let probes: LaunchProbes
        private let id = UUID()
        private var key: Key?
        private var cancelled = false

        init(_ probes: LaunchProbes) { self.probes = probes }

        func join(_ key: Key, reply: @escaping Reply) -> Bool {
            let leader = probes.lock.withLock { () -> Bool? in
                guard !cancelled else { return nil }
                self.key = key
                probes.pending[key, default: Flight(leader: id)].replies[id] = reply
                return probes.pending[key]?.leader == id
            }
            guard let leader else {
                reply(.failure(.checking))
                return false
            }
            return leader
        }

        func cancel() {
            let reply = probes.lock.withLock { () -> Reply? in
                cancelled = true
                guard let key else { return nil }
                let removed = probes.pending[key]?.replies.removeValue(forKey: id)
                if probes.pending[key]?.replies.isEmpty == true { probes.pending[key] = nil }
                return removed
            }
            // Balance the inventory's group even if the blocking read never returns.
            reply?(.failure(.checking))
        }

        func finish(with answer: Answer) {
            let replies = probes.lock.withLock { () -> [UUID: Reply] in
                // A cancelled leader can still serve peers, but never a replacement flight.
                guard let key, probes.pending[key]?.leader == id else { return [:] }
                return probes.pending.removeValue(forKey: key)?.replies ?? [:]
            }
            for reply in replies.values { reply(answer) }
        }
    }

    func waiterCount(_ key: Key) -> Int {
        lock.withLock { pending[key]?.replies.count ?? 0 }
    }
}

/// A current, account-scoped listing, never the combined picker catalog (which can contain
/// remembered rows, disabled Pi models and automatic defaults). Blocking work stays on GCD.
struct LaunchSource: Sendable {
    typealias Problem = LaunchInventory.Problem
    let engine: AgentEngine
    var read: (@Sendable () throws -> ModelListing)? = nil
    var accepts: @Sendable (String) -> Bool = { _ in true }

    var providers: Set<String>?
    var host: HarnessOffer?
    var compatible = true
    var piForLaunch: PiModelCatalog?
    var executable: String?

    private func start(_ waiter: LaunchProbes.Waiter?, reply: @escaping @Sendable (LaunchProbes.Answer, LaunchProbes.Key?) -> Void) {
        guard compatible else { return reply(.failure(.incompatible), nil) }
        guard let host, let waiter else { return reply(probe(), nil) }
        guard host.enabled(engine) else { return reply(.failure(.disabled), nil) }
        let store = host.runtimeStore(for: engine)
        let runtime = store?.active(engine.rawValue)
        if store != nil, runtime == nil { return reply(.failure(.notInstalled), nil) }
        // First discovery may itself invalidate a previously unknown Codex installation.
        if engine == .codex, host.codex.snapshot == nil { host.codex.refresh() }
        var key = LaunchProbes.Key(engine: engine, revision: host.revision(of: engine), runtime: runtime)
        if engine == .claude { key.claudeGeneration = ClaudeHarness.accountGeneration }
        if engine == .muse {
            do { key.museAccount = try LaunchProbes.Key.museIdentity(host) }
            catch { return reply(.failure(.checking), nil) }
        }
        if engine == .pi {
            if let executable, !FileManager.default.isExecutableFile(atPath: executable) {
                return reply(.failure(.notInstalled), nil)
            }
            if let piForLaunch { key.catalog = piForLaunch.prepareLaunch() }
            else { key.catalog = host.piCatalog.launchIdentity }
            guard key.catalog != nil else { return reply(.failure(.checking), nil) }
        }
        guard waiter.join(key, reply: { [key] in reply($0, key) }) else { return }
        waiter.finish(with: probe(expected: key.catalog))
    }

    /// Check at assembly, not when an individual probe finishes: another harness can
    /// take seconds to answer, during which this account or installation can change.
    private func current(_ key: LaunchProbes.Key?) -> Bool {
        guard let key, let host else { return true }
        return key.current(on: host, pi: piForLaunch)
    }

    func probe(expected: PiModelCatalog.LaunchIdentity? = nil) -> Result<[LaunchInventory.Choice], Problem> {
        do {
            let listing: ModelListing
            if let piForLaunch {
                guard let expected else { return .failure(.checking) }
                listing = try piForLaunch.launchListing(expected: expected)
            } else {
                guard let read else { return .failure(.checking) }
                listing = try read()
            }
            guard listing.failedHarnesses?.contains(engine.rawValue) != true else { return .failure(.checking) }
            let plain = Set(listing.withoutThinking ?? [])
            var seen = Set<String>()
            let rows = listing.models.compactMap { id -> LaunchInventory.Choice? in
                guard seen.insert(id).inserted, accepts(id) else { return nil }
                let levels: [ThinkingLevel]?
                if plain.contains(id) {
                    levels = [.off]
                } else if let names = listing.thinkingLevels?[id] {
                    let recognized = names.compactMap(ThinkingLevel.init(rawValue:))
                    levels = recognized.isEmpty ? nil : recognized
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
        await snapshot(sources).inventory
    }

    typealias Snapshot = (inventory: LaunchInventory, keys: [AgentEngine: LaunchProbes.Key])

    static func snapshot(_ sources: [Self]) async -> Snapshot {
        func cancelled() -> Snapshot {
            (LaunchInventory(choices: [], problems: Dictionary(uniqueKeysWithValues: sources.map { ($0.engine, .checking) })), [:])
        }
        guard !Task.isCancelled else { return cancelled() }
        // Each caller waits on its own stream. Cancellation ends only this wait,
        // never the shared GCD read or another caller's delivery.
        let stream = AsyncStream<Snapshot> { continuation in
            let answers = OSAllocatedUnfairLock(initialState: [AgentEngine: (LaunchProbes.Answer, LaunchProbes.Key?)]())
            let group = DispatchGroup()
            let waiters = sources.map { $0.host.map { LaunchProbes.Waiter($0.launchProbes) } }
            continuation.onTermination = { reason in
                if case .cancelled = reason { for waiter in waiters { waiter?.cancel() } }
            }
            for (source, waiter) in zip(sources, waiters) {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    source.start(waiter) { result, key in
                        answers.withLock { $0[source.engine] = (result, key) }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                let results = answers.withLock { $0 }
                var keys: [AgentEngine: LaunchProbes.Key] = [:]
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
                    case .success(let rows):
                        keys[source.engine] = key
                        choices += rows
                    case .failure(let problem): problems[source.engine] = problem
                    }
                }
                continuation.yield((LaunchInventory(choices: choices, problems: problems, providers: providers), keys))
                continuation.finish()
            }
        }
        for await result in stream {
            return Task.isCancelled ? cancelled() : result
        }
        return cancelled()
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
        await launchSnapshot(for: config, engine: nil, provider: nil).inventory
    }

    func launchSnapshot(for config: NewAgentConfig?, engine: AgentEngine?, provider: String?) async -> LaunchSource.Snapshot {
        var sources: [LaunchSource] = []
        if engine == nil || engine == .pi {
            sources.append(LaunchSource(engine: .pi, host: harnessOffer, piForLaunch: pi.catalog, executable: pi.engine.command.first ?? ""))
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
        return await LaunchSource.snapshot(sources.sorted { $0.engine.rawValue < $1.engine.rawValue })
    }

    /// An explicit choice probes only its own harness. Pass the user's requested thinking
    /// level, not a UI fallback, and a parent/preference only when it was actually supplied.
    public func resolveLaunch(_ model: String?, engine: AgentEngine? = nil, thinking: ThinkingLevel? = nil,
                              preference: AgentEngine? = nil, parent: AgentEngine? = nil,
                              for config: NewAgentConfig? = nil) async throws(LaunchInventory.Problem) -> LaunchInventory.Resolution {
        try await resolvedSnapshot(model, engine: engine, thinking: thinking, preference: preference, parent: parent, for: config).0
    }

    func resolvedSnapshot(_ model: String?, engine: AgentEngine?, thinking: ThinkingLevel?, preference: AgentEngine?,
                          parent: AgentEngine?, for config: NewAgentConfig?) async throws(LaunchInventory.Problem)
        -> (LaunchInventory.Resolution, LaunchSource.Snapshot) {
        guard !Task.isCancelled else { throw .checking }
        let request = try LaunchInventory.request(model, engine: engine)
        let provider = String(request.model.prefix { $0 != "/" })
        let snapshot = await launchSnapshot(for: config, engine: request.engine ?? preference, provider: provider)
        guard !Task.isCancelled else { throw .checking }
        let result = try snapshot.inventory.resolve(request.model, engine: request.engine, thinking: thinking,
                                                    preference: preference, parent: parent)
        guard let key = snapshot.keys[result.choice.engine], key.current(on: harnessOffer) else { throw .checking }
        return (result, snapshot)
    }
}
