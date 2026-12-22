import AVFoundation
import CoreGraphics
import Foundation
import Testing
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdApp

/// Screen capture's recording, as pure rules: which moments become key frames, what a frame is
/// cropped to, the ink at a moment, the timeline's words, the `capture` command's arguments and
/// output, how long captures are kept, and an older manifest still reading.
@Suite("Screen capture recording")
struct CaptureRecordingTests {
    typealias Candidate = CaptureKeyframes.Candidate

    // MARK: Key frames

    @Test func closeCandidatesMergeAndTheEndsAreAlwaysThere() {
        let picks = CaptureKeyframes.select([
            Candidate(at: 2.0, reason: .click), Candidate(at: 2.5, reason: .visual),
            Candidate(at: 6.0, reason: .mark), Candidate(at: 6.6, reason: .click),
            Candidate(at: 9.9, reason: .visual),
        ], duration: 10)
        #expect(picks.map(\.at) == [0, 2.5, 6.6, 10])
        #expect(picks[1].reasons == [.click, .visual])
        #expect(picks[2].reasons == [.mark, .click])
        // A candidate within 0.7 s of the end joins it, and the frame stays at the last moment.
        #expect(picks[3].reasons == [.end, .visual])
    }

    @Test func overTheCapMarksWinThenClicksThenVisualChanges() {
        var candidates: [Candidate] = []
        for second in 1...10 { candidates.append(.init(at: Double(second), reason: .visual)) }
        candidates += [.init(at: 11, reason: .click), .init(at: 12, reason: .mark), .init(at: 13, reason: .window)]
        let picks = CaptureKeyframes.select(candidates, duration: 14, limit: 6)
        #expect(picks.count == 6)
        #expect(picks.first?.at == 0 && picks.last?.at == 14)
        // Four in between: the mark, the click, the window change, then the earliest visual change.
        #expect(picks.dropFirst().dropLast().map(\.at) == [1, 11, 12, 13])
        #expect(CaptureKeyframes.select(candidates, duration: 14).count == CaptureKeyframes.maxFrames)
    }

    @Test func aShortCaptureIsOneFrame() {
        let picks = CaptureKeyframes.select([], duration: 0.5)
        #expect(picks == [.init(at: 0.5, reasons: [.start, .end])])
    }

    @Test func aBigChangeIsCountedOnceUntilTheNextOne() {
        let dark = [UInt8](repeating: 10, count: 100), light = [UInt8](repeating: 200, count: 100)
        var cursor = dark
        cursor[3] = 250
        let samples: [CaptureKeyframes.Sample] = [
            .init(at: 0, gray: dark), .init(at: 0.25, gray: cursor), .init(at: 0.5, gray: light), .init(at: 0.75, gray: light),
            .init(at: 1, gray: dark),
        ]
        // The cursor moving is 1% of the pixels: not a change.
        #expect(CaptureKeyframes.changes(samples).map(\.at) == [0.5, 1])
    }

    @Test func aChangeKnowsWhereItHappened() {
        // A 10×10 sample whose bottom-right 4×2 block turns bright.
        let before = [UInt8](repeating: 10, count: 100)
        var after = before
        for y in 8..<10 { for x in 6..<10 { after[y * 10 + x] = 200 } }
        let changes = CaptureKeyframes.changes([.init(at: 0, gray: before, width: 10), .init(at: 0.25, gray: after, width: 10)])
        #expect(changes == [.init(at: 0.25, bounds: CGRect(x: 0.6, y: 0.8, width: 0.4, height: 0.2))])
    }

    @Test func whatChangedStaysInTheCrop() {
        let events = [CaptureEvent(at: 2, kind: .click, window: Self.browser)]
        let jumped = CGRect(x: 650, y: 520, width: 150, height: 40)
        #expect(CaptureCrop.rect(at: 3, events: events, strokes: [], screen: Self.screen, changed: [jumped])
                == CGRect(x: 76, y: 56, width: 748, height: 528))
        // A change alone, with nothing clicked or drawn, crops nothing.
        #expect(CaptureCrop.rect(at: 3, events: [], strokes: [], screen: Self.screen, changed: [jumped]) == nil)
    }

    // MARK: Crop

    static let browser = CaptureRect(x: 100, y: 80, width: 600, height: 400)
    static let terminal = CaptureRect(x: 800, y: 500, width: 300, height: 200)
    static let screen = CGSize(width: 1440, height: 900)

    @Test func aFrameIsCroppedToTheWindowsUsedAroundIt() {
        let events = [CaptureEvent(at: 2, kind: .click, x: 200, y: 100, window: Self.browser),
                      CaptureEvent(at: 3, kind: .click, x: 900, y: 600, window: Self.terminal),
                      CaptureEvent(at: 20, kind: .click, x: 900, y: 600, window: Self.terminal)]
        let crop = CaptureCrop.rect(at: 3, events: events, strokes: [], screen: Self.screen)
        #expect(crop == CGRect(x: 76, y: 56, width: 1048, height: 668))
        // Nothing near: the last window used before it.
        #expect(CaptureCrop.rect(at: 12, events: events, strokes: [], screen: Self.screen) == CGRect(x: 776, y: 476, width: 348, height: 248))
        // Nothing before: the whole screen.
        #expect(CaptureCrop.rect(at: 0.5, events: Array(events.suffix(1)), strokes: [], screen: Self.screen) == nil)
    }

    @Test func inkOutsideTheWindowWidensTheCropAndAFullScreenWindowIsNoCrop() {
        let events = [CaptureEvent(at: 2, kind: .click, x: 200, y: 100, window: Self.browser)]
        let stroke = CaptureMarks.Stroke(points: [CGPoint(x: 650, y: 450), CGPoint(x: 760, y: 520)], at: 3)
        #expect(CaptureCrop.rect(at: 3, events: events, strokes: [stroke], screen: Self.screen) == CGRect(x: 76, y: 56, width: 708, height: 488))
        let whole = [CaptureEvent(at: 2, kind: .click, window: CaptureRect(x: 0, y: 25, width: 1440, height: 875))]
        #expect(CaptureCrop.rect(at: 2, events: whole, strokes: [], screen: Self.screen) == nil)
        #expect(CaptureCrop.pixels(CGRect(x: 76, y: 56, width: 708, height: 488), screen: Self.screen, pixels: CGSize(width: 2880, height: 1800))
                == CGRect(x: 152, y: 112, width: 1416, height: 976))
    }

    // MARK: Ink at a moment

    @Test func theInkIsAsItWasThen() {
        let stroke = CaptureMarks.Stroke(points: (0..<10).map { CGPoint(x: $0 * 10, y: 0) }, at: 4, start: 2)
        let pin = CaptureMarks.Pin(number: 1, point: .zero, at: 5)
        #expect(CaptureMarks.visible(at: 1, strokes: [stroke], pins: [pin]).isEmpty)
        #expect(CaptureMarks.visible(at: 3, strokes: [stroke], pins: [pin]).strokes.first?.points.count == 5)
        let later = CaptureMarks.visible(at: 5, strokes: [stroke], pins: [pin])
        #expect(later.strokes.first?.points.count == 10 && later.pins.count == 1)
    }

    // MARK: Timeline

    @Test func eventsReadAsWords() {
        #expect(CaptureEvent(at: 1, kind: .click, x: 412.4, y: 300, text: "Apply", app: "Browser").describe(detailed: true)
                == "clicked “Apply” at (412, 300) in Browser")
        #expect(CaptureEvent(at: 1, kind: .click, button: "right").describe() == "right-clicked")
        #expect(CaptureEvent(at: 1, kind: .front, text: "zsh", app: "Terminal").describe() == "Terminal “zsh” in front")
        #expect(CaptureEvent(at: 1, kind: .key, text: "⌘S").describe() == "pressed ⌘S")
        #expect(CaptureEvent(at: 1, kind: .stroke, mark: 2).describe() == "drew ✎②")
        #expect(CaptureEvent(at: 1, kind: .pin, mark: 3).describe() == "dropped pin 3")
    }

    @Test func theCompactTimelineFoldsScrollsAndCaps() {
        let events = [CaptureEvent(at: 1, kind: .scroll, text: "down"), CaptureEvent(at: 3, kind: .scroll, text: "down"),
                      CaptureEvent(at: 4, kind: .scroll, text: "up"), CaptureEvent(at: 65, kind: .key, text: "⌘R")]
        #expect(CaptureTimelineText.compact(events).lines == ["0:01 scrolled down", "0:04 scrolled up", "1:05 pressed ⌘R"])
        let capped = CaptureTimelineText.compact(events, limit: 2)
        #expect(capped.lines.count == 2 && capped.more == 1)
        let frames = [CaptureManifest.Frame(number: 1, at: 1, file: "frames/frame-01.png")]
        #expect(CaptureTimelineText.detailed(Array(events.prefix(1)), frames: frames)
                == ["0:01.00  key frame #1 (frames/frame-01.png)", "0:01.00  scrolled down"])
    }

    @Test func scrollsAreCoarse() {
        var coalescer = CaptureScrollCoalescer()
        #expect(coalescer.add(dx: 0, dy: -3, at: 0) == "down")
        #expect(coalescer.add(dx: 0, dy: -5, at: 0.4) == nil)
        #expect(coalescer.add(dx: 0, dy: 4, at: 0.6) == "up")
        #expect(coalescer.add(dx: 0, dy: 4, at: 2.5) == "up")
        #expect(coalescer.add(dx: 0, dy: 0, at: 3) == nil)
    }

    @Test func onlyCommandAndControlChordsAreNamed() {
        #expect(CaptureKeyName.name(keyCode: 1, command: true, shift: false, option: false, control: false) == "⌘S")
        #expect(CaptureKeyName.name(keyCode: 48, command: false, shift: true, option: false, control: true) == "⌃⇧Tab")
        // Typing, with or without ⇧ or ⌥, is never logged.
        #expect(CaptureKeyName.name(keyCode: 1, command: false, shift: false, option: false, control: false) == nil)
        #expect(CaptureKeyName.name(keyCode: 1, command: false, shift: true, option: true, control: false) == nil)
    }

    // MARK: The command

    @Test func timesParse() {
        #expect(CaptureCommand.time("0:05") == 5)
        #expect(CaptureCommand.time("1:02.5") == 62.5)
        #expect(CaptureCommand.time("65") == 65)
        #expect(CaptureCommand.time("1:00:01") == 3601)
        #expect(CaptureCommand.time("0:75") == nil)
        #expect(CaptureCommand.time("Apply") == nil)
        #expect(CaptureCommand.time("-1") == nil)
    }

    @Test func commandsParse() throws {
        #expect(try CaptureCommand.parse(["frames", "latest", "--from", "0:05", "--to", "0:09"])
                == .frames(capture: "latest", from: 5, to: 9, fps: 4, full: false))
        #expect(try CaptureCommand.parse(["frames", "/c/a.capture", "--to", "0:09", "--from", "1", "--fps", "8", "--full"])
                == .frames(capture: "/c/a.capture", from: 1, to: 9, fps: 8, full: true))
        #expect(try CaptureCommand.parse(["zoom", "latest", "--at", "0:10"]) == .zoom(capture: "latest", at: .time(10), span: 2, frames: 12, full: false))
        #expect(try CaptureCommand.parse(["zoom", "latest", "--at", "Apply", "--span", "4", "--frames", "20"])
                == .zoom(capture: "latest", at: .phrase("Apply"), span: 4, frames: 20, full: false))
        #expect(try CaptureCommand.parse(["zoom", "latest", "--mark", "#3"]) == .zoom(capture: "latest", at: .mark(3), span: 2, frames: 12, full: false))
        #expect(try CaptureCommand.parse(["timeline", "latest"]) == .timeline(capture: "latest"))
        #expect(try CaptureCommand.parse(["inspect", "latest", "--json"]) == .inspect(capture: "latest", json: true))
        #expect(try CaptureCommand.parse(["--help"]) == .help)
    }

    @Test(arguments: [
        ["frames", "latest", "--from", "0:05"],
        ["frames", "latest", "--from", "0:09", "--to", "0:05"],
        ["frames", "latest", "--from", "0:01", "--to", "0:05", "--fps", "200"],
        ["frames", "--from", "0:01"],
        ["zoom", "latest"],
        ["zoom", "latest", "--at", "1", "--mark", "2"],
        ["zoom", "latest", "--at", "1", "--frames", "99"],
        ["timeline", "latest", "--json"],
        ["record", "latest"],
        [],
    ])
    func badCommandsSayWhy(_ arguments: [String]) {
        #expect(throws: CaptureCommand.UsageError.self) { try CaptureCommand.parse(arguments) }
    }

    @Test func spansArePlannedAndCapped() {
        let plan = CaptureCommand.frameTimes(from: 5, to: 6, fps: 4, duration: 30)
        #expect(plan.times == [5, 5.25, 5.5, 5.75, 6] && !plan.capped)
        let long = CaptureCommand.frameTimes(from: 0, to: 60, fps: 4, duration: 30)
        #expect(long.times.count == CaptureCommand.maxFrames && long.capped)
        #expect(CaptureCommand.frameTimes(from: 0, to: 60, fps: 1, duration: 30).times.last == 30)
        #expect(CaptureCommand.zoomTimes(at: 10, span: 2, count: 5, duration: 30) == [9, 9.5, 10, 10.5, 11])
        // At the start the span slides in rather than shrinking.
        #expect(CaptureCommand.zoomTimes(at: 0.2, span: 2, count: 3, duration: 30) == [0, 1, 2])
        #expect(CaptureCommand.fileLabel(65.25) == "1m05.25s")
    }

    @Test func framesPrintTheirTimesPathsAndWhatHappened() {
        let events = [CaptureEvent(at: 5.3, kind: .click, text: "Apply"), CaptureEvent(at: 9, kind: .key, text: "⌘R")]
        let text = CaptureCommand.framesText(paths: [(5, "/c/zoom/frame-0m05.00s.png"), (5.25, "/c/zoom/frame-0m05.25s.png")], fps: 4,
                                             events: events, capped: true, cropped: true)
        #expect(text == """
            2 frames from 0:05.00 to 0:05.25 at 4 fps, ink drawn on, cropped like the key frames (--full for the whole screen):
            0:05.00  /c/zoom/frame-0m05.00s.png
            0:05.25  /c/zoom/frame-0m05.25s.png  · clicked “Apply” (0:05.30)
            Capped at 120 frames (the last is 0:05.25). Narrow --from/--to or lower --fps to see the rest.

            """)
        let zoom = CaptureCommand.zoomText(sheet: "/c/zoom/sheet.png", times: [9, 10], around: 9.5, events: events, cropped: false)
        #expect(zoom == """
            Sheet: /c/zoom/sheet.png
            2 frames around 0:09.50, from 0:09.00 to 0:10.00, 2 to a row, numbered left to right:
             1  0:09.00  · pressed ⌘R (0:09.00)
             2  0:10.00
            Read the sheet; for one cell at full size run frames with --from and --to at its time.

            """)
    }

    @Test func aPhraseFindsItsMoment() {
        let manifest = CaptureManifest(id: "a", createdAt: .distantPast, duration: 30, target: .init(), frames: [], strokes: [], pins: [],
                                       events: [.init(at: 4, kind: .front, text: "Checkout", app: "Browser"),
                                                .init(at: 7, kind: .click, text: "Apply", app: "Browser")])
        #expect(CaptureCommand.find("apply", in: manifest) == 7)
        #expect(CaptureCommand.find("checkout", in: manifest) == 4)
        #expect(CaptureCommand.find("nowhere", in: manifest) == nil)
    }

    // MARK: Keep

    @Test func theVideoGoesFirstAndTheFolderAfterThirtyDays() {
        let day: TimeInterval = 86_400
        #expect(CaptureRetention.decide(age: 2 * day, hasVideo: true, keep: .week) == .keep)
        #expect(CaptureRetention.decide(age: 8 * day, hasVideo: true, keep: .week) == .deleteVideo)
        #expect(CaptureRetention.decide(age: 8 * day, hasVideo: false, keep: .week) == .keep)
        #expect(CaptureRetention.decide(age: 31 * day, hasVideo: true, keep: .week) == .deleteFolder)
        #expect(CaptureRetention.decide(age: 2 * day, hasVideo: true, keep: .day) == .deleteVideo)
        #expect(CaptureRetention.decide(age: 29 * day, hasVideo: true, keep: .month) == .keep)
        #expect(CaptureRetention.decide(age: 400 * day, hasVideo: true, keep: .forever) == .keep)
        #expect(CaptureCleaner.statsText(count: 0, bytes: 0) == "No captures yet")
        #expect(CaptureCleaner.statsText(count: 1, bytes: 0).hasPrefix("1 capture, "))
    }

    @MainActor
    @Test func keepDefaultsToAWeekAndPersists() {
        let store = Fixture.defaults()
        #expect(AppSettings(store: store).captureKeepVideo == .week)
        AppSettings(store: store).captureKeepVideo = .forever
        #expect(AppSettings(store: store).captureKeepVideo == .forever)
        store.set("fortnight", forKey: AppSettings.Key.captureKeepVideo)
        #expect(AppSettings(store: store).captureKeepVideo == .week)
    }

    // MARK: Manifest

    @Test func aStageOneManifestStillReads() throws {
        let json = #"""
            {"version":1,"id":"7f3a","createdAt":"2026-01-02T03:04:05Z","duration":14,"target":{"app":"Browser"},
             "frames":[{"number":1,"at":14,"file":"frames/frame-01.png"}],
             "strokes":[{"points":[[0,0],[10,0]],"at":9}],"pins":[{"number":1,"point":[5,5],"at":12}]}
            """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(CaptureManifest.self, from: Data(json.utf8))
        #expect(manifest.version == 1 && manifest.video == nil && manifest.events.isEmpty && manifest.videoOffset == 0)
        #expect(manifest.frames.first?.reasons == [] && manifest.frames.first?.crop == nil)
        #expect(manifest.strokes.first?.start == nil && manifest.strokes.first?.began == 9)
        #expect(manifest.timeline.map(\.kind) == [.stroke, .pin])
    }

    @Test func aRecordingsManifestRoundTrips() throws {
        let manifest = CaptureManifest(id: "b", createdAt: Date(timeIntervalSince1970: 100), duration: 12, target: .init(app: "Browser"),
                                       frames: [.init(number: 1, at: 2, file: "frames/frame-01.png", reasons: [.click],
                                                      crop: CaptureRect(x: 1, y: 2, width: 3, height: 4), full: "frames-full/frame-01.png")],
                                       strokes: [.init(points: [.zero], at: 3, start: 2, window: Self.browser)], pins: [],
                                       video: "recording.mov", videoOffset: 0.08, fps: 30,
                                       events: [.init(at: 2, kind: .click, x: 1, y: 2, text: "Apply", app: "Browser", window: Self.browser)])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(CaptureManifest.self, from: encoder.encode(manifest)) == manifest)
    }

    @Test func theSheetGridFitsItsCells() {
        let grid = CaptureSheetLayout.grid(count: 5, aspect: 1.6, width: 2000, gap: 16)
        #expect(grid.columns == 3 && grid.rows == 2)
        #expect(grid.cell == CGSize(width: 645, height: 403))
        #expect(grid.rects[4] == CGRect(x: 677, y: 435, width: 645, height: 403))
        #expect(grid.size == CGSize(width: 2000, height: 854))
        #expect((1...13).map(CaptureSheetLayout.columns) == [1, 2, 2, 2, 3, 3, 3, 3, 3, 4, 4, 4, 4])
    }

    // MARK: Review fixes

    /// #5: a label is read only when the element and every ancestor have known, non-editable roles.
    @Test func elementNamesAreReadOnlyWhenNothingAroundThemTakesTyping() {
        typealias Node = CaptureAXPolicy.Node
        let button = [Node(role: "AXButton"), Node(role: "AXGroup"), Node(role: "AXWindow"), Node(role: "AXApplication")]
        #expect(CaptureAXPolicy.mayRead(button, complete: true))
        // Static text inside an editable text area: the ancestor makes it typing.
        #expect(!CaptureAXPolicy.mayRead([Node(role: "AXStaticText"), Node(role: "AXTextArea"), Node(role: "AXWindow"),
                                          Node(role: "AXApplication")], complete: true))
        // A role that didn't answer, or one nobody listed, fails closed.
        #expect(!CaptureAXPolicy.mayRead([Node(role: nil), Node(role: "AXWindow")], complete: true))
        #expect(!CaptureAXPolicy.mayRead([Node(role: "AXButton"), Node(role: "AXFancyEditor"), Node(role: "AXWindow")], complete: true))
        // A secure field's subrole, editable web content, a walk that never reached the top, nothing at all.
        #expect(!CaptureAXPolicy.mayRead([Node(role: "AXGroup", subrole: "AXSecureTextField"), Node(role: "AXWindow")], complete: true))
        #expect(!CaptureAXPolicy.mayRead([Node(role: "AXStaticText", editableAncestor: true), Node(role: "AXWebArea")], complete: true))
        #expect(!CaptureAXPolicy.mayRead(button, complete: false))
        #expect(!CaptureAXPolicy.mayRead([], complete: true))
    }

    /// #12: a label that answers late lands only on its own click of its own recording.
    @MainActor
    @Test func aLateLabelNeverLandsOnAnotherRecordingsClick() {
        let log = CaptureEventLog()
        log.reset()
        let first = log.record(CaptureEvent(at: 1, kind: .click))
        let generation = log.generation
        log.applyLabel("Apply", to: first, generation: generation)
        #expect(log.events.first?.text == "Apply")
        // The next recording starts before the next label answers: it goes nowhere.
        let second = log.record(CaptureEvent(at: 2, kind: .click))
        log.reset()
        let next = log.record(CaptureEvent(at: 0.1, kind: .click))
        log.applyLabel("Pay", to: second, generation: generation)
        log.applyLabel("Pay", to: next, generation: generation)
        #expect(log.events.count == 1 && log.events[0].text == nil)
        #expect(next != second)
    }

    /// #10: the capture's images fit beside the draft's by count and bytes, the sheet first.
    @Test func theCaptureTakesOnlyTheImagesThatFitBesideTheDraft() {
        func image(_ megabytes: Double, _ name: String) -> NativeImage {
            NativeImage(mimeType: "image/png", data: Data(count: Int(megabytes * 1024 * 1024)), name: name)
        }
        let capture = [image(1.5, "sheet"), image(1.8, "f1"), image(0.5, "f2"), image(0.4, "f3")]
        let mb = 1024 * 1024
        #expect(CaptureResult.fitting(capture, existingCount: 0, existingBytes: 0)?.map(\.name) == ["sheet", "f1", "f2", "f3"])
        // 2 MB already drafted: the 1.8 MB frame no longer fits, the smaller ones still do.
        #expect(CaptureResult.fitting(capture, existingCount: 1, existingBytes: 2 * mb)?.map(\.name) == ["sheet", "f2", "f3"])
        // Three images drafted: room for the sheet alone.
        #expect(CaptureResult.fitting(capture, existingCount: 3, existingBytes: 0)?.map(\.name) == ["sheet"])
        // Not even the sheet: refused, so the draft is left as it was.
        #expect(CaptureResult.fitting(capture, existingCount: 4, existingBytes: 0) == nil)
        #expect(CaptureResult.fitting(capture, existingCount: 1, existingBytes: 4 * mb) == nil)
    }

    /// #7: the review is never taller than its screen; its buttons keep their room.
    @MainActor
    @Test func theReviewFitsItsScreen() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let max = CapturePanels.reviewMaxHeight(visibleHeight: visible.height)
        #expect(max == 875 - AppLayout.captureTopInset * 2 - 32)
        // Short content keeps its height; tall content scrolls in what is left beside the buttons.
        #expect(CaptureReviewCard.scrollHeight(content: 300, actions: 32, maxHeight: max) == 300)
        #expect(CaptureReviewCard.scrollHeight(content: 2000, actions: 32, maxHeight: max) == max - 32 - 12 - 32)
        let frame = CapturePanels.frame(for: CGSize(width: 572, height: 1400), screen: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: visible)
        #expect(frame.height == visible.height && frame.minY >= visible.minY && frame.maxY <= visible.maxY)
    }

    /// #3: a still screen at the end is written again just before the end time.
    @Test func aStillTailIsWrittenAgainBeforeTheEnd() {
        let frame = CMTime(value: 1, timescale: 30)
        let tail = CaptureMovieWriter.tailTime(last: CMTime(seconds: 0.5, preferredTimescale: 600), end: CMTime(seconds: 60, preferredTimescale: 600),
                                               frame: frame)
        #expect(tail.map { abs($0.seconds - (60 - 1.0 / 30)) < 0.001 } == true)
        // The screen still changing at the end: nothing to add.
        #expect(CaptureMovieWriter.tailTime(last: CMTime(seconds: 59.98, preferredTimescale: 600), end: CMTime(seconds: 60, preferredTimescale: 600),
                                            frame: frame) == nil)
    }
}
