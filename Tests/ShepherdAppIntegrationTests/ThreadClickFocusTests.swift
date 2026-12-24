import AppKit
import ShepherdCore
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Where the keyboard goes when the open thread is picked again or its text is clicked.
@Suite("Click to type", .mainActorExclusive)
@MainActor
struct ThreadClickFocusTests {
    @Test func pickingTheOpenThreadAgainFocusesItsComposer() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("one", path: app.dir.path)
        let fixtures = (0..<2).map { Fixture.agent("agent-\($0)", in: space, order: $0) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: fixtures))
        let first = fixtures[0].agent.id
        vm.selectAgent(fixtures[1].agent.id)
        let input = vm.threadStores.input(for: first)
        input.setAvailable(true, for: UUID())

        vm.pickSidebarRow(.local(first))
        #expect(input.focusRequest == 0, "a switch is the composer's own claim")
        vm.pickSidebarRow(.local(first))
        #expect(input.focusRequest == 1)
        vm.selectSidebarRow(.local(first))
        #expect(input.focusRequest == 1, "the app reselecting is not a pick")
    }

    @Test(arguments: ["click", "label", "drag", "selection", "button", "field", "shift"])
    func aPlainClickOnTextFocusesTheComposer(_ route: String) throws {
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
        let document = NSView(frame: scroll.bounds)
        let text = NSTextView(frame: NSRect(x: 0, y: 100, width: 200, height: 40))
        text.string = "A reply to read"
        text.isEditable = false
        let button = NSButton(frame: NSRect(x: 0, y: 40, width: 200, height: 40))
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        // What SwiftUI draws selectable text with on macOS 26.
        let label = NSTextField(labelWithString: "A reply to read")
        label.isSelectable = true
        label.frame = NSRect(x: 0, y: 160, width: 200, height: 40)
        let reader = ThreadTextClickReader.Reader(frame: document.bounds)
        for view in [text, label, button, reader] as [NSView] { document.addSubview(view) }
        scroll.documentView = document
        content.addSubview(scroll)
        content.addSubview(field)
        window.contentView = content
        let input = ThreadInput()
        input.setAvailable(true, for: UUID())
        reader.input = input
        reader.buttonDown = { true }
        #expect(window.makeFirstResponder(route == "field" ? field : text))

        let target: NSView = route == "button" ? button : route == "label" ? label : text
        let point = target.convert(NSPoint(x: 10, y: 10), to: nil)
        let press = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
                                                    modifierFlags: route == "shift" ? .shift : [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                    clickCount: 1, pressure: 1))
        reader.handle(press)
        // What the text does with the press.
        Self.click(route == "label" ? label : text, in: window)
        if route == "selection" { text.setSelectedRange(NSRange(location: 0, length: 5)) }
        reader.settle(at: route == "drag" ? NSPoint(x: point.x + 40, y: point.y) : point)

        #expect(input.focusRequest == (["click", "label"].contains(route) ? 1 : 0))
    }

    /// Replies are SwiftUI's selectable `Text`, which answers for its selection unlike a text view does.
    @Test func aPlainClickOnAReplyFocusesTheComposer() async throws {
        let input = ThreadInput()
        input.setAvailable(true, for: UUID())
        let screen = OffscreenWindow(size: CGSize(width: 400, height: 300), ScrollView {
            Text("A reply to read").textSelection(.enabled)
                .background { ThreadTextClickReader(input: input) }
        })
        defer { screen.close() }
        var found: (reader: ThreadTextClickReader.Reader, text: NSView)?
        do {
            try await eventuallyOnMain("the reply's views") {
                screen.layout()
                let reader = Self.view(in: screen.host) { $0 is ThreadTextClickReader.Reader } as? ThreadTextClickReader.Reader
                let text = Self.view(in: screen.host) { ThreadTextClickReader.Reader.isSelectableText($0) }
                if let reader, reader.input != nil, let text { found = (reader, text) }
                return found != nil
            }
        } catch {
            Issue.record("views found: \(Self.names(in: screen.host))")
            throw error
        }
        let (reader, text) = try #require(found)
        reader.buttonDown = { true }
        let point = text.convert(NSPoint(x: text.bounds.midX, y: text.bounds.midY), to: nil)
        let content = try #require(screen.window.contentView)
        let hit = try #require(content.hitTest(content.superview?.convert(point, from: nil) ?? point))
        #expect(Self.click(hit, in: screen.window))
        #expect(!ComposerKeyboard.isHeld(hit), "nothing is selected")

        let press = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                    windowNumber: screen.window.windowNumber, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1))
        reader.handle(press)
        Self.click(hit, in: screen.window)
        reader.settle(at: point)

        #expect(input.focusRequest == 1)
    }

    /// The composer claims the keyboard from inside SwiftUI's update (`applyFocus`). Taken there from a clicked
    /// label's field editor, as a reply's text is in an app linked against the 26 SDK, the reply's words stay blank.
    @Test func theComposerTakesTheKeyboardFromAClickedLabelAfterTheUpdate() async throws {
        let screen = OffscreenWindow(size: CGSize(width: 400, height: 300))
        defer { screen.close() }
        let label = NSTextField(labelWithString: "A reply to read")
        label.isSelectable = true
        label.frame = NSRect(x: 0, y: 100, width: 200, height: 40)
        let composer = ComposerTextField.Field(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        composer.cell = ComposerTextField.Cell(textCell: "")
        composer.isEditable = true
        screen.host.addSubview(label)
        screen.host.addSubview(composer)
        label.selectText(nil)
        let editor = try #require(label.currentEditor(), "the click's field editor")
        #expect(screen.window.firstResponder === editor)

        composer.wantsFocus = true
        composer.applyFocus()

        #expect(screen.window.firstResponder === editor, "still the label's while the update runs")
        try await eventuallyOnMain("the composer has the keyboard") { screen.window.firstResponder === composer.editor }
    }

    /// A field taking the keyboard selects all of its words, so the next keystroke would replace the draft. The composer
    /// takes it back after a click on a reply's text (a clicked label), and after anything else that left it.
    @Test(arguments: ["label", "nothing"])
    func theComposerTakesTheKeyboardBackWithTheSelectionItLeft(_ holder: String) async throws {
        let screen = OffscreenWindow(size: CGSize(width: 400, height: 300))
        defer { screen.close() }
        let label = NSTextField(labelWithString: "A reply to read")
        label.isSelectable = true
        label.frame = NSRect(x: 0, y: 100, width: 200, height: 40)
        let composer = Self.composer(holding: "hello world")
        screen.host.addSubview(label)
        screen.host.addSubview(composer)
        composer.wantsFocus = true
        composer.applyFocus()
        try #require(screen.window.firstResponder === composer.editor)
        composer.editor.setSelectedRange(NSRange(location: 2, length: 3))

        if holder == "label" { label.selectText(nil) } else { screen.window.makeFirstResponder(nil) }
        try #require(screen.window.firstResponder !== composer.editor)
        composer.applyFocus()

        try await eventuallyOnMain("the composer has the keyboard") { screen.window.firstResponder === composer.editor }
        #expect(composer.editor.selectedRange() == NSRange(location: 2, length: 3))
    }

    /// A draft the composer never had the keyboard for, or one put in its place since, is taken at its end.
    @Test(arguments: ["restored", "replaced"])
    func theComposerTakesADraftItHasNoSelectionInAtItsEnd(_ route: String) async throws {
        let model = Draft()
        if route == "restored" { model.text = "hello world" }
        let screen = OffscreenWindow(size: CGSize(width: 400, height: 300), DraftComposer(model: model))
        defer { screen.close() }
        var found: ComposerTextField.Field?
        try await eventuallyOnMain("the composer") {
            screen.layout()
            found = Self.view(in: screen.host) { $0 is ComposerTextField.Field } as? ComposerTextField.Field
            return found != nil
        }
        let composer = try #require(found)
        if route == "replaced" {
            model.focused = true
            try await eventuallyOnMain("the keyboard") { screen.window.firstResponder === composer.editor }
            composer.editor.insertText("a first draft, longer than the next", replacementRange: NSRange(location: NSNotFound, length: 0))
            composer.editor.setSelectedRange(NSRange(location: 2, length: 3))
            screen.window.makeFirstResponder(nil)
            try await eventuallyOnMain("the field knows") { !model.focused }
            model.text = "hello world"
            try await eventuallyOnMain("the new draft") { screen.layout(); return composer.stringValue == "hello world" }
        }

        model.focused = true

        try await eventuallyOnMain("the keyboard") { screen.window.firstResponder === composer.editor }
        #expect(composer.editor.selectedRange() == NSRange(location: 11, length: 0))
    }

    @Observable final class Draft {
        var text = ""
        var focused = false
    }

    private struct DraftComposer: View {
        @Bindable var model: Draft

        var body: some View {
            ComposerTextField(text: $model.text, placeholder: "Message", label: "Message", focus: $model.focused, attach: { _ in })
        }
    }

    private static func composer(holding draft: String) -> ComposerTextField.Field {
        let composer = ComposerTextField.Field(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        composer.cell = ComposerTextField.Cell(textCell: "")
        composer.isEditable = true
        composer.setDraft(draft)
        return composer
    }

    /// Gives `view` the keyboard as a plain click does: a text field taking it any other way selects all of its text.
    @discardableResult
    private static func click(_ view: NSView, in window: NSWindow) -> Bool {
        let took = window.makeFirstResponder(view)
        if view is NSTextField { (window.firstResponder as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: 0)) }
        return took
    }

    private static func names(in root: NSView) -> [String] {
        [NSStringFromClass(type(of: root))] + root.subviews.flatMap { names(in: $0) }
    }

    private static func view(in root: NSView, where matches: (NSView) -> Bool) -> NSView? {
        if matches(root) { return root }
        for child in root.subviews {
            if let found = view(in: child, where: matches) { return found }
        }
        return nil
    }
}
