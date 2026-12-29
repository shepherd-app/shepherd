import Foundation
import ShepherdCore
import ShepherdProtocol

/// The live model catalog, asked of Shepherd's pi itself (`get_available_models` over RPC through
/// the launcher in its home, `PiLaunch.listModels`): models are dynamic (engine updates, sign-ins),
/// so no config file is the truth. One per `PiSetup`: an answer is kept until the home's
/// `auth.json`, `models.json`, `settings.json` or `models-store.json` changes (a sign-in, a
/// re-import, a `refresh()`), or `invalidate()` forgets it.
public final class PiModelCatalog: @unchecked Sendable {
    /// One catalog row: `provider/model`, its context window as pi prints it ("200K", "1M"),
    /// and whether it takes a thinking level.
    public struct Entry: Equatable, Sendable {
        public var id: String
        public var context: String?
        /// The window in tokens, when pi reported one.
        public var contextWindow: Int?
        public var reasoning: Bool
        public var api: String?
        /// The composed model's levels, including built-in and extension-supplied maps.
        public var thinkingLevels: [String]?
        /// Whether the model's catalog input kinds include images; nil when pi did not say.
        public var images: Bool?
        /// The model's list price, per million tokens, as pi prices each call (`calculateCost`); nil when pi gave none.
        public var price: UsagePrice?
        /// What pi's catalog or models.json calls it ("Claude Opus 4.6"); pi gives the id where neither says.
        public var name: String?

        public init(id: String, context: String? = nil, contextWindow: Int? = nil, reasoning: Bool = true, api: String? = nil, thinkingLevels: [String]? = nil, images: Bool? = nil,
                    price: UsagePrice? = nil, name: String? = nil) {
            self.price = price
            self.id = id
            self.name = name
            self.context = context
            self.contextWindow = contextWindow
            self.reasoning = reasoning
            self.api = api
            self.thinkingLevels = thinkingLevels
            self.images = images
        }

        public var provider: String { id.split(separator: "/", maxSplits: 1).first.map(String.init) ?? id }
    }

    /// Shepherd's pi home, whose launcher answers and whose models.json answers when pi can't.
    public let files: PiHome
    /// Readies the home before pi is asked; false when no pi may start there.
    private let rpc: (@Sendable () -> String?)?
    private let ready: @Sendable () -> Bool
    private let metadata: @Sendable (URL) throws -> FileIdentity?
    private let timeout: TimeInterval
    private let environment: [String: String]
    private let lock = NSLock()
    private var cached: (fingerprint: String, entries: [Entry], defaultModel: String?)?
    private var generation = 0
    private let loading = NSLock()
    private var failure: (inputs: String, version: Int, retry: ContinuousClock.Instant)?
    /// Whether the last look couldn't ask pi: an empty catalog then says nothing about who is signed in.
    private var unread = false
    private var refreshTimer: DispatchSourceTimer?

    public convenience init(home: PiHome, ready: @escaping @Sendable () -> Bool) {
        self.init(home: home, timeout: 20, ready: ready)
    }

    init(home: PiHome, timeout: TimeInterval, environment: [String: String] = ProcessInfo.processInfo.environment,
         metadata: @escaping @Sendable (URL) throws -> FileIdentity? = FileIdentity.read,
         rpc: (@Sendable () -> String?)? = nil,
         ready: @escaping @Sendable () -> Bool) {
        self.rpc = rpc
        self.metadata = metadata
        files = home
        self.timeout = timeout
        self.environment = environment
        self.ready = ready
    }

    /// The home's folder.
    public var home: URL { files.directory }

    /// `provider/model` ids in catalog order; empty when pi is missing or
    /// errors. Blocking — call off the main thread and off the server queue.
    public func modelIDs() -> [String] { entries().map(\.id) }

    /// A managed home can contain settings from an earlier installation. Those files alone
    /// must not advertise a default, offer configured models or trigger a background Pi launch.
    private var available: Bool {
        #if SHEPHERD_MANAGED_ENGINES
        let engine = files.engine
        return engine.managedRoot == nil || engine.version != nil
        #else
        return true
        #endif
    }

    /// The shared pre-creation listing, with the same speed support rules as a running thread.
    public func listing() -> ModelListing {
        guard available else { return ModelListing(models: [], defaultModel: nil) }
        let entries = entriesOrConfigured()
        var listing = ModelListing(entries: entries, defaultModel: PiConfig.defaultModel(in: home) ?? lock.withLock { cached?.defaultModel },
                                   levelMaps: PiConfig.thinkingLevelMaps(in: home))
        let tiers = entries.compactMap { entry -> (String, [String])? in
            let parts = entry.id.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let tiers = ServiceTierSupport.tiers(for: ServiceTierModel(provider: parts[0], id: parts[1], api: entry.api))
            return tiers.isEmpty ? nil : (entry.id, tiers.map(\.rawValue))
        }
        listing.serviceTiers = tiers.isEmpty ? nil : Dictionary(tiers, uniquingKeysWith: { first, _ in first })
        if lock.withLock({ unread }) { listing.failedHarnesses = [AgentEngine.pi.rawValue] }
        return listing
    }

    /// pi's catalog, or models.json's models when pi cannot be asked. Blocking, like `entries()`.
    public func entriesOrConfigured() -> [Entry] {
        let asked = entries()
        return asked.isEmpty && available ? PiConfig.modelEntries(in: home) : asked
    }

    /// Whether `listing()` answers without starting pi.
    var isKept: Bool { !available || lock.withLock { answered(changeKey) != nil } }

    /// Forgets the kept catalog, so the next ask runs pi again.
    public func invalidate() {
        lock.withLock {
            generation += 1
            cached = nil
        }
    }

    /// Blocking, like `modelIDs()`.
    public func entries() -> [Entry] {
        guard available else { return [] }
        if let kept = lock.withLock({ answered(changeKey) }) { return kept }

        loading.lock()
        defer { loading.unlock() }
        let (snapshot, version) = lock.withLock { (answered(changeKey), generation) }
        if let snapshot { return snapshot }
        guard available else { return [] }
        guard ready() else {
            lock.withLock { unread = true }
            return []
        }
        // Preparing a new home can create settings. Use the files pi will actually see.
        let inputs = changeKey
        if let failure, failure.inputs == inputs, failure.version == version, .now < failure.retry {
            lock.withLock { unread = true }
            return []
        }
        guard let output = ask() else {
            failure = (inputs, version, .now + .seconds(1))
            lock.withLock { unread = true }
            return []
        }
        failure = nil
        lock.withLock { unread = false }

        let entries = Self.parseEntries(output)
        let defaultModel = Self.parseDefaultModel(output)
        if inputs == changeKey {
            lock.withLock {
                if generation == version { cached = (inputs, entries, defaultModel) }
            }
        }
        return entries
    }

    private func ask() -> String? {
        if let rpc { return rpc() }
        let line = PiLaunch.listModels(home: files)
        // Both commands are synchronous in the pinned engine and flush before EOF shuts pi down.
        // The state identifies pi's automatic default when settings don't pin one. No prompt runs.
        let input = Data("{\"id\":\"shepherd-models\",\"type\":\"get_available_models\"}\n{\"id\":\"shepherd-model-state\",\"type\":\"get_state\"}\n".utf8)
        guard let result = try? BoundedCommand.run(line.argv, environment: environment, input: input, timeout: timeout, outputLimit: 8 << 20),
              result.status == 0 else { return nil }
        return String(decoding: result.output, as: UTF8.self)
    }

    /// No file contents enter the flight key. Replacements and in-place writes
    /// must both invalidate it, even when the writer restores the mtime.
    struct FileIdentity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int
        let modified: Int
        let modifiedNanoseconds: Int

        static func read(_ url: URL) throws -> Self? {
            var info = stat()
            guard stat(url.path, &info) == 0 else {
                let error = errno
                if error == ENOENT { return nil }
                throw LaunchInventory.Problem.checking
            }
            return Self(device: info.st_dev, inode: info.st_ino,
                        seconds: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec,
                        modified: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
        }
    }

    struct LaunchIdentity: Hashable, Sendable {
        let generation: Int
        let version: String?
        let inputs: [FileIdentity?]
        var settings: FileIdentity?

        /// The account authority: generation, engine and catalog inputs, but not
        /// Shepherd-managed settings, which a launch itself rewrites
        /// (`configureCodemode`) after the snapshot. Coalescing still compares the
        /// whole identity: different settings can list different models.
        func sameAuthority(as live: Self?) -> Bool {
            guard let live else { return false }
            return generation == live.generation && version == live.version && inputs == live.inputs
        }
    }

    private static let inputs = ["auth.json", "models.json", "models-store.json"]

    var launchIdentity: LaunchIdentity? {
        let before = lock.withLock { generation }
        do {
            let inputs = try Self.inputs.map { try metadata(home.appendingPathComponent($0)) }
            let settings = try metadata(files.settings)
            let version = files.engine.version
            guard before == lock.withLock({ generation }) else { return nil }
            return LaunchIdentity(generation: before, version: version, inputs: inputs, settings: settings)
        } catch {
            return nil }
    }

    /// Preparation may install settings. Serialize it separately from the long
    /// RPC so concurrent callers can still join the same prepared flight.
    private let preparing = NSLock()

    func prepareLaunch() -> LaunchIdentity? {
        guard var before = launchIdentity else { return nil }
        return preparing.withLock {
            guard available, ready(), let prepared = launchIdentity else { return nil }
            // Only settings may change during preparation, plus the first-boot
            // creation of still-empty identity files (install() pre-creates them;
            // pi would create them under the probe). Never adopt a new account,
            // catalog generation or engine on behalf of this caller.
            before.settings = prepared.settings
            guard before.generation == prepared.generation, before.version == prepared.version,
                  onlyEmptyCreations(from: before.inputs, to: prepared.inputs) else { return nil }
            return prepared
        }
    }

    /// True when every changed input went from absent to pi's empty first-boot
    /// file. A replacement, a deletion, or a file already holding an account
    /// is a changed authority, never a first boot.
    private func onlyEmptyCreations(from before: [FileIdentity?], to after: [FileIdentity?]) -> Bool {
        guard before.count == after.count, before.count == Self.inputs.count else { return false }
        for index in before.indices {
            if before[index] == after[index] { continue }
            guard before[index] == nil, after[index] != nil,
                  Self.isEmptyFirstBootFile(home.appendingPathComponent(Self.inputs[index])) else { return false }
        }
        return true
    }

    private static func isEmptyFirstBootFile(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text == "{}"
    }

    /// Only a successful get_available_models for the current home. Neither configured rows
    /// nor a debug table establish provider readiness. Never use the automatic default.
    func launchListing(expected: LaunchIdentity) throws -> ModelListing {
        loading.lock()
        defer { loading.unlock() }
        // A different account can appear while waiting for loading and disappear
        // before assembly. Both sides of the RPC must match the prepared flight.
        guard available, expected == launchIdentity, let output = ask(),
              expected == launchIdentity, let current = Self.availableEntries(output) else {
            throw LaunchInventory.Problem.checking
        }
        return ModelListing(entries: current, defaultModel: nil)
    }

    /// Only a successful get_available_models for the current home. Neither configured rows
    /// nor a debug table establish provider readiness. Never use the automatic default.
    func launchListing() throws -> ModelListing {
        loading.lock()
        defer { loading.unlock() }
        guard available, ready() else { throw LaunchInventory.Problem.checking }
        // Another worker starting in this home can write settings during discovery.
        // Discard that snapshot and probe once more; never admit from stale rows.
        for _ in 0..<2 {
            let key = changeKey
            guard let output = ask(), let current = Self.availableEntries(output) else { break }
            if key == changeKey { return ModelListing(entries: current, defaultModel: nil) }
        }
        throw LaunchInventory.Problem.checking
    }

    /// The kept answer for these files. Called under `lock`.
    private func answered(_ key: String) -> [Entry]? {
        guard let cached, cached.fingerprint == key else { return nil }
        unread = false
        return cached.entries
    }

    /// Fetches pi.dev's newer catalog into the home's `models-store.json`
    /// (`PiLaunch.refreshModels`), which every later pi, and so the next ask, overlays on the
    /// engine's bundled catalog. Agents run `PI_OFFLINE`, so nothing else refreshes it. Blocking,
    /// like `entries()`. False when pi couldn't run or a provider's catalog failed.
    @discardableResult public func refresh() -> Bool {
        guard available, ready() else { return false }
        let line = PiLaunch.refreshModels(home: files)
        return (try? BoundedCommand.run(line.argv, environment: environment, timeout: max(timeout, 30), outputLimit: 1 << 20))?.status == 0
    }

    /// When pi last checked pi.dev for a newer catalog: `models-store.json`'s modification date, which
    /// every forced refresh rewrites (pi records `checkedAt` even when nothing changed or the check
    /// failed). Nil before the first check.
    public var lastChecked: Date? {
        let path = files.directory.appendingPathComponent("models-store.json").path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// `refresh()` now and then daily, off the caller's thread, for the catalog's lifetime (the
    /// host's). Wall-clock, so a Mac that slept through the day refreshes when it wakes.
    public func refreshDaily() {
        lock.withLock {
            guard refreshTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(wallDeadline: .now(), repeating: .seconds(24 * 60 * 60), leeway: .seconds(10 * 60))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                _ = self.refresh()
                // Refresh rewrites models-store.json, invalidating the picker and Kestrel's launch
                // metadata. Warm them here, off the server queue, rather than on the first prompt.
                _ = self.entries()
            }
            timer.resume()
            refreshTimer = timer
        }
    }

    /// Changes whenever a kept catalog would be asked again (`fingerprint`): cheap, nothing is run.
    public var changeKey: String {
        let key = fingerprint().map { String($0) }.joined(separator: ",")
        #if SHEPHERD_MANAGED_ENGINES
        let engine = files.engine
        if engine.managedRoot != nil { return key + ":" + (engine.version ?? "") }
        #endif
        return key
    }

    /// The modification dates of what the catalog depends on in the home (-1 while missing).
    private func fingerprint() -> [Double] {
        ["auth.json", "models.json", "settings.json", "models-store.json"].map { name in
            var info = stat()
            guard stat(files.directory.appendingPathComponent(name).path, &info) == 0 else { return -1 }
            return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        }
    }

    static func parse(_ output: String) -> [String] { parseEntries(output).map(\.id) }

    // Decode only capability fields, never endpoints, headers or other provider configuration.
    private struct Model: Decodable {
        var provider: String
        var id: String
        var name: String?
        var contextWindow: Int?
        var reasoning: Bool
        var api: String?
        var thinkingLevelMap: [String: String?]?
        var input: [String]?
        var cost: Cost?
        struct Cost: Decodable { var input: Double?; var output: Double?; var cacheRead: Double?; var cacheWrite: Double? }
    }
    private struct Response: Decodable {
        struct Payload: Decodable { var models: [Model]?; var model: Model? }
        var type: String
        var id: String?
        var command: String?
        var success: Bool
        var data: Payload?
    }

    static func parseDefaultModel(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            guard let reply = try? JSONDecoder().decode(Response.self, from: Data(line.utf8)),
                  reply.type == "response", reply.id == "shepherd-model-state", reply.command == "get_state",
                  reply.success, let model = reply.data?.model else { continue }
            return "\(model.provider)/\(model.id)"
        }
        return nil
    }

    static func parseEntries(_ output: String) -> [Entry] {
        availableEntries(output, allowTable: true) ?? []
    }

    /// nil distinguishes an unreadable response from a successful empty catalog.
    static func availableEntries(_ output: String, allowTable: Bool = false) -> [Entry]? {
        for line in output.split(separator: "\n") {
            guard let reply = try? JSONDecoder().decode(Response.self, from: Data(line.utf8)),
                  reply.type == "response", reply.id == "shepherd-models", reply.command == "get_available_models" else { continue }
            guard reply.success, let models = reply.data?.models else { return nil }
            var seen = Set<String>()
            return models.compactMap { model in
                let id = "\(model.provider)/\(model.id)"
                guard seen.insert(id).inserted else { return nil }
                let context = model.contextWindow.map { count in
                    count >= 1_000_000 ? String(format: "%.3gM", Double(count) / 1_000_000)
                        : count >= 1_000 ? String(format: "%.3gK", Double(count) / 1_000) : String(count)
                }
                return Entry(id: id, context: context, contextWindow: model.contextWindow, reasoning: model.reasoning, api: model.api,
                             thinkingLevels: ThinkingLevel.supported(reasoning: model.reasoning, levelMap: model.thinkingLevelMap).map(\.rawValue),
                             images: model.input.map { $0.contains("image") },
                             price: model.cost.flatMap { cost in
                                 cost.input.map { UsagePrice(input: $0, output: cost.output ?? 0, cacheRead: cost.cacheRead ?? 0,
                                                             cacheWrite: cost.cacheWrite ?? 0) }
                             }, name: model.name)
            }
        }
        guard allowTable else { return nil }
        // Keep accepting the older table format from alternate/debug engines.
        var entries: [Entry] = []
        var seen = Set<String>()
        var header: [String] = []
        for (index, line) in output.split(separator: "\n").enumerated() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if index == 0, line.hasPrefix("provider") {
                header = fields
                continue
            }
            guard fields.count >= 2 else { continue }
            let id = "\(fields[0])/\(fields[1])"
            guard seen.insert(id).inserted else { continue }
            func column(_ name: String) -> String? {
                header.firstIndex(of: name).flatMap { fields.indices.contains($0) ? fields[$0] : nil }
            }
            entries.append(Entry(id: id, context: column("context"), reasoning: column("thinking").map { $0 != "no" } ?? true,
                                 images: column("images").map { $0 == "yes" }))
        }
        return entries
    }
}

extension ModelListing {
    /// A catalog as a listing: its ids, `defaultModel`, and the models that take no thinking level.
    /// `levelMaps` (models.json's `thinkingLevelMap`s) name the levels of the reasoning models
    /// they cover (`ThinkingLevel.supported`).
    public init(entries: [PiModelCatalog.Entry], defaultModel: String?, levelMaps: [String: [String: String?]] = [:]) {
        var levels: [String: [String]] = [:]
        for entry in entries where entry.reasoning {
            if let offered = entry.thinkingLevels {
                levels[entry.id] = offered
            } else if let map = levelMaps[entry.id] {
                levels[entry.id] = ThinkingLevel.supported(reasoning: true, levelMap: map).map(\.rawValue)
            }
        }
        self.init(models: entries.map(\.id), defaultModel: defaultModel,
                  withoutThinking: entries.filter { !$0.reasoning }.map(\.id), thinkingLevels: levels.isEmpty ? nil : levels,
                  withoutImages: entries.contains { $0.images != nil } ? entries.filter { $0.images == false }.map(\.id) : nil)
        let contexts = entries.compactMap { entry in entry.context.map { (entry.id, $0) } }
        self.contexts = contexts.isEmpty ? nil : Dictionary(contexts, uniquingKeysWith: { first, _ in first })
        names = ModelListing.names(entries.map { ($0.id, $0.name) })
    }

    /// The listing as catalog rows, for a picker and the thinking chip. A model the listing does
    /// not say takes no thinking level reasons (`takesThinking`).
    public var entries: [PiModelCatalog.Entry] {
        let plain = Set(withoutThinking ?? [])
        let blind = withoutImages.map(Set.init)
        return models.map { id in
            PiModelCatalog.Entry(id: id, context: contexts?[id], reasoning: !plain.contains(id),
                                 images: blind.map { !$0.contains(id) }, name: names?[id])
        }
    }
}
