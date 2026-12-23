#if SHEPHERD_MANAGED_ENGINES
import Foundation
import ShepherdKestrelBridge
import ShepherdSessions
import ShepherdTestSupport
import Testing

struct ManagedKestrelTests {
    private final class Marker {}
    private var helper: URL {
        Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ShepherdKestrelRuntime")
    }

    @Test func firstLaunchAndRelaunchUseTheSameServiceThroughASupportAlias() throws {
        let scratch = try makeScratchDirectory("managed-account-alias")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let support = scratch.appendingPathComponent("support", isDirectory: true)
        let alias = scratch.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: support)
        let home = alias.appendingPathComponent("kestrel", isDirectory: true)
        let firstLaunch = KestrelBridge.service(home: home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        #expect(firstLaunch == KestrelBridge.service(home: home))
        #expect(firstLaunch == KestrelBridge.service(home: support.appendingPathComponent("kestrel")))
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

    @Test func linkedAccountHomeIsNotFollowed() async throws {
        let home = try makeScratchDirectory("linked-kestrel")
        defer { try? FileManager.default.removeItem(at: home) }
        let ambient = home.appendingPathComponent("ambient", isDirectory: true)
        try FileManager.default.createDirectory(at: ambient, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("account-home"), withDestinationURL: ambient)
        await #expect(throws: CocoaError.self) {
            try await KestrelBridge.call(.status("openai"), executable: helper, home: home)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: ambient.path).isEmpty)
    }

    @Test func rpcIsolatesBeforeServingAndWorkerNeedsNoAccount() throws {
        let home = try makeScratchDirectory("managed-kestrel-rpc")
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.path.hasPrefix("/tmp/") ? "/private" + home.path : home.path
        let environment = [KestrelBridge.homeKey: root, "HOME": home.path, "CFFIXED_USER_HOME": home.path,
                           "HARNESS_API_KEY": "fixture", "DEEPSEEK_API_KEY": "fixture"]
        let rpc = try BoundedCommand.run([helper.path, "--kestrel-rpc"], directory: home, environment: environment,
                                         input: KestrelBridge.line(["type": "get_state", "id": "fixture"]), timeout: 10)
        #expect(rpc.status == 0)
        #expect(String(decoding: rpc.output, as: UTF8.self).contains("get_state"))
        #expect(String(decoding: rpc.errors, as: UTF8.self).contains("no API key"))
        let worker = try BoundedCommand.run([helper.path, "--internal-codemode-worker"], directory: home, environment: [:],
                                            input: Data("{\"script\":\"return 7\",\"names\":[]}\n".utf8), timeout: 10)
        #expect(worker.status == 0)
        let result = try JSONSerialization.jsonObject(with: worker.output) as? [String: Any]
        #expect(result?["output"] as? String == "7")
    }

    @Test func onlyKestrelReadersGetAdditionalKeys() {
        let args = ["--provider", "deepseek", "--model", "fixture"]
        #expect(KestrelBridge.keyProviders(arguments: ["--provider", "opencode-go"], visionModel: nil) == ["opencode-go"])
        #expect(KestrelBridge.keyProviders(arguments: args, visionModel: "pi:openai/reader") == ["deepseek"])
        #expect(KestrelBridge.keyProviders(arguments: args, visionModel: "kestrel:openai/reader") == ["deepseek", "openai-api"])
        #expect(KestrelBridge.keyProviders(arguments: args + ["--base-url", "https://example.org"],
                                           visionModel: "kestrel:openai/reader").isEmpty)
    }

    @Test func loginShellCredentialsAreNotEngineAccounts() {
        let home = URL(fileURLWithPath: "/fixture/kestrel")
        let result = KestrelBridge.isolatedEnvironment([
            "HOME": "/ambient", "CFFIXED_USER_HOME": "/ambient", "OPENAI_API_KEY": "secret", "HARNESS_API_KEY": "secret",
            "XDG_CONFIG_HOME": "/ambient", "CLOUDSDK_CONFIG": "/ambient", "GOOGLE_APPLICATION_CREDENTIALS": "/ambient", "KESTREL_ANTHROPIC_HELPER": "/ambient",
            "GOOGLE_CLOUD_PROJECT": "fixture-project", "SHEPHERD_HOST_TOOLS": "1"
        ], home: home)
        #expect(result == ["HOME": "/fixture/kestrel/account-home", "CFFIXED_USER_HOME": "/fixture/kestrel/account-home",
                           "GOOGLE_CLOUD_PROJECT": "fixture-project", "SHEPHERD_HOST_TOOLS": "1"])
    }
}
#endif
