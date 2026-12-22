import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Suggested prompts from a finished turn to the snapshot every client reads, with the model's reply stood in for.
@Suite("Prompt suggestions on the host", .integrationTimeLimit)
struct PromptSuggestionServerTests {
    @Test func aFinishedTurnOffersOnePromptUntilTheNextStartsAndTheSwitchTakesItAway() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let asked = Asked()
        host.server.promptSuggester = { await asked.answer($0) }
        host.server.setPromptSuggestions(true, model: "")
        let pi = try await PiAgent.launch(on: host)
        let ready = try await pi.snapshot("the thread to load") { $0.commands != nil }
        #expect(ready.suggestedPrompt == nil, "a thread that has run no turn here offers none")

        _ = try await pi.send("tools:0 add refund events", from: ready)
        let first = try await pi.snapshot("the first suggestion") { $0.suggestedPrompt != nil }
        #expect(first.suggestedPrompt == "Suggestion 1" && !first.running)
        #expect(await asked.prompts.last?.contains("add refund events") == true)

        _ = try await pi.send("tools:1 held", from: first)
        let running = try await pi.snapshot("the next turn to run") { $0.running }
        #expect(running.suggestedPrompt == nil, "a new turn drops it")
        #expect(await asked.prompts.count == 1, "one ask per turn")
        pi.finishTool(1)
        let second = try await pi.snapshot("the second suggestion") { $0.suggestedPrompt == "Suggestion 2" }

        host.server.setPromptSuggestions(false, model: "")
        let off = try await pi.snapshot("off to take it away") { $0.suggestedPrompt == nil }
        #expect(off.revision > second.revision)
        let operation = UUID()
        _ = try await pi.send("tools:0 more", operationID: operation, from: off)
        _ = try await pi.snapshot("the last turn to finish") { s in !s.running && s.messages.contains { $0.operationID == operation } }
        #expect(await asked.prompts.count == 2, "off asks no model")
    }

    actor Asked {
        var prompts: [String] = []
        func answer(_ prompt: String) -> String? {
            prompts.append(prompt)
            return "Suggestion \(prompts.count)"
        }
    }
}
