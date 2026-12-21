import Foundation
import Testing
@testable import ShepherdApp

@Suite("Recent models and harnesses")
struct RecentModelsHarnessTests {
    /// Recent covers every harness; each picker shows the ones it offers.
    @Test func recentKeepsEveryHarnesssModels() throws {
        let defaults = try #require(UserDefaults(suiteName: "recent-harness-\(UUID().uuidString)"))
        RecentModels.record("kestrel:anthropic/claude-opus", thread: nil, defaults: defaults)
        RecentModels.record("anthropic/claude-opus", thread: nil, defaults: defaults)
        #expect(RecentModels.load(defaults).map(\.id) == ["anthropic/claude-opus", "kestrel:anthropic/claude-opus"])
    }

    /// What an earlier build saved (pi's only) still loads as it was.
    @Test func whatAnEarlierBuildSavedStillLoads() throws {
        let defaults = try #require(UserDefaults(suiteName: "recent-harness-\(UUID().uuidString)"))
        let saved = try JSONEncoder().encode([RecentModels.Item(id: "openai/gpt-6", at: Date(), thread: "a thread")])
        defaults.set(saved, forKey: RecentModels.key)
        #expect(RecentModels.load(defaults).map(\.id) == ["openai/gpt-6"])
        #expect(RecentModels.load(defaults).first?.thread == "a thread")
    }

    /// A pi-only picker's Recent leaves another harness's model out, even one its catalog doesn't list.
    @Test func aPiOnlyPickerLeavesAnotherHarnesssRecentOut() {
        let catalog = ModelCatalog([])
        let list = catalog.list(query: "", recent: ["kestrel:anthropic/claude-opus", "anthropic/claude-opus"], current: nil)
        #expect(list.options.map(\.id) == ["anthropic/claude-opus"])
    }
}
