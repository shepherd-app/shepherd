import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// What dispatched threads sent back, as a client draws it: their own cards, never the person's message.
@Suite("Work report presentation")
struct WorkReportPresentationTests {
    static func report(_ body: String, work: Int = 14, title: String = "Fix folding", status: OrchestratorUpdate.Kind = .finished,
                       clipped: String? = nil) -> NativeWorkReport {
        NativeWorkReport(work: work, title: title, status: status, body: body, threadID: nil, pullRequestNumber: nil, clippedSummary: clipped)
    }

    /// The host's prompt around the reports, with the batch that marks them.
    static func delivery(_ reports: [NativeWorkReport], id: String = "d1") -> NativeThreadMessage {
        var text = "[Shepherd: news of your dispatched work.]"
        let placed = reports.map { report in
            text += "\n\n\(report.workLabel) reported:\n"
            let offset = text.utf8.count
            text += report.body
            return (offset: offset, report: report)
        }
        var message = Fixture.user(text, id: id)
        message.workReportBatch = NativeWorkReportBatch(prompt: text, reports: placed)
        return message
    }

    @Test(arguments: [
        ("Fixed the **fold**.\n\nMore.", "Fixed the fold."),
        ("## What changed\n- one", "What changed"),
        ("```swift\nlet a = 1\n```", "let a = 1"),
        ("---\n\n1 file changed", "1 file changed"),
        ("", ""),
    ])
    func theRowReadsTheFirstWords(body: String, line: String) {
        #expect(Self.report(body).previewLine == line)
    }

    @Test func aClippedReportPreviewsItsOriginalStartAndSaysSo() {
        let report = Self.report("the end of it", clipped: "Rebuilt the parser")
        #expect(report.previewLine == "Rebuilt the parser")
        #expect(report.blocks == [.paragraph("…the end of it")])
        #expect(report.clippedNote(threadIsOpen: true) == "This report was long, so its beginning was left out. The thread has all of it.")
        #expect(report.clippedNote(threadIsOpen: false) == "This report was long, so its beginning was left out.")
        #expect(Self.report("whole").clippedNote(threadIsOpen: true) == nil)
    }

    /// Cut inside a fence, the closing fence would otherwise open one and turn the words after it into code.
    @Test func aReportCutInsideAFenceKeepsItsWordsAsWords() {
        let blocks = Self.report("let b = 2\n```\nAll tests pass.", clipped: "Start").blocks
        #expect(blocks == [.code("…let b = 2", language: nil), .paragraph("All tests pass.")])
    }

    @Test func aReportCutBeforeAListStillShowsItWasCut() {
        #expect(Self.report("- one", clipped: "Start").blocks.first == .paragraph("…"))
    }

    @Test func theCardIsNamedForWhatItHolds() {
        #expect(nativeWorkReportsTitle([Self.report("a")]) == "Report from W14, Fix folding")
        #expect(nativeWorkReportsTitle([Self.report("a"), Self.report("b", work: 15)]) == "2 threads reported back")
    }

    @Test func copyTakesTheReportsWithoutTheHostsFraming() throws {
        let sent = try #require(nativeUserBubbles(Self.delivery([Self.report("one"), Self.report("two", work: 15, title: "Docs")])).first)
        #expect(sent.copyText == "W14 Fix folding\none\n\nW15 Docs\ntwo")
        #expect(try #require(nativeUserBubbles(Fixture.user("hello")).first).copyText == "hello")
    }

    @Test @MainActor func reportsOpenIndependentlyAndCloseBackToTheirClippedHeight() {
        let state = NativeWorkReportExpansion(), a = UUID(), b = UUID()
        state.toggle(a); state.toggle(b); state.showFull(a)
        #expect(state.open == [a, b] && state.full == [a])
        state.toggle(a)
        #expect(state.open == [b] && state.full.isEmpty)
    }

    /// Read mid-turn, a delivery is its cards where the agent read it, and stays in sight when the work folds.
    @Test func aDeliveryReadMidTurnIsNotASteer() {
        let reports = [Self.report("done")]
        let messages = [Fixture.tool("bash", args: #"{"command":"ls"}"#, id: "t1"), Self.delivery(reports), Fixture.assistant("Thanks.", id: "a1")]
        let items = nativeTurnPresentation(messages, live: false).items
        let kinds: [String] = items.map { item in
            switch item {
            case .workReports(_, let found, _): found == reports ? "reports" : "wrong"
            case .steer: "steer"
            case .prose: "prose"
            default: "work"
            }
        }
        #expect(kinds == ["work", "reports", "prose"])
    }

    @Test func aPastedCopyStaysTheirMessage() {
        var pasted = Self.delivery([Self.report("done")])
        pasted.workReportBatch = nil
        let bubbles = nativeUserBubbles(pasted)
        #expect(bubbles.count == 1 && bubbles[0].workReports.isEmpty && bubbles[0].copyText.hasPrefix("[Shepherd:"))
    }

    /// A long report is a closed row until pressed: its words must not size it, or the thread lands in the wrong place.
    @Test func aLongReportCountsAsAClosedRow() {
        let long = String(repeating: "A long line of the report. ", count: 200)
        let user = NativeTurn(id: "t", isUser: true, messages: [Self.delivery([Self.report(long)])]), short = NativeTurn(id: "t", isUser: true, messages: [Self.delivery([Self.report("ok")])])
        #expect(NativeMountedCost.userWords(user) == NativeMountedCost.userWords(short))
    }

    @Test func aThreadsPreviewAttributesTheReports() {
        let preview = ThreadPreview(Fixture.snapshot(messages: [Fixture.user("Fix it"), Self.delivery([Self.report("done")])]))
        #expect(preview.lines.map(\.kind) == [.user, .activity])
        #expect(preview.lines.last?.text == "Report from W14, Fix folding")
    }

    @Test @MainActor func aCopiedTranscriptAttributesTheReports() async throws {
        let page = Fixture.snapshot(messages: [Fixture.user("Fix it", id: "u"), Self.delivery([Self.report("done")])])
        var copied = ""
        #expect(try await ThreadTranscript.copy(fetch: { _ in .snapshot(value: page) }, to: { copied = $0 }))
        #expect(copied == "user: Fix it\n\nreports: W14 Fix folding\ndone")
    }

    /// A delivery waiting behind other messages is still not the person's; words the batch does not prove are.
    @Test func aWaitingDeliveryReadsAsItsReports() {
        let sent = Self.delivery([Self.report("done"), Self.report("ok", work: 15)])
        var waiting = NativeQueuedMessage(id: UUID(), text: sent.blocks[0].text, sentAt: 0)
        waiting.workReportBatch = sent.workReportBatch
        #expect(NativeQueueStack.rows([waiting]).map(\.text) == ["2 threads reported back"])
        waiting.text += " and mine"
        #expect(NativeQueueStack.rows([waiting]).map(\.text) == [waiting.text])
    }

    static func waiting(_ sent: NativeThreadMessage) -> NativeQueuedMessage {
        var item = NativeQueuedMessage(id: UUID(), text: sent.blocks[0].text, sentAt: 0)
        item.workReportBatch = sent.workReportBatch
        return item
    }

    /// Its text is the host's framing: no client offers to edit it, and an edit asked for anyway changes nothing.
    @Test func aWaitingDeliveryIsReadOnlyAndAPersonsMessageIsNot() {
        let item = Self.waiting(Self.delivery([Self.report("done")]))
        // The same words, pasted.
        let pasted = NativeQueuedMessage(id: UUID(), text: item.text, sentAt: 0)
        var queue = [item, pasted]
        #expect(NativeQueueStack.rows(queue).map(\.editable) == [false, true])
        #expect(!NativeQueueRules.edit(item.id, text: "mine", in: &queue) && queue[0] == item)
        #expect(NativeQueueRules.edit(pasted.id, text: "mine", in: &queue) && queue[1].text == "mine")
    }

    /// Steered in, reports stay in the turn that read them; delivered at its end, they open the next one.
    @Test(arguments: [(true, 2), (false, 4)])
    func aSteeredDeliveryDoesNotSplitTheTurn(steered: Bool, turns: Int) {
        var sent = Self.delivery([Self.report("done")])
        if steered { sent.origin = .steered }
        let messages = [Fixture.user("Look"), Fixture.tool("bash", args: #"{"command":"ls"}"#, id: "t1"), sent, Fixture.assistant("Thanks.", id: "a1")]
        #expect(nativeTurns(messages).count == turns)
    }

    // MARK: A refused Continue

    /// A turn the person and the threads opened together, whose reply failed and can't be continued.
    @MainActor private func refused(_ opener: [NativeThreadMessage], during: [NativeThreadMessage] = [], images: [String: Data] = [:],
                                    attached: Bool = false) async throws -> (draft: String, images: [NativeImage], notice: String) {
        var snapshot = Fixture.snapshot(actions: ["send", "images", "checkpointRecovery"],
                                        messages: opener + during + [Fixture.assistant("", status: "error", id: "a")])
        snapshot.checkpointRecovery = NativeCheckpointRecovery(refusal: "recovery_context_changed")
        let host = FakeHost(snapshot), store = NativeThreadStore()
        host.action = { request in
            guard case .image(_, let id, let offset) = request, let data = images[id] else { return .failure(code: NativeImageCode.unknown, message: "gone") }
            return .imageChunk(value: NativeImageChunk(imageID: id, mimeType: "image/png", totalBytes: data.count, offset: offset, data: data))
        }
        let run = await start(store, host)
        defer { run.cancel(); store.stop() }
        var restored: [NativeImage] = []
        await store.retry(try #require(store.rows.last), composer: .init(isEmpty: { !attached }, attach: { restored += $0 }))
        #expect(!host.actions.contains { if case .send = $0 { true } else { false } }, "nothing is sent")
        return (store.draft, restored, store.notice ?? "")
    }

    private static func picture(_ id: String) -> NativeThreadBlock {
        NativeThreadBlock(kind: .unsupportedImage, text: "[Image]", imageID: id, mimeType: "image/png")
    }

    @Test @MainActor func aMixedFailureRestoresOnlyWhatThePersonSent() async throws {
        let png = NativeThreadImagesTests.image(side: 8)
        var words = Fixture.user("Compare it with this.", id: "u")
        words.blocks.append(Self.picture("shot"))
        var command = Fixture.user("Expanded template", id: "c")
        command.typedCommand = "/check now"
        let sent = [Self.delivery([Self.report("done")]), words, command]
        let result = try await refused(sent, images: ["shot": png])
        #expect(result.draft == "Compare it with this.\n/check now")
        #expect(result.images.map(\.data) == [png] && result.images.first?.mimeType == "image/png")
        #expect(result.notice.hasSuffix("Your message is back in the composer to send again."))
        // An image the host no longer has is said, not dropped quietly.
        let gone = try await refused(sent)
        #expect(gone.images.isEmpty && gone.notice.hasSuffix("Attach its image again."))
        // Never over what the composer holds.
        let busy = try await refused(sent, images: ["shot": png], attached: true)
        #expect(busy.draft.isEmpty && busy.images.isEmpty)
    }

    @Test @MainActor func aFailureThatReportsOpenedRestoresOnlyAPersonsSteer() async throws {
        let reports = Self.delivery([Self.report("done")])
        #expect(try await refused([reports]).draft.isEmpty)
        var steer = Fixture.user("Use the second one", id: "s")
        steer.origin = .steered
        #expect(try await refused([reports], during: [steer]).draft == "Use the second one")
    }

    @Test func anUndoneDeleteIsStillTheReports() {
        let item = Self.waiting(Self.delivery([Self.report("done")]))
        var queue = [item]
        let removed = NativeQueueRules.remove([item.id], from: &queue)
        NativeQueueRules.insert(removed.map(\.item), atQueuedIndex: 0, into: &queue)
        NativeQueueRules.insert(removed.map(\.item), atQueuedIndex: 0, into: &queue)
        #expect(queue.count == 1 && queue[0].workReports.map(\.body) == ["done"])
    }

    /// Queued, handed to the agent, then saved: drawn once at every step, as the same delivery, and open if it was opened.
    @Test @MainActor func aDeliveryIsDrawnOnceFromQueueToHistory() async throws {
        let sent = Self.delivery([Self.report("done"), Self.report("ok", work: 15)], id: "user:1"), item = Self.waiting(sent)
        let batch = try #require(sent.workReportBatch), report = try #require(sent.workReports.first)
        var pending = sent
        pending.entryID = "pending:\(item.id.uuidString)"
        pending.status = "pending"
        pending.operationID = item.id
        var saved = sent
        saved.operationID = item.id
        let host = FakeHost(Fixture.snapshot(running: true, queue: NativeQueue(items: [item], mode: .oneAtATime)))
        let store = NativeThreadStore()
        let run = await start(store, host)
        defer { run.cancel(); store.stop() }
        func delivered() -> [NativeUserBubble] { store.rows.flatMap(\.turn.bubbles) }

        #expect(store.queue.map(\.queueLine) == ["2 threads reported back"] && delivered().isEmpty)
        host.snapshot = Fixture.snapshot(revision: 2, running: true, provisional: [pending], queue: NativeQueue(items: [], mode: .oneAtATime))
        await store.refresh()
        #expect(store.queue.isEmpty && delivered().map(\.id) == [batch.id.uuidString])
        store.workReports.toggle(report.id)
        host.snapshot = Fixture.snapshot(revision: 3, running: true, messages: [saved], queue: NativeQueue(items: [], mode: .oneAtATime))
        await store.refresh()
        #expect(delivered().map(\.id) == [batch.id.uuidString])
        #expect(delivered().first?.workReports.map(\.id) == sent.workReports.map(\.id) && store.workReports.open == [report.id])
    }
}
