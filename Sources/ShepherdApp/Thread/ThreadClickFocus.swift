import AppKit
import SwiftUI
import TerminalSurfaceKit
import WebKit

/// What keeps the keyboard when a pick or a click would hand it to the composer.
@MainActor
enum ComposerKeyboard {
    static func isHeld(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if isSurface(responder) { return true }
        if let editor = responder as? NSTextView, editor.isEditable { return true }
        if let text = responder as? NSTextInputClient, text.selectedRange().length > 0 { return true }
        // SwiftUI's selectable `Text` offers itself to Services with nothing selected too, so ask it for the selection.
        guard let requestor = responder.validRequestor(forSendType: .string, returnType: nil) as? NSServicesMenuRequestor
        else { return false }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        return requestor.writeSelection?(to: board, types: [.string]) ?? false
    }

    /// The keyboard is in a terminal or a web page.
    static func isSurface(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView || TerminalSurfaceView.isSurface(current) { return true }
            view = current.superview
        }
        return false
    }
}

/// Gives the composer the keyboard after a plain click on the transcript's text that leaves nothing selected: the
/// text takes the keyboard for its selection, and typing would otherwise go nowhere. Sits in the scroll view's content.
struct ThreadTextClickReader: NSViewRepresentable {
    let input: ThreadInput

    func makeNSView(context: Context) -> Reader { Reader() }

    func updateNSView(_ view: Reader, context: Context) { view.input = input }

    final class Reader: NSView {
        var input: ThreadInput?
        /// Tests stand in for the hardware.
        var buttonDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
        private var monitor: Any?
        /// Where a press on text landed, until its release is judged.
        private var press: NSPoint?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                    MainActor.assumeIsolated { self?.handle(event) }
                    return event
                }
            } else if window == nil, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        func handle(_ event: NSEvent) {
            guard let window, event.window === window else { return }
            if event.type == .leftMouseUp {
                let point = event.locationInWindow
                if press != nil { afterDispatch { $0.settle(at: point) } }
                return
            }
            press = nil
            guard event.clickCount == 1, event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]),
                  NSCursor.current !== NSCursor.pointingHand, isOnText(event.locationInWindow) else { return }
            // A terminal, a web page or a field keeps the keyboard. A composer's own field does not: the text takes it from there.
            let responder = window.firstResponder
            if ComposerKeyboard.isSurface(responder) { return }
            if let editor = responder as? NSTextView, editor.isEditable, !(editor is ComposerTextField.Editor) { return }
            press = event.locationInWindow
            // A text view tracks the drag in a loop of its own, which no monitor sees the release of.
            afterDispatch { reader in
                guard !reader.buttonDown(), let window = reader.window else { return }
                reader.settle(at: window.mouseLocationOutsideOfEventStream)
            }
        }

        /// The release, once the text has had it.
        func settle(at point: NSPoint) {
            guard let start = press else { return }
            press = nil
            guard hypot(point.x - start.x, point.y - start.y) <= 3, let window,
                  !ComposerKeyboard.isHeld(window.firstResponder) else { return }
            input?.focus()
        }

        private func afterDispatch(_ body: @escaping @MainActor @Sendable (Reader) -> Void) {
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    if let self { body(self) }
                }
            }
        }

        /// SwiftUI's selectable `Text` is drawn under a view of its own, which macOS releases name differently: 26 uses a
        /// text field, `SelectionTextField`.
        static func isSelectableText(_ view: NSView) -> Bool {
            if let text = view as? NSText { return text.isSelectable && !text.isEditable }
            if let field = view as? NSTextField { return field.isSelectable && !field.isEditable }
            let name = NSStringFromClass(type(of: view))
            return ["TextInteraction", "TextSelection", "SelectionTextField"].contains { name.contains($0) }
        }

        private func isOnText(_ point: NSPoint) -> Bool {
            guard let scroll = enclosingScrollView, let content = window?.contentView else { return false }
            var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
            guard view?.isDescendant(of: scroll) == true else { return false }
            while let current = view, current !== scroll {
                if Self.isSelectableText(current) { return true }
                if current is NSText || current is NSTextField { return false }
                view = current.superview
            }
            return false
        }
    }
}
