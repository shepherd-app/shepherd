import Testing
@testable import ShepherdRemote

/// Messages other agents sent, as a client draws them: those agents' own cards, never the person's message.
@Suite("Agent message presentation")
struct AgentMessagePresentationTests {
    static func message(_ body: String, sender: String = "Ada", id: String? = "thread-1",
                        kind: NativeAgentMessageKind = .note, reference: String? = nil) -> NativeAgentMessageContent {
        NativeAgentMessageContent(senderID: id, senderName: sender, body: body, kind: kind, reference: reference)
    }

    @Test(arguments: [
        ("Fixed the **fold**.\n\nMore.", "Fixed the fold."),
        ("## What changed\n- one", "What changed"),
        ("```swift\nlet a = 1\n```", "let a = 1"),
        ("---\n\n1 file changed", "1 file changed"),
        ("", ""),
    ])
    func theRowReadsTheFirstWords(body: String, line: String) {
        #expect(Self.message(body).previewLine == line)
    }

    /// A paste of a framed message is content, never a header: the card never parses its body.
    @Test func aPastedFramingPrefixStaysContent() {
        let body = "[from: Snapshot reader] The boards endpoint needs an authorized reader."
        let message = Self.message(body)
        #expect(message.previewLine == body)
        #expect(message.blocks == [.paragraph(body)])
    }

    @Test func theBodyParsesAsMarkdown() {
        #expect(Self.message("```\nlet a = 1\n```").blocks == [.code("let a = 1", language: nil)])
    }

    @Test(arguments: [
        ("Ada", "Ada"),
        (" Ada ", "Ada"),
        ("", "An agent"),
        ("   ", "An agent"),
    ])
    func aMissingSenderStillNamesAnAgent(sender: String, name: String) {
        #expect(Self.message("run the tests", sender: sender).displayName == name)
    }

    @Test func theCardIsNamedForWhatItHolds() {
        #expect(Self.message("a", reference: "W525").title == "Message from W525, Ada")
        #expect(Self.message("a").title == "Message from Ada")
        #expect(nativeAgentMessagesTitle([Self.message("a", reference: "W525")]) == "Message from W525, Ada")
        #expect(nativeAgentMessagesTitle([Self.message("a"), Self.message("b")]) == "2 messages from other agents")
    }

    @Test func copyTakesWhoseWordsTheyAre() {
        #expect(Self.message("run the tests").copyText == "Ada\nrun the tests")
        #expect(Self.message("", sender: "").copyText == "An agent")
    }

    @Test func aClosedThreadReadsAsWhatHappenedToIt() {
        let message = Self.message("", sender: "Link checker", id: nil, kind: .gone, reference: "W522")
        #expect(message.previewLine == "Its thread closed before the summary arrived.")
        #expect(message.blocks == [.paragraph(message.shownBody)])
        #expect(message.shownBody == "The Link checker finished, but its thread was closed before the summary arrived. What is shown here is all this chat received.")
        #expect(message.copyText == "Link checker\n\(message.shownBody)")
        #expect(Self.message("", sender: "", id: nil, kind: .gone).shownBody.hasPrefix("The agent finished, but"))
    }

    @Test @MainActor func messagesOpenIndependentlyAndCloseBackToTheirClippedHeight() {
        let state = NativeAgentMessageExpansion()
        state.toggle("a"); state.toggle("b"); state.showFull("a")
        #expect(state.open == ["a", "b"] && state.full == ["a"])
        state.toggle("a")
        #expect(state.open == ["b"] && state.full.isEmpty)
    }
}
