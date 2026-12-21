import Foundation
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// Opt in with the URL and verification key emitted by scripts/private_catalog.py.
struct ManagedCatalogSmokeTests {
    private let scratch = ScratchDirectories()

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_TEST_CATALOG"] != nil))
    func eachRuntimeCanRunAloneAcrossAnUpdate() async throws {
        let env = ProcessInfo.processInfo.environment
        let url = try #require(env["SHEPHERD_TEST_CATALOG"].flatMap(URL.init(string:)))
        let key = try #require(env["SHEPHERD_TEST_PUBLIC_KEY"])
        let home = try scratch.make()
        let root = home.appendingPathComponent("harnesses")
        let publicKey = try Data(contentsOf: URL(fileURLWithPath: key))
        let initialURL = url.deletingLastPathComponent().appendingPathComponent("initial.json")
        let initial = HarnessInstaller(root: root, catalog: initialURL, key: publicKey)
        let installer = HarnessInstaller(root: root, catalog: url, key: publicKey)
        let store = HarnessRuntimeStore(root: root)
        let earlier = try await initial.check()
        let catalog = try await installer.check()
        for id in ["kestrel", "pi"] {
            let first = try #require(earlier.first { $0.id == id })
            let second = try #require(catalog.first { $0.id == id })
            #expect(first.version != second.version)
            for (source, release) in [(initial, first), (installer, second)] {
                try await source.install(release)
                let runtime = try #require(store.active(id))
                #expect(runtime.lastPathComponent == release.version)
                let command = id == "pi" ? [runtime.path + "/Helpers/node", runtime.path + "/Resources/pi-engine/dist/bundle/cli.js", "--version"] : [runtime.path + "/Helpers/kestrel", KestrelEngine.argument, "--list-models"]
                let result = try BoundedCommand.run(command, directory: home, environment: ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin", "PI_CODING_AGENT_DIR": home.path + "/pi", "SHEPHERD_KESTREL_HOME": home.path + "/kestrel"], timeout: 30)
                #expect(result.status == 0)
                #expect(!result.output.isEmpty)
            }
            try await installer.rollback(id)
            #expect(store.active(id)?.lastPathComponent == first.version)
            try await installer.uninstall(id)
            #expect(store.active(id) == nil)
        }
    }
}
