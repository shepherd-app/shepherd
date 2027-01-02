import CryptoKit
import Darwin
import Foundation
import Security
import ShepherdCore
import ShepherdProtocol

/// File-backed non-Pi harness sign-ins in a fleet (`harnessAuth:<id>`):
/// - `harnessAuth:codex`: Codex's `auth.json` in Shepherd's own `CODEX_HOME` (`<support>/codex`, where
///   Shepherd pins `cli_auth_credentials_store="file"`). Holds either ChatGPT OAuth tokens or an OpenAI API key.
/// - `harnessAuth:kestrel/openai`: Kestrel's ChatGPT `account.json` (`OpenAI/account.json`, locked with
///   `flock` on `account.lock`).
/// - `harnessAuth:muse/v2/*`: Muse Code's OAuth `auth.json` (`<support>/muse/config/muse/auth.json`, where
///   Shepherd pins `TBH_CREDENTIAL_BACKEND=file`).
///
/// Only a Mac of the fleet ever holds these units: `FleetService` refuses sync to everything else.
final class FleetHarnessAuthSource: FleetUnitSource {
    enum Kind: Equatable {
        /// `<support>/codex/auth.json`
        case codex
        /// `<kestrel-profile>/OpenAI/account.json` (locked with `flock` on `account.lock`)
        case kestrelOpenAI
        /// `<support>/muse/config/muse/auth.json`
        case muse

        var id: String {
            switch self {
            case .codex: "codex"
            case .kestrelOpenAI: "kestrel/openai"
            case .muse: "muse/meta"
            }
        }

        var unit: String { FleetUnit.harnessAuth(id) }

        /// Names accepted in `credentials-excluded.json` to keep this harness out of Fleet sync on this Mac.
        var exclusionNames: Set<String> {
            switch self {
            case .codex: ["codex", "harness:codex"]
            case .kestrelOpenAI: ["kestrel", "kestrel/openai", "harness:kestrel/openai"]
            case .muse: ["muse", "muse/meta", "harness:muse/meta"]
            }
        }
    }

    private let file: URL
    private let kind: Kind
    private let exclusions: URL
    private let privateRoot: URL?
    private let lockPatience: TimeInterval
    private let onWrite: (@Sendable () -> Void)?

    /// `privateRoot`: ancestor directory from which every subdirectory down to `file`'s parent must be
    /// created with `0700` permissions (required by Kestrel's `ChatGPTAccountStore` and `Runtime.isolate`).
    init(file: URL, kind: Kind, exclusions: URL, privateRoot: URL? = nil,
         lockPatience: TimeInterval = 0.5, onWrite: (@Sendable () -> Void)? = nil) {
        self.file = file
        self.kind = kind
        self.exclusions = exclusions
        self.privateRoot = privateRoot
        self.lockPatience = lockPatience
        self.onWrite = onWrite
        // Create private parent directories before FleetWatcher creates them with default permissions.
        try? ensurePrivateDirectories()
    }

    var isCredential: Bool { true }
    var units: [String] { [kind.unit] }
    func owns(_ unit: String) -> Bool { unit == kind.unit }
    func storesBlob(_ unit: String) -> Bool { false }
    var watchedFiles: [URL] { [file] }

    /// A file that exists and doesn't parse (mid-write) is waited out rather than read as signed out.
    var isReady: Bool { muse != nil || FleetCredentialsSource.load(file) != nil }

    // Never expose Muse to the generic file/deletion path, including legacy ops.
    var muse: FleetMuseAuth? {
        guard kind == .muse else { return nil }
        return FleetMuseAuth(file: file, exclusions: exclusions, onWrite: onWrite)
    }

    func read() -> [String: Data] {
        guard kind != .muse, !isExcluded(), let object = FleetCredentialsSource.load(file),
              Self.hasCredential(object, for: kind),
              let json = FleetPiSettingsSource.canonical(object) else { return [:] }
        return [kind.unit: json]
    }

    func isSeedable(_ unit: String, _ value: Data) -> Bool { true }

    func write(_ unit: String, _ value: Data?, origin: String) throws {
        guard unit == kind.unit else { return }
        if isExcluded() {
            throw FleetUnitRefused(description: "\(kind.id) is kept out of the sync on this Mac", quiet: true)
        }
        var canonical: Data?
        if let value {
            guard let object = try? JSONSerialization.jsonObject(with: value) as? [String: Any],
                  Self.hasCredential(object, for: kind),
                  let encoded = FleetPiSettingsSource.canonical(object) else {
                throw FleetUnitRefused(description: "\(unit) isn't a sign-in")
            }
            canonical = encoded
        }
        switch kind {
        case .muse: throw FleetUnitRefused(description: "Legacy Muse credentials", quiet: true)
        case .codex:
            if let canonical {
                try ensurePrivateDirectories()
                try Self.writePrivateAtomic(canonical, to: file)
                onWrite?()
            } else if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
                onWrite?()
            }
        case .kestrelOpenAI:
            if canonical == nil, !FileManager.default.fileExists(atPath: file.path) { return }
            try ensurePrivateDirectories()
            try withKestrelLock {
                if let canonical {
                    try Self.writePrivateAtomic(canonical, to: file)
                } else if FileManager.default.fileExists(atPath: file.path) {
                    // Preserve `hostID` and `registration` while clearing `tokens`, matching `ChatGPTAccount.signOut()`.
                    if var existing = FleetCredentialsSource.load(file), !existing.isEmpty,
                       existing["hostID"] != nil || existing["registration"] != nil {
                        existing.removeValue(forKey: "tokens")
                        if let cleared = FleetPiSettingsSource.canonical(existing) {
                            try Self.writePrivateAtomic(cleared, to: file)
                        }
                    } else {
                        try FileManager.default.removeItem(at: file)
                    }
                }
            }
            onWrite?()
        }
    }

    // MARK: Validation

    static func hasCredential(_ object: [String: Any], for kind: Kind) -> Bool {
        guard !object.isEmpty else { return false }
        switch kind {
        case .codex:
            // Any non-null, non-empty credential field (e.g. `OPENAI_API_KEY` or `tokens`) besides metadata.
            for (key, value) in object where key != "auth_mode" && key != "last_refresh" {
                if let text = value as? String, !text.isEmpty { return true }
                if let dict = value as? [String: Any], !dict.isEmpty { return true }
                if let array = value as? [Any], !array.isEmpty { return true }
            }
            return false
        case .kestrelOpenAI:
            // Signed-out `account.json` preserves `hostID` + `registration` with `tokens` absent.
            guard let registration = object["registration"] as? [String: Any], !registration.isEmpty,
                  let tokens = object["tokens"] as? [String: Any],
                  let access = tokens["access"] as? String, !access.isEmpty else { return false }
            return true
        case .muse:
            return false // Handled only by FleetMuseAuth.
        }
    }

    // MARK: Path resolution

    /// Where Kestrel stores its ChatGPT `account.json` on this host, plus the private root whose
    /// subdirectories must stay `0700`. Returns `nil` in test runners and standalone tools so tests
    /// never touch the user's real `~/Library/Application Support/Kestrel`.
    static func kestrelOpenAILocation(
        kestrelHome: URL?,
        managedEngines: Bool = {
            #if SHEPHERD_MANAGED_ENGINES
            true
            #else
            false
            #endif
        }(),
        bundleURL: URL = Bundle.main.bundleURL,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (file: URL, privateRoot: URL)? {
        if managedEngines {
            guard let kestrelHome else { return nil }
            let accountHome = kestrelHome.appendingPathComponent("account-home", isDirectory: true)
            let file = accountHome.appendingPathComponent("Library/Application Support/Kestrel/OpenAI/account.json")
            return (file, accountHome)
        }
        // Bundled mode: Kestrel's `CredentialProfile.current` uses `~/Library/Application Support/Kestrel/Hosts/<bundleID>`.
        // Never touch the user's real Kestrel folder outside a real Shepherd `.app` or when `SHEPHERD_SUPPORT_DIR` redirects a fixture.
        guard bundleURL.pathExtension == "app",
              let bundleIdentifier, MuseAccounts.supportsApp(bundleIdentifier),
              environment["SHEPHERD_SUPPORT_DIR"] == nil else { return nil }
        let base = userHome.appendingPathComponent("Library/Application Support/Kestrel", isDirectory: true)
        let openAI = base.appendingPathComponent("Hosts/\(bundleIdentifier)/OpenAI", isDirectory: true)
        return (openAI.appendingPathComponent("account.json"), openAI)
    }

    // MARK: Private IO & locking

    private func isExcluded() -> Bool {
        guard let data = try? Data(contentsOf: exclusions),
              let names = try? JSONDecoder().decode([String].self, from: data) else { return false }
        let excluded = Set(names)
        return !kind.exclusionNames.isDisjoint(with: excluded)
    }

    private func ensurePrivateDirectories() throws {
        let leaf = file.deletingLastPathComponent().standardizedFileURL
        guard let root = privateRoot?.standardizedFileURL else {
            try Self.makePrivateDirectory(leaf)
            return
        }
        let rootComponents = root.pathComponents
        let leafComponents = leaf.pathComponents
        guard leafComponents.count >= rootComponents.count,
              Array(leafComponents.prefix(rootComponents.count)) == rootComponents else {
            try Self.makePrivateDirectory(leaf)
            return
        }
        let parentOfRoot = root.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentOfRoot.path) {
            try FileManager.default.createDirectory(at: parentOfRoot, withIntermediateDirectories: true)
        }
        var current = root
        try Self.makePrivateDirectory(current)
        for component in leafComponents.dropFirst(rootComponents.count) {
            current.appendPathComponent(component, isDirectory: true)
            try Self.makePrivateDirectory(current)
        }
    }

    private static func makePrivateDirectory(_ url: URL) throws {
        if mkdir(url.path, 0o700) != 0 && errno != EEXIST {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if info.st_mode & 0o077 != 0 {
            guard chmod(url.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
    }

    private func withKestrelLock<T>(_ body: () throws -> T) throws -> T {
        let lockFile = file.deletingLastPathComponent().appendingPathComponent("account.lock")
        let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let deadline = Date().addingTimeInterval(lockPatience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                throw CocoaError(.fileLocking)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// Writes `data` to a `0600` sibling temp file (`O_EXCL | O_NOFOLLOW`), syncs it, and atomically renames it over `destination`.
    static func writePrivateAtomic(_ data: Data, to destination: URL, validate: () throws -> Void = {}) throws {
        let directory = destination.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".\(destination.lastPathComponent)-\(UUID().uuidString)")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); unlink(temp.path) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try validate()
        guard rename(temp.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

// MARK: Shepherd-owned Keychain API keys

/// One Shepherd-owned Keychain-backed harness API key synced over Fleet.
struct FleetHarnessKeyEntry: Equatable, Hashable, Sendable {
    let engine: AgentEngine
    let provider: String
    /// `<engine>/<provider>`, e.g. `"claude/api-key"`, `"muse/meta-api"`, `"kestrel/anthropic"`.
    var id: String { "\(engine.rawValue)/\(provider)" }
    var unit: String { FleetUnit.harnessAuth(id) }

    var exclusionNames: Set<String> {
        [engine.rawValue, id, "harness:\(id)"]
    }

    static let all: [FleetHarnessKeyEntry] = [
        FleetHarnessKeyEntry(engine: .claude, provider: "api-key"),
        FleetHarnessKeyEntry(engine: .muse, provider: "meta-api"),
        FleetHarnessKeyEntry(engine: .kestrel, provider: "anthropic"),
        FleetHarnessKeyEntry(engine: .kestrel, provider: "deepseek"),
        FleetHarnessKeyEntry(engine: .kestrel, provider: "kimi"),
        FleetHarnessKeyEntry(engine: .kestrel, provider: "openai-api"),
        FleetHarnessKeyEntry(engine: .kestrel, provider: "opencode-go"),
    ]

    static let byUnit: [String: FleetHarnessKeyEntry] = Dictionary(uniqueKeysWithValues: all.map { ($0.unit, $0) })
}

/// Abstracts Shepherd's own Keychain stores for harness API keys so unit and integration tests stay pure
/// and never touch the user's macOS Keychain.
///
/// IMPORTANT: `read` must return `nil` ONLY when the key is genuinely absent (`errSecItemNotFound`), and
/// MUST throw on Keychain errors (e.g. locked Keychain) so `FleetMaterializer` never mistakes an unreadable
/// Keychain for signed-out deletions.
protocol FleetHarnessKeyStore: Sendable {
    func read(_ entry: FleetHarnessKeyEntry) throws -> String?
    func write(_ value: String?, for entry: FleetHarnessKeyEntry) throws
}

/// Production Keychain backend for Shepherd's own harness API keys (Claude `api-key`, Muse `meta-api`,
/// Kestrel's 5 provider keys). Never touches any third-party CLI's Keychain item (Claude subscription,
/// Muse subscription, Antigravity).
struct ShepherdHarnessKeychainStore: FleetHarnessKeyStore {
    let claude: ClaudeKeychain
    let muse: MuseKey
    let kestrelService: String?

    /// Returns `nil` outside a real Shepherd `.app` bundle or when `SHEPHERD_SUPPORT_DIR` redirects a fixture,
    /// so tests and standalone tools never touch the user's real macOS Keychain.
    static func forHost(
        supportDirectory: URL,
        kestrelHome: URL?,
        managedEngines: Bool = {
            #if SHEPHERD_MANAGED_ENGINES
            true
            #else
            false
            #endif
        }(),
        bundleURL: URL = Bundle.main.bundleURL,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShepherdHarnessKeychainStore? {
        guard bundleURL.pathExtension == "app",
              let bundleIdentifier, MuseAccounts.supportsApp(bundleIdentifier),
              environment["SHEPHERD_SUPPORT_DIR"] == nil else { return nil }
        let claudeRoot = supportDirectory.appendingPathComponent("ClaudeCode", isDirectory: true)
        let museHome = supportDirectory.appendingPathComponent("muse", isDirectory: true)
        let kestrelService = Self.kestrelKeychainService(
            kestrelHome: kestrelHome ?? supportDirectory.appendingPathComponent("kestrel", isDirectory: true),
            managedEngines: managedEngines,
            bundleIdentifier: bundleIdentifier
        )
        return ShepherdHarnessKeychainStore(
            claude: ClaudeKeychain(root: claudeRoot),
            muse: MuseKey(home: museHome),
            kestrelService: kestrelService
        )
    }

    /// Matches `KestrelAccountStore.keychain()` (bundled) and `KestrelBridge.service(home:)` (managed).
    static func kestrelKeychainService(kestrelHome: URL, managedEngines: Bool, bundleIdentifier: String) -> String? {
        if managedEngines {
            guard bundleIdentifier == "com.bailycase.shepherd.dev" else { return nil }
            let directory = kestrelHome.standardizedFileURL
            let identity = directory.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(directory.lastPathComponent, isDirectory: true).path
            let digest = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
            return "com.bailycase.shepherd.dev.\(digest).kestrel"
        }
        return bundleIdentifier + ".kestrel"
    }

    func read(_ entry: FleetHarnessKeyEntry) throws -> String? {
        switch entry.engine {
        case .claude:
            return try claude.read()
        case .muse:
            return try muse.read()
        case .kestrel:
            guard let service = kestrelService else { return nil }
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: entry.provider,
                kSecUseDataProtectionKeychain as String: false,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data,
                  let value = String(data: data, encoding: .utf8), !value.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            return value
        default:
            return nil
        }
    }

    func write(_ value: String?, for entry: FleetHarnessKeyEntry) throws {
        switch entry.engine {
        case .claude:
            try claude.write(value)
        case .muse:
            try muse.write(value)
        case .kestrel:
            guard let service = kestrelService else { return }
            let base: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: entry.provider,
                kSecUseDataProtectionKeychain as String: false,
            ]
            guard let value else {
                let status = SecItemDelete(base as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return
            }
            let data = Data(value.utf8)
            var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = base
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                add[kSecAttrLabel as String] = "Kestrel \(entry.provider)"
                status = SecItemAdd(add as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
        default:
            break
        }
    }
}

/// Syncs Shepherd-owned Keychain API keys (`ClaudeCode` API key, `Muse` API key, `Kestrel` provider keys)
/// across Macs in the fleet as `harnessAuth:<harness>/<provider>` units.
///
/// Only Macs of the fleet ever hold these units (`FleetAccess.member`). Keychain read errors throw so
/// a locked Keychain never broadcasts false deletions.
final class FleetHarnessKeysSource: FleetUnitSource {
    private let store: any FleetHarnessKeyStore
    private let exclusions: URL
    private let entries: [FleetHarnessKeyEntry]
    private let onWrite: (@Sendable (FleetHarnessKeyEntry) -> Void)?

    init(store: any FleetHarnessKeyStore, exclusions: URL,
         entries: [FleetHarnessKeyEntry] = FleetHarnessKeyEntry.all,
         onWrite: (@Sendable (FleetHarnessKeyEntry) -> Void)? = nil) {
        self.store = store
        self.exclusions = exclusions
        self.entries = entries
        self.onWrite = onWrite
    }

    var isCredential: Bool { true }
    var units: [String] { entries.map(\.unit) }
    func owns(_ unit: String) -> Bool { entries.contains { $0.unit == unit } }
    func storesBlob(_ unit: String) -> Bool { false }

    func read() throws -> [String: Data] {
        let excluded = excludedNames()
        var values: [String: Data] = [:]
        for entry in entries {
            guard entry.exclusionNames.isDisjoint(with: excluded) else { continue }
            guard let raw = try store.read(entry) else { continue }
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidAPIKey(key),
                  let json = FleetPiSettingsSource.canonical(["type": "api_key", "key": key]) else { continue }
            values[entry.unit] = json
        }
        return values
    }

    func isSeedable(_ unit: String, _ value: Data) -> Bool { true }

    func write(_ unit: String, _ value: Data?, origin: String) throws {
        guard let entry = entries.first(where: { $0.unit == unit }) else { return }
        if !entry.exclusionNames.isDisjoint(with: excludedNames()) {
            throw FleetUnitRefused(description: "\(entry.id) is kept out of the sync on this Mac", quiet: true)
        }
        if let value {
            guard let object = try? JSONSerialization.jsonObject(with: value) as? [String: Any],
                  object["type"] as? String == "api_key",
                  let raw = object["key"] as? String,
                  Self.isValidAPIKey(raw) else {
                throw FleetUnitRefused(description: "\(unit) isn't a valid API key")
            }
            try store.write(raw, for: entry)
            onWrite?(entry)
        } else {
            if try store.read(entry) != nil {
                try store.write(nil, for: entry)
                onWrite?(entry)
            }
        }
    }

    static func isValidAPIKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8192 && !value.hasPrefix("$")
            && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func excludedNames() -> Set<String> {
        guard let data = try? Data(contentsOf: exclusions),
              let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(names)
    }
}

// MARK: CLI `/usr/bin/security` Keychain sign-ins (Claude Code subscription & Antigravity)

/// A CLI-owned Keychain item accessed via Apple's `/usr/bin/security` (matching how `claude` and
/// `agy`'s `zalando/go-keyring` read and write them, so `/usr/bin/security` owns the ACL on every Mac
/// and neither reading nor writing triggers macOS Keychain prompts).
struct FleetSecurityKeychainEntry: Equatable, Hashable, Sendable {
    let engine: AgentEngine
    /// `<engine>/<slot>`, e.g. `"claude/subscription"`, `"antigravity/antigravity-unified"`.
    let id: String
    /// macOS Keychain `kSecAttrService` passed to `/usr/bin/security -s`.
    let service: String
    /// Primary macOS Keychain `kSecAttrAccount` passed to `/usr/bin/security -a`.
    let account: String
    /// Optional alternate account names checked on read if `account` is absent (and cleared on deletion).
    let fallbackAccounts: [String]
    /// Names accepted in `credentials-excluded.json`.
    let exclusionNames: Set<String>

    var unit: String { FleetUnit.harnessAuth(id) }

    /// Claude Code's `CLAUDE_CONFIG_DIR`-scoped Keychain service name: `"Claude Code-credentials-<sha256[:8]>"`.
    /// Because `ClaudeAccount.isolatedEnvironment()` omits `USER`, `claude` stores under account `"unknown"`.
    static func claudeServiceName(configDirectory: URL) -> String {
        let digest = SHA256.hash(data: Data(configDirectory.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-\(digest)"
    }

    static func defaults(supportDirectory: URL, userName: String = NSUserName()) -> [FleetSecurityKeychainEntry] {
        let claudeConfig = supportDirectory.appendingPathComponent("ClaudeCode/config", isDirectory: true)
        let fallbacks = userName.isEmpty || userName == "unknown" ? [] : [userName]
        return [
            FleetSecurityKeychainEntry(
                engine: .claude,
                id: "claude/subscription",
                service: claudeServiceName(configDirectory: claudeConfig),
                account: "unknown",
                fallbackAccounts: fallbacks,
                exclusionNames: ["claude", "claude/subscription", "harness:claude/subscription"]
            ),
            FleetSecurityKeychainEntry(
                engine: .antigravity,
                id: "antigravity/antigravity",
                service: "gemini",
                account: "antigravity",
                fallbackAccounts: [],
                exclusionNames: ["antigravity", "agy", "antigravity/antigravity", "harness:antigravity/antigravity"]
            ),
            FleetSecurityKeychainEntry(
                engine: .antigravity,
                id: "antigravity/antigravity-unified",
                service: "gemini",
                account: "antigravity-unified",
                fallbackAccounts: [],
                exclusionNames: ["antigravity", "agy", "antigravity/antigravity-unified", "harness:antigravity/antigravity-unified"]
            ),
        ]
    }
}

/// Abstracts `/usr/bin/security` generic-password operations so unit and integration tests stay pure and
/// never touch the user's macOS Keychain.
///
/// IMPORTANT: `read` must return `nil` ONLY when the item is genuinely absent (`errSecItemNotFound`, exit 44),
/// and MUST throw on any other error (e.g. locked Keychain) so `FleetMaterializer` never broadcasts deletions.
protocol FleetSecurityKeychain: Sendable {
    func read(service: String, account: String) throws -> String?
    func write(_ value: String?, service: String, account: String) throws

    /// No read-then-write fallback. Refuse if the backend cannot guard the target
    /// against edits made independently of Shepherd's receipt lock.
    func canChangeClaude(expecting: [String: String]) -> Bool
    func changeClaude(_ value: String?, service: String, account: String, expecting: [String: String]) throws -> Bool
}

extension FleetSecurityKeychain {
    func canChangeClaude(expecting: [String: String]) -> Bool { false }
    func changeClaude(_ value: String?, service: String, account: String, expecting: [String: String]) throws -> Bool {
        false
    }
}

/// Production `/usr/bin/security` backend. Secrets are written only through `security -i` stdin with `-X <hex>`,
/// never on `argv`. Returns `nil` outside a real Shepherd `.app` bundle or when `SHEPHERD_SUPPORT_DIR` is set.
struct SecurityCLIKeychain: FleetSecurityKeychain {
    static let executable = "/usr/bin/security"
    static let timeout: TimeInterval = 5
    /// Exit status `/usr/bin/security` returns for `errSecItemNotFound` (-25300).
    static let itemNotFoundStatus: Int32 = 44

    static func forHost(
        bundleURL: URL = Bundle.main.bundleURL,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> SecurityCLIKeychain? {
        guard bundleURL.pathExtension == "app",
              let bundleIdentifier, MuseAccounts.supportsApp(bundleIdentifier),
              environment["SHEPHERD_SUPPORT_DIR"] == nil else { return nil }
        return SecurityCLIKeychain()
    }

    func read(service: String, account: String) throws -> String? {
        guard Self.isSafeIdentifier(service), Self.isSafeIdentifier(account) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let result = try BoundedCommand.run(
            [Self.executable, "find-generic-password", "-s", service, "-a", account, "-w"],
            environment: ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path],
            input: Data(),
            timeout: Self.timeout,
            outputLimit: 128 * 1024
        )
        if result.status == Self.itemNotFoundStatus { return nil }
        guard result.status == 0 else { throw CocoaError(.fileReadUnknown) }
        let decoded = Self.decodeSecurityOutput(result.output)
        if service.hasPrefix("Claude Code-credentials-"),
           decoded == nil || String(data: result.output, encoding: .utf8) == nil {
            throw CocoaError(.fileReadCorruptFile)
        }
        return decoded
    }

    static func permitsClaudeInsert(expecting: [String: String]) -> Bool { expecting.isEmpty }
    func canChangeClaude(expecting: [String: String]) -> Bool { Self.permitsClaudeInsert(expecting: expecting) }

    func changeClaude(_ value: String?, service: String, account: String, expecting: [String: String]) throws -> Bool {
        // security(1) can insert without -U, but has no password predicate
        // for update/delete (-G matches an unrelated generic attribute).
        guard canChangeClaude(expecting: expecting), let value else { return false }
        try write(value, service: service, account: account, update: false)
        return try read(service: service, account: account) == value
    }

    func write(_ value: String?, service: String, account: String) throws {
        // A generic write must never bypass Claude's conditional path.
        guard !service.hasPrefix("Claude Code-credentials-") else { throw CocoaError(.fileWriteNoPermission) }
        try write(value, service: service, account: account, update: true)
    }

    private func write(_ value: String?, service: String, account: String, update: Bool) throws {
        guard Self.isSafeIdentifier(service), Self.isSafeIdentifier(account) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let env = ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        guard let value else {
            let result = try BoundedCommand.run(
                [Self.executable, "delete-generic-password", "-s", service, "-a", account],
                environment: env,
                input: Data(),
                timeout: Self.timeout,
                outputLimit: 16 * 1024
            )
            guard result.status == 0 || result.status == Self.itemNotFoundStatus else {
                throw CocoaError(.fileWriteUnknown)
            }
            return
        }
        let hex = Data(value.utf8).map { String(format: "%02x", $0) }.joined()
        let line = "add-generic-password \(update ? "-U " : "")-s \"\(service)\" -a \"\(account)\" -X \"\(hex)\"\n"
        let result = try BoundedCommand.run(
            [Self.executable, "-i"],
            environment: env,
            input: Data(line.utf8),
            timeout: Self.timeout,
            outputLimit: 16 * 1024
        )
        guard result.status == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128
            && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 32 || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    /// Trims trailing newlines from `security find-generic-password -w` and decodes hex output when
    /// `security` hex-encoded a payload containing newlines or non-ASCII bytes.
    static func decodeSecurityOutput(_ data: Data) -> String? {
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count >= 4, trimmed.count.isMultiple(of: 2),
           trimmed.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
           let decoded = decodeHex(trimmed),
           let text = String(data: decoded, encoding: .utf8),
           text.hasPrefix("{") || text.hasPrefix("go-keyring-base64:") {
            return text
        }
        return trimmed
    }

    private static func decodeHex(_ hex: String) -> Data? {
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var iterator = hex.utf8.makeIterator()
        func nibble(_ c: UInt8) -> UInt8? {
            if c >= 48 && c <= 57 { return c - 48 }
            if c >= 97 && c <= 102 { return c - 87 }
            return nil
        }
        while let high = iterator.next(), let low = iterator.next() {
            guard let h = nibble(high), let l = nibble(low) else { return nil }
            bytes.append((h << 4) | l)
        }
        return Data(bytes)
    }
}

/// Syncs CLI-owned Keychain sign-ins accessed via `/usr/bin/security` (Claude Code subscription & Antigravity)
/// across Macs in the fleet as `harnessAuth:*` units. Only Macs of the fleet ever hold these units.
final class FleetSecurityKeychainSource: FleetUnitSource {
    /// Leave headroom under `FleetSyncProtocol.maxInlineValueBytes` (64 KiB) for the JSON envelope.
    static let maxValueBytes = 48 * 1024

    private let keychain: any FleetSecurityKeychain
    private let exclusions: URL
    private let entries: [FleetSecurityKeychainEntry]
    private let offer: HarnessOffer?
    private let onWrite: (@Sendable (FleetSecurityKeychainEntry) -> Void)?

    init(keychain: any FleetSecurityKeychain, exclusions: URL, entries: [FleetSecurityKeychainEntry],
         offer: HarnessOffer? = nil, onWrite: (@Sendable (FleetSecurityKeychainEntry) -> Void)? = nil) {
        self.offer = offer
        self.keychain = keychain
        self.exclusions = exclusions
        self.entries = entries
        self.onWrite = onWrite
    }

    // Never route Claude through the generic missing-value/deletion or LWW paths.
    var claude: FleetClaudeAuth? {
        guard let entry = entries.first(where: { $0.id == "claude/subscription" }) else { return nil }
        return FleetClaudeAuth(entry: entry, keychain: keychain, exclusions: exclusions,
                               offer: offer, onWrite: onWrite)
    }

    var otherProviders: FleetSecurityKeychainSource {
        FleetSecurityKeychainSource(keychain: keychain, exclusions: exclusions,
                                    entries: entries.filter { $0.id != "claude/subscription" },
                                    offer: offer, onWrite: onWrite)
    }

    var isCredential: Bool { true }
    var units: [String] { entries.map(\.unit) }
    func owns(_ unit: String) -> Bool { entries.contains { $0.unit == unit } }
    func storesBlob(_ unit: String) -> Bool { false }

    func read() throws -> [String: Data] {
        let excluded = excludedNames()
        var values: [String: Data] = [:]
        for entry in entries {
            guard entry.exclusionNames.isDisjoint(with: excluded) else { continue }
            guard let raw = try readEntry(entry), !raw.isEmpty, raw.utf8.count <= Self.maxValueBytes else { continue }
            guard let encoded = Self.encodePayload(raw) else { continue }
            values[entry.unit] = encoded
        }
        return values
    }

    func isSeedable(_ unit: String, _ value: Data) -> Bool { true }

    func write(_ unit: String, _ value: Data?, origin: String) throws {
        guard let entry = entries.first(where: { $0.unit == unit }) else { return }
        if !entry.exclusionNames.isDisjoint(with: excludedNames()) {
            throw FleetUnitRefused(description: "\(entry.id) is kept out of the sync on this Mac", quiet: true)
        }
        if let value {
            guard let raw = Self.decodePayload(value), !raw.isEmpty, raw.utf8.count <= Self.maxValueBytes else {
                throw FleetUnitRefused(description: "\(unit) isn't a valid Keychain sign-in")
            }
            offer?.invalidate(entry.engine)
            defer { onWrite?(entry) }
            try keychain.write(raw, service: entry.service, account: entry.account)
        } else {
            // Fence existing launches before mutation. Even on a later failure,
            // onWrite also invalidates probes begun during the deletion.
            var deleting = false
            defer { if deleting { onWrite?(entry) } }
            for account in [entry.account] + entry.fallbackAccounts {
                if try keychain.read(service: entry.service, account: account) != nil {
                    if !deleting {
                        offer?.invalidate(entry.engine)
                        deleting = true
                    }
                    try keychain.write(nil, service: entry.service, account: account)
                }
            }
        }
    }

    private func readEntry(_ entry: FleetSecurityKeychainEntry) throws -> String? {
        if let primary = try keychain.read(service: entry.service, account: entry.account) { return primary }
        for fallback in entry.fallbackAccounts {
            if let value = try keychain.read(service: entry.service, account: fallback) { return value }
        }
        return nil
    }

    static func encodePayload(_ raw: String) -> Data? {
        if let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !object.isEmpty {
            return FleetPiSettingsSource.canonical(["format": "json", "value": object])
        }
        return FleetPiSettingsSource.canonical(["format": "raw", "value": raw])
    }

    static func decodePayload(_ data: Data) -> String? {
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let format = envelope["format"] as? String else { return nil }
        switch format {
        case "json":
            guard let object = envelope["value"] as? [String: Any], !object.isEmpty,
                  let canonical = FleetPiSettingsSource.canonical(object) else { return nil }
            return String(decoding: canonical, as: UTF8.self)
        case "raw":
            guard let text = envelope["value"] as? String, !text.isEmpty else { return nil }
            return text
        default:
            return nil
        }
    }

    private func excludedNames() -> Set<String> {
        guard let data = try? Data(contentsOf: exclusions),
              let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(names)
    }
}
