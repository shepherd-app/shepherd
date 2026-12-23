import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdApp

@MainActor
struct HarnessManagerTests {
    @Test(arguments: [("antigravity", "Google", "agy", "1.6.2", "1.6.3"), ("codex", "OpenAI", "bin/codex", "0.154.0", "0.155.0")])
    func aMakersHarnessIsOfferedWithoutAskingItUntilTheClick(id: String, maker: String, program: String, old: String, new: String) throws {
        let root = try ScratchDirectories().make().appendingPathComponent("harnesses")
        let defaults = try #require(UserDefaults(suiteName: "\(id)-manager-\(UUID())"))
        func manager() -> HarnessManager {
            HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: defaults) { _, _ in
                Issue.record("Checking local availability should not enable a harness")
            }
        }
        let fresh = manager()
        fresh.refresh()
        #expect(fresh.manages(id) && fresh.canInstall(id))
        #expect(fresh.state(id) == HarnessInstallState(automatic: false))
        #expect(fresh.state(id).detail(for: id) == "Download the latest release directly from \(maker)")
        #expect(!FileManager.default.fileExists(atPath: root.path))

        for version in [old, new] {
            let binary = root.appendingPathComponent("\(id)/versions/\(version)/\(program)")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }
        let pointer = root.appendingPathComponent("\(id)/current.json")
        try Data(#"{"active":"\#(new)","previous":"\#(old)"}"#.utf8).write(to: pointer)
        let installed = manager()
        #expect(installed.state(id) == HarnessInstallState(version: new, previous: old, automatic: false))
        installed.setAutomatic(true, for: id)
        #expect(!installed.state(id).automatic, "an update stays a click")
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
