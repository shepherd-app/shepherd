import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What Shepherd brought over from the user's own pi: saved in Shepherd's pi home
/// (`.shepherd-imports.json`). Once it says `copied` (or can't be read), the first copy never
/// runs again on its own; Settings ▸ Pi ▸ From your pi copies again on request.
public struct YourPiImportState: Codable, Equatable, Sendable {
    /// 2: instructions, skills, prompts, themes and extensions are copied into the home. A state
    /// of version 1 (they were read in place) gets them copied once at the next launch.
    public static let currentVersion = 2

    public var version = YourPiImportState.currentVersion
    /// The first copy ran. False only when a change in Settings ▸ Pi was saved before it did (a
    /// first launch whose copy overran its deadline): the next launch still copies.
    public var copied = true
    /// When the first copy ran (or the state was first saved).
    public var copiedAt: Date
    /// The folder it read, or nil when the user had no pi.
    public var from: String?
    /// Everything copied into the home as files, each by where its copy lives.
    public var copies: [YourPiCopy] = []
    /// The extensions switched on (by their copy's `destination`): loaded by their absolute path
    /// through the home's settings.json `extensions`.
    public var extensionsOn: [String] = []
    /// Switched-on extensions that failed to load, by `destination`: left out of every launch
    /// until their files change or the user tries again.
    public var extensionFailures: [String: YourPiExtensionFailure] = [:]
    /// The entries Shepherd put in its settings.json's `extensions`, so a change replaces exactly
    /// those.
    public var extensionEntries: [String] = []
    /// Switched-on extensions a fleet's sync is rewriting (some of their files have arrived, not all):
    /// left out of settings.json `extensions` until the files are whole again, so pi never starts on half an extension.
    public var extensionsHeld: [String] = []
    /// Version 1's settings.json `skills` and `prompts` entries, which pointed at the user's pi;
    /// removed from Shepherd's settings when their files are copied.
    public var legacySkills: [String] = []
    public var legacyPrompts: [String] = []
    /// A digest of what each item was when Shepherd last recorded it ("login:<provider>"),
    /// never the value: Settings tells a credential that is still the recorded one.
    public var digests: [String: String] = [:]

    public init(copiedAt: Date, from: String?, copied: Bool = true) {
        self.copiedAt = copiedAt
        self.from = from
        self.copied = copied
    }

    private enum CodingKeys: String, CodingKey {
        case version, copied, copiedAt, from, copies, extensionsOn, extensionFailures, extensionEntries, extensionsHeld, digests
        // Version 1's.
        case skills, prompts
    }

    // New fields decode with defaults, so an older file keeps loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        copied = try c.decodeIfPresent(Bool.self, forKey: .copied) ?? true
        copiedAt = try c.decodeIfPresent(Date.self, forKey: .copiedAt) ?? Date(timeIntervalSince1970: 0)
        from = try c.decodeIfPresent(String.self, forKey: .from)
        copies = try c.decodeIfPresent([YourPiCopy].self, forKey: .copies) ?? []
        extensionsOn = try c.decodeIfPresent([String].self, forKey: .extensionsOn) ?? []
        extensionFailures = try c.decodeIfPresent([String: YourPiExtensionFailure].self, forKey: .extensionFailures) ?? [:]
        extensionEntries = try c.decodeIfPresent([String].self, forKey: .extensionEntries) ?? []
        extensionsHeld = try c.decodeIfPresent([String].self, forKey: .extensionsHeld) ?? []
        legacySkills = try c.decodeIfPresent([String].self, forKey: .skills) ?? []
        legacyPrompts = try c.decodeIfPresent([String].self, forKey: .prompts) ?? []
        digests = try c.decodeIfPresent([String: String].self, forKey: .digests) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(copied, forKey: .copied)
        try c.encode(copiedAt, forKey: .copiedAt)
        try c.encodeIfPresent(from, forKey: .from)
        try c.encode(copies, forKey: .copies)
        try c.encode(extensionsOn, forKey: .extensionsOn)
        try c.encode(extensionFailures, forKey: .extensionFailures)
        try c.encode(extensionEntries, forKey: .extensionEntries)
        if !extensionsHeld.isEmpty { try c.encode(extensionsHeld, forKey: .extensionsHeld) }
        if !digests.isEmpty { try c.encode(digests, forKey: .digests) }
        if !legacySkills.isEmpty { try c.encode(legacySkills, forKey: .skills) }
        if !legacyPrompts.isEmpty { try c.encode(legacyPrompts, forKey: .prompts) }
    }

    /// What was copied of `kind`, in the order it was found.
    public func copies(_ kind: YourPiResourceKind) -> [YourPiCopy] {
        copies.filter { $0.kind == kind }
    }
}

/// Why a switched-on extension of the user's is left out of every launch.
public struct YourPiExtensionFailure: Codable, Equatable, Sendable {
    /// pi's words (or Shepherd's, for files gone missing), without the extension's path.
    public var reason: String
    /// When its files last changed then: a later change tries it again.
    public var modified: Double
    /// pi's last lines as it failed (Show log); none in a state saved before they were kept.
    public var lines: [String]

    public init(reason: String, modified: Double, lines: [String] = []) {
        self.reason = reason
        self.modified = modified
        self.lines = lines
    }

    private enum CodingKeys: String, CodingKey { case reason, modified, lines }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reason = try c.decode(String.self, forKey: .reason)
        modified = try c.decodeIfPresent(Double.self, forKey: .modified) ?? 0
        lines = try c.decodeIfPresent([String].self, forKey: .lines) ?? []
    }
}

/// Everything Settings ▸ Pi shows about Shepherd's own pi, as plain values. Shepherd is
/// isolated from standalone pi: nothing here is read from the user's own pi, and nothing is
/// copied from it. Files already in Shepherd's home (skills, prompts, themes, extensions)
/// are Shepherd's own, recorded in its import state when they were brought over long ago.
public struct YourPiSurvey: Equatable, Sendable {
    /// One provider's row: what Shepherd's pi has.
    public struct Login: Equatable, Sendable, Identifiable {
        public var provider: String
        public var shepherd: PiLogin.Kind?
        public var id: String { provider }

        public init(provider: String, shepherd: PiLogin.Kind? = nil) {
            self.provider = provider
            self.shepherd = shepherd
        }

        public var name: String { PiProviders.name(provider) }
    }

    public var logins: [Login] = []
    public var shepherdCustomProviders: [String] = []
    public var shepherdDefaultModel: String?
    /// What is in Shepherd's home as copied files, in the order recorded.
    public var copies: [YourPiCopy] = []
    /// The instructions file's line count, when it has one.
    public var instructionLines: Int?
    /// Shepherd-home extensions: each off until switched on.
    public var extensions: [YourPiExtensionRow] = []
    /// Files that couldn't be read.
    public var problems: [String] = []
    /// The repair message when the state file can't be read. Also the first problem.
    public fileprivate(set) var stateProblem: String?
    /// The state file says a copy ran long ago (kept for compatibility with older state).
    public var copied = false
    /// When it happened, if known.
    public var copiedAt: Date?
    /// Shepherd's keys, as Settings shows them (a mask, a variable, a command), by provider.
    public var keys: [String: PiKeyDisplay] = [:]
    /// Providers whose credential in Shepherd's pi is still the one recorded at copy time.
    public var copiedLogins: Set<String> = []
    /// Shepherd's custom providers, with their keys and addresses.
    public var customProviderDetails: [PiCustomProvider] = []

    public init() {}

    /// What was copied of `kind`.
    public func copies(_ kind: YourPiResourceKind) -> [YourPiCopy] {
        copies.filter { $0.kind == kind }
    }

    /// Whether any provider can start an agent: a login in Shepherd's pi or a custom provider.
    public var canStartAgents: Bool {
        logins.contains { $0.shepherd != nil } || !shepherdCustomProviders.isEmpty
    }

    /// The providers `models` (`provider/model` references) name that nothing in Shepherd's pi
    /// can sign in to: no login and no custom provider of that name. Only providers Shepherd
    /// knows, and never one that signs in with cloud credentials pi doesn't store
    /// (`PiProviders.ambient`). In first-seen order, once each.
    public func missingSignIns(for models: [String]) -> [String] {
        var missing: [String] = []
        for model in models {
            guard let slash = model.firstIndex(of: "/"), slash != model.startIndex else { continue }
            let provider = String(model[..<slash])
            guard PiProviders.names[provider] != nil, !PiProviders.ambient.contains(provider),
                  !shepherdCustomProviders.contains(provider), !missing.contains(provider) else { continue }
            let login = logins.first { $0.provider == provider }
            if login?.shepherd == nil { missing.append(provider) }
        }
        return missing
    }
}

/// One of the user's extensions in Settings ▸ Pi ▸ From your pi: its copy, whether it is switched
/// on, and why it didn't load.
public struct YourPiExtensionRow: Equatable, Sendable, Identifiable {
    public var copy: YourPiCopy
    public var on: Bool
    /// Switched on, but left out of launches: pi's reason.
    public var failure: String?
    /// Its package.json's description, when it has one.
    public var summary: String?
    /// pi's last lines as it failed (Show log).
    public var failureLines: [String] = []
    /// Terminal UI its code calls that Shepherd can't show (`PiExtensionSupport.scan`); only for one that is on.
    public var terminalOnly: [String] = []

    public init(copy: YourPiCopy, on: Bool = false, failure: String? = nil, summary: String? = nil) {
        self.copy = copy
        self.on = on
        self.failure = failure
        self.summary = summary
    }

    public var id: String { copy.destination }
}

/// Shepherd's own pi-home state: what was brought into the home long ago (instructions, skills,
/// prompts, themes and extensions as files, plus the sign-ins and custom providers of the time),
/// recorded in `.shepherd-imports.json`, and the extensions a person switches on or adds here.
///
/// Shepherd is isolated from standalone pi: nothing is read from or copied from the user's own
/// pi any more, and there is no first-launch copy and no re-import. Everything already in the
/// home is Shepherd's own. Writes land in the home by temp file and rename under pi's lock;
/// auth.json is 0600 in the 0700 home.
public struct YourPiImport: Sendable {
    public static let stateName = ".shepherd-imports.json"

    /// Shepherd's pi home: every write goes here.
    public let home: PiHome
    /// The user's home folder, which is never trusted as a project.
    public let userHome: String
    /// Where notes go (counts and names only).
    public let log: @Sendable (String) -> Void
    /// Where Settings ▸ Skills keeps the skills that are switched off (`SkillsStore`): a copied
    /// skill found there is copied again there, and the first copy never adds a second of its name.
    public let offSkills: URL

    public init(home: PiHome, userHome: String = NSHomeDirectory(), offSkills: URL? = nil,
                log: @escaping @Sendable (String) -> Void = { ShepherdLog.info($0) }) {
        self.home = home
        self.userHome = userHome
        self.offSkills = offSkills ?? YourPiImport.offSkillsDirectory(home: home)
        self.log = log
    }

    /// `<support directory>/skills/off`, beside the home, where `SkillsStore` moves a skill that is off.
    public static func offSkillsDirectory(home: PiHome) -> URL {
        home.directory.deletingLastPathComponent().appendingPathComponent("skills/off", isDirectory: true)
    }

    /// Changes to the state file wait for one another.
    private static let stateLock = NSLock()
    /// So do copies of files into the home.
    static let filesLock = NSLock()

    public var stateURL: URL { home.directory.appendingPathComponent(Self.stateName) }
    var auth: URL { home.directory.appendingPathComponent("auth.json") }
    var models: URL { home.directory.appendingPathComponent("models.json") }

    private func loadState() -> PersistedFile<YourPiImportState> {
        .load(from: stateURL, dateDecodingStrategy: .iso8601)
    }

    /// What the first copy (or a switch) left, or nil before either, or when it can't be read.
    public func state() -> YourPiImportState? {
        guard case .loaded(let state) = loadState() else { return nil }
        return state
    }

    private func stateForUpdate() throws -> YourPiImportState? {
        switch loadState() {
        case .loaded(let state): return state
        case .missing: return nil
        case .damaged(_, let error): throw YourPiFileError(damagedStateMessage(error))
        }
    }

    private var stateRepairGuidance: String { "Restore the file from a backup or fix its JSON." }

    func damagedStateMessage(_ error: any Error) -> String {
        "Couldn't read \(stateURL.path): \(error). \(stateRepairGuidance)"
    }

    private func save(_ state: YourPiImportState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try PiHome.write(try encoder.encode(state), to: stateURL, mode: 0o600)
    }

    /// Only a missing file starts fresh. Refuse damage before `change`, which can write settings.
    @discardableResult
    func updateState<T>(_ change: (inout YourPiImportState) throws -> T) throws -> T {
        try Self.stateLock.withLock {
            var state = try stateForUpdate() ?? YourPiImportState(copiedAt: Date(), from: nil, copied: false)
            let before = state
            let value = try change(&state)
            if state != before { try save(state) }
            return value
        }
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// The skills copied from the user's pi, by folder name, with where each came from (for
    /// Settings ▸ Skills' Source). Reads the state only.
    public func copiedSkills() -> [String: String] {
        Dictionary((state()?.copies(.skills) ?? []).map { ($0.name, $0.source) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Extensions

    /// Switches one of the user's extensions (by its copy's `destination`) on or off. On clears a
    /// failure, so it is tried again at the next launch.
    public func setExtension(_ destination: String, on: Bool) throws {
        try updateState { state in
            guard state.copies.contains(where: { $0.kind == .extensions && $0.destination == destination }) else {
                throw YourPiFileError("Shepherd has no copy of that extension.")
            }
            state.extensionsOn.removeAll { $0 == destination }
            if on { state.extensionsOn.append(destination) }
            state.extensionFailures[destination] = nil
            try applyExtensions(&state)
        }
    }

    // MARK: Fleet sync

    var stateReadError: (any Error)? {
        if case .damaged(_, let error) = loadState() { return error }
        return nil
    }

    /// The extensions as copied here, each with whether it is on: what a fleet syncs (`FleetExtensionsSource`).
    func syncedExtensions() -> [(copy: YourPiCopy, on: Bool)] {
        let state = state()
        return (state?.copies(.extensions) ?? []).map { ($0, state?.extensionsOn.contains($0.destination) == true) }
    }

    /// Takes an extension another Mac has: records its copy (its files are already under the
    /// home's `your-extensions`) and switches it on or off, which puts its absolute path here in
    /// settings.json's `extensions`. A copy made here keeps where it came from. Nothing changes,
    /// and no failure is forgotten, when it already is as wanted.
    func applySyncedExtension(destination: String, name: String, entries: [String]?, on: Bool) throws {
        try updateState { state in
            state.extensionsHeld.removeAll { $0 == destination }
            if let index = state.copies.firstIndex(where: { $0.destination == destination }) {
                state.copies[index].name = name
                state.copies[index].entries = entries
            } else {
                state.copies.append(YourPiCopy(kind: .extensions, name: name, source: "", destination: destination, entries: entries))
            }
            let wasOn = state.extensionsOn.contains(destination)
            if on != wasOn {
                state.extensionsOn.removeAll { $0 == destination }
                if on { state.extensionsOn.append(destination) }
                state.extensionFailures[destination] = nil
            }
            try applyExtensions(&state)
        }
    }

    /// The extensions held out of settings.json while a sync rewrites their files.
    func heldExtensions() -> Set<String> { Set(state()?.extensionsHeld ?? []) }

    /// Takes a switched-on extension out of settings.json while a sync rewrites its files; `applySyncedExtension`
    /// puts it back once they are whole. Nothing changes for one that is off or already held.
    func holdSyncedExtension(destination: String) throws {
        try updateState { state in
            guard state.extensionsOn.contains(destination), !state.extensionsHeld.contains(destination) else { return }
            state.extensionsHeld.append(destination)
            try applyExtensions(&state)
        }
    }

    /// Forgets an extension that is gone from the fleet: its copy, its switch and its entry in settings.json.
    func removeSyncedExtension(destination: String) throws {
        try updateState { state in
            state.extensionsHeld.removeAll { $0 == destination }
            state.copies.removeAll { $0.kind == .extensions && $0.destination == destination }
            state.extensionsOn.removeAll { $0 == destination }
            state.extensionFailures[destination] = nil
            try applyExtensions(&state)
        }
    }

    /// An opted-in extension failed to load at `path` (pi's words: `Failed to load extension
    /// "<path>": <reason>`): it is left out of launches, with `reason`, until its files change or
    /// the user tries again. Returns its name, or nil when `path` isn't one of the user's
    /// switched-on extensions (Shepherd's own, a project's): nothing changes then.
    @discardableResult
    public func extensionFailed(path: String, reason: String, lines: [String] = []) throws -> String? {
        let canonical = PiHome.canonical(path)
        return try updateState { state -> String? in
            guard let copy = state.copies(.extensions).first(where: { copy in
                state.extensionsOn.contains(copy.destination) && state.extensionFailures[copy.destination] == nil
                    && PiHome.isInside(canonical, PiHome.canonical(home.directory.appendingPathComponent(copy.destination).path))
            }) else { return nil }
            state.extensionFailures[copy.destination] = YourPiExtensionFailure(reason: Self.shortened(reason), modified: modified(copy),
                                                                               lines: Array(lines.suffix(NativeStartProblem.maxLines)))
            try applyExtensions(&state)
            return copy.name
        }
    }

    /// The failures pi reports for extensions on its stderr: each path and reason.
    public static func extensionFailures(in lines: [String]) -> [(path: String, reason: String)] {
        lines.compactMap { line in
            guard let start = line.range(of: "Failed to load extension \""),
                  let end = line[start.upperBound...].range(of: "\": ") else { return nil }
            var reason = String(line[end.upperBound...])
            if reason.hasPrefix("Failed to load extension: ") { reason.removeFirst("Failed to load extension: ".count) }
            return (String(line[start.upperBound..<end.lowerBound]), reason)
        }
    }

    /// Writes the switched-on extensions' files into Shepherd's settings.json `extensions`: each
    /// that is there and hasn't failed (or whose files changed since it did). Blocking, briefly:
    /// run before every launch (`PiSetup.prepare`).
    public func applyExtensions() throws {
        try updateState { state in try applyExtensions(&state) }
    }

    func applyExtensions(_ state: inout YourPiImportState) throws {
        var entries: [String] = []
        for destination in state.extensionsOn {
            guard !state.extensionsHeld.contains(destination),
                  let copy = state.copies(.extensions).first(where: { $0.destination == destination }) else { continue }
            let paths = (copy.entries ?? [""]).map { entry in
                (entry.isEmpty ? home.directory.appendingPathComponent(copy.destination)
                    : home.directory.appendingPathComponent(copy.destination).appendingPathComponent(entry)).standardizedFileURL.path
            }
            let now = modified(copy)
            if let failure = state.extensionFailures[destination] {
                // Its files changed since: try it again.
                guard now != failure.modified else { continue }
                state.extensionFailures[destination] = nil
            }
            guard paths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else {
                state.extensionFailures[destination] = YourPiExtensionFailure(
                    reason: Self.isAdded(destination) ? "Its files are missing from Shepherd's pi. Add it again to copy them."
                        : "Its files are missing from Shepherd's pi. Re-import your extensions to copy them again.", modified: now)
                continue
            }
            entries += paths
        }
        let previous = state.extensionEntries
        let notes = try PiSettingsFile(url: home.settings).updateTakingTheLockOnlyToWrite { settings in
            let others = (settings["extensions"] as? [Any] ?? []).filter { entry in
                guard let text = entry as? String else { return true }
                return !previous.contains(text) && !entries.contains(text)
            }
            let merged = others + entries.map { $0 as Any }
            if merged.isEmpty { settings.removeValue(forKey: "extensions") } else { settings["extensions"] = merged }
            return []
        }
        guard notes.isEmpty else { throw YourPiFileError(notes.joined(separator: " ")) }
        state.extensionEntries = entries
    }

    /// When an extension's copy last changed: the newest of its entry files.
    func modified(_ copy: YourPiCopy) -> Double {
        let root = home.directory.appendingPathComponent(copy.destination)
        return (copy.entries ?? [""]).map { entry -> Double in
            var info = stat()
            let path = entry.isEmpty ? root.path : root.appendingPathComponent(entry).path
            guard stat(path, &info) == 0 else { return -1 }
            return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        }.max() ?? -1
    }

    /// pi's reason, on one line and short enough for a row.
    /// Why a file of theirs couldn't be read, in the parser's words where it gave some ("Unexpected
    /// character '}' around line 31, column 5."), never the file's contents.
    static func parserReason(_ error: Error) -> String {
        (error as? YourPiFileError).map { $0.detail ?? $0.description } ?? String(describing: error)
    }

    static func shortened(_ reason: String) -> String {
        let line = reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? reason
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 300 ? String(trimmed.prefix(299)) + "…" : trimmed
    }

    // MARK: Reading Shepherd's own home

    /// Shepherd's pi home as Settings ▸ Pi shows it: plain reads of its own files only.
    public func survey() -> YourPiSurvey {
        var survey = YourPiSurvey()
        let state: YourPiImportState?
        switch loadState() {
        case .loaded(let saved):
            state = saved
            survey.copied = saved.copied
        case .missing:
            state = nil
        case .damaged(_, let error):
            state = nil
            survey.copied = true
            let problem = damagedStateMessage(error)
            survey.stateProblem = problem
            survey.problems.append(problem)
        }
        survey.copies = state?.copies ?? []
        if let context = survey.copies(.instructions).first(where: { YourPiFiles.contextFileNames.contains($0.name) }),
           let data = try? YourPiFiles.read(home.directory.appendingPathComponent(context.destination)) {
            let text = String(decoding: data, as: UTF8.self)
            survey.instructionLines = text.split(separator: "\n", omittingEmptySubsequences: false).count - (text.hasSuffix("\n") ? 1 : 0)
        }
        survey.extensions = survey.copies(.extensions).map { copy in
            let root = home.directory.appendingPathComponent(copy.destination)
            let summary = (try? YourPiFiles.read(root.appendingPathComponent("package.json")))
                .flatMap { $0 }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["description"] as? String
            var row = YourPiExtensionRow(copy: copy, on: state?.extensionsOn.contains(copy.destination) == true,
                                         failure: state?.extensionFailures[copy.destination]?.reason, summary: summary)
            row.failureLines = state?.extensionFailures[copy.destination]?.lines ?? []
            if row.on { row.terminalOnly = PiExtensionSupport.scan(root) }
            return row
        }

        survey.copiedAt = state?.copied == true ? state?.copiedAt : nil
        let digests = state?.digests ?? [:]
        let mineCredentials = (try? YourPiFiles.read(auth)).flatMap { $0 }.flatMap { try? YourPiFiles.credentials($0) } ?? [:]
        let mine = mineCredentials.map { YourPiFiles.login(provider: $0.key, credential: $0.value) }.sorted { $0.provider < $1.provider }
        for (provider, credential) in mineCredentials {
            if let key = credential["key"] as? String, credential["type"] as? String == "api_key" { survey.keys[provider] = .of(key) }
            if let copied = digests["login:\(provider)"], PiDigest.of(credential) == copied { survey.copiedLogins.insert(provider) }
        }
        survey.shepherdCustomProviders = (try? YourPiFiles.read(models)).flatMap { $0 }.flatMap { try? YourPiFiles.customProviders($0) } ?? []
        survey.customProviderDetails = (try? YourPiFiles.read(models)).flatMap { $0 }.flatMap { try? PiCustomProvider.parse($0) } ?? []
        let ownSettings = (try? YourPiFiles.read(home.settings)).flatMap { $0 }.flatMap { try? YourPiFiles.object($0, file: "settings.json") }
        survey.shepherdDefaultModel = YourPiFiles.defaultModel(ownSettings)

        survey.logins = mine.map { login in
            YourPiSurvey.Login(provider: login.provider, shepherd: login.kind)
        }.sorted { ($0.name.lowercased(), $0.provider) < ($1.name.lowercased(), $1.provider) }
        return survey
    }
}

private extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}
