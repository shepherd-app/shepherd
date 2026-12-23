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
            Look at the contact sheet first: the marks and clicks only make sense on the images.
            - #1 (0:14) ✎① pin 1 pin 2

            Only on the narrow window. Wide is fine.
            """)
    }

    @Test func noMarksNoWindowNoNote() {
        let bare = CaptureSummary(duration: 75, app: nil, window: nil, folder: "/tmp/a.capture",
                                  frames: [.init(number: 1, at: 75)], note: " ")
        #expect(bare.text == """
            [capture 1:15 · Screen · /tmp/a.capture]
            Look at the contact sheet first: the marks and clicks only make sense on the images.
            - #1 (1:15)
            """)
    }

    /// A recording's block: tags, the crop, the timeline (capped), and the command lines with the
    /// executable and folder quoted for the shell.
    @Test func aRecordingNamesItsTimelineAndTheCommand() {
        let summary = CaptureSummary(
            duration: 33.4, app: "Browser", window: "Checkout · acme-web", folder: "~/captures/7f3a.capture",
            frames: [.init(number: 1, at: 0),
                     .init(number: 2, at: 7.2, tags: ["clicked “Apply”"]),
                     .init(number: 3, at: 10.1, strokes: 1, firstStroke: 1, pins: [1]),
                     .init(number: 4, at: 18, strokes: 1, firstStroke: 2)],
            note: "Only on the narrow window.",
            cropped: "where you clicked and drew in Browser",
            timeline: ["0:00 Browser “Checkout · acme-web” in front", "0:07 clicked “Apply”", "0:09 drew ✎①"], moreEvents: 2,
            commands: .init(executable: "/Applications/Shepherd Nightly.app/Contents/MacOS/Shepherd", folder: "/Users/rosa/it's/7f3a.capture",
                            from: 8.1, to: 12.1, at: 10.1, mark: 3))
        #expect(summary.text == """
            [capture 0:33 · Browser “Checkout · acme-web” · ~/captures/7f3a.capture]
            Look at the contact sheet first: the marks and clicks only make sense on the images.
            Cropped to: where you clicked and drew in Browser (full frames in frames-full/)
            - #1 (0:00)
            - #2 (0:07) [clicked “Apply”]
            - #3 (0:10) ✎① pin 1
            - #4 (0:18) ✎②
            Timeline:
            0:00 Browser “Checkout · acme-web” in front
            0:07 clicked “Apply”
            0:09 drew ✎①
            … 2 more (run timeline for all)
            Key frames are only a first look. The whole recording is on disk; step through any part of it frame by frame, \
            above all where something moves or changes between key frames:
            '/Applications/Shepherd Nightly.app/Contents/MacOS/Shepherd' capture frames '/Users/rosa/it'\\''s/7f3a.capture' \
            --from 0:08 --to 0:12 --fps 8
            '/Applications/Shepherd Nightly.app/Contents/MacOS/Shepherd' capture zoom '/Users/rosa/it'\\''s/7f3a.capture' \
            --at 0:10 --span 2 --frames 12
            # zoom also takes --at "a phrase from the timeline", or --mark 3 for key frame #3
            '/Applications/Shepherd Nightly.app/Contents/MacOS/Shepherd' capture timeline '/Users/rosa/it'\\''s/7f3a.capture'
            Each prints the images' paths with their times and what happened then; read the images it names.

            Only on the narrow window.
            """)
        // Still a card: four frames, the note, the folder.
        let card = NativeCaptureCard.parse(summary.text)
        #expect(card == NativeCaptureCard(duration: "0:33", frames: 4, note: "Only on the narrow window.",
                                          folder: "~/captures/7f3a.capture"))
        #expect(card?.folderPath(home: "/Users/rosa") == "/Users/rosa/captures/7f3a.capture")
        // Every line that names the executable is a whole shell command: nothing unquoted after its options.
        for line in summary.text.split(separator: "\n") where line.hasPrefix("'/Applications") {
            #expect(!line.contains("(") && !line.hasSuffix(")"), "\(line)")
        }
    }

    @Test func clockAndHome() {
        #expect(CaptureSummary.clock(0) == "0:00")
        #expect(CaptureSummary.clock(59.9) == "0:59")
        #expect(CaptureSummary.clock(754) == "12:34")
        #expect(CaptureSummary.abbreviate("/Users/rosa/Library/x.capture", home: "/Users/rosa") == "~/Library/x.capture")
        #expect(CaptureSummary.abbreviate("/Users/rosalind/x", home: "/Users/rosa") == "/Users/rosalind/x")
        #expect(CaptureSummary.circled(2) == "②")
        #expect(CaptureSummary.preciseClock(65.257) == "1:05.26")
        #expect(CaptureSummary.shellQuoted("a b'c") == #"'a b'\''c'"#)
    }

    @Test func aCaptureReadsBackAsACard() throws {
        let card = try #require(NativeCaptureCard.parse(Self.summary.text))
        #expect(card == NativeCaptureCard(duration: "0:14", frames: 1, note: "Only on the narrow window. Wide is fine.",
                                          folder: "~/captures/7f3a.capture"))
        let unmarked = try #require(NativeCaptureCard.parse(CaptureSummary(duration: 3, app: nil, window: nil, folder: "/f",
                                                                           frames: [.init(number: 1, at: 3)], note: "").text))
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

    /// With speech: the trust-the-screen line, ⚑ on a flagged frame, each frame's words quoted.
    @Test func speechJoinsTheFrameLines() throws {
        let summary = CaptureSummary(
            duration: 33, app: "Browser", window: nil, folder: "~/c/a.capture",
            frames: [.init(number: 1, at: 2, said: ["So this is checkout."]),
                     .init(number: 2, at: 7, tags: ["clicked “pin it”"], said: ["Promo works."]),
                     .init(number: 3, at: 10, strokes: 1, pins: [1], said: ["But the pay button sticks out, see ✎ there."]),
                     .init(number: 4, at: 24, flagged: true, said: ["Look.", "The total wraps too, pin 2 is it."])],
            note: "")
        #expect(summary.text == """
            [capture 0:33 · Browser · ~/c/a.capture]
            Look at the contact sheet first: the marks and clicks only make sense on the images.
            The words are speech recognition and mishear code terms: where they and the screen disagree, trust the screen.
            - #1 (0:02) “So this is checkout.”
            - #2 (0:07) [clicked “pin it”] “Promo works.”
            - #3 (0:10) ✎① pin 1 “But the pay button sticks out, see ✎ there.”
            - #4 (0:24) ⚑ “Look. The total wraps too, pin 2 is it.”
            """)
        let card = try #require(NativeCaptureCard.parse(summary.text))
        #expect(card.frames == 4)
    }

    @Test func upNextShowsACaptureAsACapture() {
        #expect(NativeCaptureCard.queuePreview(Self.summary.text) == "Capture 0:14 · Only on the narrow window. Wide is fine.")
        #expect(NativeCaptureCard.queuePreview("[capture 0:05 · Screen · /f]\n- #1 (0:05)") == "Capture 0:05")
        #expect(NativeCaptureCard.queuePreview("Fix the pay button") == "Fix the pay button")
    }

    @Test func editingAQueuedCaptureChangesOnlyItsNote() {
        let block = "[capture 0:05 · Screen · /f]\n- #1 (0:05)"
        let text = block + "\n\nThe button clips."
        #expect(NativeCaptureCard.queueEditText(text) == "The button clips.")
        let edited = NativeCaptureCard.queueEdited("Only on iPad.\n\nSee #1.", original: text)
        #expect(edited == block + "\n\nOnly on iPad.\n\nSee #1.")
        #expect(NativeCaptureCard.parse(edited)?.note == "Only on iPad.\n\nSee #1.")
        #expect(NativeCaptureCard.queueEdited(" The button clips.\n", original: text) == text)
        #expect(NativeCaptureCard.queueEdited("  ", original: text) == block)
        #expect(NativeCaptureCard.queueEditText(block) == "")
        #expect(NativeCaptureCard.queueEdited("", original: block) == block)
        #expect(NativeCaptureCard.queueEdited("A note", original: block) == block + "\n\nA note")
        #expect(NativeCaptureCard.queueEditText("One\n\ntwo") == "One\n\ntwo")
        #expect(NativeCaptureCard.queueEdited("Three", original: "One\n\ntwo") == "Three")
    }

    /// Away from the recording Mac, the poster is the first marked frame, else the sheet's first cell.
    @Test func thePosterComesFromAMarkedFrameElseTheSheetsFirstCell() {
        #expect(CapturePoster.source(images: 0) == nil)
        #expect(CapturePoster.source(images: 1).map { [$0.index, $0.cut ? 1 : 0] } == [0, 1])
        #expect(CapturePoster.source(images: 3).map { [$0.index, $0.cut ? 1 : 0] } == [1, 0])
        // A 2000-wide sheet of 6 frames: 3 columns, 2 rows, a 16-pixel gap.
        let cell = CaptureSheetGeometry.firstCell(width: 2000, height: 860, count: 6)
        #expect(cell.minX == 16 && cell.minY == 16)
        #expect(abs(cell.width - 645.33) < 0.01 && abs(cell.height - 406) < 0.01)
    }
}
