import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct OrchestratorModelsTests {
    @Test func onlyLaunchChoicesAndKnownLevels() throws {
        let source = LaunchSource(engine: .antigravity, read: {
            ModelListing(models: ["google/neon-42", "google/plain", "google/unknown", "google/hidden"], defaultModel: nil,
                         withoutThinking: ["google/plain"], thinkingLevels: ["google/neon-42": ["high", "future"]],
                         names: ["google/neon-42": "Gemini Neon", "google/hidden": "Hidden"])
        }, accepts: { $0 != "google/hidden" })
        let inventory = LaunchInventory(choices: try source.probe().get())
        let page = try OrchestratorModels.page(inventory, offset: 0)
        #expect(page.contains(#"{"model":"antigravity:google/neon-42","name":"Gemini Neon","thinking":"high"}"#))
        #expect(page.contains(#""antigravity:google/plain","thinking":"off""#))
        #expect(page.contains(#""antigravity:google/unknown","thinking":"unknown""#))
        #expect(!page.contains("hidden") && !page.contains("Hidden"))
        #expect(!page.contains("future"))
    }

    @Test func emptyAndUnavailableAreDistinctAndErrorsArePrivate() async throws {
        let inventory = await LaunchSource.inventory([
            .init(engine: .antigravity, read: { ModelListing(models: [], defaultModel: nil) }),
            .init(engine: .kestrel, read: { throw OrchestratorRefusal("sensitive diagnostic") }),
            .init(engine: .claude, read: { throw LaunchInventory.Problem.disabled })
        ])
        let page = try OrchestratorModels.page(inventory, offset: 0)
        #expect(page.contains("antigravity returned no models"))
        #expect(page.contains("kestrel listing unavailable"))
        #expect(!page.contains("sensitive") && !page.contains("claude"))
    }

    @Test func stableBoundedPagesIncludeEveryID() throws {
        let choices = (0...50).map { LaunchInventory.Choice(engine: .pi, model: "vendor/m-\($0)", levels: nil) }
        let first = try OrchestratorModels.page(.init(choices: choices), offset: 0)
        let second = try OrchestratorModels.page(.init(choices: choices.reversed()), offset: 50)
        #expect(first.contains("offset 50"))
        #expect(!second.contains("offset"))
        for choice in choices {
            #expect((first + second).components(separatedBy: "\"\(choice.qualified)\"").count == 2)
        }
        let long = LaunchInventory.Choice(engine: .pi, model: "vendor/" + String(repeating: "x", count: 9_000), levels: nil)
        let inventory = LaunchInventory(choices: [long, .init(engine: .pi, model: long.model + "2", levels: nil)])
        let page = try OrchestratorModels.page(inventory, offset: 0)
        #expect(page.utf8.count < 17_000 && page.contains("offset 1"))
        #expect(throws: OrchestratorRefusal.self) { try OrchestratorModels.page(inventory, offset: Int.max) }
    }
}
