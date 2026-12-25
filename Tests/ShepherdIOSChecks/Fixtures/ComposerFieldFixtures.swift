import Foundation
import UIKit
import UniformTypeIdentifiers
import ShepherdCore
import ShepherdRemote
import ShepherdSpeech
import ShepherdUI

extension FixtureCatalog {
    static var composerField: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        return [
            // Keys typed into a long draft, then layout asked again with the text and width unchanged: the field lays its text out
            // once per edit, not once per probe. Needs a Debug build (the counts are SHRenderProbe's).
            FixtureScreen(name: "composer-field-work", hosts: ThreadFixtures.hosts(), routes: [.thread(thread)], prepare: ComposerFieldFixture.work),
            // The field's height as the draft grows from one line to past the eight it shows, shrinks back, is pasted into, restored,
            // holds a skill chip and is turned to a new width: each look prints its geometry (and saves a PNG when FIXTURE_LOOKS_DIR is set).
            FixtureScreen(name: "composer-field-looks", hosts: ThreadFixtures.hosts(preview: ThreadFixtures.skills()), routes: [.thread(thread)],
                          prepare: ComposerFieldFixture.looks),
            // Words typed, deleted, composed and dictated against a skill chip: a space stays between them, so none joins its name.
            FixtureScreen(name: "composer-field-chips", hosts: ThreadFixtures.hosts(preview: ThreadFixtures.skills()), routes: [.thread(thread)],
                          prepare: ComposerFieldFixture.chips, setup: { DictationFixture.on(.installed(bytes: ParakeetModel.downloadBytes)) }),
        ]
    }
}

enum ComposerFieldFixture {
    static let sentence = "The relay keeps the row in the outbox and tries again. "
    /// Keys typed at each size of draft; the most any one edit may lay the field's text out for.
    static let keys = 12
    static let measuresPerEdit = 1

    /// The composer's field as it is now: the thread screen builds its composer again as the thread arrives, so a field held
    /// from earlier may be one that left the window.
    @MainActor static var field: UITextView {
        guard let field = FollowFixture.composerField() else { FixtureCheck.fail("no composer field") }
        return field
    }

    /// Waits for the thread to be on screen and its composer to stop being rebuilt, with the caret in its field.
    @MainActor static func ready(_ app: MobileApp) async -> NativeThreadStore {
        let store = app.threads.store(for: FixtureData.ref(FixtureData.preview))
        await FixtureWindows.wait("the thread", seconds: 20) { !store.rows.isEmpty && FollowFixture.composerField() != nil }
        try? await Task.sleep(for: .seconds(2))
        await FixtureWindows.wait("the composer field to take focus", seconds: 20) {
            if !field.isFirstResponder { field.becomeFirstResponder() }
            return field.isFirstResponder
        }
        try? await Task.sleep(for: .seconds(1))
        return store
    }

    @MainActor static func settle() async {
        for _ in 0..<2 { try? await Task.sleep(for: .milliseconds(150)) }
    }

    /// "composer-field-work".
    @MainActor static func work(_ app: MobileApp) async {
        let store = await ready(app)
        var failures: [String] = []
        for size in [0, 6_000, 40_000] {
            store.draft = String(repeating: sentence, count: size / sentence.count)
            await settle()
            field.selectedRange = NSRange(location: (field.text as NSString).length, length: 0)
            let length = (field.text as NSString).length
            SHRenderProbe.start()
            for index in 0..<keys {
                field.insertText(index % 12 == 11 ? " " : "k")
                await settle()
            }
            let counts = SHRenderProbe.stop()
            let probed = counts["layout.composerFieldProbed", default: 0]
            let measured = counts["layout.composerFieldMeasured", default: 0]
            let typed = (field.text as NSString).length - length
            let published = store.draft.utf16.count == (field.text as NSString).length
            let held = typed == keys && published && probed > 0 && measured <= keys * measuresPerEdit
            if !held { failures.append("\(size / 1000) KB: \(typed) of \(keys) keys typed\(published ? "" : ", not in the draft"), \(measured) layouts") }
            print("FIXTURE CHECK \(held ? "ok" : "not ok"): \(keys) keys into a \(size / 1000) KB draft: the field was asked its size \(probed) times and laid its text out \(measured) times (at most \(keys * measuresPerEdit))")
        }
        // The text and the width stay as they are while SwiftUI is asked for the field's size again.
        SHRenderProbe.start()
        for _ in 0..<5 {
            field.invalidateIntrinsicContentSize()
            await settle()
        }
        let counts = SHRenderProbe.stop()
        let probed = counts["layout.composerFieldProbed", default: 0]
        let measured = counts["layout.composerFieldMeasured", default: 0]
        if probed == 0 || measured > 0 { failures.append("unchanged text: \(measured) layouts in \(probed) asks") }
        print("FIXTURE CHECK \(probed > 0 && measured == 0 ? "ok" : "not ok"): five size invalidations over the same text and width: asked \(probed) times, laid out \(measured) times (none)")
        FixtureCheck.report("FIXTURE CHECK \(failures.isEmpty ? "ok" : "FAILED"): the field lays its text out once per edit, not once per size ask\(failures.isEmpty ? "" : " (" + failures.joined(separator: "; ") + ")")")
    }

    struct Look {
        var label: String
        var height: CGFloat
        var scrolls: Bool
        var width: CGFloat
        var offset: CGFloat
        var content: CGFloat
    }

    @MainActor static func look(_ label: String, _ field: UITextView) async -> Look {
        await settle()
        let look = Look(label: label, height: field.frame.height, scrolls: field.isScrollEnabled, width: field.frame.width,
                        offset: field.contentOffset.y, content: field.contentSize.height)
        print("FIXTURE CHECK ok: look \(label) height=\(look.height) width=\(look.width) scrolls=\(look.scrolls) offset=\(look.offset) content=\(look.content) chars=\((field.text as NSString).length)")
        snapshot(label, field)
        return look
    }

    @MainActor static func snapshot(_ label: String, _ field: UITextView) {
        guard let directory = ProcessInfo.processInfo.environment["FIXTURE_LOOKS_DIR"], let window = field.window else { return }
        let range = field.selectedTextRange
        field.selectedTextRange = nil
        let data = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        field.selectedTextRange = range
        let name = label.replacingOccurrences(of: " ", with: "-")
        try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    @MainActor static func turn(_ scene: UIWindowScene, to mask: UIInterfaceOrientationMask) async {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        await FixtureWindows.wait("the turn", seconds: 5) {
            mask == .portrait ? scene.effectiveGeometry.interfaceOrientation.isPortrait : scene.effectiveGeometry.interfaceOrientation.isLandscape
        }
        try? await Task.sleep(for: .seconds(1))
    }

    /// "composer-field-looks".
    @MainActor static func looks(_ app: MobileApp) async {
        let store = await ready(app)
        let fontLine = (field.typingAttributes[.font] as? UIFont ?? .preferredFont(forTextStyle: .body)).lineHeight
        let lineHeight = ceil(fontLine)
        let most = ceil(fontLine * CGFloat(SHComposerMetrics.fieldMaxLines))
        var failures: [String] = []
        func expect(_ holds: Bool, _ what: String) { if !holds { failures.append(what) } }

        let empty = await look("empty", field)
        expect(empty.height == lineHeight && !empty.scrolls, "an empty field is one line and does not scroll")

        // Typed a line at a time: it grows to the ceiling, then holds there and scrolls.
        field.insertText("Fix the flaky retry test")
        var heights = [await look("typed-1-line", field).height]
        var scrolls: [Bool] = []
        for line in 2...30 {
            field.insertText("\nline \(line)")
            let now = await look("typed-\(line)-lines", field)
            heights.append(now.height)
            scrolls.append(now.scrolls)
        }
        expect(heights.first == lineHeight, "one typed line is one line tall")
        expect(zip(heights, heights.dropFirst()).allSatisfy { $0 <= $1 }, "typing lines never shortens the field")
        expect(abs(heights[7] - most) < 1 && heights.last == most, "eight lines and thirty lines stand at the ceiling")
        expect(heights[6] < heights[7], "seven lines are shorter than eight")
        expect(scrolls.prefix(6).allSatisfy { !$0 } && scrolls.suffix(21).allSatisfy { $0 }, "the field scrolls only past the eighth line")

        // Deleted back down: the heights they had on the way up, in reverse.
        var shrunk: [CGFloat] = []
        for line in stride(from: 30, to: 1, by: -1) {
            for _ in 0..<"\nline \(line)".count { field.deleteBackward() }
            shrunk.append(await look("deleted-to-\(line - 1)-lines", field).height)
        }
        expect(shrunk == heights.dropLast().reversed(), "deleting lines gives the heights typing them did, back to one line")

        // A paste of a long draft in one insert.
        store.draft = ""
        await settle()
        field.insertText((1...60).map { "pasted line \($0) " + sentence }.joined(separator: "\n"))
        let pasted = await look("pasted-60-lines", field)
        expect(pasted.height == most && pasted.scrolls, "a long paste stands at the ceiling and scrolls")

        // Restored by code, as when a draft returns after a thread switch or a failed send.
        store.draft = (1...12).map { "Line \($0) of a restored draft" }.joined(separator: "\n")
        let restored = await look("restored-12-lines", field)
        expect(restored.height == most && restored.scrolls, "a restored long draft stands at the ceiling and scrolls")
        store.draft = "Short again"
        let back = await look("restored-1-line", field)
        expect(back.height == lineHeight && !back.scrolls, "a short restored draft is one line and does not scroll")

        // A skill is one chip in the line.
        store.draft = "Run /skill:debug on the failing job"
        let chip = await look("skill-chip", field)
        expect(chip.height < 2 * lineHeight && !chip.scrolls, "a draft with a skill chip is one line")
        store.draft = "/skill:debug " + (1...10).map { "line \($0) after the skill" }.joined(separator: "\n")
        let chipLong = await look("skill-chip-long", field)
        expect(chipLong.height == most && chipLong.scrolls, "a long draft led by a skill chip stands at the ceiling")

        // The width changes with a turn: the same draft is laid out again at the new width. Past the ceiling at a phone's portrait
        // field (iPhone Duo's front screen gives the words the card's whole width, 301pt), and under it turned to landscape (333pt).
        store.draft = String(repeating: sentence, count: 6) + "It gives up after five tries."
        let portrait = await look("wrapped-portrait", field)
        expect(portrait.height == most && portrait.scrolls, "ten wrapped lines stand at the ceiling and scroll")
        if let scene = field.window?.windowScene {
            await turn(scene, to: .landscapeRight)
            let landscape = await look("wrapped-landscape", field)
            expect(landscape.width > portrait.width && landscape.height < portrait.height && !landscape.scrolls, "turned wider, the same words take fewer lines")
            await turn(scene, to: .portrait)
            let again = await look("wrapped-portrait-again", field)
            expect(again.height == portrait.height && again.width == portrait.width && again.scrolls == portrait.scrolls, "turned back, the field is as it was")
        }
        store.draft = ""
        FixtureCheck.report("FIXTURE CHECK \(failures.isEmpty ? "ok" : "FAILED"): the composer field's height, ceiling and scrolling\(failures.isEmpty ? "" : ": " + failures.joined(separator: "; "))")
    }

    /// "composer-field-chips".
    @MainActor static func chips(_ app: MobileApp) async {
        let store = await ready(app)
        var failures: [String] = []
        let token = "/skill:debug"
        func caret() -> Int { field.selectedRange.location }
        /// A key as the keyboard delivers it: the delegate is asked first. UIKit does not ask it for a change code makes,
        /// which `insertText` and `deleteBackward` are.
        func asks(_ range: NSRange, _ words: String) -> Bool {
            field.delegate?.textView?(field, shouldChangeTextIn: range, replacementText: words) ?? true
        }
        func type(_ words: String) { if asks(field.selectedRange, words) { field.insertText(words) } }
        func backspace() {
            var range = field.selectedRange
            if range.length == 0 {
                guard range.location > 0 else { return }
                range = (field.text as NSString).rangeOfComposedCharacterSequence(at: range.location - 1)
            }
            if asks(range, "") { field.deleteBackward() }
        }
        /// Puts `draft` in the field with the caret (or selection) at `range`, in the field's offsets, where a chip is one.
        func start(_ draft: String, _ location: Int? = nil, _ length: Int = 0) async {
            store.draft = ""
            await settle()
            store.draft = draft
            await settle()
            field.selectedRange = NSRange(location: location ?? (field.text as NSString).length, length: length)
            await settle()
        }
        func expect(_ what: String, _ draft: String, caret expected: Int) async {
            await settle()
            let held = store.draft == draft && caret() == expected
            if !held { failures.append(what) }
            print("FIXTURE CHECK \(held ? "ok" : "not ok"): \(what): draft \(String(reflecting: store.draft)) caret \(caret())\(held ? "" : ", wanted \(String(reflecting: draft)) caret \(expected)")")
            fflush(stdout)
        }

        await start(token + " ")
        backspace()
        await expect("⌫ takes a chip's trailing space", token, caret: 1)
        type("q")
        await expect("a letter after the chip, its space deleted, stays its own word", token + " q", caret: 3)

        await start(token + " fix", 2)
        backspace()
        await expect("⌫ on the space between a chip and a word moves the caret before it", token + " fix", caret: 1)

        await start(token)
        type("q")
        await expect("a letter typed directly after a chip", token + " q", caret: 3)

        await start(token, 0)
        type("q")
        await expect("a letter typed directly before a chip", "q " + token, caret: 1)

        await start("fix " + token, 4)
        backspace()
        await expect("⌫ on the space before a chip moves the caret past it", "fix " + token, caret: 3)

        await start(token + " go fix", 1, 4)
        backspace()
        await expect("a selection deleted up against a chip leaves its space", token + " fix", caret: 1)

        await start(token)
        type("pasted words")
        await expect("words put in after a chip", token + " pasted words", caret: 14)

        await start(token + " ", 1, 1)
        type("x")
        await expect("a letter over the space after a chip", token + " x", caret: 3)

        await start(token)
        field.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        await settle()
        field.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
        field.unmarkText()
        await expect("an input method composing after a chip", token + " 日本", caret: 4)

        await start(token, 0)
        field.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        field.unmarkText()
        await expect("an input method composing before a chip", "にほ " + token, caret: 2)

        await start(token)
        type("q")
        await settle()
        field.undoManager?.undo()
        await settle()
        let undone = store.draft == token
        if !undone { failures.append("undo after a letter typed against a chip") }
        print("FIXTURE CHECK \(undone ? "ok" : "not ok"): undo takes the letter and its space back out: draft \(String(reflecting: store.draft))")
        field.undoManager?.redo()
        await expect("redo puts them back", token + " q", caret: 3)

        // Where the composer records the caret, which is where dictation puts its words: in the draft's offsets, a chip
        // its whole token.
        let recorded = app.navigator.composerPresentation.state(for: FixtureData.ref(FixtureData.preview)).caret
        await start(token + " fix it", 5)
        let held = recorded.range == NSRange(location: (token + " fix").utf16.count, length: 0)
        if !held { failures.append("the caret recorded after a chip") }
        print("FIXTURE CHECK \(held ? "ok" : "not ok"): the caret recorded after a chip is a place in the draft: \(recorded.range.map(NSStringFromRange) ?? "none")")

        // A new appearance redraws the chips where they are: what was typed can still be undone.
        await start(token)
        type("q")
        let appearance = app.appearance.mode
        app.appearance.mode = appearance == .dark ? .light : .dark
        try? await Task.sleep(for: .seconds(1))
        field.undoManager?.undo()
        await expect("undo after a new appearance", token, caret: 1)
        app.appearance.mode = appearance

        // Cut, copy and paste, on a pasteboard of the check's own.
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        var composer: ComposerPasteTextView {
            guard let composer = field as? ComposerPasteTextView else { FixtureCheck.fail("no composer text view") }
            composer.pasteboard = board
            return composer
        }
        func holds(_ what: String, _ ok: Bool) {
            if !ok { failures.append(what) }
            print("FIXTURE CHECK \(ok ? "ok" : "not ok"): \(what): pasteboard \(String(reflecting: board.string ?? "")) draft \(String(reflecting: store.draft))")
        }

        for cuts in [true, false] {
            let name = cuts ? "cut" : "copied"
            await start("fix " + token + " the bug", 4, 1)
            if cuts { composer.cut(nil) } else { composer.copy(nil) }
            await settle()
            holds("a \(name) chip reads as its words elsewhere", board.string == token)
            if cuts {
                await expect("a cut chip leaves the words around it", "fix  the bug", caret: 4)
                composer.undoManager?.undo()
                await expect("one undo brings a cut chip back", "fix " + token + " the bug", caret: field.selectedRange.location)
                composer.undoManager?.redo()
                await settle()
            }
            field.selectedRange = NSRange(location: (field.text as NSString).length, length: 0)
            composer.paste(nil)
            let before = cuts ? "fix  the bug " : "fix " + token + " the bug "
            await expect("a \(name) chip pastes back apart from the word before it", before + token,
                         caret: (field.text as NSString).length)
            holds("a \(name) chip pastes back as a chip", field.textStorage.string.last == "\u{FFFC}")
        }

        await start("fix " + token + " the bug", 0, 9)
        composer.cut(nil)
        await settle()
        holds("words and a chip are cut together", board.string == "fix " + token + " the" && store.draft == " bug")
        field.selectedRange = NSRange(location: (field.text as NSString).length, length: 0)
        composer.paste(nil)
        await expect("words and a chip paste back together", " bugfix " + token + " the", caret: 13)

        await start(token + " fix", 2, 3)
        board.items = [[UTType.utf8PlainText.identifier: token, SHSkillChips.pasteboardType: Data()]]
        composer.paste(nil)
        await expect("a chip pasted over a word keeps apart from the chip before it", token + " " + token, caret: 3)

        // Dictation's caret is a place in the draft too: the field shows it after the heard word, past the chip. This step
        // stays last: a drawn dictation has no run to cancel, so it goes on moving the field's caret.
        let key = MobileDictation.key(FixtureData.ref(FixtureData.preview), window: MobileWindowSeed.lone.id)
        await start(token + " fix it", 0)
        MobileDictation.shared.showListening(key, live: DictationLive(start: nil, startedAt: Date(), meter: DictationMeter(),
            display: DictationDisplay(settling: nil, caret: (token + " fix").utf16.count)))
        await expect("the caret dictation gives lands after its word", token + " fix it", caret: 5)

        store.draft = ""
        FixtureCheck.report("FIXTURE CHECK \(failures.isEmpty ? "ok" : "FAILED"): words stay apart from a skill chip\(failures.isEmpty ? "" : ": " + failures.joined(separator: "; "))")
    }
}
