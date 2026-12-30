import Testing
@testable import ShepherdRemote

/// A message another agent sent, as a client draws it: that agent's own card, never the person's message.
@Suite("Agent message presentation")
struct AgentMessagePresentationTests {
    static func message(_ body: String, sender: String = "Ada", id: String? = "thread-1") -> NativeAgentMessageContent {
        NativeAgentMessageContent(senderID: id, senderName: sender, body: body)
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
        let body = "[from: Ada, an agent, not the user. Reply with agent_send only if this asks for a reply.] run the tests"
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
        let message = Self.message("run the tests", sender: sender)
        #expect(message.displayName == name)
        #expect(message.title == "Message from \(name)")
    }

    @Test func copyTakesWhoseWordsTheyAre() {
        #expect(Self.message("run the tests").copyText == "Ada\nrun the tests")
        #expect(Self.message("", sender: "").copyText == "An agent")
    }

    @Test @MainActor func messagesOpenIndependentlyAndCloseBackToTheirClippedHeight() {
        let state = NativeAgentMessageExpansion()
        state.toggle("a"); state.toggle("b"); state.showFull("a")
        #expect(state.open == ["a", "b"] && state.full == ["a"])
        state.toggle("a")
        #expect(state.open == ["b"] && state.full.isEmpty)
    }
}
