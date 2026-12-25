import AppKit
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// An orchestrator's plain paragraph is an AppKit label: a click gives it a field editor, and the composer then takes the
/// keyboard back. The test starts the field editor itself: an off-screen window that is not key takes no click.
@Suite("Paragraph click", .mainActorExclusive)
@MainActor
struct ThreadParagraphClickTests {
    static let paragraph = "Every change is now committed to the branch and the checks that cover the thread view "
        + "have passed on this machine without a single failure, so the release note is what is left to write."

    @Test(arguments: [true, false])
    func aClickedPlainParagraphIsDrawnAsItWas(dark: Bool) async throws {
        let screen = OffscreenWindow(size: CGSize(width: 600, height: 200), dark: dark, deckHosting: true,
                                     SHAgentProse([.paragraph(AttributedString(Self.paragraph))])
                                         .environment(\.shProseHalfLeading, true)
                                         .padding(20)
                                         .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        defer { screen.close() }
        var found: NSTextField?
        try await eventuallyOnMain("the paragraph's label") {
            screen.layout()
            found = Self.label(in: screen.host)
            return found.map { $0.frame.height > 20 } ?? false
        }
        let label = try #require(found)
        let elsewhere = NSTextView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        screen.host.addSubview(elsewhere)
        #expect(screen.window.makeFirstResponder(elsewhere))
        let region = label.convert(label.bounds, to: screen.host)
        let rest = FrameTimer.capture(screen, region)
        #expect(rest.ink > 0)

        label.selectText(nil)
        let editor = try #require(label.currentEditor(), "the click's field editor")
        editor.selectedRange = NSRange(location: 0, length: 0)
        #expect(screen.window.makeFirstResponder(elsewhere))
        // The label's new size, if it had one, reaches SwiftUI on a later turn of the main queue.
        for _ in 0..<3 {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            ListPerf.settle(screen)
        }

        #expect(label.convert(label.bounds, to: screen.host) == region)
        #expect(FrameTimer.capture(screen, region) == rest)
    }

    @Test func aClickedPlainParagraphStillCopiesAsPlainText() async throws {
        let screen = OffscreenWindow(size: CGSize(width: 600, height: 200), deckHosting: true,
                                     SHAgentProse([.paragraph(AttributedString(Self.paragraph))])
                                         .environment(\.shProseHalfLeading, true))
        defer { screen.close() }
        var found: NSTextField?
        try await eventuallyOnMain("the paragraph's label") {
            screen.layout()
            found = Self.label(in: screen.host)
            return found != nil
        }
        let label = try #require(found)
        label.selectText(nil)
        let editor = try #require(label.currentEditor() as? NSTextView, "the click's field editor")
        editor.selectedRange = NSRange(location: 0, length: (Self.paragraph as NSString).length)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        #expect(editor.writeSelection(to: pasteboard, types: editor.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == Self.paragraph)
        #expect(pasteboard.availableType(from: [.rtf, .rtfd, .html]) == nil)

        let click = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: editor.convert(NSPoint(x: 4, y: 4), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: screen.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let titles = editor.menu(for: click)?.items.map(\.title) ?? []
        #expect(!titles.contains("Font"))
    }

    private static func label(in root: NSView) -> NSTextField? {
        if let label = root as? NSTextField { return label }
        return root.subviews.lazy.compactMap { label(in: $0) }.first
    }
}
