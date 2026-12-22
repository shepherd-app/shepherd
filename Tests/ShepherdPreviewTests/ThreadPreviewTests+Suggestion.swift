import ShepherdRemote
import SwiftUI
import Testing
@testable import ShepherdApp

extension ThreadPreviewTests {
    /// SuggestB, SuggestBUsed: the suggested prompt in the empty field with Tab after it, then in the draft.
    @Test func threadSuggestedPrompt() async throws {
        var snapshot = ActivityThreads.idle
        snapshot.suggestedPrompt = "Start on slash commands"
        let fixture = ThreadFixture(snapshot)
        defer { fixture.store.stop() }
        try await Preview.render("thread-suggested-prompt", size: CGSize(width: 900, height: 620), ready: { fixture.store.composerSuggestion != nil }) {
            fixture.thread()
        }
        fixture.store.draft = "Start on slash commands"
        try await Preview.render("thread-suggested-prompt-used", size: CGSize(width: 900, height: 620), ready: { fixture.store.ready }) {
            fixture.thread()
        }
    }
}
