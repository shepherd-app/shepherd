import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// When an empty composer offers the host's suggested prompt.
@Suite("Composer suggestion", .timeLimit(.minutes(1)))
@MainActor
struct ComposerSuggestionTests {
    typealias F = Fixture

    private func snapshot(_ suggestion: String?, revision: UInt64 = 1, running: Bool = false, queue: NativeQueue? = nil) -> NativeThreadSnapshot {
        var value = F.snapshot(revision: revision, running: running, actions: NativeThreadStoreQueueTests.actions,
                               messages: [F.assistant("done", id: "a")], queue: queue)
        value.suggestedPrompt = suggestion
        return value
    }

    @Test func itShowsOnlyWhileTheComposerIsEmptyAndTheThreadRests() async {
        let host = FakeHost(snapshot("Run the tests")), store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        #expect(store.composerSuggestion == "Run the tests")
        store.draft = "R"
        #expect(store.composerSuggestion == nil && store.suggestedPrompt == "Run the tests")
        store.draft = " "
        #expect(store.composerSuggestion == nil)
        store.draft = ""
        #expect(store.composerSuggestion == "Run the tests", "clearing the field brings it back")

        host.snapshot = snapshot("Run the tests", revision: 2, queue: NativeQueue(items: [NativeThreadStoreQueueTests.a], mode: .all, paused: true))
        await store.refresh()
        #expect(store.composerSuggestion == nil, "a waiting message comes first")
        host.snapshot = snapshot("Run the tests", revision: 3, running: true)
        await store.refresh()
        #expect(store.composerSuggestion == nil)
    }

    /// The composer empties at once on Send, before the host says the turn started.
    @Test func aSentMessageRetiresItUntilTheHostSuggestsAgain() async {
        let host = FakeHost(snapshot("Run the tests")), store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        host.action = { request in
            guard case .send(_, _, let op, _, _, _, _, _, _) = request else { return .failure(code: "x", message: "x") }
            return .accepted(operationID: op)
        }
        store.draft = "Run the tests"
        await store.send()
        #expect(store.draft.isEmpty && store.composerSuggestion == nil, "the stale one never comes back")
        host.snapshot = snapshot("Run the tests", revision: 2)
        await store.refresh()
        #expect(store.composerSuggestion == nil)
        host.snapshot = snapshot("Commit this", revision: 3)
        await store.refresh()
        #expect(store.suggestedPrompt == "Commit this")
    }
}
