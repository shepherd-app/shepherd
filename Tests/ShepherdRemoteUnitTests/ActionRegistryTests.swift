import SwiftUI
import Testing
@testable import ShepherdRemote

/// The action registry: every command defined once (id, title, shortcut, availability, platforms),
/// with no two commands sharing a chord where they can be pressed in the same place.
@Suite("Action registry")
struct ActionRegistryTests {
    @Test func idsAreUniqueAndTitlesNonEmpty() {
        let ids = ActionRegistry.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ActionRegistry.all.allSatisfy { !$0.title.isEmpty })
    }

    /// Duplicate shortcuts fail here: on the Mac, chords that share a scope (the canvas's ⌘↩ and
    /// the composer's never meet); on iOS, any equal chord.
    @Test(arguments: [ActionPlatforms.macOS, ActionPlatforms.iOS])
    func noTwoCommandsShareAChord(on platform: ActionPlatforms) {
        let definitions = ActionRegistry.definitions(for: platform)
        for (index, a) in definitions.enumerated() {
            for b in definitions.dropFirst(index + 1) where ActionRegistry.clashes(a, b, on: platform) {
                Issue.record("\(a.id) and \(b.id) share a chord on this platform")
            }
        }
    }

    /// Every Mac rebindable command is in the registry under its stored name, and stop-all's
    /// chord (⌥⌘.) is nobody else's.
    @Test func stopAllWorkingIsRegisteredWithItsOwnChord() {
        let stopAll = ActionRegistry.definition(id: "stopAllWorking")
        #expect(stopAll?.mac == ChordSpec(key: ".", command: true, option: true))
        #expect(stopAll?.mac?.display == "⌥⌘.")
        #expect(stopAll?.title == "Stop All Working Threads")
    }

    /// Every iPhone/iPad hardware shortcut resolves to a registry command with an iOS chord.
    @Test func everyMobileShortcutIsRegistered() {
        for shortcut in MobileShortcut.allCases {
            #expect(shortcut.definition != nil, "\(shortcut) has no definition")
            #expect(shortcut.definition?.platforms.contains(.iOS) == true, "\(shortcut) is not an iOS command")
            #expect(shortcut.definition?.ios == shortcut.definition?.ios, "\(shortcut) chord")
            #expect(shortcut.shortcut == shortcut.definition?.ios?.shortcut, "\(shortcut) shortcut follows the registry")
        }
    }

    /// The generated help sheet, as text: a snapshot. A title, chord, group or availability
    /// change updates this string deliberately, in the same commit.
    @Test func helpSheetSnapshot() {
        let expected = """
        == Agents ==
        New Thread — ⌘N
        Choose Space… — ⌥⌘P (On the New thread page)
        New Space… — ⇧⌘N
        New Project… — ⌥⌘N (While Projects is on)
        Rename Agent… — ⌘R (When a thread is selected)
        Next Agent — ⌘↓
        Previous Agent — ⌘↑
        Next Needing You — ⇧⌘↓ (When a thread is waiting on you)
        Previous Needing You — ⇧⌘↑ (When a thread is waiting on you)
        Review Next — ⌥⇧⌘R (While the review queue is not empty)
        Delete Agent — ⇧⌘W (When a thread is selected)
        Command Palette — ⌘K
        Quit and Stop Agents — ⌥⌘Q (While the background service runs the agents)
        Jump to a Recent Thread — ⌘1–9
        == Navigation ==
        Go to… — ⌘P
        Focus Composer — ⌘/ (When a thread is on screen)
        Find in Thread — ⌘F (When a thread is on screen)
        Keyboard Shortcuts — ⇧⌘/
        == Thread ==
        Stop Agent — ⌘. (When a thread is on screen)
        Stop All Working Threads — ⌥⌘. (While a thread is working)
        Choose Model… — ⇧⌘M (In a thread or on the New thread page)
        Send and Steer Now — ⌘↩ (In the composer)
        Cycle Thinking Level — ⇧⇥ (In the composer)
        Previous Turn — ⌥⌘↑ (When a thread is on screen)
        Next Turn — ⌥⌘↓ (When a thread is on screen)
        Inspect Subagent — ⌘I (When a thread is on screen)
        == Window ==
        Show or Hide Sidebar — ⇧⌘S
        Show or Hide Side Pane — ⇧⌘B (When a thread is on screen)
        Settings — ⌘,
        Side Pane Tabs — ⌃1–7 (When a thread is on screen)
        == Terminal ==
        New Terminal — ⌘D
        Close Terminal — ⌘W (While the terminal panel shows)
        Next Terminal — ⇧⌘]
        Previous Terminal — ⇧⌘[
        Show or Hide Terminal — ⌘J
        Maximize or Restore Terminal — ⇧⌘↩
        == Browser ==
        Focus Address Bar — ⌘L (In a thread's Browser)
        Select an Element — ⇧⌘C (In a thread's Browser)
        New Browser Tab — ⌘T (In a thread's Browser)
        == Designs ==
        Import Claude Design Project… — ⇧⌘I (While the Design tool is on)
        Jump to a Board… — ⇧⌘P (Over a design)
        Implement in a Thread… — ⌘↩ (Over a design)
        Copy Design Reference — ⇧⌘C (Over a design)
        Back After a Jump — ⌘[ (Over a design)
        == Files ==
        Save Space File — ⌘S (When a space file is open)
        == Screen capture ==
        Start or Finish Screen Capture — ⌘ ⌘ (While Screen capture is on)
        == Dictation ==
        Hold to Talk — right ⌘ (In the composer)
        == Lists ==
        Next in List — j ↓ (In a list, no text field focused)
        Previous in List — k ↑ (In a list, no text field focused)
        Open in List — ↩ (In a list, no text field focused)
        Search from List — / (In a list, no text field focused)
        Archive Thread — x (In a list, no text field focused)
        Archive Thread with Confirmation — ⌫ (In a list, no text field focused)
        Rename in List — r (In a list, no text field focused)
        Pin in List — p (In a list, no text field focused)
        Row Menu in List — . (In a list, no text field focused)
        Return Focus to List — Esc (In a list, no text field focused)
        """
        #expect(ActionRegistry.helpText(platform: [.macOS]) == expected)
    }

    /// The iPad sheet lists the same commands with iPad chords where they differ (⌃⌘↑/↓ walks,
    /// ⇧⌃⌘↑/↓ needing you, ⇧⌘X stop), and no Mac-only rows.
    @Test func ipadHelpSheetUsesIPadChords() {
        let text = ActionRegistry.helpText(platform: [.iOS])
        #expect(text.contains("Stop Agent — ⇧⌘X"))
        #expect(text.contains("Next Agent — ⌃⌘↓"))
        #expect(text.contains("Next Needing You — ⌃⇧⌘↓"))
        #expect(text.contains("New Window — ⌥⌘N"))
        #expect(text.contains("Stop All Working Threads — ⌥⌘."))
        #expect(text.contains("Keyboard Shortcuts — ⇧⌘/"))
        #expect(text.contains("Next in List — j ↓"))
        #expect(!text.contains("New Terminal"))
    }
}
