import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import ShepherdSpeech

/// The three image-capable composers own their field editor. SwiftUI's plain field editor
/// consumes native Paste before `onPasteCommand` can receive an image. Keep AppKit's editing,
/// undo and text paste; only image/file paste and the composer's explicit keys are different.
struct ComposerTextField: NSViewRepresentable {
    @Binding var text: String
    var caret: ComposerCaret?
    let placeholder: String
    let label: String
    let focus: Binding<Bool>
    let attach: ([NSItemProvider]) -> Void
    var lineSpacing: CGFloat = 0
    /// The words' size: `body`, or New thread's larger 15pt (the boards' hero `.ta`).
    var size: CGFloat = SHTextStyle.body.size
    /// While dictation listens: the words still settling (drawn `textTertiary`) and where the caret stays.
    var dictation: Dictation?
    private var keys: [KeyEquivalent: (Press) -> KeyPress.Result] = [:]
    private var referencePaste: (([DesignReference]) -> Void)?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var appearance

    @MainActor struct Press {
        let modifiers: EventModifiers
        let editor: NSTextView
        var composing: Bool { editor.hasMarkedText() }
        func lineBreak() -> KeyPress.Result? {
            switch SHReturnKey.action(modifiers: modifiers, composing: composing) {
            case .submit: nil
            case .system: .ignored
            case .lineBreak: SHReturnKey.insertLineBreak(in: editor) ? .handled : .ignored
            }
        }
    }

    init(text: Binding<String>, caret: ComposerCaret? = nil, placeholder: String,
         label: String, focus: Binding<Bool>, attach: @escaping ([NSItemProvider]) -> Void,
         lineSpacing: CGFloat = 0, size: CGFloat = SHTextStyle.body.size) {
        _text = text
        self.size = size
        self.caret = caret
        self.placeholder = placeholder
        self.label = label
        self.focus = focus
        self.attach = attach
        self.lineSpacing = lineSpacing
    }

    /// Dictation's words in the draft (`DictationInsertion`), in UTF-16 offsets of the draft.
    typealias Dictation = DictationDisplay

    /// Shows dictation's settling words lighter and keeps the caret after the heard words.
    func dictating(_ dictation: Dictation?) -> Self {
        var copy = self
        copy.dictation = dictation
        return copy
    }

    func onComposerKey(_ key: KeyEquivalent, perform: @escaping (Press) -> KeyPress.Result) -> Self {
        var copy = self
        copy.keys[key] = perform
        return copy
    }

    /// Design references in pasted text become chips through `perform` (the text around them is pasted as text). Read
    /// at paste only: typing never looks for a reference. Without it, a paste is plain text.
    func onReferencePaste(_ perform: (([DesignReference]) -> Void)?) -> Self {
        var copy = self
        copy.referencePaste = perform
        return copy
    }

    func onComposerKey(_ key: KeyEquivalent, perform: @escaping () -> KeyPress.Result) -> Self {
        onComposerKey(key) { _ in perform() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// The editor outlives its field (`ComposerCaret.editor`): it lets go of what reaches back into the composer.
    static func dismantleNSView(_ field: Field, coordinator: Coordinator) {
        guard field.editor.owner === field else { return }
        field.editor.attach = nil
        field.editor.keys = [:]
        field.editor.referencePaste = nil
    }

    func makeNSView(context: Context) -> Field {
        // A question takes the field's place in the card: the editor it comes back with is the one it had, with its
        // selection and undo history.
        let kept = caret?.editor
        let field = Field(editor: kept ?? Editor())
        caret?.editor = field.editor
        field.editor.owner = field
        field.cell = Cell(textCell: "")
        Self.configureLayout(field)
        field.focusRingType = .none
        field.cell?.allowsUndo = true
        if kept == nil {
            field.editor.allowsUndo = true
            field.editor.observeUndo()
            field.editor.isFieldEditor = true
            field.editor.isRichText = false
            field.editor.importsGraphics = false
            field.editor.isAutomaticSpellingCorrectionEnabled = false
            field.editor.isAutomaticQuoteSubstitutionEnabled = false
            field.editor.isAutomaticDashSubstitutionEnabled = false
        }
        field.editor.changedText = { [weak field, weak coordinator = context.coordinator] in
            guard let field, !field.updating else { return }
            coordinator?.readText(field)
        }
        field.editor.changedFocus = { [weak field, weak coordinator = context.coordinator] focused in
            guard let field, !field.updating, let coordinator else { return }
            // Native focus is not a new request: do not replay it on the next SwiftUI update.
            field.wantsFocus = focused
            if coordinator.parent.focus.wrappedValue != focused { coordinator.parent.focus.wrappedValue = focused }
        }
        field.editor.changedSelection = { [weak field, weak coordinator = context.coordinator] in
            // Ending editing resets the selection after the editor gave up the keyboard: that is not where the person was.
            guard let field, !field.updating, field.window?.firstResponder === field.editor else { return }
            coordinator?.readSelection(field)
        }
        return field
    }

    /// What sets a field's size: the field and the one that measures it for the editing path are alike in it.
    /// The field's cell is set first.
    static func configureLayout(_ field: NSTextField) {
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.maximumNumberOfLines = SHComposerMetrics.fieldMaxLines
        field.lineBreakMode = .byWordWrapping
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.cell?.usesSingleLineMode = false
    }

    func updateNSView(_ field: Field, context: Context) {
        // Observation can render synchronously from willSet, before the binding holds the
        // native edit. Do not write that old snapshot back into the editor publishing it.
        guard !field.publishingEdit else { return }
        context.coordinator.parent = self
        field.updating = true
        defer { field.updating = false }
        field.updateStyle(Style(appearance: appearance, scale: ThemeStore.shared.textScale,
                                text: Color.sh.textPrimary, placeholderColor: Color.sh.textTertiary,
                                caret: Color.sh.lantern, placeholder: placeholder, lineSpacing: lineSpacing, size: size))
        if field.isEnabled != enabled { field.isEnabled = enabled }
        if field.accessibilityLabel() != label { field.setAccessibilityLabel(label) }
        field.editor.attach = attach
        field.editor.keys = keys
        field.editor.referencePaste = referencePaste
        let replaced: Bool
        if !field.loaded {
            replaced = true
        } else if field.trustsPublished {
            replaced = text != field.published
        } else {
            let shown = field.draftText
            replaced = shown != text
            if !replaced { field.publish(shown) }
        }
        if replaced {
            field.setDraft(text)
            field.invalidateSize()
            if field.currentEditor() != nil {
                field.editor.setSelectedRange(NSRange(location: field.editor.textStorage?.length ?? 0, length: 0))
                context.coordinator.readSelection(field)
            } else {
                // Where an editor coming back to this draft was left; nil for a draft it has no selection for.
                caret?.range = field.editor.leftSelection
            }
        } else if field.chipsStyle != field.styleVersion {
            field.restyle()
        }
        if !replaced, let range = caret?.range {
            let native = field.editorRange(range)
            if field.currentEditor() != nil, field.editor.selectedRange() != native { field.editor.setSelectedRange(native) }
        }
        if let dictation {
            field.showDictation(dictation)
        } else if field.dictationShown {
            field.showDictation(nil)
        }
        if field.wantsFocus != focus.wrappedValue {
            field.wantsFocus = focus.wrappedValue
            field.applyFocus()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        field.preferredMaxLayoutWidth = width
        let height: CGFloat
        if field.currentEditor() != nil {
            // The cell holds what editing began with: the editor's words are the field's. A row asks the most room it
            // could have (an unbounded width) to rank its parts; the height it needs is the one placed, so that ask
            // is answered with the last one instead of laying the words out a third time.
            height = width.isInfinite ? field.lastAnswer ?? field.fittingHeight(width: width) : field.fittingHeight(width: width)
        } else {
            let bounds = CGRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
            height = field.cell?.cellSize(forBounds: bounds).height ?? field.intrinsicContentSize.height
        }
        if width.isFinite { field.answered(height, forWidth: width) }
        return CGSize(width: width, height: height)
    }

    final class Coordinator {
        var parent: ComposerTextField
        init(_ parent: ComposerTextField) { self.parent = parent }
        func readText(_ field: Field) {
            field.publishingEdit = true
            defer { field.publishingEdit = false }
            // Not editing (an assistive client set AXValue): the cell holds the text, not the editor.
            let text = field.draftText
            field.publish(text)
            parent.text = text
            field.edited()
            readSelection(field)
        }
        func readSelection(_ field: Field) {
            parent.caret?.range = field.draftRange(field.editor.selectedRange())
        }
    }

    struct Style: Equatable {
        var appearance: ColorScheme
        var scale: CGFloat
        var text: Color
        var placeholderColor: Color
        var caret: Color
        var placeholder: String
        var lineSpacing: CGFloat
        /// The words' size; New thread passes its larger one.
        var size: CGFloat = SHTextStyle.body.size
    }

    final class Field: NSTextField {
        let editor: Editor
        private var appliedStyle: Style?
        private var pendingStyle: Style?

        /// The words the draft last spelled out of this field, and how often they changed.
        private(set) var published = ""
        private(set) var revision = 0
        /// Character edits the editor's storage has processed, and how many it had when `published` was set.
        private var storageEdits = 0
        private var publishedEdits = 0

        override convenience init(frame: NSRect) {
            self.init(editor: Editor())
            self.frame = frame
        }

        init(editor: Editor) {
            self.editor = editor
            super.init(frame: .zero)
            NotificationCenter.default.addObserver(self, selector: #selector(storageProcessed(_:)),
                                                   name: NSTextStorage.didProcessEditingNotification, object: editor.textStorage)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func storageProcessed(_ note: Notification) {
            if let storage = note.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) { storageEdits &+= 1 }
        }

        /// The heights answered to `sizeThatFits`, and the editing heights measured for one set of words and style.
        private var answers = Heights()
        private var measured: (styleVersion: Int, revision: Int, heights: Heights)?
        /// Characters the field's measures have laid out; a test zeroes it before an edit.
        var lastMeasuredCharacters = 0

        /// A cell alike the field's in everything that sets its size, holding the sample being measured. It is
        /// never in a window.
        private lazy var measurer: NSTextField = {
            let measurer = NSTextField(frame: .zero)
            measurer.cell = Cell(textCell: "")
            ComposerTextField.configureLayout(measurer)
            return measurer
        }()

        func publish(_ text: String) {
            if text != published { revision &+= 1 }
            published = text
            if text != editor.draft { editor.leftChips = nil }
            editor.draft = text
            publishedEdits = storageEdits
        }

        /// The editor holds `published` while it has had no character edit since: only the field's own edits
        /// changed it. Anything else (AppKit loading the cell as editing begins, undo, a service, a programmatic set)
        /// breaks this, and the update compares what the field shows.
        var trustsPublished: Bool { currentEditor() != nil && publishedEdits == storageEdits }

        func updateStyle(_ style: Style) {
            pendingStyle = style
            applyStyle()
        }

        private func applyStyle() {
            guard let style = pendingStyle, style != appliedStyle,
                  appliedStyle == nil || (window != nil && !isHiddenOrHasHiddenAncestor) else { return }
            font = SHFonts.platform(mono: false, weight: .regular, size: style.size * style.scale)
            textColor = NSColor(style.text)
            // One line: a placeholder wider than the room beside the controls is cut, never wrapped, so the card keeps its height.
            let oneLine = NSMutableParagraphStyle()
            oneLine.lineBreakMode = .byTruncatingTail
            placeholderAttributedString = NSAttributedString(string: style.placeholder, attributes: [
                .font: font!, .foregroundColor: NSColor(style.placeholderColor), .paragraphStyle: oneLine
            ])
            editor.insertionPointColor = NSColor(style.caret)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = style.lineSpacing
            editor.defaultParagraphStyle = paragraph
            appliedStyle = style
            styleVersion &+= 1
            invalidateSize()
        }

        func invalidateSize() {
            SHRenderProbe.tick("layout.composerFieldInvalidated")
            invalidateIntrinsicContentSize()
        }

        func answered(_ height: CGFloat, forWidth width: CGFloat) { answers[width] = height }
        /// The height last answered, at whatever width.
        var lastAnswer: CGFloat? { answers.latest }

        /// The field's words changed. Its size is asked again only when their height is not the one it last answered:
        /// a keystroke that keeps the height changes nothing SwiftUI laid out.
        func edited() {
            // The width SwiftUI proposed: the frame is wider than the alignment rect the field is placed by, and the
            // rect is on whole points where the proposal need not be.
            let placed = alignmentRect(forFrame: frame).width
            if currentEditor() != nil, placed > 0, let answer = answers.nearest(to: placed, within: 1),
               answer.height == fittingHeight(width: answer.width) { return }
            invalidateSize()
        }

        /// The height the words being edited need at `width`, as the cell would measure them whole, up to the
        /// field's lines. The sample laid out is the start of the words, only as long as it must be to see whether
        /// a line comes past the last one shown. Cached, so each edit is measured once.
        func fittingHeight(width: CGFloat) -> CGFloat {
            let words: String
            if trustsPublished {
                words = published
            } else {
                words = draftText
                publish(words)
            }
            if let measured, measured.styleVersion == styleVersion, measured.revision == revision, let height = measured.heights[width] {
                return height
            }
            let lines = SHComposerMetrics.fieldMaxLines
            let height = SHComposerFit.height { count in
                let sample = words.prefix(count)
                show(sample)
                let shown = cellHeight(of: sample, lines: lines, width: width)
                if sample.endIndex == words.endIndex { return (shown, true, false) }
                // A sample with a line past the last shown has the words' own first lines, and the cell stops at those.
                return (shown, false, cellHeight(of: sample, lines: lines + 1, width: width) > shown)
            }
            if measured?.styleVersion != styleVersion || measured?.revision != revision { measured = (styleVersion, revision, Heights()) }
            measured?.heights[width] = height
            return height
        }

        /// Puts `sample` in the measurer as the field holds the words: with chips only if `setDraft` showed chips.
        private func show(_ sample: Substring) {
            if measurer.font != font { measurer.font = font }
            if measurer.placeholderAttributedString !== placeholderAttributedString {
                measurer.placeholderAttributedString = placeholderAttributedString
            }
            let text = String(sample)
            guard showsChips else {
                measurer.stringValue = text
                return
            }
            let chips = text.contains(ComposerSkillToken.prefix)
                ? SHSkillChips.attributed(text, tokens: ComposerSkillToken.ranges(in: text), name: ComposerSkillToken.name,
                                          attributes: draftAttributes) : nil
            measurer.attributedStringValue = chips ?? NSAttributedString(string: text, attributes: draftAttributes)
        }

        private func cellHeight(of sample: Substring, lines: Int, width: CGFloat) -> CGFloat {
            SHRenderProbe.tick("layout.composerFieldMeasured")
            if SHRenderProbe.isRecording { lastMeasuredCharacters += sample.count }
            measurer.maximumNumberOfLines = lines
            return measurer.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0
        }

        /// Whether `setDraft` last showed the words with their skills as chips. Words typed or pasted in are plain text.
        private(set) var showsChips = false
        /// Whether `setDraft` has put the draft in this field.
        private(set) var loaded = false
        /// Bumped with each style applied; `chipsStyle` is the one the chips were drawn in.
        private(set) var styleVersion = 0
        private(set) var chipsStyle = 0
        /// What the field holds, as the draft spells it: each skill chip as its "/skill:name".
        var draftText: String {
            SHRenderProbe.tick("text.composerFieldCopied")
            if currentEditor() != nil, let storage = editor.textStorage { return SHSkillChips.text(of: storage) }
            return SHSkillChips.text(of: attributedStringValue)
        }
        private var shown: NSAttributedString { currentEditor() != nil ? editor.textStorage ?? attributedStringValue : attributedStringValue }
        func draftRange(_ range: NSRange) -> NSRange { SHSkillChips.draftRange(range, in: shown) }
        func editorRange(_ range: NSRange) -> NSRange { SHSkillChips.fieldRange(range, in: shown) }

        /// What the words are shown in when they hold skill chips.
        private var draftAttributes: [NSAttributedString.Key: Any] {
            var attributes: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: SHTextStyle.body.size)]
            if let textColor { attributes[.foregroundColor] = textColor }
            if let paragraph = editor.defaultParagraphStyle { attributes[.paragraphStyle] = paragraph }
            return attributes
        }

        /// `words` of a draft with its skills as chips, the field made ready to hold them; nil when they name none.
        fileprivate func insertable(_ words: String) -> NSAttributedString? {
            guard let chips = SHSkillChips.attributed(words, tokens: ComposerSkillToken.ranges(in: words), name: ComposerSkillToken.name,
                                                      attributes: draftAttributes) else { return nil }
            showsChips = true
            (cell as? Cell)?.carry(chips, in: editor)
            return chips
        }

        /// Shows `text`, its skills as inline chips.
        func setDraft(_ text: String) {
            chipsStyle = styleVersion
            loaded = true
            defer { publish(text) }
            var tokens = ComposerSkillToken.ranges(in: text)
            // A token typed by hand is words, not a chip, until the draft is another one.
            if text == editor.draft, let left = editor.leftChips {
                tokens = tokens.filter { left.contains(NSRange($0, in: text).location) }
            }
            let chips = SHSkillChips.attributed(text, tokens: tokens, name: ComposerSkillToken.name, attributes: draftAttributes)
            // The selection and the undo history are offsets into the words they were made over.
            if text != editor.draft { editor.leftSelection = nil }
            if text != editor.draft || (chips?.string ?? text) != (currentEditor() != nil ? editor.string : editor.leftWords) {
                editor.forgetHistory()
            }
            guard let chips else {
                showsChips = false
                stringValue = text
                return
            }
            showsChips = true
            // Rich before the editor holds the chips: a plain one ends editing with the bare attachment character.
            (cell as? Cell)?.carry(chips, in: editor)
            attributedStringValue = chips
            if currentEditor() != nil { editor.textStorage?.setAttributedString(chips) }
        }

        /// A new appearance or text size redraws the chips and words where they are: the caret, the undo history and
        /// words that only spell a skill stay as they are.
        func restyle() {
            chipsStyle = styleVersion
            guard showsChips else { return }
            let editing = currentEditor() != nil
            guard let words = editing ? editor.textStorage : NSMutableAttributedString(attributedString: attributedStringValue),
                  let font else { return }
            words.beginEditing()
            words.enumerateAttribute(.attachment, in: NSRange(location: 0, length: words.length)) { value, range, _ in
                guard let chip = value as? SHSkillChipAttachment else { return }
                words.addAttribute(.attachment, value: SHSkillChipAttachment(token: chip.token, name: ComposerSkillToken.name(chip.token),
                                                                             font: font, dark: false), range: range)
            }
            words.addAttributes(draftAttributes, range: NSRange(location: 0, length: words.length))
            words.endEditing()
            if editing { editor.typingAttributes = draftAttributes } else { attributedStringValue = words }
        }

        /// Whether dictation's colors are on the words.
        private(set) var dictationShown = false

        /// Colors the settling words `textTertiary` and the rest as they are, and puts the caret after the heard words;
        /// nil puts every word back in its own color.
        func showDictation(_ dictation: ComposerTextField.Dictation?) {
            dictationShown = dictation != nil
            let primary = textColor ?? .textColor
            let settling = appliedStyle.map { NSColor($0.placeholderColor) } ?? .tertiaryLabelColor
            let target: NSMutableAttributedString
            if currentEditor() != nil, let storage = editor.textStorage {
                target = storage
            } else {
                target = NSMutableAttributedString(attributedString: attributedStringValue)
            }
            let whole = NSRange(location: 0, length: target.length)
            target.addAttribute(.foregroundColor, value: primary, range: whole)
            if let range = dictation?.settling {
                let shown = editorRange(range)
                if NSMaxRange(shown) <= target.length { target.addAttribute(.foregroundColor, value: settling, range: shown) }
            }
            if currentEditor() != nil {
                if let caret = dictation?.caret {
                    let at = editorRange(NSRange(location: caret, length: 0))
                    if NSMaxRange(at) <= target.length, editor.selectedRange() != at { editor.setSelectedRange(at) }
                }
            } else {
                attributedStringValue = target
            }
        }

        /// AppKit copies the editor's words back to the cell here, as editing ends and whenever it asks before then.
        override func validateEditing() {
            // Only towards rich: as editing ends the editor no longer counts as current, and may already be empty.
            if let storage = editor.textStorage, storage.containsAttachments(in: NSRange(location: 0, length: storage.length)) {
                SHRenderProbe.tick("text.composerFieldCarried")
                (cell as? Cell)?.carry(storage, in: editor)
            }
            super.validateEditing()
        }
        override func viewDidUnhide() { super.viewDidUnhide(); applyStyle() }
        /// The cell's own measure first copies the editor's words back to the cell, which with chips compares every
        /// word and attribute on each keystroke. `sizeThatFits` is what places the field.
        override var intrinsicContentSize: NSSize {
            guard currentEditor() != nil, showsChips, let height = lastAnswer else { return super.intrinsicContentSize }
            return NSSize(width: NSView.noIntrinsicMetric, height: height)
        }
        var updating = false
        var publishingEdit = false
        /// Where an editor taking over `words` puts its selection: where it was left, or the caret at the end of a
        /// draft it has none for. AppKit would select all of them, and the next keystroke would replace them.
        fileprivate func keptSelection(in words: NSAttributedString) -> NSRange {
            guard let leftSelection = editor.leftSelection else { return NSRange(location: words.length, length: 0) }
            let kept = SHSkillChips.fieldRange(leftSelection, in: words)
            let start = min(kept.location, words.length)
            return NSRange(location: start, length: min(kept.length, words.length - start))
        }
        var wantsFocus = false
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyStyle(); applyFocus() }
        /// An assistive client (dictation, AX scripting) writing AXValue bypasses the field editor,
        /// so nothing fires `didChangeText`; publish the new text ourselves.
        override func setAccessibilityValue(_ value: Any?) {
            super.setAccessibilityValue(value)
            if currentEditor() == nil, let text = value as? String, stringValue != text {
                stringValue = text
                editor.forgetHistory()
            }
            editor.changedText?()
        }
        /// AXConfirm on the field is the Return key: the composer's handler sends or chooses.
        override func accessibilityPerformConfirm() -> Bool {
            guard isEnabled, let handler = editor.keys[.return] else { return super.accessibilityPerformConfirm() }
            return handler(Press(modifiers: [], editor: editor)) == .handled
        }
        func applyFocus() {
            guard let window else { return }
            if wantsFocus, currentEditor() == nil {
                // Linked against the 26 SDK, a clicked reply is a label under a field editor, and taking the keyboard
                // from that editor inside SwiftUI's update leaves its words undrawn for good. Take it on the next turn.
                if let text = window.firstResponder as? NSText, !text.isEditable {
                    RunLoop.main.perform(inModes: [.default]) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.wantsFocus, self.currentEditor() == nil else { return }
                            window.makeFirstResponder(self)
                        }
                    }
                } else {
                    window.makeFirstResponder(self)
                }
            } else if !wantsFocus, window.firstResponder === editor { window.makeFirstResponder(nil) }
        }
    }

    /// A height for each of the last few widths a field was asked at.
    struct Heights {
        private var entries: [(width: CGFloat, height: CGFloat)] = []
        /// The answer for the width nearest `width`, if one is within `tolerance` of it.
        func nearest(to width: CGFloat, within tolerance: CGFloat) -> (width: CGFloat, height: CGFloat)? {
            guard let best = entries.min(by: { abs($0.width - width) < abs($1.width - width) }),
                  abs(best.width - width) < tolerance else { return nil }
            return best
        }
        var latest: CGFloat? { entries.last?.height }
        subscript(width: CGFloat) -> CGFloat? {
            get { entries.first { $0.width == width }?.height }
            set {
                entries.removeAll { $0.width == width }
                guard let newValue else { return }
                entries.append((width, newValue))
                if entries.count > 4 { entries.removeFirst() }
            }
        }
    }

    /// Loads the field's words into its editor; `Field.validateEditing` is the way back.
    final class Cell: NSTextFieldCell {
        override func fieldEditor(for controlView: NSView) -> NSTextView? { (controlView as? Field)?.editor }

        /// AppKit carries a plain field's words as bare characters, which would leave a skill chip as a U+FFFC
        /// with no skill. The field is rich only while its words hold a chip.
        func carry(_ words: NSAttributedString, in editor: NSText) {
            let rich = words.containsAttachments(in: NSRange(location: 0, length: words.length))
            if allowsEditingTextAttributes != rich { allowsEditingTextAttributes = rich }
            if let editor = editor as? NSTextView, editor.isRichText != rich { editor.isRichText = rich }
        }

        override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
            let words = attributedStringValue
            carry(words, in: editor)
            let kept = (controlView as? Field)?.keptSelection(in: words) ?? NSRange(location: start, length: length)
            super.select(withFrame: rect, in: controlView, editor: editor, delegate: delegate, start: kept.location, length: kept.length)
            space(editor)
        }

        /// The words AppKit loads from a plain cell carry no line spacing.
        private func space(_ editor: NSText) {
            guard let editor = editor as? NSTextView, let paragraph = editor.defaultParagraphStyle, let words = editor.textStorage else { return }
            words.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: words.length))
        }

        override func edit(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
            carry(attributedStringValue, in: editor)
            super.edit(withFrame: rect, in: controlView, editor: editor, delegate: delegate, event: event)
            space(editor)
        }
    }

    /// AppKit empties a field editor's undo history each time editing begins, so the composer keeps its own:
    /// only a draft replaced under it forgets (`Editor.forgetHistory`).
    private final class History: UndoManager {
        override func removeAllActions() {}
        func forget() { super.removeAllActions() }
    }

    final class Editor: NSTextView {
        private let edits = History()
        override var undoManager: UndoManager? { edits }
        func forgetHistory() { edits.forget() }
        /// The draft the words were last read as; the words, and the selection in the draft's offsets, when the
        /// keyboard last left.
        var draft = ""
        private(set) var leftWords = ""
        var leftSelection: NSRange?
        /// Where the chips were then, as offsets of the draft; nil once the words have changed.
        var leftChips: Set<Int>?
        func observeUndo() {
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoChanged), name: name, object: edits)
            }
        }
        @objc private func undoChanged() { didChangeText() }
        deinit { NotificationCenter.default.removeObserver(self) }
        weak var owner: Field?
        var attach: (([NSItemProvider]) -> Void)?
        /// Tests supply a named pasteboard; native Paste otherwise uses the system clipboard.
        var pasteboard: () -> NSPasteboard = { .general }
        var keys: [KeyEquivalent: (Press) -> KeyPress.Result] = [:]
        /// Set where a pasted design reference becomes a chip.
        var referencePaste: (([DesignReference]) -> Void)?
        var changedSelection: (() -> Void)?
        var changedText: (() -> Void)?
        var changedFocus: ((Bool) -> Void)?
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { changedFocus?(true) }
            return accepted
        }
        override func resignFirstResponder() -> Bool {
            // Read before editing ends, which empties the editor and resets its selection.
            if let textStorage {
                leftWords = string
                leftSelection = SHSkillChips.draftRange(selectedRange(), in: textStorage)
                var chips: Set<Int> = []
                textStorage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: textStorage.length)) { value, range, _ in
                    if value != nil { chips.insert(SHSkillChips.draftRange(range, in: textStorage).location) }
                }
                leftChips = chips
            }
            // Typing after the keyboard is back is its own step, not more of the last one.
            breakUndoCoalescing()
            let accepted = super.resignFirstResponder()
            if accepted { changedFocus?(false) }
            return accepted
        }
        /// The skills of the chips AppKit's kill commands took, oldest first. The kill ring is shared by every editor
        /// and holds only bare attachment characters.
        private static var killed: [String] = []
        private var killing = false
        private var yanking = false
        private func kill(_ command: () -> Void) {
            killing = true
            defer { killing = false }
            command()
        }
        override func deleteToEndOfLine(_ sender: Any?) { kill { super.deleteToEndOfLine(sender) } }
        override func deleteToEndOfParagraph(_ sender: Any?) { kill { super.deleteToEndOfParagraph(sender) } }
        override func deleteToBeginningOfLine(_ sender: Any?) { kill { super.deleteToBeginningOfLine(sender) } }
        override func deleteToBeginningOfParagraph(_ sender: Any?) { kill { super.deleteToBeginningOfParagraph(sender) } }
        override func yank(_ sender: Any?) {
            yanking = true
            defer { yanking = false }
            super.yank(sender)
        }
        /// Puts the words of a draft in place of `range`, their skills as chips and a space kept beside each.
        private func insert(_ words: String, replacing range: NSRange) -> Bool {
            guard let textStorage, let chips = owner?.insertable(words) else { return false }
            var attributes = typingAttributes
            attributes[.attachment] = nil
            let (shown, caret) = SHSkillChips.placing(chips, replacing: range, in: textStorage, attributes: attributes)
            // Already spaced: past the typing rule, to AppKit's own.
            guard super.shouldChangeText(in: range, replacementString: shown.string) else { return false }
            textStorage.replaceCharacters(in: range, with: shown)
            setSelectedRange(NSRange(location: caret, length: 0))
            didChangeText()
            return true
        }

        /// A draft the person's own pick made: one step of undo, unlike a draft replaced under the editor, whose
        /// history goes with it.
        func replaceDraft(_ draft: String) -> Bool {
            guard let textStorage else { return false }
            var attributes = typingAttributes
            attributes[.attachment] = nil
            let shown = owner?.insertable(draft) ?? NSAttributedString(string: draft, attributes: attributes)
            let all = NSRange(location: 0, length: textStorage.length)
            breakUndoCoalescing()
            guard super.shouldChangeText(in: all, replacementString: shown.string) else { return false }
            textStorage.replaceCharacters(in: all, with: shown)
            setSelectedRange(NSRange(location: shown.length, length: 0))
            didChangeText()
            breakUndoCoalescing()
            return true
        }

        /// A skill chip is a whole word of the draft: a space stays between it and words put against it
        /// (`SHSkillChips.spaced`, iPhone and iPad's rule too).
        override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
            if killing, replacementString?.isEmpty == true {
                textStorage?.enumerateAttribute(.attachment, in: range) { value, _, _ in
                    if let chip = value as? SHSkillChipAttachment { Self.killed.append(chip.token) }
                }
                Self.killed = Self.killed.suffix(64)
            }
            // ⌃Y brings a killed chip back as its bare attachment character: it gets its skill again.
            if yanking, let words = replacementString, words.contains("\u{FFFC}") {
                let pieces = words.components(separatedBy: "\u{FFFC}")
                var tokens = Self.killed.suffix(pieces.count - 1)[...]
                let draft = pieces.dropFirst().reduce(pieces[0]) { $0 + (tokens.popFirst() ?? "") + $1 }
                if insert(draft, replacing: range) { return false }
            }
            // ⌃T and the case commands rewrite a chip as its bare attachment character, which loses the skill or moves
            // it into a word: a case command changes the words around the chips, and ⌃T leaves them alone.
            if let words = replacementString, words.contains("\u{FFFC}"), !composing, !edits.isUndoing, !edits.isRedoing,
               let textStorage, textStorage.containsAttachments(in: range) {
                let original = (textStorage.string as NSString).substring(with: range)
                if words != original, words.caseInsensitiveCompare(original) == .orderedSame {
                    recase(original, as: words, in: range)
                    return false
                }
                if words.utf16.count == range.length { return false }
            }
            guard let words = replacementString, !hasMarkedText(), !composing, !edits.isUndoing, !edits.isRedoing,
                  let textStorage,
                  let spaced = SHSkillChips.spaced(words, replacing: range, in: textStorage, selection: selectedRange()) else {
                return super.shouldChangeText(in: range, replacementString: replacementString)
            }
            // ⌫ on the space a chip needs changes no words: only the caret moves, and there is nothing to undo.
            if (textStorage.string as NSString).substring(with: range) != spaced.words {
                guard super.shouldChangeText(in: range, replacementString: spaced.words) else { return false }
                var attributes = typingAttributes
                attributes[.attachment] = nil
                textStorage.replaceCharacters(in: range, with: NSAttributedString(string: spaced.words, attributes: attributes))
                setSelectedRange(NSRange(location: spaced.caret, length: 0))
                didChangeText()
            } else {
                setSelectedRange(NSRange(location: spaced.caret, length: 0))
            }
            return false
        }
        /// Writes the words between the chips of `range` as `words` has them, the chips as they were.
        private func recase(_ original: String, as words: String, in range: NSRange) {
            let before = original.components(separatedBy: "\u{FFFC}"), after = words.components(separatedBy: "\u{FFFC}")
            guard let textStorage, before.count == after.count else { return }
            let result = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: range))
            var at = 0
            for (old, new) in zip(before, after) {
                result.replaceCharacters(in: NSRange(location: at, length: old.utf16.count), with: new)
                at += new.utf16.count + 1
            }
            guard super.shouldChangeText(in: range, replacementString: result.string) else { return }
            textStorage.replaceCharacters(in: range, with: result)
            setSelectedRange(NSRange(location: range.location, length: result.length))
            didChangeText()
        }
        /// An input method composes in the editor's words: the space beside a chip goes in before it starts.
        private var composing = false
        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            var replaced = replacementRange
            if !hasMarkedText(), let textStorage {
                var at = replaced.location == NSNotFound ? self.selectedRange() : replaced
                let spaces = SHSkillChips.spaces(for: "x", replacing: at, in: textStorage)
                if !spaces.lead.isEmpty || !spaces.trail.isEmpty {
                    if !spaces.trail.isEmpty { super.insertText(spaces.trail, replacementRange: NSRange(location: NSMaxRange(at), length: 0)) }
                    if !spaces.lead.isEmpty {
                        super.insertText(spaces.lead, replacementRange: NSRange(location: at.location, length: 0))
                        at.location += 1
                        if replaced.location != NSNotFound { replaced.location += 1 }
                    }
                    setSelectedRange(at)
                }
            }
            composing = true
            defer { composing = false }
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replaced)
        }
        override func didChangeText() {
            super.didChangeText()
            changedText?()
        }
        override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
            changedSelection?()
        }
        override func keyDown(with event: NSEvent) {
            let key: KeyEquivalent? = switch event.keyCode {
            case 53: .escape
            case 51: .delete
            default: KeyChord(event: event)?.keyEquivalent
            }
            let flags = event.modifierFlags
            var modifiers: EventModifiers = []
            if flags.contains(.command) { modifiers.insert(.command) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            if flags.contains(.option) { modifiers.insert(.option) }
            if flags.contains(.control) { modifiers.insert(.control) }
            if !hasMarkedText(), let key, let handler = keys[key],
               handler(Press(modifiers: modifiers, editor: self)) == .handled { return }
            super.keyDown(with: event)
        }
        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            let board = pasteboard()
            let content = Self.pasteContent(of: board)
            let providers = content == .text ? [] : AppImageDrop.providers(from: board)
            let attached = !providers.isEmpty && attach != nil
            if attached { attach?(providers) }
            if attached, content == .picture { return }
            let text = content != .picture
            if let referencePaste, pasteReferences(from: board, perform: referencePaste) { return }
            guard let type = text ? NSPasteboard.PasteboardType.string : preferredPasteboardType(from: board.types ?? [], restrictedToTypesFrom: nil) else {
                NSSound.beep()
                return
            }
            breakUndoCoalescing()
            // A chip copied from a composer comes back as a chip, so words put against it stay out of its name.
            if board.availableType(from: [Self.chipType]) != nil, let words = board.string(forType: .string),
               insert(words, replacing: selectedRange()) {
                breakUndoCoalescing()
                return
            }
            // The untyped reader is the Services entry point, not the selected-text paste path.
            if !super.readSelection(from: board, type: type) { NSSound.beep() }
            breakUndoCoalescing()
        }
        private static let chipType = NSPasteboard.PasteboardType(SHSkillChips.pasteboardType)
        /// A copied or dragged chip is its skill's token, never the attachment character.
        override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
            guard isRichText else { return super.writablePasteboardTypes }
            let chips = selectedRanges.contains { textStorage?.containsAttachments(in: $0.rangeValue) == true }
            return chips ? [.string, Self.chipType] : [.string]
        }
        override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if type == Self.chipType { return board.setString("", forType: type) }
            guard isRichText, type == .string, let textStorage else { return super.writeSelection(to: board, type: type) }
            let selected = selectedRanges.map { SHSkillChips.text(of: textStorage.attributedSubstring(from: $0.rangeValue)) }
            return board.setString(selected.joined(separator: "\n"), forType: type)
        }
        enum PasteContent: Sendable { case text, picture, both }
        /// What a clipboard holding words, a picture or both is mainly of. A file, words that are no more than a placeholder,
        /// HTML that is one image and plain text beside a picture are the picture. Tab-separated or HTML table cells are the text, and so is
        /// styled text declared ahead of its picture (the order is the source's preference). Styled text declared behind a
        /// picture, or with a picture inside it (a placeholder, or an `<img>` in its HTML), can't be told apart, so both go in.
        static func pasteContent(of board: NSPasteboard) -> PasteContent {
            let types = board.types ?? []
            guard !types.contains(.fileURL), let text = board.string(forType: .string),
                  !text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return .picture }
            let html = board.string(forType: .html).map(visibleMarkup) ?? ""
            let images = html.lowercased().components(separatedBy: "<img").count - 1
            if images == 1, isWordless(html) { return .picture }
            // One cell or one column has no tab; its HTML table still says it is cells.
            let cells = text.contains("\t") || html.range(of: "(?i)<t[dh][\\s/>]", options: .regularExpression) != nil
            guard types.contains(.rtf) || cells else { return .picture }
            guard let picture = types.firstIndex(where: { UTType($0.rawValue)?.conforms(to: .image) == true }) else { return .text }
            if text.contains("\u{FFFC}") || images > 0 { return .both }
            if cells { return .text }
            let words = types.firstIndex { [.string, .rtf, .rtfd, .html].contains($0) }
            return words.map { $0 < picture } == true ? .text : .both
        }
        /// `html` without comments and the elements that draw nothing.
        private static func visibleMarkup(_ html: String) -> String {
            html.replacingOccurrences(of: "(?is)<!--.*?-->|<(head|style|script|title)\\b.*?</\\1\\s*>", with: "",
                                      options: .regularExpression)
        }
        /// No words, whatever wraps it: with one `<img>`, what a browser's Copy Image puts beside the picture.
        private static func isWordless(_ markup: String) -> Bool {
            markup.replacingOccurrences(of: "<[^>]*>|&nbsp;", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        /// Pastes the text on `board` with its design references taken out as chips; false when it holds none, and
        /// AppKit pastes as it does. The draft is read only for a paste that has a reference.
        private func pasteReferences(from board: NSPasteboard, perform: ([DesignReference]) -> Void) -> Bool {
            guard let text = board.string(forType: .string),
                  let pasted = ComposerReferencePaste.extract(pasting: text, into: {
                      textStorage.map { SHSkillChips.text(of: $0) } ?? string
                  }) else { return false }
            breakUndoCoalescing()
            if !pasted.text.isEmpty || selectedRange().length > 0 {
                insertText(pasted.text, replacementRange: selectedRange())
            }
            breakUndoCoalescing()
            perform(pasted.references)
            return true
        }
        /// Dropped files and images attach like pasted ones instead of inserting their paths.
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let providers = AppImageDrop.providers(from: sender.draggingPasteboard)
            if isEditable, !providers.isEmpty, let attach { attach(providers); return true }
            return super.performDragOperation(sender)
        }
        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)) {
                return isEditable && pasteboard().availableType(from: readablePasteboardTypes) != nil
            }
            return super.validateUserInterfaceItem(item)
        }
        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            // Rich only to carry chips: what comes in is still plain words.
            (isRichText ? [.string] : super.readablePasteboardTypes)
                + NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) } + [.fileURL]
        }
    }
}
