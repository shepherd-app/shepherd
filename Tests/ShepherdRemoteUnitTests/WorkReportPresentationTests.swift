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

    /// A delivery waiting behind other messages is still not the person's; edited, it is their message.
    @Test func aWaitingDeliveryReadsAsItsReports() {
        let sent = Self.delivery([Self.report("done"), Self.report("ok", work: 15)])
        var waiting = NativeQueuedMessage(id: UUID(), text: sent.blocks[0].text, sentAt: 0)
        waiting.workReportBatch = sent.workReportBatch
        #expect(NativeQueueStack.rows([waiting]).map(\.text) == ["2 threads reported back"])
        waiting.text += " and mine"
        #expect(NativeQueueStack.rows([waiting]).map(\.text) == [waiting.text])
    }
}
