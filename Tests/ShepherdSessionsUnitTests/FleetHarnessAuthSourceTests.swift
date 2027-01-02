import Darwin
import Foundation
import Synchronization
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// Non-Pi harness sign-ins as Fleet units: file-backed Codex `auth.json` and Kestrel ChatGPT `account.json`,
/// plus Shepherd-owned Keychain API keys (`ClaudeCode`, `Muse`, `Kestrel`).
/// Only fake values: no real provider, no real token, no real Keychain.
@Suite("Fleet harness sign-in units")
struct FleetHarnessAuthSourceTests {
    struct Sandbox {
        let dir: URL
        var codexAuth: URL { dir.appendingPathComponent("codex/auth.json") }
        var museRoot: URL { dir.appendingPathComponent("muse") }
        var museAuth: URL { museRoot.appendingPathComponent("config/muse/auth.json") }
        var kestrelRoot: URL { dir.appendingPathComponent("kestrel/account-home") }
        var kestrelAccount: URL { kestrelRoot.appendingPathComponent("Library/Application Support/Kestrel/OpenAI/account.json") }
        var exclusions: URL { dir.appendingPathComponent("credentials-excluded.json") }

        init() throws { dir = try makeTempDirectory() }
        func remove() { try? FileManager.default.removeItem(at: dir) }

        func codex(onWrite: (@Sendable () -> Void)? = nil) -> FleetHarnessAuthSource {
            FleetHarnessAuthSource(file: codexAuth, kind: .codex, exclusions: exclusions, onWrite: onWrite)
        }

        func muse(onWrite: (@Sendable () -> Void)? = nil) -> FleetHarnessAuthSource {
            FleetHarnessAuthSource(file: museAuth, kind: .muse, exclusions: exclusions, privateRoot: museRoot, onWrite: onWrite)
        }

        func kestrel(lockPatience: TimeInterval = 0.5, onWrite: (@Sendable () -> Void)? = nil) -> FleetHarnessAuthSource {
            FleetHarnessAuthSource(file: kestrelAccount, kind: .kestrelOpenAI, exclusions: exclusions,
                                   privateRoot: kestrelRoot, lockPatience: lockPatience, onWrite: onWrite)
        }

        func json(_ url: URL) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }
    }

    final class FakeKeyStore: FleetHarnessKeyStore {
        private struct State {
            var values: [FleetHarnessKeyEntry: String] = [:]
            var locked = false
        }
        private let state = Mutex(State())

        var locked: Bool {
            get { state.withLock { $0.locked } }
            set { state.withLock { $0.locked = newValue } }
        }

        func read(_ entry: FleetHarnessKeyEntry) throws -> String? {
            try state.withLock {
                if $0.locked { throw CocoaError(.fileReadNoPermission) }
                return $0.values[entry]
            }
        }

        func write(_ value: String?, for entry: FleetHarnessKeyEntry) throws {
            try state.withLock {
                if $0.locked { throw CocoaError(.fileWriteNoPermission) }
                $0.values[entry] = value
            }
        }

        func raw(_ entry: FleetHarnessKeyEntry) -> String? { state.withLock { $0.values[entry] } }
    }

    static func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    static let codexOAuth = #"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"access_token":"fake-codex-a1","refresh_token":"fake-codex-r1","account_id":"acct_fake"},"last_refresh":"2026-12-24T00:00:00Z"}"#
    static let codexAPIKey = #"{"auth_mode":"apikey","OPENAI_API_KEY":"sk-fake-codex"}"#
    static let museOAuth = #"{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","access_token":"fake-muse-a1","refresh_token":"fake-muse-r1","expires_at":1893456000}}}"#
    static let kestrelOAuth = #"{"hostID":"urn:uuid:11111111-1111-1111-1111-111111111111","registration":{"clientID":"fake-client","subject":"sub-fake","email":"fake@example.com"},"tokens":{"access":"fake-kestrel-a1","refresh":"fake-kestrel-r1","scopes":["openid","resource.invoke","chatgpt.tokens.use.direct"],"expiresAt":1790003600}}"#

    final class FakeSecurityKeychain: FleetSecurityKeychain {
        private struct Key: Hashable { let service: String; let account: String }
        private struct State {
            var values: [Key: String] = [:]
            var locked = false
            var edit: String?
            var editAccount = "unknown"
            var writes = 0
        }
        private let state = Mutex(State())

        var locked: Bool {
            get { state.withLock { $0.locked } }
            set { state.withLock { $0.locked = newValue } }
        }

        var writes: Int { state.withLock { $0.writes } }

        func editAfterPrimaryRead(_ value: String, account: String = "unknown") {
            state.withLock {
                $0.edit = value
                $0.editAccount = account
            }
        }

        func read(service: String, account: String) throws -> String? {
            try state.withLock {
                if $0.locked { throw CocoaError(.fileReadNoPermission) }
                let key = Key(service: service, account: account)
                let value = $0.values[key]
                if account == "unknown", let edit = $0.edit {
                    $0.values[Key(service: service, account: $0.editAccount)] = edit
                    $0.edit = nil
                }
                return value
            }
        }

        func write(_ value: String?, service: String, account: String) throws {
            try state.withLock {
                if $0.locked { throw CocoaError(.fileWriteNoPermission) }
                $0.writes += 1
                $0.values[Key(service: service, account: account)] = value
            }
        }

        func raw(service: String, account: String) -> String? {
            state.withLock { $0.values[Key(service: service, account: account)] }
        }
    }

    @Test func codexOAuthAndAPIKeyReadWriteRotateAndSignOutPrivately() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let source = box.codex()
        #expect(source.isCredential && source.isReady && source.read().isEmpty)
        #expect(source.owns("harnessAuth:codex") && !source.owns("harnessAuth:kestrel/openai") && !source.owns("credential:openai"))
        #expect(!source.storesBlob("harnessAuth:codex"))
        #expect(source.watchedFiles == [box.codexAuth])

        // Write ChatGPT OAuth sign-in from a peer.
        try source.write("harnessAuth:codex", Data(Self.codexOAuth.utf8), origin: "Mac mini")
        #expect(try Self.mode(box.codexAuth) == 0o600)
        #expect(try Self.mode(box.codexAuth.deletingLastPathComponent()) == 0o700)
        let readBack = try #require(source.read()["harnessAuth:codex"])
        let parsed = try #require(try JSONSerialization.jsonObject(with: readBack) as? [String: Any])
        #expect((parsed["tokens"] as? [String: Any])?["refresh_token"] as? String == "fake-codex-r1")

        // Switch to API key.
        try source.write("harnessAuth:codex", Data(Self.codexAPIKey.utf8), origin: "Mac mini")
        #expect(try box.json(box.codexAuth)["OPENAI_API_KEY"] as? String == "sk-fake-codex")
        #expect(try Self.mode(box.codexAuth) == 0o600)

        // Sign out removes the file; deleting again is a no-op.
        try source.write("harnessAuth:codex", nil, origin: "Mac mini")
        #expect(!FileManager.default.fileExists(atPath: box.codexAuth.path))
        try source.write("harnessAuth:codex", nil, origin: "Mac mini")
    }

    @Test func codexWaitsOutMidWriteAndTreatsClearedObjectAsSignedOut() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let source = box.codex()

        try Data(#"{"tokens":{"access"#.utf8).write(to: box.codexAuth)
        #expect(!source.isReady, "partial JSON must not read as signed out")
        try Data().write(to: box.codexAuth)
        #expect(!source.isReady, "empty truncated file must not read as signed out")

        try Data(#"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":null}"#.utf8).write(to: box.codexAuth)
        #expect(source.isReady && source.read().isEmpty, "cleared credentials read as signed out")

        #expect(throws: FleetUnitRefused.self) {
            try source.write("harnessAuth:codex", Data(#"{"OPENAI_API_KEY":null}"#.utf8), origin: "Mac mini")
        }
    }

    @Test func kestrelOpenAIEnforcesPrivateHierarchyPreservesRegistrationOnSignOutAndRespectsFlock() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let writes = Mutex(0)
        let source = box.kestrel { writes.withLock { $0 += 1 } }

        // Every directory from account-home down to OpenAI must be 0700 (Kestrel's Runtime.isolate + ChatGPTAccountStore check).
        var dir = box.kestrelAccount.deletingLastPathComponent()
        while dir.path.hasPrefix(box.kestrelRoot.path) {
            #expect(try Self.mode(dir) == 0o700, "\(dir.path) must stay 0700")
            if dir.standardizedFileURL == box.kestrelRoot.standardizedFileURL { break }
            dir.deleteLastPathComponent()
        }

        // Write synced sign-in.
        try source.write("harnessAuth:kestrel/openai", Data(Self.kestrelOAuth.utf8), origin: "Mac mini")
        #expect(try Self.mode(box.kestrelAccount) == 0o600)
        #expect(writes.withLock { $0 } == 1)
        let readBack = try #require(source.read()["harnessAuth:kestrel/openai"])
        let parsed = try #require(try JSONSerialization.jsonObject(with: readBack) as? [String: Any])
        #expect((parsed["tokens"] as? [String: Any])?["refresh"] as? String == "fake-kestrel-r1")

        // Sign-out clears tokens while preserving hostID and registration, and reads back as signed out.
        try source.write("harnessAuth:kestrel/openai", nil, origin: "Mac mini")
        #expect(writes.withLock { $0 } == 2)
        let afterSignOut = try box.json(box.kestrelAccount)
        #expect(afterSignOut["tokens"] == nil)
        #expect(afterSignOut["hostID"] as? String == "urn:uuid:11111111-1111-1111-1111-111111111111")
        #expect((afterSignOut["registration"] as? [String: Any])?["clientID"] as? String == "fake-client")
        #expect(source.isReady && source.read().isEmpty, "registration without tokens is signed out")

        // Holding account.lock causes a contending write to fail with fileLocking (so FleetSync retries later).
        let lockURL = box.kestrelAccount.deletingLastPathComponent().appendingPathComponent("account.lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        defer { if fd >= 0 { _ = flock(fd, LOCK_UN); Darwin.close(fd) } }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let impatient = box.kestrel(lockPatience: 0)
        #expect(throws: Error.self) {
            try impatient.write("harnessAuth:kestrel/openai", Data(Self.kestrelOAuth.utf8), origin: "Mac mini")
        }
    }

    @Test func harnessKeychainKeysSyncRoundTripDeleteAndThrowWhenLocked() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let store = FakeKeyStore()
        let wrote = Mutex<[FleetHarnessKeyEntry]>([])
        let source = FleetHarnessKeysSource(store: store, exclusions: box.exclusions) { entry in
            wrote.withLock { $0.append(entry) }
        }
        #expect(source.isCredential)
        #expect(source.owns("harnessAuth:claude/api-key") && source.owns("harnessAuth:muse/meta-api") && source.owns("harnessAuth:kestrel/anthropic"))
        #expect(!source.owns("harnessAuth:codex") && !source.owns("harnessAuth:kestrel/openai"))
        #expect(try source.read().isEmpty)

        // Write Claude, Muse, and Kestrel API keys from a peer.
        try source.write("harnessAuth:claude/api-key", Data(#"{"type":"api_key","key":"sk-ant-fake"}"#.utf8), origin: "Mac mini")
        try source.write("harnessAuth:muse/meta-api", Data(#"{"type":"api_key","key":"meta-fake"}"#.utf8), origin: "Mac mini")
        try source.write("harnessAuth:kestrel/deepseek", Data(#"{"type":"api_key","key":"ds-fake"}"#.utf8), origin: "Mac mini")

        let claudeEntry = FleetHarnessKeyEntry(engine: .claude, provider: "api-key")
        let museEntry = FleetHarnessKeyEntry(engine: .muse, provider: "meta-api")
        let deepseekEntry = FleetHarnessKeyEntry(engine: .kestrel, provider: "deepseek")
        #expect(store.raw(claudeEntry) == "sk-ant-fake")
        #expect(store.raw(museEntry) == "meta-fake")
        #expect(store.raw(deepseekEntry) == "ds-fake")
        #expect(wrote.withLock { $0 } == [claudeEntry, museEntry, deepseekEntry])

        let values = try source.read()
        #expect(Set(values.keys) == ["harnessAuth:claude/api-key", "harnessAuth:muse/meta-api", "harnessAuth:kestrel/deepseek"])
        #expect(String(decoding: try #require(values["harnessAuth:claude/api-key"]), as: UTF8.self) == #"{"key":"sk-ant-fake","type":"api_key"}"#)

        // Deleting removes only that key; deleting an already absent key is a no-op.
        try source.write("harnessAuth:muse/meta-api", nil, origin: "Mac mini")
        #expect(store.raw(museEntry) == nil && store.raw(claudeEntry) == "sk-ant-fake")
        try source.write("harnessAuth:muse/meta-api", nil, origin: "Mac mini")
        #expect(wrote.withLock { $0.count } == 4)

        // Invalid payloads are refused without touching the store.
        for bad in [#"{"type":"oauth","key":"x"}"#, #"{"type":"api_key","key":""}"#, #"{"type":"api_key","key":"$ENV_VAR"}"#, #"{"type":"api_key","key":"has space"}"#] {
            #expect(throws: FleetUnitRefused.self) {
                try source.write("harnessAuth:claude/api-key", Data(bad.utf8), origin: "Mac mini")
            }
        }
        #expect(store.raw(claudeEntry) == "sk-ant-fake")

        // A locked Keychain throws from read() so FleetMaterializer never mistakes it for signed-out deletions.
        store.locked = true
        #expect(throws: Error.self) { _ = try source.read() }
    }

    @Test func exclusionsKeepFileAndKeychainHarnessesOutOfSync() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let codex = box.codex()
        let kestrel = box.kestrel()
        let store = FakeKeyStore()
        let keys = FleetHarnessKeysSource(store: store, exclusions: box.exclusions)
        try codex.write("harnessAuth:codex", Data(Self.codexOAuth.utf8), origin: "Mac mini")
        try kestrel.write("harnessAuth:kestrel/openai", Data(Self.kestrelOAuth.utf8), origin: "Mac mini")
        try keys.write("harnessAuth:claude/api-key", Data(#"{"type":"api_key","key":"sk-ant-fake"}"#.utf8), origin: "Mac mini")
        try keys.write("harnessAuth:muse/meta-api", Data(#"{"type":"api_key","key":"meta-fake"}"#.utf8), origin: "Mac mini")

        try Data(#"["codex","kestrel","claude"]"#.utf8).write(to: box.exclusions)
        #expect(codex.read().isEmpty && kestrel.read().isEmpty)
        #expect(Set(try keys.read().keys) == ["harnessAuth:muse/meta-api"])
        for (source, unit, payload) in [(codex as any FleetUnitSource, "harnessAuth:codex", Self.codexAPIKey),
                                        (kestrel as any FleetUnitSource, "harnessAuth:kestrel/openai", Self.kestrelOAuth),
                                        (keys as any FleetUnitSource, "harnessAuth:claude/api-key", #"{"type":"api_key","key":"sk-new"}"#)] {
            do {
                try source.write(unit, Data(payload.utf8), origin: "Mac mini")
                Issue.record("excluded \(unit) was written")
            } catch let refused as FleetUnitRefused {
                #expect(refused.quiet)
            }
        }
    }

    @Test func locationsAndKeychainStoresStayIsolatedInTestsAndManagedBuilds() {
        let home = URL(fileURLWithPath: "/Users/fake", isDirectory: true)
        let support = URL(fileURLWithPath: "/tmp/scratch", isDirectory: true)
        let kestrelHome = support.appendingPathComponent("kestrel", isDirectory: true)

        // Bundled mode in a test runner (not a .app bundle): nil (never touch user's real Kestrel folder or Keychain).
        #expect(FleetHarnessAuthSource.kestrelOpenAILocation(
            kestrelHome: kestrelHome, managedEngines: false,
            bundleURL: URL(fileURLWithPath: "/usr/bin/xctest"),
            bundleIdentifier: "com.bailycase.shepherd.nightly", userHome: home, environment: [:]
        ) == nil)
        #expect(ShepherdHarnessKeychainStore.forHost(
            supportDirectory: support, kestrelHome: kestrelHome, managedEngines: false,
            bundleURL: URL(fileURLWithPath: "/usr/bin/xctest"),
            bundleIdentifier: "com.bailycase.shepherd.nightly", environment: [:]
        ) == nil)

        // Bundled mode with SHEPHERD_SUPPORT_DIR set (fixture app): nil.
        #expect(FleetHarnessAuthSource.kestrelOpenAILocation(
            kestrelHome: kestrelHome, managedEngines: false,
            bundleURL: URL(fileURLWithPath: "/Applications/Shepherd Nightly.app"),
            bundleIdentifier: "com.bailycase.shepherd.nightly", userHome: home,
            environment: ["SHEPHERD_SUPPORT_DIR": "/tmp/fixture"]
        ) == nil)
        #expect(ShepherdHarnessKeychainStore.forHost(
            supportDirectory: support, kestrelHome: kestrelHome, managedEngines: false,
            bundleURL: URL(fileURLWithPath: "/Applications/Shepherd Nightly.app"),
            bundleIdentifier: "com.bailycase.shepherd.nightly",
            environment: ["SHEPHERD_SUPPORT_DIR": "/tmp/fixture"]
        ) == nil)

        // Real bundled Shepherd .app: ~/Library/Application Support/Kestrel/Hosts/<bundleID>/OpenAI/account.json + <bundleID>.kestrel.
        let bundled = FleetHarnessAuthSource.kestrelOpenAILocation(
            kestrelHome: kestrelHome, managedEngines: false,
            bundleURL: URL(fileURLWithPath: "/Applications/Shepherd Nightly.app"),
            bundleIdentifier: "com.bailycase.shepherd.nightly", userHome: home, environment: [:]
        )
        #expect(bundled?.file.path == "/Users/fake/Library/Application Support/Kestrel/Hosts/com.bailycase.shepherd.nightly/OpenAI/account.json")
        let bundledKeys = ShepherdHarnessKeychainStore.forHost(
            supportDirectory: support, kestrelHome: kestrelHome, managedEngines: false,
            bundleURL: URL(fileURLWithPath: "/Applications/Shepherd Nightly.app"),
            bundleIdentifier: "com.bailycase.shepherd.nightly", environment: [:]
        )
        #expect(bundledKeys?.kestrelService == "com.bailycase.shepherd.nightly.kestrel")

        // Managed engines mode: isolated under kestrelHome/account-home/... and dev-only Kestrel Keychain service.
        let managed = FleetHarnessAuthSource.kestrelOpenAILocation(
            kestrelHome: kestrelHome, managedEngines: true,
            bundleURL: URL(fileURLWithPath: "/usr/bin/xctest"),
            bundleIdentifier: nil, userHome: home, environment: [:]
        )
        #expect(managed?.file.path == "/tmp/scratch/kestrel/account-home/Library/Application Support/Kestrel/OpenAI/account.json")
        #expect(managed?.privateRoot.path == "/tmp/scratch/kestrel/account-home")
        #expect(ShepherdHarnessKeychainStore.kestrelKeychainService(
            kestrelHome: kestrelHome, managedEngines: true, bundleIdentifier: "com.bailycase.shepherd.nightly"
        ) == nil)
        let devService = ShepherdHarnessKeychainStore.kestrelKeychainService(
            kestrelHome: kestrelHome, managedEngines: true, bundleIdentifier: "com.bailycase.shepherd.dev"
        )
        #expect(devService?.hasPrefix("com.bailycase.shepherd.dev.") == true && devService?.hasSuffix(".kestrel") == true)
    }

    struct ClaudeMac {
        let box: Sandbox
        let store: FleetStore
        let sync: FleetMaterializer
        let keys: FakeSecurityKeychain
        let entry: FleetSecurityKeychainEntry
        let exclusions: URL

        init(_ box: Sandbox, mac: UUID = UUID(), keys: FakeSecurityKeychain = FakeSecurityKeychain()) throws {
            self.box = box
            self.keys = keys
            let folder = box.dir.appendingPathComponent("fleet/store")
            exclusions = box.dir.appendingPathComponent("fleet/credentials-excluded.json")
            entry = try #require(FleetSecurityKeychainEntry.defaults(supportDirectory: box.dir, userName: "alice").first)
            store = try FleetStore(directory: folder, mac: mac)
            sync = FleetMaterializer(store: store, directory: folder)
            sync.add(FleetSecurityKeychainSource(keychain: keys, exclusions: exclusions, entries: [entry]))
        }

        static func token(_ n: Int) -> String {
            #"{"claudeAiOauth":{"accessToken":"a\#(n)","expiresAt":\#(n),"refreshToken":"r\#(n)"}}"#
        }

        func put(_ raw: String?, _ account: String = "unknown") throws {
            try keys.write(raw, service: entry.service, account: account)
        }

        func value(_ account: String = "unknown") -> String? {
            keys.raw(service: entry.service, account: account)
        }

        var receipt: URL { box.dir.appendingPathComponent("fleet/claude-subscription.json") }
        var auth: FleetClaudeAuth { FleetClaudeAuth(entry: entry, keychain: keys, exclusions: exclusions) }

        func rotate(_ version: Int) throws {
            try put(Self.token(version))
            #expect(sync.scan(name: "mac").count == 1)
        }

        func end() throws {
            try auth.logout { try put(nil) }
            #expect(sync.scan(name: "mac").count == 1)
        }

        var issue: FleetClaudeIssue? {
            #expect(!sync.materialize(name: "mac").failed)
            return sync.claudeIssue
        }

        func match(_ version: Int) throws {
            try put(Self.token(version))
            #expect(sync.scan(name: "mac").isEmpty)
            #expect(issue == nil)
        }

        func send(to peer: ClaudeMac) {
            let writes = peer.keys.writes
            for op in store.ops(after: peer.store.vector) { _ = peer.store.receive(op) }
            #expect(!peer.sync.materialize(name: "peer").failed)
            #expect(peer.keys.writes == writes)
        }
    }

    @Test func claudeWithholdsAmbiguousReadsAndStaleFallback() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let a = try ClaudeMac(box)
        try a.put(ClaudeMac.token(2))
        #expect(a.sync.scan(name: "a").count == 1)
        for raw: String? in [nil, "", "  ", "{}", "broken", #"{"claudeAiOauth":{"accessToken":"a"}}"#,
                             String(repeating: "x", count: FleetSecurityKeychainSource.maxValueBytes + 1)] {
            try a.put(raw)
            #expect(a.sync.scan(name: "a").isEmpty)
            _ = a.sync.materialize(name: "a")
            #expect(a.value() == raw)
        }
        try a.put(nil)
        try a.put(ClaudeMac.token(1), "alice")
        let restart = try ClaudeMac(box, mac: a.store.mac, keys: a.keys)
        #expect(restart.sync.scan(name: "a").isEmpty)
        _ = restart.sync.materialize(name: "a")
        #expect(a.value() == nil)
        try a.put(ClaudeMac.token(2))
        for names in [#"["claude"]"#, "["] {
            try Data(names.utf8).write(to: a.exclusions)
            #expect(restart.sync.scan(name: "a").isEmpty)
        }
        try FileManager.default.removeItem(at: a.exclusions)
        a.keys.locked = true
        #expect(restart.sync.scan(name: "a").isEmpty)
        a.keys.locked = false
        #expect(restart.sync.scan(name: "a").isEmpty)
    }

    @Test func claudeLogoutIsExplicitDurableAndRequiresLocalActionForBothSlots() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        let first = ClaudeMac.token(2)
        for mac in [a, b] {
            try mac.put(first)
            try mac.put(ClaudeMac.token(1), "alice")
            #expect(mac.sync.scan(name: "mac").count == 1)
        }
        a.send(to: b)
        let auth = FleetClaudeAuth(entry: a.entry, keychain: a.keys, exclusions: a.exclusions)
        #expect(throws: CocoaError.self) {
            try auth.logout { throw CocoaError(.fileWriteUnknown) }
        }
        #expect(a.sync.scan(name: "a").isEmpty)
        try auth.logout { try a.put(nil) }
        let restart = try ClaudeMac(left, mac: a.store.mac, keys: a.keys)
        let ends = restart.sync.scan(name: "a")
        #expect(ends.count == 1 && ends.allSatisfy { FleetUnit.isCredential($0.unit) })
        _ = restart.sync.materialize(name: "a")
        restart.send(to: b)
        #expect(restart.issue == .signOut && b.issue == .signOut)
        #expect(b.value() == first && b.value("alice") == ClaudeMac.token(1))
        try b.auth.logout {
            try b.put(nil)
            try b.put(nil, "alice")
        }
        b.sync.scan(name: "b")
        try restart.put(nil, "alice")
        #expect(restart.issue == nil && b.issue == nil)
        try restart.rotate(3)
        restart.send(to: b)
        #expect(b.issue == .signIn && b.value() == nil)
        try b.match(3)
    }

    @Test func claudeLateSiblingAndOldPeerCannotOverwriteRotation() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.put(ClaudeMac.token(1))
        a.sync.scan(name: "a")
        a.send(to: b)
        try b.match(1)
        try a.put(ClaudeMac.token(4))
        a.sync.scan(name: "a")
        try b.put(ClaudeMac.token(2))
        b.sync.scan(name: "b")
        b.send(to: a)
        #expect(a.value() == ClaudeMac.token(4))
        a.send(to: b)
        #expect(b.value() == ClaudeMac.token(2))
        let stale = try #require(FleetSecurityKeychainSource.encodePayload(ClaudeMac.token(1)))
        b.store.appendLocal(unit: b.entry.unit, change: .value(String(decoding: stale, as: UTF8.self)), seed: false, name: "old")
        b.send(to: a)
        b.store.appendLocal(unit: b.entry.unit, change: .deletion, seed: false, name: "old")
        b.send(to: a)
        #expect(a.value() == ClaudeMac.token(4))
        try a.put(ClaudeMac.token(3))
        #expect(a.sync.scan(name: "a").isEmpty)
    }

    @Test func claudeRechecksAtWriteAndDelete() throws {
        for logout in [false, true] {
            let left = try Sandbox(), right = try Sandbox()
            defer { left.remove(); right.remove() }
            let a = try ClaudeMac(left), b = try ClaudeMac(right)
            try a.put(ClaudeMac.token(1))
            a.sync.scan(name: "a")
            a.send(to: b)
            try b.match(1)
            b.sync.scan(name: "b")
            if logout {
                try FleetClaudeAuth(entry: a.entry, keychain: a.keys, exclusions: a.exclusions)
                    .logout { try a.put(nil) }
            } else {
                try a.put(ClaudeMac.token(2))
            }
            #expect(a.sync.scan(name: "a").count == 1)
            for op in a.store.ops(after: b.store.vector) { _ = b.store.receive(op) }
            b.keys.editAfterPrimaryRead(ClaudeMac.token(3))
            _ = b.sync.materialize(name: "b")
            #expect(b.value() == ClaudeMac.token(3))
            _ = b.sync.materialize(name: "b")
            #expect(b.value() == ClaudeMac.token(3))
        }
    }

    @Test func claudeRotationRequiresAnObservedPredecessorAndLaterExpiry() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.put(ClaudeMac.token(1))
        a.sync.scan(name: "a")
        a.send(to: b)
        try b.match(1)
        try a.put(ClaudeMac.token(2))
        #expect(a.sync.scan(name: "a").count == 1)
        a.send(to: b)
        #expect(b.issue == .conflict && b.value() == ClaudeMac.token(1))
        try b.match(2)
        try b.put(ClaudeMac.token(1))
        #expect(b.sync.scan(name: "b").isEmpty)
        try b.put(ClaudeMac.token(2))
        try a.put(ClaudeMac.token(3))
        a.sync.scan(name: "a")
        try b.put(nil)
        a.send(to: b)
        #expect(b.value() == nil)
        try b.put(ClaudeMac.token(4))
        a.send(to: b)
        #expect(b.value() == ClaudeMac.token(4))
    }

    @Test func claudeStaleLogoutCannotEndNewerSessionOrReviveSibling() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.put(ClaudeMac.token(1))
        a.sync.scan(name: "a")
        a.send(to: b)
        try b.match(1)
        try b.put(ClaudeMac.token(2))
        b.sync.scan(name: "b")
        try a.put(ClaudeMac.token(3))
        a.sync.scan(name: "a")
        try FleetClaudeAuth(entry: b.entry, keychain: b.keys, exclusions: b.exclusions)
            .logout { try b.put(nil) }
        b.sync.scan(name: "b")
        b.send(to: a)
        #expect(a.value() == ClaudeMac.token(3))
        a.send(to: b)
        #expect(b.value() == nil)
    }

    @Test func claudeUnchangedOnlyFallbackIsNotALogout() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let a = try ClaudeMac(box)
        try a.put(ClaudeMac.token(1), "alice")
        #expect(a.sync.scan(name: "a").count == 1)
        try a.auth.logout {}
        #expect(a.sync.scan(name: "a").isEmpty)
        _ = a.sync.materialize(name: "a")
        #expect(a.value("alice") == ClaudeMac.token(1))
        try a.auth.logout { try a.put(nil, "alice") }
        #expect(a.sync.scan(name: "a").count == 1)
    }

    @Test func claudeLostReceiptCannotPromoteShadowOnRestart() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let a = try ClaudeMac(box)
        try a.put(ClaudeMac.token(2))
        try a.put(ClaudeMac.token(1), "alice")
        a.sync.scan(name: "a")
        try FileManager.default.removeItem(at: a.receipt)
        try a.put(nil)
        let restarted = try ClaudeMac(box, mac: a.store.mac, keys: a.keys)
        #expect(restarted.sync.scan(name: "a").isEmpty)
        _ = restarted.sync.materialize(name: "a")
        #expect(a.value() == nil && a.value("alice") == ClaudeMac.token(1))
    }

    @Test func claudeNeverMutatesEitherAccountAfterFinalRead() throws {
        for operation in ["create", "replace", "delete"] {
            for account in ["unknown", "alice"] {
                let left = try Sandbox(), right = try Sandbox()
                defer { left.remove(); right.remove() }
                let a = try ClaudeMac(left), b = try ClaudeMac(right)
                try a.rotate(1)
                if operation != "create" {
                    a.send(to: b)
                    try b.match(1)
                    if operation == "replace" { try a.rotate(2) } else { try a.end() }
                }
                b.keys.editAfterPrimaryRead(ClaudeMac.token(9), account: account)
                a.send(to: b)
                #expect(b.value(account) == ClaudeMac.token(9))
                if operation == "create", account == "alice" { #expect(b.value() == nil) }
                #expect(b.issue != nil)
            }
        }
    }

    @Test func claudeCleanFirstSyncIsActionablePrivateAndResolvesAcrossRestart() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        let data = try JSONEncoder().encode(a.store.ops(after: b.store.vector))
        #expect(!String(decoding: data, as: UTF8.self).contains("accessToken"))
        a.send(to: b)
        #expect(b.value() == nil && b.issue == .signIn)
        let restart = try ClaudeMac(right, mac: b.store.mac, keys: b.keys)
        #expect(restart.issue == .signIn)
        try restart.rotate(2)
        #expect(restart.issue == nil)
        restart.send(to: a)
        #expect(a.issue == nil)
        try a.rotate(3)
        a.send(to: restart)
        #expect(restart.issue == .conflict && b.value() == ClaudeMac.token(2))
        try restart.end()
        try restart.rotate(4)
        #expect(restart.issue == nil)
    }

    @Test func claudeLocalLogoutBeforeBootstrapBlocksStaleReplay() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        try b.put(ClaudeMac.token(1))
        try b.auth.logout { try b.put(nil) }
        #expect(b.sync.scan(name: "b").isEmpty)
        let restart = try ClaudeMac(right, mac: b.store.mac, keys: b.keys)
        a.send(to: restart)
        #expect(restart.issue == nil && b.value() == nil)
        try a.rotate(2)
        a.send(to: restart)
        #expect(restart.issue == nil && b.value() == nil)
    }

    @Test func claudeReturningShadowAfterLogoutCannotBecomeANewLogin() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let a = try ClaudeMac(box)
        try a.put(ClaudeMac.token(9), "alice")
        try a.rotate(1)
        try a.auth.logout {
            try a.put(nil)
            try a.put(nil, "alice")
        }
        #expect(a.sync.scan(name: "a").count == 1)
        try a.put(ClaudeMac.token(9), "alice")
        let restart = try ClaudeMac(box, mac: a.store.mac, keys: a.keys)
        #expect(restart.sync.scan(name: "a").isEmpty)
        #expect(restart.issue == .signOut && a.value() == nil)
    }

    @Test func claudeExactMatchResolvesConflictWithoutInferringExpiry() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try b.put(#"{"claudeAiOauth":{"accessToken":"x","refreshToken":"y"}}"#)
        b.sync.scan(name: "b")
        try a.rotate(1)
        a.send(to: b)
        #expect(b.issue == .conflict)
        try b.put(ClaudeMac.token(1))
        #expect(b.sync.scan(name: "b", credentialsOnly: true).count == 1)
        #expect(b.sync.claudeIssue == nil)
        b.send(to: a)
        #expect(a.issue == nil)
    }

    @Test func claudeLegacyIntentAndExcludedOrLockedReadsRecoverLocally() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        a.store.appendLocal(unit: a.entry.unit, change: .value("legacy"), seed: false, name: "old")
        a.send(to: b)
        #expect(b.issue == .legacy && b.value() == nil)
        try a.rotate(1)
        a.send(to: b)
        b.keys.locked = true
        #expect(b.issue == .unavailable && b.sync.scan(name: "b").isEmpty)
        try Data(#"["claude"]"#.utf8).write(to: b.exclusions)
        #expect(b.issue == nil)
        try FileManager.default.removeItem(at: b.exclusions)
        b.keys.locked = false
        #expect(b.issue == .signIn)
        try b.match(1)
    }

    @Test func claudeOfflineAncestorRetiresAndAcceptsNewLogin() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        a.send(to: b)
        try b.match(1)
        try a.rotate(2)
        try a.end()
        a.send(to: b)
        #expect(b.issue == .signOut && b.value() == ClaudeMac.token(1))
        try b.end()
        try a.rotate(3)
        a.send(to: b)
        #expect(b.issue == .signIn && b.value() == nil)
        try b.match(3)
    }

    @Test func claudeRecoversWhenReceiptIsUnavailable() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        a.send(to: b)
        try b.match(1)
        let backup = b.receipt.appendingPathExtension("backup")
        try FileManager.default.moveItem(at: b.receipt, to: backup)
        try FileManager.default.createDirectory(at: b.receipt, withIntermediateDirectories: false)
        try a.rotate(2)
        a.send(to: b)
        #expect(b.issue == .unavailable && b.value() == ClaudeMac.token(1))
        try FileManager.default.removeItem(at: b.receipt)
        try FileManager.default.moveItem(at: backup, to: b.receipt)
        let restarted = try ClaudeMac(right, mac: b.store.mac, keys: b.keys)
        try restarted.match(2)
        try a.rotate(3)
        a.send(to: restarted)
        #expect(restarted.issue == .conflict)
        try restarted.match(3)
    }

    @Test func claudeRemoteRetirementBeforeScanAllowsIndependentLocalRotation() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        a.send(to: b)
        try b.match(1)
        try b.put(ClaudeMac.token(3))
        try a.rotate(2)
        a.send(to: b)
        #expect(b.value() == ClaudeMac.token(3))
        #expect(b.sync.scan(name: "b").count == 1)
        try b.rotate(4)
        b.send(to: a)
        #expect(a.value() == ClaudeMac.token(2))
        #expect(b.value() == ClaudeMac.token(4))
    }

    @Test func claudeFreshUsernameLoginAfterLogoutOrLegacyAbsence() throws {
        for legacy in [false, true] {
            let box = try Sandbox()
            defer { box.remove() }
            let a = try ClaudeMac(box)
            if legacy {
                let data = try JSONEncoder().encode([a.entry.unit: "-"])
                try data.write(to: a.store.directory.appendingPathComponent("observed.json"))
            } else {
                try a.rotate(1)
                try a.end()
            }
            let restart = try ClaudeMac(box, mac: a.store.mac, keys: a.keys)
            try a.put(ClaudeMac.token(2), "alice")
            #expect(restart.sync.scan(name: "a").count == 1)
        }
    }

    @Test func claudeFormattingChangeAllowsRotationAndLogout() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        a.send(to: b)
        try b.match(1)
        try b.put("  " + ClaudeMac.token(1))
        #expect(b.sync.scan(name: "b").isEmpty)
        try a.rotate(2)
        a.send(to: b)
        #expect(b.issue == .conflict)
        try b.match(2)
        try b.put(ClaudeMac.token(2) + "  ")
        #expect(b.sync.scan(name: "b").isEmpty)
        try b.end()
        b.send(to: a)
        #expect(a.issue == .signOut && a.value() == ClaudeMac.token(2))
    }

    @Test func claudeOfflineSignedOutPeerAcceptsLoginAcrossMissedCycle() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try ClaudeMac(left), b = try ClaudeMac(right)
        try a.rotate(1)
        a.send(to: b)
        try b.match(1)
        try a.end()
        a.send(to: b)
        #expect(b.issue == .signOut)
        try b.auth.logout { try b.put(nil) }
        #expect(b.sync.scan(name: "b").isEmpty, "Confirming the same end must not echo it")
        #expect(b.value() == nil && b.issue == nil)
        try a.rotate(2)
        try a.end()
        try a.rotate(3)
        a.send(to: b)
        #expect(b.issue == .signIn && b.value() == nil)
        try b.match(3)
    }

    struct MuseMac {
        let box: Sandbox
        let store: FleetStore
        let sync: FleetMaterializer

        init(_ box: Sandbox, mac: UUID = UUID()) throws {
            self.box = box
            let folder = box.dir.appendingPathComponent("fleet")
            store = try FleetStore(directory: folder, mac: mac)
            sync = FleetMaterializer(store: store, directory: folder)
            sync.add(box.muse())
        }

        func put(_ value: String) throws {
            try Data(value.utf8).write(to: box.museAuth, options: .atomic)
        }

        var access: String? {
            let root = try? box.json(box.museAuth)
            let providers = root?["providers"] as? [String: Any]
            return (providers?["meta"] as? [String: Any])?["access_token"] as? String
        }

        func send(to peer: MuseMac) {
            for op in store.ops(after: peer.store.vector) { _ = peer.store.receive(op) }
            #expect(!peer.sync.materialize(name: "peer").failed)
        }

        func logout(success: Bool = true) throws {
            try FleetMuseAuth.logout(home: box.museRoot) { validate in
                try validate()
                try FileManager.default.removeItem(at: box.museAuth)
                return success
            }
        }
    }

    @Test func museOnlyPublishesCompleteOAuthAndNeverInfersLogout() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let mac = try MuseMac(box)
        let legacy = "harnessAuth:muse/meta"
        mac.store.appendLocal(unit: legacy, change: .deletion, seed: false, name: "legacy")
        try mac.put(Self.museOAuth)
        #expect(mac.sync.scan(name: "A").count == 1)
        _ = mac.sync.materialize(name: "A")
        #expect(mac.access == "fake-muse-a1")
        #expect(throws: FleetUnitRefused.self) { try box.muse().write(legacy, nil, origin: "old") }
        try Data(#"["muse"]"#.utf8).write(to: box.exclusions)
        #expect(mac.sync.scan(name: "A").isEmpty)
        try FileManager.default.removeItem(at: box.exclusions)
        for value in ["{", #"{"providers":{}}"#, #"{"providers":{"meta":{"access_token":"partial"}}}"#,
                      #"{"providers":{"meta":{"storage":"keychain","refresh_token":"r","access_token":"a"}}}"#,
                      #"{"providers":{"meta":{"api_key":"local"}}}"#] {
            try mac.put(value)
            #expect(mac.sync.scan(name: "A").isEmpty)
            _ = mac.sync.materialize(name: "A")
            #expect(try Data(contentsOf: box.museAuth) == Data(value.utf8))
        }
        try FileManager.default.removeItem(at: box.museAuth)
        #expect(mac.sync.scan(name: "A").isEmpty)
        try mac.put(Self.museOAuth)
        try mac.logout(success: false)
        #expect(mac.sync.scan(name: "A").isEmpty)
        try mac.put(Self.museOAuth.replacingOccurrences(of: "a1", with: "unscanned"))
        try mac.logout()
        #expect(mac.sync.scan(name: "A").isEmpty)
    }

    @Test func museMatchedEndSurvivesRestartWithoutEchoAndNewLoginSyncs() throws {
        let left = try Sandbox(), right = try Sandbox()
        defer { left.remove(); right.remove() }
        let a = try MuseMac(left), b = try MuseMac(right)
        try a.put(Self.museOAuth.replacingOccurrences(of: #""schema_version":1"#, with: #""private":"sender-only""#))
        try b.put(#"{"schema_version":1,"private":"recipient","providers":{"other":{"api_key":"keep"}}}"#)
        #expect(a.sync.scan(name: "A").count == 1)
        a.send(to: b)
        #expect(b.access == "fake-muse-a1")
        #expect(try Self.mode(right.museAuth) == 0o600)
        #expect(try Self.mode(right.museAuth.deletingLastPathComponent()) == 0o700)
        try b.logout()
        let restarted = try MuseMac(right, mac: b.store.mac)
        #expect(restarted.sync.scan(name: "B").count == 1)
        restarted.send(to: a)
        #expect(a.access == nil)
        #expect(try left.json(left.museAuth)["private"] as? String == "sender-only")
        let preserved = try right.json(right.museAuth)
        #expect(preserved["private"] as? String == "recipient")
        let providers = try #require(preserved["providers"] as? [String: Any])
        #expect((providers["other"] as? [String: Any])?["api_key"] as? String == "keep")
        try a.put(Self.museOAuth)
        #expect(a.sync.scan(name: "A").isEmpty)
        try a.put(Self.museOAuth.replacingOccurrences(of: "a1", with: "new"))
        #expect(a.sync.scan(name: "A").count == 1)
        a.send(to: restarted)
        #expect(restarted.access == "fake-muse-new")
    }

    @Test func museRechecksAtApplyAndDoesNotReviveAnEndedPair() throws {
        let left = try Sandbox(), right = try Sandbox(), third = try Sandbox()
        defer { left.remove(); right.remove(); third.remove() }
        let a = try MuseMac(left), b = try MuseMac(right), c = try MuseMac(third)
        try a.put(Self.museOAuth)
        a.sync.scan(name: "A")
        a.send(to: b)
        try a.logout()
        #expect(a.sync.scan(name: "A").count == 1)
        try b.put(Self.museOAuth.replacingOccurrences(of: "a1", with: "race"))
        a.send(to: b)
        #expect(b.access == "fake-muse-race")
        #expect(b.sync.scan(name: "B").isEmpty)
        a.send(to: c)
        #expect(!FileManager.default.fileExists(atPath: third.museAuth.path))
        try c.put(Self.museOAuth)
        #expect(c.sync.scan(name: "C").isEmpty)
        _ = c.sync.materialize(name: "C")
        #expect(c.access == "fake-muse-a1") // no local receipt authorizing removal
    }

    @Test func museOfflineSiblingRefreshAndStaleLogoutCannotReplaceRotation() throws {
        let left = try Sandbox(), right = try Sandbox(), third = try Sandbox()
        defer { left.remove(); right.remove(); third.remove() }
        let a = try MuseMac(left), b = try MuseMac(right), c = try MuseMac(third)
        try a.put(Self.museOAuth)
        a.sync.scan(name: "A")
        a.send(to: b)
        a.send(to: c)
        try a.put(Self.museOAuth.replacingOccurrences(of: "a1", with: "rotated"))
        try b.put(Self.museOAuth.replacingOccurrences(of: "a1", with: "stale"))
        b.sync.scan(name: "B")
        b.send(to: a) // Before the watcher has scanned A.
        #expect(a.access == "fake-muse-rotated")
        a.sync.scan(name: "A")
        try c.logout()
        c.sync.scan(name: "C")
        c.send(to: a)
        b.send(to: a)
        #expect(a.access == "fake-muse-rotated")
        #expect(a.sync.scan(name: "A").isEmpty)
    }

    @Test func securityCLIKeychainSyncsClaudeSubscriptionAndAntigravityAndHandlesHexAndLocks() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let support = box.dir
        let entries = FleetSecurityKeychainEntry.defaults(supportDirectory: support, userName: "alice")
        let claudeEntry = try #require(entries.first { $0.id == "claude/subscription" })
        let agyEntry = try #require(entries.first { $0.id == "antigravity/antigravity" })
        let agyUnifiedEntry = try #require(entries.first { $0.id == "antigravity/antigravity-unified" })

        #expect(claudeEntry.service.hasPrefix("Claude Code-credentials-") && claudeEntry.service.count == "Claude Code-credentials-".count + 8)
        #expect(claudeEntry.account == "unknown" && claudeEntry.fallbackAccounts == ["alice"])
        #expect(agyEntry.service == "gemini" && agyEntry.account == "antigravity")
        #expect(agyUnifiedEntry.service == "gemini" && agyUnifiedEntry.account == "antigravity-unified")

        let keychain = FakeSecurityKeychain()
        let wrote = Mutex<[String]>([])
        let source = FleetSecurityKeychainSource(keychain: keychain, exclusions: box.exclusions, entries: entries) { entry in
            wrote.withLock { $0.append(entry.id) }
        }
        #expect(source.isCredential)
        #expect(try source.read().isEmpty)

        // Claude subscription stored as JSON under fallback account is read & canonicalized; writing lands on "unknown".
        let claudeJSON = #"{"claudeAiOauth":{"accessToken":"sk-ant-fake-a1","refreshToken":"sk-ant-fake-r1","expiresAt":1893456000000}}"#
        try keychain.write(claudeJSON, service: claudeEntry.service, account: "alice")
        let agyToken = "go-keyring-base64:eyJhY2Nlc3NfdG9rZW4iOiJmYWtlLWFneSJ9"
        try keychain.write(agyToken, service: "gemini", account: "antigravity-unified")

        let read = try source.read()
        #expect(Set(read.keys) == ["harnessAuth:claude/subscription", "harnessAuth:antigravity/antigravity-unified"])

        // Materializing onto a fresh peer Mac writes Claude to "unknown" and Antigravity verbatim.
        let peerKeychain = FakeSecurityKeychain()
        let peerEntries = FleetSecurityKeychainEntry.defaults(supportDirectory: URL(fileURLWithPath: "/Users/bob/Shepherd", isDirectory: true), userName: "bob")
        let peerClaude = try #require(peerEntries.first { $0.id == "claude/subscription" })
        #expect(peerClaude.service != claudeEntry.service, "each Mac hashes its own CLAUDE_CONFIG_DIR")
        let peerSource = FleetSecurityKeychainSource(keychain: peerKeychain, exclusions: box.exclusions, entries: peerEntries)
        try peerSource.write("harnessAuth:claude/subscription", read["harnessAuth:claude/subscription"], origin: "MacBook Pro")
        try peerSource.write("harnessAuth:antigravity/antigravity-unified", read["harnessAuth:antigravity/antigravity-unified"], origin: "MacBook Pro")

        let writtenClaude = try #require(peerKeychain.raw(service: peerClaude.service, account: "unknown"))
        #expect(writtenClaude.contains("sk-ant-fake-r1"))
        #expect(peerKeychain.raw(service: "gemini", account: "antigravity-unified") == agyToken)

        // Deletion clears primary and fallback accounts.
        try source.write("harnessAuth:claude/subscription", nil, origin: "Mac mini")
        #expect(keychain.raw(service: claudeEntry.service, account: "alice") == nil)
        #expect(keychain.raw(service: claudeEntry.service, account: "unknown") == nil)

        // Exclusions keep Antigravity out when "agy" is listed.
        try Data(#"["agy"]"#.utf8).write(to: box.exclusions)
        #expect(try source.read().isEmpty)
        do {
            try source.write("harnessAuth:antigravity/antigravity-unified", read["harnessAuth:antigravity/antigravity-unified"], origin: "Mac mini")
            Issue.record("excluded antigravity was written")
        } catch let refused as FleetUnitRefused { #expect(refused.quiet) }

        // Locked Keychain throws from read() so deletions are never broadcast.
        try FileManager.default.removeItem(at: box.exclusions)
        keychain.locked = true
        #expect(throws: Error.self) { _ = try source.read() }

        // Hex decoding for `/usr/bin/security -w` and test isolation.
        let jsonWithNewline = "{\"k\":\"v\"}\n"
        let hex = Data(jsonWithNewline.utf8).map { String(format: "%02x", $0) }.joined()
        #expect(SecurityCLIKeychain.decodeSecurityOutput(Data((hex + "\n").utf8)) == jsonWithNewline)
        #expect(SecurityCLIKeychain.decodeSecurityOutput(Data((agyToken + "\n").utf8)) == agyToken)
        #expect(SecurityCLIKeychain.forHost(bundleURL: URL(fileURLWithPath: "/usr/bin/xctest"),
                                            bundleIdentifier: "com.bailycase.shepherd.nightly", environment: [:]) == nil)
        #expect(SecurityCLIKeychain.forHost(bundleURL: URL(fileURLWithPath: "/Applications/Shepherd Nightly.app"),
                                            bundleIdentifier: "com.bailycase.shepherd.nightly",
                                            environment: ["SHEPHERD_SUPPORT_DIR": "/tmp/x"]) == nil)
        #expect(SecurityCLIKeychain.forHost(bundleURL: URL(fileURLWithPath: "/Applications/Shepherd Nightly.app"),
                                            bundleIdentifier: "com.bailycase.shepherd.nightly", environment: [:]) != nil)
    }
}
