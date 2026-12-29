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
        var auth: FileStamp? = nil
        var catalog: PiModelCatalog.LaunchIdentity? = nil
        var claudeGeneration: Int?
        var museAccount: PiModelCatalog.FileIdentity?
        /// Codex's `auth.json` identity: metadata only, never contents. A sign-out
        /// or change the revision hasn't caught yet (another process, no invalidation)
        /// still fails closed, without re-probing or logging credentials.
        var codexAuth: FileStamp? = nil

        static func museIdentity(_ host: HarnessOffer) throws -> PiModelCatalog.FileIdentity? {
            let home = MuseSessionFile.home(beside: host.piCatalog.home)
            return try PiModelCatalog.FileIdentity.read(home.appendingPathComponent("config/muse/auth.json"))
        }

        /// Reuse the *observed* key at admission and at commitment. Never stamp
        /// an old answer with the host's revision after the lookup completed.
        func current(on host: HarnessOffer, pi: PiModelCatalog? = nil) -> Bool {
            guard baseCurrent(on: host) else { return false }
            switch engine {
            case .pi:
                return auth == FileStamp(host.piAuthFile) && catalog != nil
                    && catalog == (pi ?? host.piCatalog).launchIdentity
            case .claude: return claudeGeneration == ClaudeHarness.accountGeneration
            case .muse:
                do { return try museAccount == Self.museIdentity(host) }
                catch { return false }
            case .codex: return codexAuth == FileStamp(host.codexAuthFile)
            default: return true
            }
        }

        /// The carried authority alone, for commitment (`LaunchFence`): the
        /// account, sign-in and catalog generation, but not Shepherd-managed
        /// settings, which the launch itself rewrites after the snapshot and
        /// another launch may rewrite between preflight and commitment. A
        /// changed account still fails closed; only settings churn is tolerated.
        func authorityCurrent(on host: HarnessOffer, pi: PiModelCatalog? = nil) -> Bool {
            guard baseCurrent(on: host) else { return false }
            switch engine {
            case .pi:
                return auth == FileStamp(host.piAuthFile)
                    && catalog?.sameAuthority(as: (pi ?? host.piCatalog).launchIdentity) == true
            case .claude: return claudeGeneration == ClaudeHarness.accountGeneration
            case .muse:
                do { return try museAccount == Self.museIdentity(host) }
                catch { return false }
            case .codex: return codexAuth == FileStamp(host.codexAuthFile)
            default: return true
            }
        }

        private func baseCurrent(on host: HarnessOffer) -> Bool {
            host.enabled(engine) && revision == host.revision(of: engine)
                && runtime == host.runtimeStore(for: engine)?.active(engine.rawValue)
        }
    }

    typealias Answer = Result<[LaunchInventory.Choice], LaunchInventory.Problem>
    typealias Reply = @Sendable (Answer) -> Void
    private let lock = NSLock()
    private var pending: [Key: [Reply]] = [:]
    /// Tests: told on every join whether it leads the flight.
    var didJoinForTests: (@Sendable (Bool) -> Void)?

    func join(_ key: Key, reply: @escaping Reply) -> Bool {
        let leads = lock.withLock {
            pending[key, default: []].append(reply)
            return pending[key]?.count == 1
        }
        didJoinForTests?(leads)
        return leads
    }

    func finish(_ key: Key, with answer: Answer) {
        let waiters = lock.withLock { pending.removeValue(forKey: key) ?? [] }
        for reply in waiters { reply(answer) }
    }
}

/// Pi's Fleet file writes don't invalidate the harness cache. Include their
/// generation in coalescing and admission without reading any credential.
struct FileStamp: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
    }
}

/// A native fork keeps model context and the visible transcript in separate files.
/// Kestrel validates its own record format. Require a committed record after the
/// header and readable history beside it before relying on that copy.
struct KestrelResume: Sendable {
    let file: URL
    let sessionStamp: FileStamp
    let transcriptStamp: FileStamp

    var current: Bool {
        let transcript = KestrelSessionFile.transcript(beside: file)
        return PiSessionFile.isOwnFile(file) && FileStamp(file) == sessionStamp
            && PiSessionFile.isOwnFile(transcript) && FileStamp(transcript) == transcriptStamp
    }

    static func capture(session: String, cwd: String, home: URL) throws -> Self? {
        guard SkillsStore.isName(session) else { return nil }
        let file = KestrelSessionFile.sessionURL(sessionID: session, cwd: cwd, home: home)
        let transcript = KestrelSessionFile.transcript(beside: file)
        // A partial native copy must not fall through to a same-ID Pi seed.
        guard FileManager.default.fileExists(atPath: file.path) || FileManager.default.fileExists(atPath: transcript.path) else { return nil }
        let failure = AgentStartFailure(message: "The original Kestrel conversation is incomplete or no longer available.")
        guard PiHome.isInside(PiHome.canonical(file.path), PiHome.canonical(home.path)),
              let sessionStamp = FileStamp(file),
              let transcriptStamp = FileStamp(transcript) else { throw failure }
        let proof = Self(file: file, sessionStamp: sessionStamp, transcriptStamp: transcriptStamp)
        guard proof.current, hasRecord(in: file, session: true), hasRecord(in: transcript, session: false),
              proof.current else { throw failure }
        return proof
    }

    private static func hasRecord(in url: URL, session: Bool) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return hasRecord(in: handle, session: session)
    }

    // SessionStore.newest probes 64 KiB including the header LF. Allow a full
    // Shepherd RPC history record (including large images) plus its committing LF.
    static let headerBytes = 64 * 1024

    static func hasRecord(in handle: FileHandle, session: Bool, recordLimit: Int = RPCSession.maxRecordBytes) -> Bool {
        var headerLeft = session ? headerBytes : 0
        var remaining = recordLimit
        var message = Data()
        while true {
            // Even when the header ends at the first byte, read at most one
            // record plus its terminator. Never search accumulated bytes again.
            let count = min(16 * 1024, remaining + 1, headerLeft > 0 ? headerLeft : Int.max)
            guard var chunk = try? handle.read(upToCount: count), !chunk.isEmpty else { return false }
            if headerLeft > 0 {
                guard let lf = chunk.firstIndex(of: 10) else {
                    headerLeft -= chunk.count
                    if headerLeft == 0 { return false }
                    continue
                }
                if headerLeft == headerBytes && lf == chunk.startIndex { return false }
                headerLeft = 0
                chunk = chunk[chunk.index(after: lf)...]
            }
            let end = chunk.firstIndex(of: 10) ?? chunk.endIndex
            let bytes = chunk[..<end]
            guard bytes.count <= remaining else { return false }
            remaining -= bytes.count
            // Only the transcript needs decoding. Kestrel reads its own session.
            if !session { message.append(bytes) }
            if end == chunk.endIndex { continue }
            guard remaining < recordLimit else { return false }
            if session { return true }
            guard let decoded = try? JSONDecoder().decode(RPCMessage.self, from: message) else { return false }
            return !decoded.role.isEmpty && !decoded.content.isEmpty
        }
    }
}

/// Only admission needs this stronger proof. The ordinary Pi freshness probe
/// intentionally counts partial writes, to avoid clobbering a running session.
struct PiResume: Sendable {
    let file: URL
    let stamp: FileStamp

    var current: Bool { PiSessionFile.isOwnFile(file) && FileStamp(file) == stamp }

    private static func hasHistory(_ blocks: [RPCContentBlock]) -> Bool {
        blocks.contains { block in
            switch block {
            case .text(let text), .thinking(let text):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .toolCall(_, let name, _):
                return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .image(let mimeType, let data, let ref):
                if let ref { return ThreadImages.named(mimeType: mimeType, ref: ref) != nil }
                let mime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
                guard mime.hasPrefix("image/"), mime.count > "image/".count,
                      mime.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                      let decoded = Data(base64Encoded: data), !decoded.isEmpty else { return false }
                return true
            case .unknown:
                return false
            }
        }
    }

    static func capture(session: String, cwd: String, root: URL) -> Self? {
        guard PiSessionFile.writableProjectDirectory(forCwd: cwd, sessionsRoot: root) != nil,
              let file = PiSessionFile.file(sessionID: session, cwd: cwd, sessionsRoot: root),
              PiSessionFile.isOwnFile(file), let stamp = FileStamp(file),
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let proof = Self(file: file, stamp: stamp)
        let decoder = JSONDecoder()
        var pending = Data()
        var header = true
        // Read through the first real event, not the entire conversation.
        while let chunk = try? handle.read(upToCount: PiSessionFile.runtimeStateProbeBytes), !chunk.isEmpty {
            pending.append(chunk)
            while let end = pending.firstIndex(of: 10) {
                let line = pending[..<end]
                pending = pending[pending.index(after: end)...]
                guard let entry = try? decoder.decode(PiSessionPreview.Entry.self, from: line) else { return nil }
                if header {
                    guard entry.type == "session", entry.id == session else { return nil }
                    header = false
                    continue
                }
                let runtime: Bool
                switch entry.type {
                case "message":
                    runtime = entry.message.map {
                        !$0.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasHistory($0.content)
                    } ?? false
                case "thinking_level_change":
                    runtime = entry.thinkingLevel.flatMap(ThinkingLevel.init(rawValue:)) != nil
                case "model_change":
                    runtime = entry.provider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        && entry.modelId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                case "compaction", "branch_summary":
                    runtime = entry.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                case "custom_message":
                    runtime = entry.content.map { hasHistory($0.blocks) } ?? false
                default: continue
                }
                if runtime { return proof.current ? proof : nil }
            }
        }
        return nil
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
    var piForLaunch: PiModelCatalog?
    var executable: String?

    private func start(_ reply: @escaping @Sendable (LaunchProbes.Answer, LaunchProbes.Key?) -> Void) {
        guard compatible else { return reply(.failure(.incompatible), nil) }
        guard let host else { return reply(probe(), nil) }
        guard host.enabled(engine) else { return reply(.failure(.disabled), nil) }
        let store = host.runtimeStore(for: engine)
        let runtime = store?.active(engine.rawValue)
        if store != nil, runtime == nil { return reply(.failure(.notInstalled), nil) }
        // First discovery may itself invalidate a previously unknown Codex installation.
        if engine == .codex, host.codex.snapshot == nil { host.codex.refresh() }
        var key = LaunchProbes.Key(engine: engine, revision: host.revision(of: engine), runtime: runtime)
        if engine == .claude { key.claudeGeneration = ClaudeHarness.accountGeneration }
        if engine == .codex { key.codexAuth = FileStamp(host.codexAuthFile) }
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
            // After preparation, beside the catalog: preparation creates a cold
            // home's still-empty auth file, which an earlier stamp would refuse.
            key.auth = FileStamp(host.piAuthFile)
        }
        guard host.launchProbes.join(key, reply: { [key] in reply($0, key) }) else { return }
        host.launchProbes.finish(key, with: probe(expected: key.catalog))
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
                    // Empty and wholly unrecognized lists are unknown; only the explicit plain-model list means Off.
                    levels = recognized.isEmpty ? nil : recognized
                } else {
                    // In particular, agy only reports the current model's levels.
                    levels = nil
                }
                return .init(engine: engine, model: id, levels: levels, name: listing.name(of: id))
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
        // A canceled caller discards this; the value only has to be prompt, never used.
        (try? await snapshot(sources))?.inventory ?? LaunchInventory(choices: [])
    }

    typealias Snapshot = (inventory: LaunchInventory, keys: [AgentEngine: LaunchProbes.Key])

    /// A canceled waiter is released promptly; its flight's probes still run to
    /// completion for coalesced peers (their replies fire normally — only this
    /// waiter's continuation settles early).
    static func snapshot(_ sources: [Self]) async throws -> Snapshot {
        let cancel = OSAllocatedUnfairLock(initialState: Optional<@Sendable () -> Void>.none)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let settled = OSAllocatedUnfairLock(initialState: false)
                let settle: @Sendable (Result<Snapshot, any Error>) -> Void = { result in
                    let first = settled.withLock { already in
                        if already { return false }
                        already = true
                        return true
                    }
                    guard first else { return }
                    continuation.resume(with: result)
                }
                cancel.withLock { $0 = { settle(.failure(CancellationError())) } }
                // A cancel that landed before the handler arms still releases promptly.
                if Task.isCancelled { settle(.failure(CancellationError())) }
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
                    settle(.success((LaunchInventory(choices: choices, problems: problems, providers: providers), keys)))
                }
            }
        }, onCancel: {
            cancel.withLock { $0?() }
        })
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
        (try? await launchSnapshot(for: config, engine: nil, provider: nil))?.inventory ?? LaunchInventory(choices: [])
    }

    /// The whole inventory but for `skipping`: harnesses the caller will not have looked at (Fleet's report, which never starts a
    /// managed harness's first look).
    func launchInventory(skipping: Set<AgentEngine>) async -> LaunchInventory {
        (try? await launchSnapshot(for: nil, engine: nil, provider: nil, skipping: skipping))?.inventory ?? LaunchInventory(choices: [])
    }

    func launchSnapshot(for config: NewAgentConfig?, engine: AgentEngine?, provider: String?,
                        skipping: Set<AgentEngine> = []) async throws -> LaunchSource.Snapshot {
        await fleetCredentialFence()
        var sources: [LaunchSource] = []
        if engine == nil || engine == .pi {
            var piSource = harnessOffer.launchSource(.pi, compatible: true, read: { [pi] in
                guard let path = pi.engine.command.first, FileManager.default.isExecutableFile(atPath: path) else {
                    throw LaunchInventory.Problem.notInstalled
                }
                return try pi.catalog.launchListing()
            })
            piSource.piForLaunch = pi.catalog
            piSource.executable = pi.engine.command.first ?? ""
            sources.append(piSource)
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
        return try await LaunchSource.snapshot(sources.sorted(by: { a, b in a.engine.rawValue < b.engine.rawValue }))
    }

    /// Common host boundary. Only a real conversation, not just a client-supplied
    /// ID or a seeded header, may resume on Pi without a live model selection.
    func admittedLaunch(_ input: NewAgentConfig) async throws -> (NewAgentConfig, AgentEngine) {
        let admission = try await launchAdmission(input, id: input.reservedAgentID ?? AgentID())
        return (admission.config, admission.engine)
    }

    struct Admission: Sendable {
        let config: NewAgentConfig
        let engine: AgentEngine
        let key: LaunchProbes.Key?
        let resume: PiResume?
        var kestrelResume: KestrelResume? = nil
    }

    func launchAdmission(_ input: NewAgentConfig, id: AgentID) async throws -> Admission {
        var config = input
        if config.movedFrom != nil || config.dispatchedFrom != nil {
            guard config.serviceTier != .fast else { throw AgentStartFailure(message: "Fast requires local approval.") }
            config.serviceTier = .standard
        }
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
            // A moved thread's resume was proven by its install (`resumesMovedPi`): the file on disk already carries this
            // Mac's move note, which must never prove a resume itself. The install's proof and the model check's authority
            // travel with it, revalidated where they are consumed. Otherwise the session on disk must prove it: a thread whose
            // session is named by its own id carries no separate session id (`Agent.effectivePiSessionID`), so the reserved
            // agent id is probed like any supplied one.
            let transcript: PiResume?
            let installedResume: Bool
            let movedKey: LaunchProbes.Key?
            if config.movedFrom != nil {
                installedResume = config.resumesMovedPi
                transcript = installedResume ? config.movedResumeProof : nil
                movedKey = installedResume ? config.movedLaunchKey : nil
            } else {
                installedResume = false
                movedKey = nil
                let session = config.piSessionID ?? id.rawValue
                if session.isEmpty {
                    transcript = nil
                } else {
                    let cwd = (config.workingDirectory as NSString).expandingTildeInPath
                    transcript = await Task.detached { [pi] in
                        PiResume.capture(session: session, cwd: cwd, root: pi.sessionsRoot)
                    }.value
                }
            }
            if transcript != nil || installedResume {
                if !harnessOffer.enabled(.pi) || (harnessOffer.runtimeStore(for: .pi) != nil && !harnessOffer.isOn(.pi)) {
                    throw AgentStartFailure(message: "Install or enable Pi to resume this thread.", kind: .harnessMissing)
                }
                config.model = parsed?.model.isEmpty == false ? parsed?.model : nil
                return Admission(config: config, engine: .pi, key: movedKey, resume: transcript)
            }
        }
        // A reserved agent ID also keys brand-new sessions. Only a supplied
        // conversation ID requires history, even with a usable model. A moved thread's
        // install already proved what arrived: a divider alone starts fresh, never refused.
        if config.piSessionID != nil, config.movedFrom == nil, engine == nil || engine == .pi {
            throw AgentStartFailure(message: "The original Pi conversation is missing or has no usable history.")
        }
        // A Kestrel fork already has its own history. Other supplied conversations
        // need a usable Pi seed. Both routes still require live launch authority.
        var seedProof: PiResume?
        var native: KestrelResume?
        // A moved Kestrel thread whose session is named by its own id carries no separate session id: the reserved
        // agent id addresses its installed conversation for the native check, like a supplied one.
        var supplied = config.piSessionID
        if (supplied == nil || supplied?.isEmpty == true), config.movedFrom != nil, engine == .kestrel {
            supplied = config.reservedAgentID?.rawValue
        }
        if let supplied, !supplied.isEmpty, let engine, engine != .pi {
            let cwd = (config.workingDirectory as NSString).expandingTildeInPath
            if engine == .kestrel, let home = kestrelEngine?.home {
                native = try await Task.detached {
                    try KestrelResume.capture(session: supplied, cwd: cwd, home: home)
                }.value
            }
            // Moves never seed from a local file here: a moved thread without installed files starts fresh, like a
            // divider-only Pi move, instead of reading whatever a previous id left behind.
            if native == nil, config.movedFrom == nil {
                seedProof = await Task.detached { [pi] in
                    PiResume.capture(session: supplied, cwd: cwd, root: pi.sessionsRoot)
                }.value
                guard seedProof != nil else {
                    throw AgentStartFailure(message: "The original Pi conversation is missing or has no usable history, so it can’t start on \(harnessName(engine)).")
                }
            }
        }
        let required = engine ?? config.launchPreference
        let bare = parsed?.model ?? ""
        let legacy = !bare.isEmpty && !bare.contains("/") && !bare.contains(":")
            && bare.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        do {
            let resolution: LaunchInventory.Resolution
            let snapshot: LaunchSource.Snapshot
            if legacy {
                let model: String
                (model, snapshot) = try await legacyLaunchModel(bare, engine: required, config: config)
                resolution = try snapshot.inventory.resolve(model, engine: engine, thinking: config.requestedThinking,
                                                            preference: config.launchPreference, parent: config.launchParent)
            } else {
                (resolution, snapshot) = try await resolvedSnapshot(config.model, engine: engine, thinking: config.requestedThinking,
                                                                    preference: config.launchPreference, parent: config.launchParent,
                                                                    for: config)
            }
            let choice = resolution.choice
            config.model = legacy && choice.engine == .pi ? bare : choice.model
            let preference = choice.engine.launchThinking(config.requestedThinking,
                                                          inherited: config.thinking ?? config.inheritedThinking)
            if let resolved = resolution.thinking {
                config.thinking = resolved
            } else {
                switch choice.levels {
                case .some(let levels) where levels.isEmpty:
                    config.thinking = nil
                case .some(let levels):
                    config.thinking = preference.map { $0.clamped(to: levels) } ?? (levels == [.off] ? .off : nil)
                case nil:
                    config.thinking = preference
                }
            }
            guard let key = snapshot.keys[choice.engine] else { throw LaunchInventory.Problem.checking }
            return Admission(config: config, engine: choice.engine, key: key, resume: seedProof, kestrelResume: native)
        } catch let problem as LaunchInventory.Problem {
            if config.isAutomation { throw AgentStartFailure.admission(problem, config: config) }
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

    func resolvedSnapshot(_ model: String?, engine: AgentEngine?, thinking: ThinkingLevel?, preference: AgentEngine?,
                          parent: AgentEngine?, for config: NewAgentConfig?) async throws
        -> (LaunchInventory.Resolution, LaunchSource.Snapshot) {
        let request = try LaunchInventory.request(model, engine: engine)
        let provider = String(request.model.prefix { $0 != "/" })
        let snapshot = try await launchSnapshot(for: config, engine: request.engine ?? preference, provider: provider)
        let result: LaunchInventory.Resolution
        do {
            result = try snapshot.inventory.resolve(request.model, engine: request.engine, thinking: thinking,
                                                    preference: preference, parent: parent)
        } catch .unavailable {
            guard let engine = request.engine ?? preference, config?.isAutomation != true else {
                throw LaunchInventory.Problem.unavailable
            }
            throw snapshot.inventory.modelRefusal(request.model, engine: engine, name: harnessName(engine))
        }
        guard let key = snapshot.keys[result.choice.engine], key.current(on: harnessOffer) else {
            throw LaunchInventory.Problem.checking
        }
        return (result, snapshot)
    }

    /// An explicit choice probes only its own harness. Pass the user's requested thinking
    /// level, not a UI fallback, and a parent/preference only when it was actually supplied.
    public func resolveLaunch(_ model: String?, engine: AgentEngine? = nil, thinking: ThinkingLevel? = nil,
                              preference: AgentEngine? = nil, parent: AgentEngine? = nil,
                              for config: NewAgentConfig? = nil) async throws -> LaunchInventory.Resolution {
        let request = try LaunchInventory.request(model, engine: engine)
        let provider = String(request.model.prefix { $0 != "/" })
        let inventory = try await launchSnapshot(for: config, engine: request.engine ?? preference, provider: provider).inventory
        return try inventory.resolve(request.model, engine: request.engine, thinking: thinking, preference: preference, parent: parent)
    }
}

extension LaunchInventory {
    /// Only after a successful listing. Keep untrusted IDs out of prose unless they are short, plain identifiers.
    func modelRefusal(_ model: String, engine: AgentEngine, name: String) -> AgentStartFailure {
        func printable(_ id: String) -> Bool {
            id.utf8.count <= 160 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/:".contains($0)) }
        }
        let requested = printable(model) ? model : nil
        let provider = String(model.prefix { $0 != "/" }) + "/"
        let offered = choices.filter { $0.engine == engine && printable($0.qualified) }
        let relevant = offered.filter { $0.model.hasPrefix(provider) }
        let examples = (relevant.isEmpty ? offered : relevant).sorted {
            model.commonPrefix(with: $0.model).count > model.commonPrefix(with: $1.model).count
        }.prefix(3).map(\.qualified)
        var message = "\(name) doesn’t offer \(requested ?? "the requested model")."
        if !examples.isEmpty { message += " Available IDs include \(examples.joined(separator: ", "))." }
        return AgentStartFailure(message: message, cause: NativeStartCause(reason: .modelGone, harness: engine.rawValue, model: requested),
                                 launchProblem: .unavailable)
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

    private func legacyLaunchModel(_ bare: String, engine required: AgentEngine?,
                                   config: NewAgentConfig) async throws -> (String, LaunchSource.Snapshot) {
        // Old clients sent provider-less IDs. Match the whole ID, not a substring
        // or a provider's default. An incomplete probe cannot prove uniqueness.
        let snapshot = try await launchSnapshot(for: config, engine: required, provider: nil)
        let inventory = snapshot.inventory
        if let required, let problem = inventory.problems[required] { throw problem }
        if inventory.problems.values.contains(.checking) { throw LaunchInventory.Problem.checking }
        let candidates = Set(inventory.choices.map(\.model).filter {
            $0.split(separator: "/", maxSplits: 1).last.map(String.init) == bare
        })
        guard candidates.count <= 1 else { throw LaunchInventory.Problem.ambiguous }
        guard let model = candidates.first else { throw LaunchInventory.Problem.unavailable }
        return (model, snapshot)
    }

    /// The inventory can reject a route up front. Missing level metadata still
    /// requires the actual child to confirm the selected level before dispatch.
    @MainActor
    func checkRetry(_ agent: Agent, model: String) async throws -> String {
        let engine = agent.engine ?? .pi
        do {
            let route: LaunchInventory.Resolution
            if model.contains("/") {
                route = try await resolveLaunch(model, engine: engine, for: Self.config(of: agent))
            } else {
                let (full, snapshot) = try await legacyLaunchModel(model, engine: engine, config: Self.config(of: agent))
                route = try snapshot.inventory.resolve(full, engine: engine)
            }
            if let level = agent.thinkingLevel, let levels = route.choice.levels, !levels.contains(level) {
                throw LaunchInventory.Problem.unsupportedThinking
            }
            return route.choice.model
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw refusal(of: error as? LaunchInventory.Problem ?? .checking, model: engine.rawValue + ":" + model)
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
