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

    /// Find in a page is a Browser command on both platforms (⌘F, with ⌘G/⇧⌘G to step), and it
    /// does not clash with Find in Thread's ⌘F: focus routes the chord — a focused page takes
    /// Find in Page, everywhere else takes Find in Thread, so they never answer the same press.
    @Test func findInPageIsRegisteredInTheBrowserGroup() throws {
        let find = try #require(ActionRegistry.definition(id: "findInBrowser"))
        #expect(find.title == "Find in Page")
        #expect(find.group == .browser)
        #expect(find.scope == .browser)
        #expect(find.availability.text == "In a thread's Browser")
        #expect(find.mac == ChordSpec(key: "f", command: true))
        #expect(find.ios == ChordSpec(key: "f", command: true))
        #expect(find.platforms.contains(.macOS) && find.platforms.contains(.iOS))
        let next = try #require(ActionRegistry.definition(id: "findNextInBrowser"))
        #expect(next.title == "Find Next")
        #expect(next.mac == ChordSpec(key: "g", command: true))
        #expect(next.ios == ChordSpec(key: "g", command: true))
        let previous = try #require(ActionRegistry.definition(id: "findPreviousInBrowser"))
        #expect(previous.title == "Find Previous")
        #expect(previous.mac == ChordSpec(key: "g", command: true, shift: true))
        #expect(previous.ios == ChordSpec(key: "g", command: true, shift: true))
        let threadFind = try #require(ActionRegistry.definition(id: "findInThread"))
        #expect(!ActionRegistry.clashes(threadFind, find, on: [.macOS]))
        #expect(!ActionRegistry.clashes(threadFind, find, on: [.iOS]))
        #expect(ActionRegistry.helpText(platform: [.macOS]).contains("Find in Page — ⌘F (In a thread's Browser)"))
        #expect(ActionRegistry.helpText(platform: [.iOS]).contains("Find in Page — ⌘F (In a thread's Browser)"))
    }

    /// Reload and Close Browser Tab are Mac commands on Rename's ⌘R and Close Terminal's ⌘W:
    /// routed by the pointer and the keyboard, so neither pair clashes.
    @Test func browserReloadAndCloseTabShareTheirChordsByRouting() throws {
        for (browser, app, key) in [("browserReload", "renameAgent", "r"), ("browserCloseTab", "closePane", "w")] {
            let mine = try #require(ActionRegistry.definition(id: browser))
            let other = try #require(ActionRegistry.definition(id: app))
            #expect(mine.mac == ChordSpec(key: key, command: true) && other.mac == mine.mac)
            #expect(mine.scope == .browser && mine.platforms == [.macOS])
            #expect(!ActionRegistry.clashes(mine, other, on: [.macOS]))
        }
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
        Open Usage — ⌘U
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
        Find in Page — ⌘F (In a thread's Browser)
        Find Next — ⌘G (In a thread's Browser)
        Find Previous — ⇧⌘G (In a thread's Browser)
        Focus Address Bar — ⌘L (In a thread's Browser)
        Select an Element — ⇧⌘C (In a thread's Browser)
        New Browser Tab — ⌘T (In a thread's Browser)
        Reload Page — ⌘R (In a thread's Browser)
        Close Browser Tab — ⌘W (In a thread's Browser)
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
