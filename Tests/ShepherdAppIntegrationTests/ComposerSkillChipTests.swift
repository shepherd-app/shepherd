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
