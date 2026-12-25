import AppKit
import SwiftUI
import Testing
@testable import ShepherdApp

/// The composer's AppKit field as an assistive client sees it: AXValue and AXConfirm reach the
/// draft and the Return handler without a field editor.
@Suite("Composer text field accessibility")
@MainActor
struct ComposerTextFieldTests {
    @Test func axValueReachesTheDraftWithoutAFieldEditor() {
        let field = ComposerTextField.Field()
        field.cell = ComposerTextField.Cell(textCell: "")
        var published = 0
        field.editor.changedText = { published += 1 }
        field.setAccessibilityValue("dictated words")
        #expect(field.stringValue == "dictated words")
        #expect(published == 1)
    }

    @Test func aPickedCommandIsAStepOfUndo() throws {
        let field = ComposerTextField.Field()
        field.cell = ComposerTextField.Cell(textCell: "")
        let editor = field.editor
        editor.owner = field
        editor.allowsUndo = true
        editor.textStorage?.setAttributedString(NSAttributedString(string: "/rev"))
        #expect(editor.replaceDraft("/skill:review "))
        #expect(editor.string == "\u{FFFC} ")
        let undo = try #require(editor.undoManager)
        undo.undo()
        #expect(editor.string == "/rev")
        undo.redo()
        #expect(editor.string == "\u{FFFC} ")
    }

    struct Copied: Sendable, CustomTestStringConvertible {
        let name: String
        let strings: [NSPasteboard.PasteboardType: String]
        let picture: NSPasteboard.PasteboardType
        var pictureFirst = false
        let content: ComposerTextField.Editor.PasteContent
        var testDescription: String { name }
    }

    nonisolated private static let styled: [NSPasteboard.PasteboardType: String] = [.rtf: #"{\rtf1 cells}"#, .string: "cells"]

    @Test(arguments: [
        Copied(name: "styled text", strings: styled, picture: .tiff, content: .text),
        Copied(name: "styled text behind a picture", strings: styled, picture: .png, pictureFirst: true, content: .both),
        Copied(name: "styled text holding a picture", strings: [.rtf: #"{\rtf1 a}"#, .string: "see \u{FFFC}"], picture: .tiff, content: .both),
        Copied(name: "tab-separated cells", strings: [.string: "a\tb"], picture: .tiff, content: .text),
        Copied(name: "cells behind their picture", strings: [.rtf: #"{\rtf1 a}"#, .string: "a\tb"], picture: .tiff, pictureFirst: true,
               content: .text),
        Copied(name: "one cell behind its picture",
               strings: [.html: "<table><tr><td>42</td></tr></table>", .rtf: #"{\rtf1 42}"#, .string: "42"], picture: .tiff,
               pictureFirst: true, content: .text),
        Copied(name: "one cell with no styled text",
               strings: [.html: "<table><tr><td>42</td></tr></table>", .string: "42"], picture: .tiff, pictureFirst: true,
               content: .text),
        Copied(name: "a column of cells behind its picture",
               strings: [.html: "<table><tr><td>1</td></tr><tr><td>2</td></tr></table>", .rtf: #"{\rtf1 1\par 2}"#, .string: "1\n2"],
               picture: .tiff, pictureFirst: true, content: .text),
        Copied(name: "image with fallback text", strings: [.string: "image fallback text"], picture: .tiff, content: .picture),
        Copied(name: "web image", strings: [.html: "<img>", .string: "https://example.com/a.png"], picture: .png, content: .picture),
        Copied(name: "web image with styled text",
               strings: [.html: #"<meta charset="utf-8"><a href="https://example.com"><img src="a.png" alt="Chart"></a>"#,
                         .rtf: #"{\rtf1 Chart}"#, .string: "Chart"], picture: .png, content: .picture),
        Copied(name: "styled text whose HTML has words beside an image",
               strings: [.html: #"<p>Total <img src="a.png"></p>"#, .rtf: #"{\rtf1 Total}"#, .string: "Total"], picture: .png,
               content: .both),
        Copied(name: "styled text whose HTML has no image",
               strings: [.html: "<p>Total</p>", .rtf: #"{\rtf1 Total}"#, .string: "Total"], picture: .png, content: .text),
        Copied(name: "styled attachment only", strings: [.rtf: #"{\rtf1}"#, .string: "\u{FFFC}"], picture: .tiff, content: .picture),
        Copied(name: "a copied file", strings: [.fileURL: "file:///acme-web/a.png", .string: "a\tb"], picture: .tiff, content: .picture),
    ])
    func whatAClipboardWithAPictureIsMainlyOf(_ copied: Copied) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        if copied.pictureFirst { board.setData(Data([0]), forType: copied.picture) }
        for (type, value) in copied.strings { board.setString(value, forType: type) }
        if !copied.pictureFirst { board.setData(Data([0]), forType: copied.picture) }
        #expect(ComposerTextField.Editor.pasteContent(of: board) == copied.content)
    }

    @Test func axConfirmIsTheReturnKey() {
        let field = ComposerTextField.Field()
        var pressed: EventModifiers?
        field.editor.keys[.return] = { press in pressed = press.modifiers; return .handled }
        #expect(field.accessibilityPerformConfirm())
        #expect(pressed == [])
        field.isEnabled = false
        pressed = nil
        _ = field.accessibilityPerformConfirm()
        #expect(pressed == nil)
    }
}
