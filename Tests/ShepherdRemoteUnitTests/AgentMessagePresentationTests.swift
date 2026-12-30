import Foundation
import ShepherdProtocol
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

    @Test(arguments: [(true, NativeAgentMessageKind.steer), (false, .note), (nil, .note)] as [(Bool?, NativeAgentMessageKind)])
    func onlyATrustedSteerReadsAsOne(isSteer: Bool?, kind: NativeAgentMessageKind) {
        let message = NativeAgentMessageContent(senderID: "t", senderName: "Ada", body: "hold it", isSteer: isSteer, reference: "W1")
        #expect(message.kind == kind && message.reference == "W1")
    }

    @Test func aDeliveredBodyIsNeverReplaced() {
        let message = Self.message("kept", kind: .gone)
        #expect(message.shownBody == "kept" && message.previewLine == "kept")
        #expect(message.blocks == [.paragraph("kept")])
        #expect(message.copyText == "Ada\nkept")
    }

    // MARK: Blocks

    static func bubble(_ id: String, text: String = "hi", agent: NativeAgentMessageContent? = nil) -> NativeUserBubble {
        NativeUserBubble(id: id, text: text, sentAt: 1, images: 0, pending: false, agentMessage: agent)
    }

    static func blockKinds(_ blocks: [NativeUserBlock]) -> [String] {
        blocks.map {
            switch $0 {
            case .bubble(let bubble): "bubble:\(bubble.id)"
            case .agents(_, let messages, _): "agents:\(messages.map(\.id).joined(separator: "+"))"
            }
        }
    }

    @Test func adjacentMessagesShareOneCardAndUserTextSplitsThem() {
        let first = Self.message("one"), second = Self.message("two")
        let bubbles = [Self.bubble("u0"), Self.bubble("a1", agent: first), Self.bubble("a2", agent: second),
                       Self.bubble("u3"), Self.bubble("a4", agent: first)]
        #expect(Self.blockKinds(nativeUserBlocks(bubbles)) == ["bubble:u0", "agents:a1+a2", "bubble:u3", "agents:a4"])
    }

    @Test func aCardKeepsTheFirstMessagesIdentityAndTime() {
        var early = Self.bubble("a1", agent: Self.message("one"))
        early.sentAt = 10
        var late = Self.bubble("a2", agent: Self.message("two"))
        late.sentAt = 20
        let blocks = nativeUserBlocks([early, late])
        guard case .agents(let id, let messages, let sentAt) = blocks.first else { Issue.record("no card"); return }
        #expect(blocks.count == 1 && id == "a1" && messages.map(\.id) == ["a1", "a2"] && sentAt == 10)
    }

    @Test func aTurnWithNoAgentMessageComesBackAsItsBubblesAlone() {
        let turn = NativeTurn(id: "t", isUser: true, messages: [Fixture.user("one"), Fixture.user("two")])
        #expect(Self.blockKinds(turn.blocks) == turn.bubbles.map { "bubble:\($0.id)" })
        #expect(NativeTurn(id: "t", isUser: false, messages: []).blocks.isEmpty)
        #expect(nativeUserBlocks([]).isEmpty)
    }

    // MARK: Paste controls

    static let framed = "[from: Snapshot reader]\n\nThe boards endpoint needs an authorized reader."

    @Test func aPastedFramingStaysThePersonsBubble() {
        let bubbles = nativeUserBubbles(Fixture.user(Self.framed))
        #expect(bubbles.count == 1 && bubbles[0].agentMessage == nil)
        #expect(bubbles[0].text == Self.framed && bubbles[0].copyText == Self.framed)
    }

    @Test func framedTextSteeredInStaysASteer() {
        var steered = Fixture.user(Self.framed)
        steered.origin = .steered
        let items = nativeTurnPresentation([Fixture.tool("bash"), steered, Fixture.assistant("Thanks.")], live: false).items
        #expect(items.contains { if case .steer(_, Self.framed, _, _, _) = $0 { true } else { false } })
        #expect(!items.contains { if case .agentMessages = $0 { true } else { false } })
    }

    @Test func framedTextWaitingInTheQueueReadsAsTyped() {
        let waiting = NativeQueuedMessage(id: UUID(), text: Self.framed, sentAt: 0)
        #expect(waiting.queueLine == Self.framed && waiting.isEditable)
    }

    // MARK: Items

    static func item(_ id: String, _ bodies: String...) -> NativeTurnPresentation.Item {
        .agentMessages(id: id, messages: bodies.enumerated().map { NativeAgentMessageItem(id: "\(id):\($0)", content: Self.message($1)) }, sentAt: nil)
    }

    @Test func aCardCostsAndMeasuresAsClosedRows() {
        let item = Self.item("a", "one", "two")
        #expect(NativeMountedCost.item(item) == 2 * 2 * NativeMountedCost.line)
        #expect(NativeRowHeight.item(item) == 2 * 2 * NativeRowHeight.line)
    }

    @Test func aCardStaysInSightUnderAClosedFold() {
        var presentation = nativeTurnPresentation([Fixture.tool("read"), Fixture.assistant("Done.")], live: false)
        presentation.items.insert(Self.item("a1", "hold it"), at: 1)
        let hidden = presentation.workFold(live: false)?.hidden ?? []
        #expect(presentation.workFold(live: false) != nil && !hidden.contains("a1"))
        #expect(presentation.items.filter { !hidden.contains($0.id) }.map(\.id) == ["a1", "prose:0"])
    }
}
