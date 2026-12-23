import SwiftUI
import Testing
@testable import ShepherdUI

/// What ↩ means in a field whose Return submits (`SHReturnKey`): ⇧↩ and ⌥↩ add a line, a chord
/// that carries ⌘ or ⌃ is not theirs to take, and an input method that is composing keeps ↩.
@Suite("Return key")
struct ReturnKeyTests {
    @Test(arguments: [
        (EventModifiers([]), SHReturnKey.Action.submit),
        ([.shift], .lineBreak),
        ([.option], .lineBreak),
        ([.shift, .option], .lineBreak),
        ([.command], .submit),
        ([.control], .submit),
        ([.command, .control], .submit),
        ([.shift, .command], .system),
        ([.option, .command], .system),
        ([.shift, .control], .system),
        ([.shift, .option, .command], .system),
    ] as [(EventModifiers, SHReturnKey.Action)])
    func aReturnPressMeansWhatItsModifiersSay(modifiers: EventModifiers, expected: SHReturnKey.Action) {
        #expect(SHReturnKey.action(modifiers: modifiers) == expected)
    }

    @Test(arguments: [
        EventModifiers([]), [.shift], [.option], [.command], [.control], [.shift, .command],
    ] as [EventModifiers])
    func anInputMethodThatIsComposingKeepsReturn(modifiers: EventModifiers) {
        #expect(SHReturnKey.action(modifiers: modifiers, composing: true) == .system)
    }

    @Test(arguments: [
        (EventModifiers([]), false, false, SHComposerKey.send),
        ([], false, true, .pickFirst),
        ([.shift], false, false, nil),
        ([.option], false, false, nil),
        ([.command], false, false, nil),
        ([.control], false, false, nil),
        ([.command], false, true, nil),
        ([], true, false, nil),
        ([], true, true, nil),
    ] as [(EventModifiers, Bool, Bool, SHComposerKey?)])
    func aHardwareReturnInTheTouchComposer(modifiers: EventModifiers, composing: Bool, listOpen: Bool, expected: SHComposerKey?) {
        #expect(SHComposerKey.action(.enter, modifiers: modifiers, composing: composing, listOpen: listOpen) == expected)
    }

    @Test(arguments: [
        (SHComposerKey.Key.tab, EventModifiers([]), true, SHComposerKey.pickFirst),
        (.tab, [], false, nil),
        (.tab, [.shift], true, nil),
        (.escape, [], true, .closeList),
        (.escape, [], false, nil),
        (.escape, [.command], true, nil),
    ] as [(SHComposerKey.Key, EventModifiers, Bool, SHComposerKey?)])
    func tabAndEscActOnlyOnAnOpenList(key: SHComposerKey.Key, modifiers: EventModifiers, listOpen: Bool, expected: SHComposerKey?) {
        #expect(SHComposerKey.action(key, modifiers: modifiers, composing: false, listOpen: listOpen) == expected)
        #expect(SHComposerKey.action(key, modifiers: modifiers, composing: true, listOpen: listOpen) == nil)
    }
}
