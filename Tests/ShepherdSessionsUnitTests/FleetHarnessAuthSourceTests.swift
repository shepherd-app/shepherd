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
        var kestrelRoot: URL { dir.appendingPathComponent("kestrel/account-home") }
        var kestrelAccount: URL { kestrelRoot.appendingPathComponent("Library/Application Support/Kestrel/OpenAI/account.json") }
        var exclusions: URL { dir.appendingPathComponent("credentials-excluded.json") }

        init() throws { dir = try makeTempDirectory() }
        func remove() { try? FileManager.default.removeItem(at: dir) }

        func codex(onWrite: (@Sendable () -> Void)? = nil) -> FleetHarnessAuthSource {
            FleetHarnessAuthSource(file: codexAuth, kind: .codex, exclusions: exclusions, onWrite: onWrite)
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
    static let kestrelOAuth = #"{"hostID":"urn:uuid:11111111-1111-1111-1111-111111111111","registration":{"clientID":"fake-client","subject":"sub-fake","email":"fake@example.com"},"tokens":{"access":"fake-kestrel-a1","refresh":"fake-kestrel-r1","scopes":["openid","resource.invoke","chatgpt.tokens.use.direct"],"expiresAt":1790003600}}"#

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
}
