import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdApp

@MainActor
struct HarnessManagerTests {
    @Test func antigravityIsOfferedWithoutAskingGoogleUntilTheClick() throws {
        let root = try ScratchDirectories().make().appendingPathComponent("harnesses")
        let defaults = try #require(UserDefaults(suiteName: "antigravity-manager-\(UUID())"))
        func manager() -> HarnessManager {
            HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: defaults) { _, _ in
                Issue.record("Checking local availability should not enable a harness")
            }
        }
        let fresh = manager()
        fresh.refresh()
        #expect(fresh.manages("antigravity") && fresh.canInstall("antigravity"))
        #expect(fresh.state("antigravity") == HarnessInstallState(automatic: false))
        #expect(fresh.state("antigravity").detail(for: "antigravity") == "Download the latest release directly from Google")
        #expect(!FileManager.default.fileExists(atPath: root.path))

        for version in ["1.6.2", "1.6.3"] {
            let tree = root.appendingPathComponent("antigravity/versions/\(version)")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: tree.appendingPathComponent("agy"))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tree.appendingPathComponent("agy").path)
        }
        let pointer = root.appendingPathComponent("antigravity/current.json")
        try Data(#"{"active":"1.6.3","previous":"1.6.2"}"#.utf8).write(to: pointer)
        let installed = manager()
        #expect(installed.state("antigravity") == HarnessInstallState(version: "1.6.3", previous: "1.6.2", automatic: false))
        installed.setAutomatic(true, for: "antigravity")
        #expect(!installed.state("antigravity").automatic, "an update stays a click")
    }

    @Test(arguments: [true, false])
    func claudeIsOfferedWithoutPrivateCatalogOrAutomaticDownloads(claudeOnly: Bool) throws {
        let scratch = ScratchDirectories()
        let root = try scratch.make().appendingPathComponent("harnesses")
        let defaults = try #require(UserDefaults(suiteName: "claude-manager-\(UUID())"))
        let manager = HarnessManager(root: root, catalog: nil, key: nil, defaults: defaults, claudeOnly: claudeOnly) { _, _ in
            Issue.record("Checking local availability should not enable a harness")
        }
        manager.refresh()
        #expect((manager.state("pi").error == nil) == claudeOnly)
        let state = manager.state("claude")
        // Nothing asks Anthropic before an install: the version comes from the click.
        #expect(manager.canInstall("claude"))
        #expect(state.detail(for: "claude") == "Download the latest release directly from Anthropic")
        #expect(state.available == nil)
        #expect(state.version == nil)
        #expect(state.error == nil)
        #expect(!state.automatic)
        #expect(!state.busy)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
