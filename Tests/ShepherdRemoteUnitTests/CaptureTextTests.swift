import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// The text a screen capture sends (docs/plans/screen-capture.md › What the agent receives), and
/// how a thread recognizes it again as a capture card.
@Suite("Capture text")
struct CaptureTextTests {
    static let summary = CaptureSummary(
        duration: 14.6, app: "Browser", window: "Checkout · acme-web", folder: "~/captures/7f3a.capture",
        frames: [.init(number: 1, at: 14.2, strokes: 1, pins: [1, 2])],
        note: "  Only on the narrow window. Wide is fine.\n")

    @Test func summaryTextIsExact() {
        #expect(Self.summary.text == """
            [capture 0:14 · Browser “Checkout · acme-web” · ~/captures/7f3a.capture]
            Look at the contact sheet before changing anything: the marks and words only make sense on the images.
            - #1 (0:14) ✎① pin 1 pin 2

            Only on the narrow window. Wide is fine.
            """)
    }

    @Test func noMarksNoWindowNoNote() {
        let bare = CaptureSummary(duration: 75, app: nil, window: nil, folder: "/tmp/a.capture",
                                  frames: [.init(number: 1, at: 75)], note: " ")
        #expect(bare.text == """
            [capture 1:15 · Screen · /tmp/a.capture]
            Look at the contact sheet before changing anything: the marks and words only make sense on the images.
            - #1 (1:15)
            """)
    }

    @Test func clockAndHome() {
        #expect(CaptureSummary.clock(0) == "0:00")
        #expect(CaptureSummary.clock(59.9) == "0:59")
        #expect(CaptureSummary.clock(754) == "12:34")
        #expect(CaptureSummary.abbreviate("/Users/rosa/Library/x.capture", home: "/Users/rosa") == "~/Library/x.capture")
        #expect(CaptureSummary.abbreviate("/Users/rosalind/x", home: "/Users/rosa") == "/Users/rosalind/x")
        #expect(CaptureSummary.circled(2) == "②")
    }

    @Test func aCaptureReadsBackAsACard() throws {
        let card = try #require(NativeCaptureCard.parse(Self.summary.text))
        #expect(card == NativeCaptureCard(duration: "0:14", frames: 1, marks: 3, note: "Only on the narrow window. Wide is fine."))
        #expect(card.meta == "1 frame · 3 marks")
        #expect(card.shortMeta == "1 frame")
        let unmarked = try #require(NativeCaptureCard.parse(CaptureSummary(duration: 3, app: nil, window: nil, folder: "/f",
                                                                           frames: [.init(number: 1, at: 3)], note: "").text))
        #expect(unmarked.meta == "1 frame")
        #expect(unmarked.note.isEmpty)
    }

    @Test(arguments: [
        "Look at [capture 0:14 · x]",
        "[capture of the bug] please",
        "[capture 0:14 · Screen · /f",
        "[capture]\nhello",
        "",
    ])
    func otherTextIsNoCapture(_ text: String) {
        #expect(NativeCaptureCard.parse(text) == nil)
    }

    @Test func aUserMessageCarriesItsCardOnce() {
        let message = NativeThreadMessage(entryID: "u1", role: "user", blocks: [NativeThreadBlock(kind: .text, text: Self.summary.text)])
        let bubble = nativeUserBubbles(message)[0]
        #expect(bubble.capture?.frames == 1)
        #expect(bubble.capture?.note == "Only on the narrow window. Wide is fine.")
        let plain = NativeThreadMessage(entryID: "u2", role: "user", blocks: [NativeThreadBlock(kind: .text, text: "Fix the pay button")])
        #expect(nativeUserBubbles(plain)[0].capture == nil)
    }
}
