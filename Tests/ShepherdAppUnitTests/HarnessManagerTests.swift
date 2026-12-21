import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdApp

@MainActor
struct HarnessManagerTests {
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
        #expect(state.available != nil)
        #expect(state.bytes != nil)
        #expect(state.version == nil)
        #expect(state.error == nil)
        #expect(!state.automatic)
        #expect(!state.busy)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
