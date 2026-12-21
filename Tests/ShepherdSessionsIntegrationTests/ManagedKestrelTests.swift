#if SHEPHERD_MANAGED_ENGINES
import Foundation
import ShepherdKestrelBridge
import ShepherdTestSupport
import Testing

struct ManagedKestrelTests {
    private final class Marker {}
    private var helper: URL {
        Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ShepherdKestrelRuntime")
    }

    @Test func credentialsBelongOnlyToThisSupportRoot() async throws {
        let home = try makeScratchDirectory("managed-kestrel")
        defer { try? FileManager.default.removeItem(at: home) }
        let other = home.appendingPathComponent("other")
        #expect(KestrelBridge.service(home: home) != KestrelBridge.service(home: other))
        let account = try await KestrelBridge.call(.status("openai"), executable: helper, home: home)
        #expect(account == nil)
        let lock = home.appendingPathComponent("account-home/Library/Application Support/Kestrel/OpenAI/account.lock")
        #expect(FileManager.default.fileExists(atPath: lock.path))
        // Invalid local input fails before any network access. No validation errors echo the key.
        do {
            _ = try await KestrelBridge.call(.validate("openai-api", key: "bad credential"), executable: helper, home: home)
            Issue.record("Accepted an invalid key")
        } catch let error as KestrelAccountError {
            #expect(!error.message.contains("bad credential"))
        }
    }

    @Test func loginShellCredentialsAreNotEngineAccounts() {
        let home = URL(fileURLWithPath: "/fixture/kestrel")
        let result = KestrelBridge.isolatedEnvironment([
            "HOME": "/ambient", "CFFIXED_USER_HOME": "/ambient", "OPENAI_API_KEY": "secret", "HARNESS_API_KEY": "secret",
            "CLOUDSDK_CONFIG": "/ambient", "GOOGLE_APPLICATION_CREDENTIALS": "/ambient", "KESTREL_ANTHROPIC_HELPER": "/ambient",
            "GOOGLE_CLOUD_PROJECT": "fixture-project", "SHEPHERD_HOST_TOOLS": "1"
        ], home: home)
        #expect(result == ["HOME": "/fixture/kestrel/account-home", "CFFIXED_USER_HOME": "/fixture/kestrel/account-home",
                           "GOOGLE_CLOUD_PROJECT": "fixture-project", "SHEPHERD_HOST_TOOLS": "1"])
    }
}
#endif
