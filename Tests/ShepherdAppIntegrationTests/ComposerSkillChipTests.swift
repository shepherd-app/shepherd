import AppKit
import Foundation
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// A skill in the draft ("/skill:debug") is one inline chip in the composer's field: the draft
/// stays plain text, ⌫ after the chip takes the whole skill, and the caret never lands inside it.
@Suite("Composer skill chip", .mainActorExclusive)
@MainActor
struct ComposerSkillChipTests {
    @MainActor private final class Draft {
        var text: String
        var focused: Bool
        init(text: String, focused: Bool) {
            self.text = text
            self.focused = focused
        }
    }

    /// A composer field holding `text`, once its editor has the keyboard. Unfocused, it renders first and then takes focus.
    private func composer(_ text: String, focused: Bool = true) async throws
        -> (window: OffscreenWindow, draft: Draft, render: @MainActor () -> Void, editor: ComposerTextField.Editor) {
        let draft = Draft(text: text, focused: focused)
        let window = OffscreenWindow(size: CGSize(width: 500, height: 200))
        func render() {
            window.show(ComposerTextField(text: Binding(get: { draft.text }, set: { draft.text = $0 }), placeholder: "Message",
                                          label: "Message", focus: Binding(get: { draft.focused }, set: { draft.focused = $0 }),
                                          attach: { _ in }))
        }
        render()
        if !focused {
            draft.focused = true
            render()
        }
        do {
            try await eventuallyOnMain("the native composer editor to focus") { window.window.firstResponder is ComposerTextField.Editor }
            let editor = try #require(window.window.firstResponder as? ComposerTextField.Editor)
            return (window, draft, render, editor)
        } catch {
            window.close()
            throw error
        }
    }

    @Test func aSkillIsOneChipThatDeletesWhole() async throws {
        let (window, draft, render, editor) = try await composer("")
        defer { window.close() }

        draft.text = "fix the login bug /skill:debug "
        render()
        try await eventuallyOnMain("the skill to become a chip") { editor.string == "fix the login bug \u{FFFC} " }
        #expect(editor.textStorage?.attribute(.attachment, at: 18, effectiveRange: nil) is SHSkillChipAttachment)

        // Typing after the chip keeps the skill and adds plain words.
        editor.insertText("and add a test", replacementRange: editor.selectedRange())
        #expect(draft.text == "fix the login bug /skill:debug and add a test")
        #expect(!(editor.textStorage?.attribute(.attachment, at: 21, effectiveRange: nil) is NSTextAttachment), "typed words are not chips")

        // The caret right after the chip: ⌫ takes the whole skill.
        editor.setSelectedRange(NSRange(location: 19, length: 0))
        editor.deleteBackward(nil)
        #expect(draft.text == "fix the login bug  and add a test")
        #expect(editor.string == draft.text)
    }

    /// Words typed or closed up against a chip would join the skill's name, so a space keeps them apart: what is drawn
    /// is what is sent.
    @Test func wordsNeverJoinAChipsName() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug today")
        defer { window.close() }
        let undo = try #require(editor.undoManager)
        func typed(_ text: String, at location: Int) {
            editor.setSelectedRange(NSRange(location: location, length: 0))
            for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        }
        typed("qr", at: 5)
        #expect(draft.text == "fix /skill:debug qr today")
        #expect(editor.string == "fix \u{FFFC} qr today")
        #expect(editor.selectedRange() == NSRange(location: 8, length: 0))
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        undo.undo()
        #expect(draft.text == "fix /skill:debug today")

        typed("ab", at: 4)
        #expect(draft.text == "fix ab /skill:debug today")
        #expect(editor.selectedRange() == NSRange(location: 6, length: 0))

        // ⌫ on the space after the chip moves the caret back to it instead of joining the words.
        editor.setSelectedRange(NSRange(location: 9, length: 0))
        editor.deleteBackward(nil)
        #expect(draft.text == "fix ab /skill:debug today")
        #expect(editor.selectedRange() == NSRange(location: 8, length: 0))
        editor.deleteBackward(nil)
        #expect(draft.text == "fix ab  today")

        editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
        editor.insertText("done", replacementRange: editor.selectedRange())
        #expect(draft.text == "done")
    }

    /// Pasted words get the same space, and the paste is not taken for a refused one (which beeps).
    @Test func pastedWordsNeverJoinAChipsName() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug")
        defer { window.close() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([.string], owner: nil)
        board.setString("now", forType: .string)
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        #expect(editor.readSelection(from: board, type: .string))
        #expect(draft.text == "fix /skill:debug now")
    }

    /// An input method composing right after a chip starts its word past a space.
    @Test func composingBesideAChipStartsItsOwnWord() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug")
        defer { window.close() }
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.insertText("\u{306B}", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(draft.text == "fix /skill:debug \u{306B}")
    }

    /// ⌫ on the space a chip needs only moves the caret: the next undo takes back the last words, not a selection.
    @Test func deletingTheSpaceBesideAChipAddsNoUndoStep() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug today")
        defer { window.close() }
        let undo = try #require(editor.undoManager)
        editor.insertText("!", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        editor.breakUndoCoalescing()
        editor.setSelectedRange(NSRange(location: 4, length: 0))
        editor.deleteBackward(nil)
        #expect(editor.selectedRange() == NSRange(location: 3, length: 0))
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        undo.undo()
        #expect(draft.text == "fix /skill:debug today")
    }

    /// Composing over a selection that touches a chip starts its own word too.
    @Test func composingOverASelectionBesideAChipStartsItsOwnWord() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug now")
        defer { window.close() }
        editor.setSelectedRange(NSRange(location: 5, length: 1))
        editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.insertText("\u{306B}", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(draft.text == "fix /skill:debug \u{306B}now")
    }

    /// ⌃T and the Edit menu's case commands hand AppKit a chip as a bare attachment character: the chip stays.
    @Test func transposingAndRecasingLeaveAChipWhole() async throws {
        let (window, draft, _, editor) = try await composer("ab /skill:debug cd")
        defer { window.close() }
        for caret in [3, 4] {
            editor.setSelectedRange(NSRange(location: caret, length: 0))
            editor.transpose(nil)
            #expect(draft.text == "ab /skill:debug cd", "transpose at \(caret)")
        }
        // The case commands change the words around the chip, never its name.
        editor.selectAll(nil)
        editor.uppercaseWord(nil)
        #expect(draft.text == "AB /skill:debug CD")
        #expect(isChip(editor, at: 3))
        editor.selectAll(nil)
        editor.lowercaseWord(nil)
        #expect(draft.text == "ab /skill:debug cd")
        #expect(isChip(editor, at: 3))

        // Away from the chip they still work.
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.transpose(nil)
        #expect(draft.text == "ba /skill:debug cd")
    }

    /// ⌃K keeps only bare attachment characters: ⌃Y gives each chip its skill back.
    @Test func aKilledChipYanksBackWithItsSkill() async throws {
        let (window, draft, _, editor) = try await composer("ab /skill:debug cd /skill:review")
        defer { window.close() }
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        editor.deleteToEndOfParagraph(nil)
        #expect(draft.text == "ab")
        editor.yank(nil)
        #expect(draft.text == "ab /skill:debug cd /skill:review")
        #expect(isChip(editor, at: 3))
        #expect(isChip(editor, at: 8))

        // Yanked against words, the chip keeps its space.
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.deleteToEndOfParagraph(nil)
        editor.insertText("xy", replacementRange: editor.selectedRange())
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.yank(nil)
        #expect(draft.text.hasPrefix("xab /skill:debug cd /skill:review y"), "\(draft.text)")
    }

    /// A copied chip pastes as a chip, a space kept between it and the words around it.
    @Test(arguments: [("", "/skill:debug"), ("ab cd", "/skill:debug ab cd"), ("fix  the bug", "fix /skill:debug the bug")])
    func aPastedChipStaysAWholeWord(_ words: String, _ pasted: String) async throws {
        let (window, draft, render, editor) = try await composer("/skill:debug")
        defer { window.close() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        editor.pasteboard = { board }
        editor.selectAll(nil)
        #expect(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
        draft.text = words
        render()
        let caret = words.hasPrefix("fix") ? 4 : 0
        editor.setSelectedRange(NSRange(location: caret, length: 0))

        editor.paste(nil)
        #expect(draft.text == pasted)
        #expect(isChip(editor, at: caret))
        editor.insertText("x", replacementRange: editor.selectedRange())
        #expect(draft.text.contains("/skill:debug x"), "\(draft.text)")
    }

    /// A field that never held a chip takes one too: it has to be made able to hold it.
    @Test func aChipPastedAfterAWordKeepsItsSpace() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        do {
            let (window, _, _, source) = try await composer("/skill:debug")
            defer { window.close() }
            source.selectAll(nil)
            #expect(source.writeSelection(to: board, types: source.writablePasteboardTypes))
        }
        let (window, draft, _, editor) = try await composer("cd")
        defer { window.close() }
        editor.pasteboard = { board }

        editor.paste(nil)
        #expect(draft.text == "cd /skill:debug")
        #expect(isChip(editor, at: 3))
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))
        #expect(isChip(editor, at: 3))
        #expect(field.draftText == draft.text)
    }

    /// A draft kept with a skill (a relaunch, a restored send) shows its chip once the field takes the keyboard.
    @Test func aChipSurvivesTheFieldTakingTheKeyboard() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug now", focused: false)
        defer { window.close() }
        #expect(editor.string == "fix \u{FFFC} now")
        #expect(draft.text == "fix /skill:debug now")
    }

    /// Losing the keyboard ends editing: the cell takes the editor's words, and the draft still shows its skill as a chip.
    @Test func aChipSurvivesTheFieldLosingTheKeyboard() async throws {
        let (window, draft, render, editor) = try await composer("fix /skill:debug now")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        #expect(editor.string == "fix \u{FFFC} now")

        draft.focused = false
        render()
        try await eventuallyOnMain("the field to give up the keyboard") { field.currentEditor() == nil }
        render()
        try await eventuallyOnMain("the idle cell to hold the chip") {
            window.layout()
            return field.attributedStringValue.attribute(.attachment, at: 4, effectiveRange: nil) is SHSkillChipAttachment
        }
        #expect(draft.text == "fix /skill:debug now")
    }

    /// AppKit reloads the editor from the cell when editing begins. A field that loses the keyboard and takes it
    /// back before the next render must still repair the chip the reload may have dropped, and keep the skill.
    @Test func aChipSurvivesLosingAndRetakingTheKeyboardInOneTurn() async throws {
        let (window, draft, render, editor) = try await composer("fix /skill:debug now")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        #expect(editor.string == "fix \u{FFFC} now")

        #expect(window.window.makeFirstResponder(nil))
        #expect(window.window.makeFirstResponder(field))
        #expect(!field.trustsPublished, "the editor was reloaded from the cell: the field no longer trusts the words it published")
        try await eventuallyOnMain("the editor to show the chip again") {
            render()
            return editor.textStorage?.attribute(.attachment, at: 4, effectiveRange: nil) is SHSkillChipAttachment
        }
        #expect(draft.text == "fix /skill:debug now")

        editor.insertText("x", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        #expect(draft.text == "fix /skill:debug nowx")
    }

    /// Where the selection is left, in the draft's offsets: the draft is "fix /skill:debug now please".
    static let selections = [NSRange(location: 0, length: 0), NSRange(location: 2, length: 0),
                             NSRange(location: 18, length: 0), NSRange(location: 1, length: 2),
                             NSRange(location: 2, length: 17), NSRange(location: 27, length: 0)]

    /// The keyboard leaves and comes back: to nothing, to a clicked reply's label, or to another field's editor. It comes
    /// back through the composer's focus (`applyFocus`) or straight to the field, as the find bar gives it back on Esc
    /// and on its X. The chip, the selection and the skill that is sent are all as they were, with or without a render
    /// between.
    @Test(arguments: ["nothing", "label", "field"], ["focus", "focus after a render", "find bar"])
    func aChipAndTheSelectionSurviveTheKeyboardLeaving(_ holder: String, _ back: String) async throws {
        for selection in Self.selections {
            let (window, draft, render, editor) = try await composer("fix /skill:debug now please")
            defer { window.close() }
            let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
            editor.setSelectedRange(field.editorRange(selection))
            let shown = editor.selectedRange()

            try leave(holder, window: window)
            #expect(SHSkillChips.text(of: field.attributedStringValue) == draft.text, "the idle field still holds the skill")
            if back == "focus after a render" { render() }
            if back == "find bar" {
                #expect(window.window.makeFirstResponder(field))
            } else {
                draft.focused = true
                field.wantsFocus = true
                field.applyFocus()
                try await eventuallyOnMain("the keyboard") { window.window.firstResponder === editor }
            }

            #expect(isChip(editor, at: 4), "\(selection)")
            #expect(editor.selectedRange() == shown, "\(selection)")
            render()
            #expect(isChip(editor, at: 4), "\(selection)")
            #expect(editor.selectedRange() == shown, "\(selection) after a render")
            let typed = (draft.text as NSString).replacingCharacters(in: field.draftRange(shown), with: "Z")
            editor.insertText("Z", replacementRange: shown)
            #expect(draft.text == typed, "\(selection)")
        }
    }

    /// A click on the unfocused field starts editing through the cell's other entry, at the click.
    @Test func aChipSurvivesEditingStartingAtAClick() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug now")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        #expect(window.window.makeFirstResponder(nil))

        field.cell?.edit(withFrame: field.bounds, in: field, editor: field.editor, delegate: field, event: nil)

        #expect(isChip(editor, at: 4))
        #expect(field.draftText == draft.text)
    }

    /// A draft with a skill put in the field while it is being edited keeps the caret the first time the keyboard leaves.
    @Test(arguments: [0, 1, 6])
    func aChipDraftedWhileEditingKeepsTheCaretTheFirstTime(_ caret: Int) async throws {
        let (window, draft, render, editor) = try await composer("")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        draft.text = "/skill:debug fix the login bug"
        // As the update does it, with nothing between it and the keyboard leaving that would copy the editor's words back.
        field.setDraft(draft.text)
        editor.setSelectedRange(NSRange(location: caret, length: 0))

        #expect(window.window.makeFirstResponder(nil))
        render()
        #expect(window.window.makeFirstResponder(field))

        #expect(editor.selectedRange() == NSRange(location: caret, length: 0))
        #expect(isChip(editor, at: 0))
    }

    @Test func undoStillWorksAfterTheKeyboardLeavesAndComesBack() async throws {
        let (window, draft, _, editor) = try await composer("fix /skill:debug ")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        let undo = try #require(editor.undoManager)
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))

        editor.breakUndoCoalescing()
        editor.insertText("now", replacementRange: editor.selectedRange())
        #expect(draft.text == "fix /skill:debug now")
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        undo.undo()
        #expect(draft.text == "fix /skill:debug ")

        editor.setSelectedRange(NSRange(location: 6, length: 0))
        editor.breakUndoCoalescing()
        editor.deleteBackward(nil)
        editor.deleteBackward(nil)
        #expect(draft.text == "fix ")
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        undo.undo()
        #expect(draft.text == "fix /skill:debug ")
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))
        #expect(isChip(editor, at: 4))
        #expect(field.draftText == "fix /skill:debug ")
    }

    /// What was typed before the keyboard left undoes after it is back, and redoes.
    @Test(arguments: ["nothing", "label", "field"], ["fix /skill:debug now", "fix the bug now"])
    func whatWasTypedBeforeTheKeyboardLeftStillUndoes(_ holder: String, _ text: String) async throws {
        let (window, draft, render, editor) = try await composer(text)
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        let undo = try #require(editor.undoManager)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.insertText("q", replacementRange: editor.selectedRange())
        let typed = draft.text
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }

        for _ in 0..<2 {
            try leave(holder, window: window)
            render()
            #expect(window.window.makeFirstResponder(field))
        }

        undo.undo()
        #expect(draft.text == text)
        #expect(field.draftText == text)
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        undo.redo()
        #expect(draft.text == typed)
    }

    /// A question takes the field out of the card; the one that comes back has the caret, the selection and the history,
    /// whether it asks for the keyboard as it appears or an update later, as the composer does.
    @Test(arguments: [NSRange(location: 0, length: 0), NSRange(location: 2, length: 0), NSRange(location: 1, length: 4)],
          ["fix /skill:debug now", "fix the bug now", ""])
    func theFieldComingBackKeepsWhatTheOneBeforeHad(_ selection: NSRange, _ text: String) async throws {
        try await expectTheFieldBack(selection, text, claimed: false)
        try await expectTheFieldBack(selection, text, claimed: true)
    }

    private func expectTheFieldBack(_ selection: NSRange, _ text: String, claimed: Bool) async throws {
        var draft = text
        var focused = true
        let caret = ComposerCaret()
        let window = OffscreenWindow(size: CGSize(width: 500, height: 200))
        defer { window.close() }
        func render(field shown: Bool) {
            window.show(VStack {
                if shown {
                    ComposerTextField(text: Binding(get: { draft }, set: { draft = $0 }), caret: caret, placeholder: "Message",
                                      label: "Message", focus: Binding(get: { focused }, set: { focused = $0 }), attach: { _ in })
                } else {
                    Text("Question")
                }
            })
        }
        func editor() async throws -> ComposerTextField.Editor {
            try await eventuallyOnMain("the editor to focus") { window.window.firstResponder is ComposerTextField.Editor }
            return try #require(window.window.firstResponder as? ComposerTextField.Editor)
        }
        render(field: true)
        let first = try await editor()
        first.insertText("q", replacementRange: NSRange(location: (first.string as NSString).length, length: 0))
        let typed = draft
        let undo = try #require(first.undoManager)
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        let length = (first.string as NSString).length
        first.setSelectedRange(NSRange(location: min(selection.location, length),
                                       length: min(selection.length, length - min(selection.location, length))))
        let left = first.selectedRange()

        focused = false
        render(field: false)
        try await eventuallyOnMain("the field to leave") { window.window.firstResponder !== first }
        focused = !claimed
        render(field: true)
        if claimed {
            focused = true
            render(field: true)
        }
        let second = try await editor()

        #expect(second.selectedRange() == left)
        // Dictation and ⌫ read the caret from here, before the selection moves again.
        let field = try #require((second.delegate as AnyObject?) as? ComposerTextField.Field)
        #expect(caret.range == field.draftRange(left))
        #expect(SHSkillChips.text(of: try #require(second.textStorage)) == typed)
        second.undoManager?.undo()
        #expect(draft == text)
    }

    @Test(arguments: ["look today", "/skill:review look today"])
    func aTypedTokenStaysWordsThroughAQuestionCard(_ start: String) async throws {
        var draft = start
        var focused = true
        let caret = ComposerCaret()
        let window = OffscreenWindow(size: CGSize(width: 500, height: 200))
        defer { window.close() }
        func render(field shown: Bool) {
            window.show(VStack {
                if shown {
                    ComposerTextField(text: Binding(get: { draft }, set: { draft = $0 }), caret: caret, placeholder: "Message",
                                      label: "Message", focus: Binding(get: { focused }, set: { focused = $0 }), attach: { _ in })
                } else {
                    Text("Question")
                }
            })
        }
        func editor() async throws -> ComposerTextField.Editor {
            try await eventuallyOnMain("the editor to focus") { window.window.firstResponder is ComposerTextField.Editor }
            return try #require(window.window.firstResponder as? ComposerTextField.Editor)
        }
        render(field: true)
        let first = try await editor()
        first.insertText(" /skill:debug", replacementRange: NSRange(location: (first.string as NSString).length, length: 0))
        let typed = draft
        let shown = first.string
        let undo = try #require(first.undoManager)
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }

        focused = false
        render(field: false)
        try await eventuallyOnMain("the field to leave") { window.window.firstResponder !== first }
        focused = true
        render(field: true)
        let second = try await editor()

        #expect(second.string == shown)
        #expect(draft == typed)
        second.undoManager?.undo()
        #expect(draft == start)
    }

    /// A draft replaced from outside takes the history with it: its offsets are the old words'.
    @Test func aReplacedDraftHasNothingToUndo() async throws {
        let (window, draft, render, editor) = try await composer("fix the bug now")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        editor.insertText(" and test it", replacementRange: editor.selectedRange())
        try leave("nothing", window: window)
        draft.text = "no"
        render()
        #expect(window.window.makeFirstResponder(field))
        let undo = try #require(editor.undoManager)
        #expect(!undo.canUndo)
        #expect(draft.text == "no")
    }

    /// Another client, a suggestion, or a send and a restore put a different draft in the field.
    @Test(arguments: [true, false])
    func aDraftReplacedFromOutsideKeepsItsSkill(_ focused: Bool) async throws {
        let (window, draft, render, editor) = try await composer("first /skill:debug words")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        for text in ["second /skill:review words", "no skill", "/skill:debug again"] {
            if !focused { try leave("nothing", window: window) }
            draft.text = text
            render()
            if !focused { #expect(window.window.makeFirstResponder(field)) }
            #expect(field.draftText == text)
            #expect(editor.selectedRange() == NSRange(location: (editor.string as NSString).length, length: 0))
            editor.breakUndoCoalescing()
            editor.insertText("!", replacementRange: editor.selectedRange())
            #expect(draft.text == text + "!")
            expectFieldStyle(editor, field)
            let undo = try #require(editor.undoManager)
            try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
            undo.undo()
            #expect(draft.text == text)
            try leave("nothing", window: window)
            #expect(window.window.makeFirstResponder(field))
            #expect(field.draftText == text)
        }
    }

    @Test func aChipSurvivesAnAppearanceChangeAndThenTheKeyboardLeaving() async throws {
        let (window, draft, render, editor) = try await composer("fix /skill:debug now")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        window.window.appearance = NSAppearance(named: .aqua)
        window.host.appearance = window.window.appearance
        render()
        let style = field.styleVersion

        window.window.appearance = NSAppearance(named: .darkAqua)
        window.host.appearance = window.window.appearance
        try await eventuallyOnMain("the chips to redraw") {
            render()
            window.layout()
            return field.styleVersion != style && field.chipsStyle == field.styleVersion
        }
        #expect(editor.selectedRange() == NSRange(location: 2, length: 0))
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))

        #expect(isChip(editor, at: 4))
        #expect(editor.selectedRange() == NSRange(location: 2, length: 0))
        #expect(field.draftText == draft.text)
    }

    /// A skill spelled out by hand is words: a new appearance leaves it so, with what was typed still undoable.
    @Test(arguments: ["look today", "/skill:review look today"])
    func aTypedTokenStaysWordsThroughAnAppearanceChange(_ start: String) async throws {
        let (window, draft, render, editor) = try await composer(start)
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        window.window.appearance = NSAppearance(named: .aqua)
        window.host.appearance = window.window.appearance
        render()
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText(" /skill:debug", replacementRange: editor.selectedRange())
        let shown = editor.string
        let typed = draft.text
        let undo = try #require(editor.undoManager)
        try await eventuallyOnMain("the undo group to close") { undo.groupingLevel == 0 }
        let style = field.styleVersion

        window.window.appearance = NSAppearance(named: .darkAqua)
        window.host.appearance = window.window.appearance
        try await eventuallyOnMain("the new style") {
            render()
            window.layout()
            return field.styleVersion != style && field.chipsStyle == field.styleVersion
        }
        #expect(editor.string == shown)
        #expect(draft.text == typed)
        undo.undo()
        #expect(draft.text == start)
    }

    /// The composer's line spacing is on the words an editor takes back from its field.
    @Test func linesKeepTheirSpacingAfterTheKeyboardLeaves() async throws {
        var text = "one\ntwo\nthree"
        var focused = true
        let window = OffscreenWindow(size: CGSize(width: 500, height: 200))
        defer { window.close() }
        window.show(ComposerTextField(text: Binding(get: { text }, set: { text = $0 }), placeholder: "Message", label: "Message",
                                      focus: Binding(get: { focused }, set: { focused = $0 }), attach: { _ in }, lineSpacing: 5))
        try await eventuallyOnMain("the editor to focus") { window.window.firstResponder is ComposerTextField.Editor }
        let editor = try #require(window.window.firstResponder as? ComposerTextField.Editor)
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        func spacing() -> CGFloat? {
            (editor.textStorage?.attribute(.paragraphStyle, at: 4, effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing
        }
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))
        #expect(spacing() == 5)
    }

    /// A field that held a chip styles its words itself: deleted, they still follow the appearance.
    @Test func wordsKeepTheFieldsStyleAfterTheirChipIsDeleted() async throws {
        let (window, draft, render, editor) = try await composer("/skill:debug")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))
        editor.deleteBackward(nil)
        #expect(draft.text == "")
        editor.insertText("words", replacementRange: editor.selectedRange())
        expectFieldStyle(editor, field)

        window.window.appearance = NSAppearance(named: .aqua)
        window.host.appearance = window.window.appearance
        render()
        let style = field.styleVersion
        window.window.appearance = NSAppearance(named: .darkAqua)
        window.host.appearance = window.window.appearance
        try await eventuallyOnMain("the new style") { render(); return field.styleVersion != style }
        render()

        #expect(draft.text == "words")
        expectFieldStyle(editor, field)
    }

    private func expectFieldStyle(_ editor: NSTextView, _ field: ComposerTextField.Field) {
        guard let storage = editor.textStorage else { return }
        for at in 0..<storage.length where storage.attribute(.attachment, at: at, effectiveRange: nil) == nil {
            #expect(storage.attribute(.font, at: at, effectiveRange: nil) as? NSFont == field.font, "at \(at) of \(editor.string)")
            #expect(storage.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor == field.textColor, "at \(at)")
        }
    }

    /// Copy, and so cut and a dragged selection, spells the skill out: never the attachment character.
    @Test func aCopiedChipIsItsSkill() async throws {
        let (window, _, _, editor) = try await composer("fix /skill:debug now")
        defer { window.close() }
        let field = try #require((editor.delegate as AnyObject?) as? ComposerTextField.Field)
        try leave("nothing", window: window)
        #expect(window.window.makeFirstResponder(field))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
        #expect(editor.writeSelection(to: pasteboard, types: editor.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == "fix /skill:debug now")
        #expect(pasteboard.availableType(from: [.rtf, .rtfd, .html]) == nil)
        #expect(!editor.readablePasteboardTypes.contains(.rtf), "what comes in is plain words")
    }

    private func leave(_ holder: String, window: OffscreenWindow) throws {
        switch holder {
        case "label":
            let label = NSTextField(labelWithString: "A reply to read")
            label.isSelectable = true
            label.frame = NSRect(x: 0, y: 150, width: 200, height: 40)
            window.host.addSubview(label)
            label.selectText(nil)
            try #require(window.window.firstResponder === label.currentEditor())
        case "field":
            let other = NSTextField(frame: NSRect(x: 0, y: 150, width: 200, height: 30))
            window.host.addSubview(other)
            try #require(window.window.makeFirstResponder(other))
        default:
            try #require(window.window.makeFirstResponder(nil))
        }
    }

    private func isChip(_ editor: NSTextView, at location: Int) -> Bool {
        editor.textStorage?.attribute(.attachment, at: location, effectiveRange: nil) is SHSkillChipAttachment
    }

    @Test func rangesMapAcrossAChip() throws {
        let font = NSFont.systemFont(ofSize: 13)
        func chips(_ text: String) -> NSAttributedString? {
            SHSkillChips.attributed(text, tokens: ComposerSkillToken.ranges(in: text), name: ComposerSkillToken.name, attributes: [.font: font])
        }
        let shown = try #require(chips("a /skill:debug b"))
        #expect(shown.string == "a \u{FFFC} b")
        #expect(SHSkillChips.text(of: shown) == "a /skill:debug b")
        #expect(SHSkillChips.draftRange(NSRange(location: 3, length: 2), in: shown) == NSRange(location: 14, length: 2))
        #expect(SHSkillChips.fieldRange(NSRange(location: 16, length: 0), in: shown) == NSRange(location: 5, length: 0))
        // A draft offset inside the token lands after the chip.
        #expect(SHSkillChips.fieldRange(NSRange(location: 6, length: 0), in: shown) == NSRange(location: 3, length: 0))
        #expect(chips("costs $5 and/or /tmp") == nil)
    }
}
