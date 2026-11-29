import AppKit
import SwiftUI
import Testing
@testable import ShepherdApp

/// The Markdown source editor behind Settings ▸ Instructions and the subagent form.
@Suite("Instructions editor")
@MainActor
struct InstructionsEditorTests {
    /// Writing Tools' "compose" affordance for an empty view is a child window that outlived
    /// the editor and floated over every later Settings page; the editor opts out.
    @Test func writingToolsStayOff() {
        for (project, plain) in [(false, false), (true, false), (true, true)] {
            let view = InstructionsEditor.makeTextView(project: project, plain: plain)
            #expect(view.writingToolsBehavior == .none)
            #expect(!view.isRichText)
        }
    }

    private func editor(_ text: String, saved: String) -> (InstructionsTextView, InstructionsEditor.Coordinator) {
        let editor = InstructionsEditor(text: .constant(text), saved: saved, accessibilityLabel: "Instructions")
        let coordinator = editor.makeCoordinator()
        let view = InstructionsEditor.makeTextView(project: false, plain: false)
        view.string = text
        view.textStorage?.delegate = coordinator
        view.delegate = coordinator
        coordinator.restyle(view, saved: saved)
        return (view, coordinator)
    }

    private func settle(_ coordinator: InstructionsEditor.Coordinator) async {
        while let diffing = coordinator.diffing { await diffing.value }
    }

    private func isHeading(_ view: InstructionsTextView, at location: Int) -> Bool {
        let font = view.textStorage?.attribute(.font, at: location, effectiveRange: nil) as? NSFont
        return font?.fontDescriptor.symbolicTraits.contains(.bold) == true || font?.fontName.contains("SemiBold") == true
    }

    /// Typing restyles the edited line only, and the tint's diff runs off the main actor.
    @Test func typingRestylesTheEditedLineAndTintsAsynchronously() async {
        let lines = (0..<1000).map { "line \($0)" }
        let saved = lines.joined(separator: "\n") + "\n"
        let (view, coordinator) = editor(saved, saved: saved)
        #expect(coordinator.diffRuns == 0)
        let start = (saved as NSString).range(of: "line 500").location
        view.setSelectedRange(NSRange(location: start, length: 0))
        view.insertText("# ", replacementRange: NSRange(location: start, length: 0))
        #expect(view.string.contains("# line 500"))
        #expect(isHeading(view, at: start + 2))
        #expect(!isHeading(view, at: 0))
        await settle(coordinator)
        #expect(view.changedLines == [500])
        #expect(coordinator.diffRuns == 1)
    }

    /// A diff superseded by newer typing never lands; the newest text's does.
    @Test func aStaleDiffNeverLands() async {
        let saved = "a\nb\nc\n"
        let (view, coordinator) = editor(saved, saved: saved)
        view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        view.insertText("y", replacementRange: NSRange(location: 4, length: 0))
        await settle(coordinator)
        #expect(view.string == "xa\nby\nc\n")
        #expect(view.changedLines == [0, 1])
    }

    /// Composing with an input method leaves the marked text's attributes alone until it commits.
    @Test func markedTextWaitsForCommit() async {
        let (view, coordinator) = editor("", saved: "")
        view.setMarkedText("#", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        #expect(view.hasMarkedText())
        let marked = view.textStorage?.attributes(at: 0, effectiveRange: nil)
        coordinator.restyle(view, saved: "")
        #expect(view.textStorage?.attributes(at: 0, effectiveRange: nil).count == marked?.count)
        view.unmarkText()
        view.insertText(" Title", replacementRange: NSRange(location: 1, length: 0))
        #expect(!view.hasMarkedText())
        #expect(isHeading(view, at: 2))
        await settle(coordinator)
        #expect(view.changedLines == [0])
    }

    /// Undo puts the saved text back: styled again, and nothing tinted.
    @Test func undoRestoresStylingAndTint() async {
        let saved = "# Title\nbody\n"
        let (view, coordinator) = editor(saved, saved: saved)
        let undo = view.undoManager!
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        view.insertText("more ", replacementRange: NSRange(location: 8, length: 0))
        undo.endUndoGrouping()
        await settle(coordinator)
        #expect(view.changedLines == [1])
        undo.undo()
        #expect(view.string == saved)
        await settle(coordinator)
        #expect(view.changedLines.isEmpty)
        #expect(isHeading(view, at: 2))
    }

    /// Draws `rect` of the view's background into pixels, in view coordinates.
    private func pixels(_ view: InstructionsTextView, _ rect: NSRect) -> [UInt8] {
        let width = Int(view.frame.width), height = Int(rect.height)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: 0, y: -rect.minY)
        view.drawBackground(in: rect)
        NSGraphicsContext.current = previous
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: data, count: height * width * 4))
    }

    /// A window deep in a document draws exactly what the same rows draw in a full-height pass,
    /// with wrapped lines, tinted lines and the final empty line numbered.
    @Test(arguments: [false, true]) func gutterDrawsOnlyTheVisibleRowsCorrectly(project: Bool) {
        let long = String(repeating: "wrapped words ", count: 40)
        let text = (0..<400).map { $0 % 50 == 7 ? long : "line \($0)" }.joined(separator: "\n") + "\n"
        let view = InstructionsEditor.makeTextView(project: project, plain: false)
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 100)
        view.string = text
        view.changedLines = [250, 257, 399]
        let layout = view.layoutManager!
        layout.ensureLayout(for: view.textContainer!)
        let total = layout.usedRect(for: view.textContainer!).height + view.textContainerOrigin.y * 2
        view.frame.size.height = total
        let full = pixels(view, NSRect(x: 0, y: 0, width: 500, height: total.rounded(.up)))
        let stride = 500 * 4
        // Windows inside wrapped lines (the row 257 wraps) and at the very end.
        let wrapped = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: (text as NSString).range(of: "line 249\n").upperBound + 3), effectiveRange: nil).minY
        for top in [(wrapped + 40).rounded(.down), total.rounded(.up) - 120, 3000] {
            let window = NSRect(x: 0, y: top, width: 500, height: 120)
            let slice = pixels(view, window)
            let expected = Array(full[Int(top) * stride ..< Int(top + 120) * stride])
            #expect(slice == expected)
            #expect(slice.contains { $0 != 0 })
        }
    }

    /// Editing above shifts the numbers below it; the gutter never keeps the old numbering.
    @Test func gutterFollowsEdits() {
        let view = InstructionsEditor.makeTextView(project: false, plain: false)
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 100)
        view.string = (0..<100).map { "line \($0)" }.joined(separator: "\n")
        view.textContainer.map { view.layoutManager?.ensureLayout(for: $0) }
        let window = NSRect(x: 0, y: 1000, width: 500, height: 120)
        let before = pixels(view, window)
        // A wrapped paragraph occupies many visual rows but has only one line number.
        // Adding ordinary one-row lines instead leaves the numbers at a fixed y unchanged.
        view.insertText(String(repeating: "wrapped words ", count: 120) + "\n", replacementRange: NSRange(location: 0, length: 0))
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        let after = pixels(view, window)
        #expect(!after.elementsEqual(before))
        let fresh = InstructionsEditor.makeTextView(project: false, plain: false)
        fresh.frame = view.frame
        fresh.string = view.string
        fresh.layoutManager?.ensureLayout(for: fresh.textContainer!)
        #expect(after.elementsEqual(pixels(fresh, window)))
    }

    /// A replacement after the line index is built renumbers; attribute-only edits keep the index.
    @Test func lineIndexTracksTextEditsOnly() {
        let view = InstructionsEditor.makeTextView(project: false, plain: false)
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 100)
        view.string = (0..<100).map { "line \($0)" }.joined(separator: "\n")
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        let window = NSRect(x: 0, y: 1000, width: 500, height: 120)
        _ = pixels(view, window)
        let builds = view.lineIndexBuilds
        #expect(builds > 0)
        view.textStorage?.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 4))
        _ = pixels(view, window)
        #expect(view.lineIndexBuilds == builds)
        view.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "a\nb\nc\n")
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        _ = pixels(view, window)
        #expect(view.lineIndexBuilds == builds + 1)
    }
}
