import Foundation
import Testing
@testable import ShepherdApp

@Suite("Recent models and harnesses")
struct RecentModelsHarnessTests {
    /// Recent is shared by every picker, and all but New thread's offer pi's models only.
    @Test func anotherHarnesssModelIsNeverRecent() throws {
        let defaults = try #require(UserDefaults(suiteName: "recent-harness-\(UUID().uuidString)"))
        RecentModels.record("kestrel:anthropic/claude-opus", thread: nil, defaults: defaults)
        #expect(RecentModels.load(defaults).isEmpty)
        // One an earlier build saved is not shown either.
        let saved = try JSONEncoder().encode([RecentModels.Item(id: "kestrel:anthropic/claude-opus", at: Date(), thread: nil)])
        defaults.set(saved, forKey: RecentModels.key)
        #expect(RecentModels.load(defaults).isEmpty)
        RecentModels.record("anthropic/claude-opus", thread: nil, defaults: defaults)
        #expect(RecentModels.load(defaults).map(\.id) == ["anthropic/claude-opus"])
    }
}
