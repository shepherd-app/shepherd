import Foundation
import Testing
@testable import ShepherdApp

/// Single-key list navigation: every plain key works in a focused list, and none of them works
/// while a text field, a terminal or a Browser page holds the keyboard — typing keeps its keys.
@Suite("List navigation keys")
struct ListNavigationTests {
    typealias Action = ListNavigation.Action

    /// Physical key codes: j, k, r, p, x, /, ., Return, ↑, ↓, ⌫, ⎋.
    static let keys: [(code: UInt16, chars: String, action: Action)] = [
        (38, "j", .moveNext), (125, "", .moveNext),
        (40, "k", .movePrevious), (126, "", .movePrevious),
        (36, "", .open),
        (44, "/", .focusFilter),
        (7, "x", .archive),
        (51, "", .archiveConfirm),
        (15, "r", .rename),
        (35, "p", .pin),
        (47, ".", .contextMenu),
    ]

    private func act(_ code: UInt16, _ chars: String = "", command: Bool = false, shift: Bool = false,
                     option: Bool = false, control: Bool = false,
                     focus: ListNavigation.Focus = .init(listEngaged: true)) -> Action? {
        ListNavigation.action(keyCode: code, characters: chars, command: command, shift: shift,
                              option: option, control: control, focus: focus)
    }

    @Test func everyKeyWorksInAFocusedList() {
        for key in Self.keys {
            #expect(act(key.code, key.chars) == key.action, "key \(key.code)")
        }
        #expect(act(53, focus: .init(listEngaged: true)) == .returnToList)
        #expect(act(53, focus: .init(threadVisible: true, listAvailable: true)) == .returnToList)
    }

    /// The gate that matters: with a text field focused, every new key is the field's.
    @Test func noKeyWorksWhileATextFieldIsFocused() {
        let focus = ListNavigation.Focus(textFocused: true, listEngaged: true, threadVisible: true, listAvailable: true)
        for key in Self.keys {
            #expect(act(key.code, key.chars, focus: focus) == nil, "key \(key.code)")
        }
        #expect(act(53, focus: focus) == nil)
    }

    @Test func noKeyWorksWhileATerminalBrowserOrSheetHoldsTheKeyboard() {
        for focus in [
            ListNavigation.Focus(terminalFocused: true, listEngaged: true),
            ListNavigation.Focus(browserFocused: true, listEngaged: true),
            ListNavigation.Focus(modalPresented: true, listEngaged: true),
        ] {
            for key in Self.keys {
                #expect(act(key.code, key.chars, focus: focus) == nil, "key \(key.code)")
            }
            #expect(act(53, focus: focus) == nil)
        }
    }

    @Test func plainKeysDoNothingUntilAListIsEngaged() {
        let focus = ListNavigation.Focus(threadVisible: true, listAvailable: true)
        for key in Self.keys {
            #expect(act(key.code, key.chars, focus: focus) == nil, "key \(key.code)")
        }
        // Esc still engages the list from the thread; with no list to return to, it does not.
        #expect(act(53, focus: focus) == .returnToList)
        #expect(act(53, focus: .init(threadVisible: true)) == nil)
        #expect(act(53, focus: .init(listAvailable: true)) == nil)
    }

    @Test func modifiedChordsFallThroughToTheirOwners() {
        #expect(act(38, "j", command: true) == nil, "⌘J is the terminal panel")
        #expect(act(125, "", command: true) == nil, "⌘↓ walks agents")
        #expect(act(125, "", option: true) == nil)
        #expect(act(125, "", shift: true) == nil, "⇧↓ selects in text")
        #expect(act(36, "", shift: true) == nil, "⇧↩")
        #expect(act(51, "", shift: true) == nil, "⇧⌫")
        #expect(act(44, "/", command: true) == nil, "⌘/ focuses the composer")
        #expect(act(53, "", command: true, focus: .init(listEngaged: true)) == nil)
        // Caps-lock letters still count as the plain letter.
        #expect(act(38, "J", shift: true) == .moveNext)
        #expect(act(40, "K", shift: true) == .movePrevious)
    }

    @Test func cursorClampsAtBothEndsAndEntersAtTheNearEnd() {
        #expect(ListNavigation.movedIndex(count: 0, current: nil, delta: 1) == nil)
        #expect(ListNavigation.movedIndex(count: 3, current: nil, delta: 1) == 0)
        #expect(ListNavigation.movedIndex(count: 3, current: nil, delta: -1) == 2)
        #expect(ListNavigation.movedIndex(count: 3, current: 0, delta: -1) == 0)
        #expect(ListNavigation.movedIndex(count: 3, current: 2, delta: 1) == 2)
        #expect(ListNavigation.movedIndex(count: 3, current: 1, delta: 1) == 2)
        #expect(ListNavigation.movedIndex(count: 3, current: 1, delta: -1) == 0)
    }
}
