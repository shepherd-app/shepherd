import AppKit
import SwiftUI
import ShepherdRemote
import ShepherdUI

/// ⌘F over the thread on screen (`ThreadFind`): the bar at the top of the transcript, its matches kept current as the thread
/// changes, and the older history they need. ↩ and ⇧↩ hand a match to the thread's finder, which loads older pages until the
/// thread holds its turn and brings that turn to the top, under the bar (it insets the transcript's top while it shows). Esc
/// gives the keyboard back to where it was when the bar opened: the composer, usually.
///
/// Its own view, so typing in it and the thread's changes while it shows redraw the bar, never the thread.
struct ThreadFindBar: View {
    let find: ThreadFind
    let store: NativeThreadStore
    let finder: ThreadFinder
    /// The rows as the thread lists them (a Project's wake-ups drop out).
    let listed: ([NativeThreadRow]) -> [NativeThreadRow]
    @FocusState private var focused: Bool
    @State private var keyboard = KeyboardReturn()

    var body: some View {
        ZStack(alignment: .trailing) {
            if find.isOpen {
                SHThreadFindBar(query: Bindable(find).query, count: find.countText, focus: $focused,
                                next: { go(forward: true) }, previous: { go(forward: false) }, close: close)
                    .padding(SHThreadFindMetrics.inset)
                    .onChange(of: find.query) { find.refresh(from: store, force: true, listed: listed) }
                    .onChange(of: store.threadVersion) { find.refresh(from: store, force: false, listed: listed) }
                    .task(id: History(searching: !find.query.isEmpty, cursor: store.olderCursor, session: store.sessionKey)) {
                        await find.loadHistory(from: store, pageLimit: AppLayout.findPageLimit)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background { KeyboardReturn.Reader(keyboard: keyboard) }
        .onChange(of: find.openRequests) {
            // Asked again with the field already holding the keyboard, it keeps where to return to.
            if !focused { keyboard.remember() }
            find.refresh(from: store, force: true, listed: listed)
            focused = true
        }
    }

    private struct History: Equatable {
        let searching: Bool
        let cursor: String?
        let session: String?
    }

    private func go(forward: Bool) {
        guard let match = find.step(forward: forward) else { NSSound.beep(); return }
        finder.find(match.entryID)
    }

    private func close() {
        keyboard.restore()
        find.close()
    }
}

/// Where the keyboard was before the find bar took it, to give it back on Esc.
@MainActor
final class KeyboardReturn {
    private weak var window: NSWindow?
    private weak var responder: NSResponder?

    func remember() {
        let current = window?.firstResponder
        // A field's text is edited by the window's field editor; the field itself is what takes the keyboard back.
        if let editor = current as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSResponder {
            responder = field
        } else {
            responder = current
        }
    }

    func restore() {
        guard let window, let responder else { return }
        if let view = responder as? NSView, view.window !== window { return }
        window.makeFirstResponder(responder)
        self.responder = nil
    }

    /// Notes the window the bar is in.
    struct Reader: NSViewRepresentable {
        let keyboard: KeyboardReturn

        func makeNSView(context: Context) -> Marker {
            let view = Marker()
            view.keyboard = keyboard
            return view
        }

        func updateNSView(_ view: Marker, context: Context) {
            view.keyboard = keyboard
            keyboard.window = view.window
        }

        final class Marker: NSView {
            weak var keyboard: KeyboardReturn?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                keyboard?.window = window
            }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}
