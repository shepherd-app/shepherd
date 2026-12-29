import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Muse Code harness")
struct MuseHarnessTests {
    @Test func directDownloadTrustBoundary() async throws {
        let address = "https://lookaside.facebook.com/lookaside/muse/download/?fixture=1"
        let release = try await MuseDistribution.resolve { url, _ in
            if url.host == "api.meta.ai" {
                return Data(#"{"version":"1.5.1-R11278.1","manifest_url":"\#(address)"}"#.utf8)
            }
            #expect(url.absoluteString == address)
            let digest = String(repeating: "a", count: 64)
            return Data(#"{"version":"1.5.1-R11278.1","checksum_algorithm":"sha256","artifacts":{"aarch64_macos":{"url":"\#(address)","size":537735168,"checksum":"\#(digest)"}}}"#.utf8)
        }
        #expect(release.0.version == "1.5.1-R11278.1")
        #expect(release.0.bytes == 537735168)
        for host in ["lookaside.facebook.com.example.org", "example.org@lookaside.facebook.com", "lookaside.facebook.com:8080"] {
            let url = try #require(URL(string: "https://\(host)/lookaside/muse/download/"))
            #expect(!MuseDistribution.validDownload(url))
        }
        #expect(!MuseDistribution.validVersion("../1.5.1-R11278.1"))
    }

    @Test func accountCheckFailuresAreNeitherLogoutNorCachedSuccess() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let accounts = MuseAccounts(home: home, executable: { nil }, readKey: { "fixture" }, writeKey: { _ in })
        let failed = [
            accounts.inventory { throw URLError(.timedOut) },
            accounts.inventory { throw CocoaError(.fileReadUnknown) },
            accounts.inventory { (nil, "private") },
            accounts.inventory { ("unexpected", nil) }
        ]
        for rows in failed {
            #expect(rows.map(\.auth) == [.checkFailed, .apiKey])
            #expect(rows[0].problem != nil && !rows[0].isSignedIn && rows[0].detail == nil && rows[0].usage == nil)
            let data = try JSONEncoder().encode(rows)
            #expect(try JSONDecoder().decode([HostProviderStatus].self, from: data) == rows)
            struct Legacy: Decodable { var auth: String; var problem: String? }
            let legacy = try JSONDecoder().decode([Legacy].self, from: data)
            #expect(legacy[0].auth == "notSignedIn" && legacy[0].problem != nil)
        }
        let recovered = accounts.inventory { ("accountLogin", "Fixture") }
        #expect(recovered.map(\.auth) == [.signedIn, .apiKey])
        #expect(recovered[0].problem == nil && recovered[0].detail == "Fixture")
        let out = accounts.inventory { ("loggedOut", nil) }
        #expect(out[0].auth == .notSignedIn && out[0].problem == nil)
        let locked = MuseAccounts(home: home, executable: { nil }, readKey: { throw CocoaError(.fileReadNoPermission) }, writeKey: { _ in })
        #expect(locked.inventory { ("accountLogin", nil) }[1].auth == .checkFailed)
    }

    @Test func accountAndCatalogNeverInheritMeteredBilling() {
        let env = MuseHarness.environment(home: URL(fileURLWithPath: "/fixture/muse"), inherited: [
            "META_API_KEY": "shell", "MUSE_HOME": "/personal", "XDG_CONFIG_HOME": "/personal",
            "HOME": "/fixture", "SHEPHERD_SOCKET": "unrelated", "ANTHROPIC_API_KEY": "unrelated"
        ])
        #expect(env["META_API_KEY"] == nil && env["ANTHROPIC_API_KEY"] == nil)
        #expect(env["SHEPHERD_SOCKET"] == nil)
        #expect(env["MUSE_HOME"] == "/fixture/muse")
        #expect(env["XDG_CONFIG_HOME"] == "/fixture/muse/config")
        #expect(env["MUSE_SHELL_DROP_META_API_KEY"] == "1")
        #expect(env["TBH_CREDENTIAL_BACKEND"] == "file")
    }

    @Test func modelListPreservesDefaultAndOfferedEfforts() {
        let listing = MuseHarness.listing([
            ["modelId": "fixture-large", "variants": ["none", "high"], "contextLimit": 128000],
            ["modelId": "fixture-fast", "isDefault": true], ["modelId": "fixture-fast"],
            ["modelId": "pi:other/model"]
        ])
        #expect(listing.models == ["meta/fixture-large", "meta/fixture-fast"])
        #expect(listing.defaultModel == "meta/fixture-fast")
        #expect(listing.thinkingLevels?["meta/fixture-large"] == ["off", "high"])
        #expect(listing.contexts?["meta/fixture-large"] == "128K")
        #expect(AgentEngine.parse("muse:meta/fixture-large").engine == .muse)
    }

    @Test func modelListKeepsUnknownEffortDistinctFromPlainAndOff() {
        let listing = MuseHarness.listing([
            ["modelId": "future", "variants": ["ultra"]],
            ["modelId": "missing"],
            ["modelId": "plain", "variants": [String]()],
            ["modelId": "mixed", "variants": ["high", "ultra"]],
            ["modelId": "optional", "variants": ["none", "high", "ultra"]],
        ])
        #expect(listing.models == ["meta/future", "meta/missing", "meta/plain", "meta/mixed", "meta/optional"])
        #expect(listing.thinkingLevels == ["meta/future": [], "meta/missing": [], "meta/plain": [],
                                          "meta/mixed": ["high"], "meta/optional": ["off", "high"]])
        #expect(listing.withoutThinking == ["meta/plain"])
    }

    @Test func modelListNamesModelsByTheirDisplayLabels() {
        let listing = MuseHarness.listing([
            ["modelId": "fixture-large", "displayLabel": "Fixture Large"],
            ["modelId": "fixture-fast-1.0", "displayLabel": "fixture-fast-1.0"]
        ])
        #expect(listing.names == ["meta/fixture-large": "Fixture Large", "meta/fixture-fast-1.0": "Fixture Fast 1.0"])
    }

    @Test func olderUsageMustNotReplaceNewerOrSurviveSignOut() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        func record(_ time: Int, _ percent: Int) throws {
            try MuseUsage.record(["observedAtMs": time, "tier": "fixture",
                                  "window": ["usedPercent": percent, "resetsAtMs": 100000, "windowDurationMins": 300],
                                  "weekly": ["usedPercent": 101, "resetsAtMs": 200000]], home: home)
        }
        try record(2000, 70)
        try record(1000, 45)
        let accounts = MuseAccounts(home: home, executable: { nil }, readKey: { nil }, writeKey: { _ in })
        #expect(accounts.inventory { throw URLError(.timedOut) }[0].usage == nil)
        #expect(accounts.inventory { ("loggedOut", nil) }[0].usage == nil)
        #expect(accounts.inventory { ("accountLogin", nil) }[0].usageObservedAt == 2)
        let keyed = MuseAccounts(home: home, executable: { nil }, readKey: { "fixture" }, writeKey: { _ in })
        #expect(keyed.inventory { ("accountLogin", nil) }[0].usage == nil)
        var status = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn)
        MuseUsage.apply(to: &status, home: home)
        #expect(status.usageObservedAt == 2)
        #expect(status.usage == [HostUsageWindow(name: "5-hour", usedPercent: 70, resetsAt: 100),
                                 HostUsageWindow(name: "Week", usedPercent: 101, resetsAt: 200)])
        MuseUsage.clear(home: home)
        var next = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn)
        MuseUsage.apply(to: &next, home: home)
        #expect(next.usage == nil)
    }

    @Test func clearKeychainMetaSlotRemovesOnlyKeychainMetaEntry() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dir = home.appendingPathComponent("config/muse", isDirectory: true)
        let auth = dir.appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // 1. Keychain-only auth.json is deleted completely so TBH_CREDENTIAL_BACKEND=file can write fresh tokens.
        try Data(#"{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","storage":"keychain","subs_active":true}}}"#.utf8).write(to: auth)
        MuseAccounts.clearKeychainMetaSlot(home: home)
        #expect(!FileManager.default.fileExists(atPath: auth.path))

        // 2. Keychain meta slot alongside another provider preserves the other provider.
        try Data(#"{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","storage":"keychain"},"other":{"api_key":"keep"}}}"#.utf8).write(to: auth)
        MuseAccounts.clearKeychainMetaSlot(home: home)
        let preserved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as? [String: Any])
        let providers = try #require(preserved["providers"] as? [String: Any])
        #expect(providers["meta"] == nil)
        #expect((providers["other"] as? [String: Any])?["api_key"] as? String == "keep")

        // 3. File-backed meta slot is left untouched.
        let fileBacked = Data(#"{"schema_version":1,"providers":{"meta":{"access_token":"tok","storage":"file"}}}"#.utf8)
        try fileBacked.write(to: auth)
        MuseAccounts.clearKeychainMetaSlot(home: home)
        #expect(try Data(contentsOf: auth) == fileBacked)
    }
}
