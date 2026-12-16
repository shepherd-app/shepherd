import SwiftUI
import Testing
import ShepherdRemote

struct MobileShortcutTests {
    /// Every chord is one action's alone, save ⌘F: Find in Thread and Find in Page share it by
    /// focus (the thread's bar behind, the page's when the page has the keyboard), as their
    /// registry pair does.
    @Test func appChordsAreUnique() {
        let chords = MobileShortcut.allCases.filter { $0 != .findInBrowser }.map(\.shortcut)
        #expect(Set(chords).count == chords.count)
        #expect(MobileShortcut.findInBrowser.shortcut == MobileShortcut.find.shortcut)
    }

    @Test(arguments: MobileShortcut.allCases)
    func appChordsLeaveSystemShortcutsAlone(action: MobileShortcut) {
        let commandKeys: [KeyEquivalent] = [
            // iPadOS Home, search, app switcher, new/close window navigation and screenshots.
            "h", .space, .tab, "n", "w", "`", "[", "]", "3", "4",
            // Minimize, Settings, Quit and Print.
            "m", ",", "q", "p",
            // Standard editing and document movement (including the iPadOS Escape alias).
            "a", "b", "c", "f", "i", "u", "v", "x", "z", ".",
            .upArrow, .downArrow, .leftArrow, .rightArrow, .delete,
        ]
        let reserved = commandKeys.map { KeyboardShortcut($0) } + [
            .cancelAction, .defaultAction,
            KeyboardShortcut(.tab, modifiers: [.command, .shift]),
            KeyboardShortcut("z", modifiers: [.command, .shift]),
            KeyboardShortcut("v", modifiers: [.command, .shift, .option]),
            KeyboardShortcut("s", modifiers: [.command, .control]),
        ]
        if action == .newThread {
            // The File menu replaces the system New Window command for this one chord.
            #expect(action.shortcut == KeyboardShortcut("n"))
        } else if action == .goTo {
            // The app has no Print command, so ⌘P is Go to, as on the Mac.
            #expect(action.shortcut == KeyboardShortcut("p"))
        } else if action == .find || action == .findInBrowser {
            // Over a thread, its find bar takes the system's Find chord, as the Mac's Edit ▸ Find… does;
            // over a focused page, Find in Page takes it the same way.
            #expect(action.shortcut == KeyboardShortcut("f"))
        } else {
            #expect(!reserved.contains(action.shortcut))
        }
    }

    /// ⌃⌘↑/↓ walk every thread, so the needing-you walk adds ⇧ (the Mac's ⇧⌘↑/↓ select to a field's start or end on
    /// iPadOS); ⌘/ focuses the composer as on the Mac.
    @Test func needingYouAndFocusComposerChords() {
        #expect(MobileShortcut.previousNeedingYou.shortcut == KeyboardShortcut(.upArrow, modifiers: [.command, .control, .shift]))
        #expect(MobileShortcut.nextNeedingYou.shortcut == KeyboardShortcut(.downArrow, modifiers: [.command, .control, .shift]))
        #expect(MobileShortcut.focusComposer.shortcut == KeyboardShortcut("/"))
        #expect(MobileShortcut.focusComposer.display == "⌘/")
    }

    @Test func newWindowUsesOptionCommandN() {
        #expect(MobileShortcut.newWindow.shortcut == KeyboardShortcut("n", modifiers: [.command, .option]))
    }

    @Test(arguments: [(MobileShortcut.newThread, "⌘N"), (.newWindow, "⌥⌘N"), (.toggleSidebar, "⇧⌘S"), (.search, "⌘K"), (.goTo, "⌘P"), (.find, "⌘F")])
    func chordsReadAsTheMacShowsThem(action: MobileShortcut, display: String) {
        #expect(action.display == display)
    }
}
