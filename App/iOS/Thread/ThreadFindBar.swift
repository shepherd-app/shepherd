import SwiftUI
import ShepherdRemote
import ShepherdUI

/// ⌘F over an iPad's thread (the Mac's `ThreadFindBar`): the bar at the top of the transcript, its matches kept current as the
/// thread changes, and the older history they need. ↩ and ⇧↩ hand a match to the transcript's finder (`ComposerPresentation.find`),
/// which loads older pages until it holds the turn and brings that turn to the top, under the bar. Esc closes it; the composer takes
/// the keyboard back if it had it (`ThreadComposer`). Under the side pane (`composerCovered`) the bar takes no key and no keyboard.
struct PadThreadFindBar: View {
    let find: ThreadFind
    let store: NativeThreadStore
    /// The rows as the transcript lists them (a Project's wake-ups drop out).
    let listed: ([NativeThreadRow]) -> [NativeThreadRow]
    let jump: (String) -> Void
    @Environment(\.threadDetailActive) private var active
    @Environment(\.composerCovered) private var covered
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .trailing) {
            if find.isOpen {
                SHThreadFindBar(query: Bindable(find).query, count: find.countText, focus: $focused,
                                next: { go(forward: true) }, previous: { go(forward: false) }, close: { find.close() })
                    .padding(SHThreadFindMetrics.inset)
                    .onChange(of: find.query) { find.refresh(from: store, force: true, listed: listed) }
                    .onChange(of: store.threadVersion) { find.refresh(from: store, force: false, listed: listed) }
                    .task(id: History(searching: !find.query.isEmpty, cursor: store.olderCursor, session: store.sessionKey)) {
                        await find.loadHistory(from: store, pageLimit: MobileLayout.findPageLimit)
                    }
                    // A text field takes plain keys first: ⇧↩ and Esc come as the bar's key commands.
                    .background {
                        Button("Previous Match") { go(forward: false) }
                            .keyboardShortcut(.return, modifiers: .shift)
                            .disabled(covered)
                            .hidden()
                            .accessibilityHidden(true)
                        Button("Close Find") { find.close() }
                            .keyboardShortcut(.cancelAction)
                            .disabled(covered)
                            .hidden()
                            .accessibilityHidden(true)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        // ⌘F: a key command of the thread's own, so it comes before the system's Find in the menu bar, which would take the key
        // and do nothing (only a thread on screen has one; iPad keeps others mounted behind it).
        .background {
            Button("Find in Thread") { find.open() }
                .keyboardShortcut(MobileShortcut.find.shortcut)
                .disabled(!active || covered)
                .hidden()
                .accessibilityHidden(true)
        }
        .onChange(of: find.openRequests) {
            find.refresh(from: store, force: true, listed: listed)
            if !covered { focused = true }
        }
        .onChange(of: covered && focused, initial: true) { _, hidden in
            if hidden { focused = false }
        }
    }

    private struct History: Equatable {
        let searching: Bool
        let cursor: String?
        let session: String?
    }

    private func go(forward: Bool) {
        // Return ends the field's editing; the bar keeps the keyboard for the next ↩.
        focused = true
        guard let match = find.step(forward: forward) else { return }
        jump(match.entryID)
    }
}
