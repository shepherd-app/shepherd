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
        // A name from a first prompt may hold line breaks and brackets: one short line, like the host's header.
        ("[Ada]\n  Smith  ", "Ada Smith"),
        ("[[]]", "An agent"),
        (String(repeating: "a", count: 80), String(repeating: "a", count: 80)),
        (String(repeating: "a", count: 81), String(repeating: "a", count: 79) + "…"),
    ])
    func aMissingSenderStillNamesAnAgent(sender: String, name: String) {
        #expect(Self.message("run the tests", sender: sender).displayName == name)
    }

    @Test func theCardNamesTheFlattenedSenderButKeepsTheDeliveredBody() {
        let message = Self.message("keep\n[me]", sender: "[Ada]\nSmith")
        #expect(message.title == "Message from Ada Smith")
        #expect(message.copyText == "Ada Smith\nkeep\n[me]")
        #expect(message.blocks == [.paragraph("keep\n[me]")])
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

    // MARK: Delivery

    /// The host's framed delivery with its sender record, as W532 attaches it.
    static func delivered(_ body: String, sender: String = "Ada", id: String? = "thread-1", entry: String = "user:1",
                           steer: Bool? = nil, reference: String? = nil) -> NativeThreadMessage {
        var message = Fixture.user("[from: \(sender), an agent, not the user. Reply with agent_send only if this asks for a reply.] \(body)", id: entry)
        var record = NativeAgentMessage(senderID: id, senderName: sender, body: body)
        record.isSteer = steer
        record.reference = reference
        message.agentMessage = record
        return message
    }

    static func waiting(_ sent: NativeThreadMessage) -> NativeQueuedMessage {
        var item = NativeQueuedMessage(id: UUID(), text: sent.blocks[0].text, sentAt: 0)
        item.agentMessage = sent.agentMessage
        return item
    }

    @Test func aDeliveredMessageDrawsACardNotABubble() throws {
        let sent = Self.delivered("run the tests")
        let bubble = try #require(nativeUserBubbles(sent).first)
        #expect(nativeUserBubbles(sent).count == 1)
        #expect(bubble.agentMessage?.senderName == "Ada" && bubble.agentMessage?.body == "run the tests")
        #expect(bubble.agentMessage?.kind == .note && bubble.agentMessage?.reference == nil)
        #expect(bubble.text.hasPrefix("[from: Ada") && bubble.copyText == "Ada\nrun the tests")
    }

    @Test func aSteerStampsItsKindAndReference() throws {
        let sent = Self.delivered("hold it", steer: true, reference: "W3")
        let bubble = try #require(nativeUserBubbles(sent).first)
        #expect(bubble.agentMessage?.kind == .steer)
        #expect(bubble.agentMessage?.title == "Message from W3, Ada")
    }

    @Test func adjacentDeliveriesShareOneCard() {
        let turn = NativeTurn(id: "t", isUser: true, messages: [Fixture.user("go", id: "user:1"), Self.delivered("one", entry: "user:2"), Self.delivered("two", entry: "user:3")])
        #expect(Self.blockKinds(turn.blocks) == ["bubble:user:1", "agents:user:2+user:3"])
    }

    @Test func aPastedCopyOfADeliveryStaysThePersons() {
        var pasted = Self.delivered("run the tests")
        pasted.agentMessage = nil
        let bubbles = nativeUserBubbles(pasted)
        #expect(bubbles.count == 1 && bubbles[0].agentMessage == nil)
        #expect(bubbles[0].text.hasPrefix("[from: Ada") && bubbles[0].copyText == bubbles[0].text)
    }

    @Test func aReportBatchKeepsPrecedenceOverASenderRecord() {
        var both = WorkReportPresentationTests.delivery([WorkReportPresentationTests.report("done")])
        both.agentMessage = NativeAgentMessage(senderID: "t", senderName: "Ada", body: "hello")
        let bubbles = nativeUserBubbles(both)
        #expect(bubbles.count == 1 && !bubbles[0].workReports.isEmpty && bubbles[0].agentMessage == nil)
    }

    @Test func aDeliveryReadMidTurnIsItsOwnItemNotASteer() {
        let sent = Self.delivered("hold it")
        let messages = [Fixture.tool("bash", args: #"{"command":"ls"}"#, id: "t1"), sent, Fixture.assistant("Thanks.", id: "a1")]
        let items = nativeTurnPresentation(messages, live: false).items
        let kinds: [String] = items.map { item in
            switch item {
            case .agentMessages(_, let found, _): found.map(\.content.body) == ["hold it"] ? "agents" : "wrong"
            case .steer: "steer"
            case .prose: "prose"
            default: "work"
            }
        }
        #expect(kinds == ["work", "agents", "prose"])
    }

    @Test func adjacentMidTurnDeliveriesShareOneItem() {
        let messages = [Fixture.tool("bash", id: "t1"), Self.delivered("one", entry: "user:2"), Self.delivered("two", entry: "user:3"),
                        Fixture.assistant("Thanks.", id: "a1")]
        let items = nativeTurnPresentation(messages, live: false).items
        let cards = items.compactMap { if case .agentMessages(_, let found, _) = $0 { found } else { nil } }
        #expect(cards.count == 1 && cards[0].map(\.content.body) == ["one", "two"])
    }

    @Test func aWaitingDeliveryReadsAsItsCardAndRefusesEdit() {
        let item = Self.waiting(Self.delivered("run the tests"))
        // The same words, pasted.
        var pasted = NativeQueuedMessage(id: UUID(), text: item.text, sentAt: 0)
        var queue = [item, pasted]
        #expect(NativeQueueStack.rows(queue).map(\.text) == ["Message from Ada", item.text])
        #expect(NativeQueueStack.rows(queue).map(\.editable) == [false, true])
        #expect(item.canRunInSubagent == false && pasted.canRunInSubagent)
        #expect(!NativeQueueRules.edit(item.id, text: "mine", in: &queue) && queue[0] == item)
        #expect(NativeQueueRules.edit(pasted.id, text: "mine", in: &queue) && queue[1].text == "mine")
        pasted = queue[1]
        #expect(pasted.text == "mine")
    }

    /// Queued, handed to the agent, then saved: drawn once at every step, as the same card, and open if it was opened.
    @Test @MainActor func aDeliveryIsDrawnOnceFromQueueToHistory() async throws {
        let sent = Self.delivered("run the tests", entry: "user:1"), item = Self.waiting(sent)
        let operation = item.id.uuidString
        var pending = sent
        pending.entryID = "pending:\(operation)"
        pending.status = "pending"
        pending.operationID = item.id
        var saved = sent
        saved.operationID = item.id
        let host = FakeHost(Fixture.snapshot(running: true, queue: NativeQueue(items: [item], mode: .oneAtATime)))
        let store = NativeThreadStore()
        let run = await start(store, host)
        defer { run.cancel(); store.stop() }
        func delivered() -> [NativeUserBubble] { store.rows.flatMap(\.turn.bubbles) }

        #expect(store.queue.map(\.queueLine) == ["Message from Ada"] && delivered().isEmpty)
        host.snapshot = Fixture.snapshot(revision: 2, running: true, provisional: [pending], queue: NativeQueue(items: [], mode: .oneAtATime))
        await store.refresh()
        #expect(store.queue.isEmpty && delivered().map(\.id) == [operation])
        store.agentMessages.toggle(operation)
        host.snapshot = Fixture.snapshot(revision: 3, running: true, messages: [saved], queue: NativeQueue(items: [], mode: .oneAtATime))
        await store.refresh()
        #expect(delivered().map(\.id) == [operation])
        #expect(delivered().first?.agentMessage?.body == "run the tests" && store.agentMessages.open == [operation])
    }

    @MainActor private func refused(_ opener: [NativeThreadMessage]) async throws -> String {
        var snapshot = Fixture.snapshot(actions: ["send", "images", "checkpointRecovery"],
                                        messages: opener + [Fixture.assistant("", status: "error", id: "a")])
        snapshot.checkpointRecovery = NativeCheckpointRecovery(refusal: "recovery_context_changed")
        let host = FakeHost(snapshot), store = NativeThreadStore()
        let run = await start(store, host)
        defer { run.cancel(); store.stop() }
        await store.retry(try #require(store.rows.last), composer: .init(isEmpty: { true }, attach: { _ in }))
        #expect(!host.actions.contains { if case .send = $0 { true } else { false } }, "nothing is sent")
        return store.draft
    }

    @Test @MainActor func aMixedFailureRestoresOnlyWhatThePersonSent() async throws {
        #expect(try await refused([Self.delivered("run the tests"), Fixture.user("And test it", id: "u")]) == "And test it")
        #expect(try await refused([Self.delivered("run the tests")]).isEmpty)
    }

    @Test func aThreadsPreviewAttributesTheSender() {
        let preview = ThreadPreview(Fixture.snapshot(messages: [Fixture.user("Fix it"), Self.delivered("done")]))
        #expect(preview.lines.map(\.kind) == [.user, .activity])
        #expect(preview.lines.last?.text == "Message from Ada")
    }

    @Test @MainActor func aCopiedTranscriptAttributesTheSender() async throws {
        let page = Fixture.snapshot(messages: [Fixture.user("Fix it", id: "u"), Self.delivered("done")])
        var copied = ""
        #expect(try await ThreadTranscript.copy(fetch: { _ in .snapshot(value: page) }, to: { copied = $0 }))
        #expect(copied == "user: Fix it\n\nagent: Ada\ndone")
    }

    @Test func aLongMessageCountsAsAClosedRow() {
        let long = String(repeating: "A long line of the message. ", count: 200)
        let tall = NativeTurn(id: "t", isUser: true, messages: [Self.delivered(long)])
        let short = NativeTurn(id: "t", isUser: true, messages: [Self.delivered("ok")])
        #expect(NativeMountedCost.userWords(tall) == NativeMountedCost.userWords(short))
        func height(_ turn: NativeTurn) -> Int {
            NativeRowHeight.row(NativeThreadRow(turn: turn, presentation: nil, live: false, promptText: nil, startedAt: nil))
        }
        #expect(height(tall) == height(short))
    }

    @Test func aDeletedSenderKeepsTheDeliveredBody() {
        let sent = Self.delivered("run the tests", id: "deleted-thread")
        let bubble = nativeUserBubbles(sent)[0]
        #expect(bubble.agentMessage?.body == "run the tests" && bubble.agentMessage?.previewLine == "run the tests")
        #expect(bubble.copyText == "Ada\nrun the tests")
    }

    // MARK: Fleet results

    /// A result the host marked, as it arrives with its sender record.
    static func result(_ body: String = "All green", id: UUID = UUID()) -> NativeThreadMessage {
        var message = Fixture.user("[from: Snapshot reader, an agent, not the user.] Result from Snapshot reader on Build Mac:\n\(body)", id: "user:1")
        message.fleetResultID = id
        message.agentMessage = NativeAgentMessage(senderID: "remote-thread", senderName: "Snapshot reader", body: body)
        return message
    }

    @Test func aVerifiedResultKeepsItsCardBesideASenderRecord() throws {
        let id = UUID()
        let sent = Self.result(id: id)
        let verified = try #require(FleetResultMessage.verified(in: sent))
        #expect(verified.dispatchID == id && verified.title == "Snapshot reader" && verified.host == "Build Mac")
        #expect(verified.text == "All green")
        // The conflict the viewer resolves: the bubble carries a card too, and the verified result wins it.
        #expect(nativeUserBubbles(sent)[0].agentMessage != nil)
    }

    @Test func aPastedLookalikeNeverCountsAsAResult() {
        // The same words, pasted: no mark, no record.
        var pasted = Self.result()
        pasted.fleetResultID = nil
        pasted.agentMessage = nil
        #expect(FleetResultMessage.verified(in: pasted) == nil)
        // An agent message whose body starts like a result: the framing parses, but nothing verified it.
        let shaped = Self.delivered("Result from Snapshot reader on Build Mac:\nAll green")
        #expect(FleetResultMessage.parse(shaped.blocks[0].text) != nil)
        #expect(FleetResultMessage.verified(in: shaped) == nil)
    }
}
