import ShepherdRemote
import ShepherdSpeech
import ShepherdUI
import SwiftUI
import UIKit

/// The thread composer's field on iPhone and iPad. A UITextView rather than a TextField so a
/// skill in the draft ("/skill:debug") shows as one inline chip (`SHSkillChipAttachment`), as the
/// Mac's field draws it: ⌫ after it takes the whole skill and the caret never lands inside it.
/// A chip is a whole word: a space stays between it and words put against it (`SHSkillChips.spaced`).
/// The draft stays plain text. It grows to `SHComposerMetrics.fieldMaxLines` lines, then scrolls.
struct ComposerTextView: View {
    @Binding var text: String
    let placeholder: String
    @Binding var focused: Bool
    var style: SHTextStyle = .body
    let label: String
    /// Takes the images pasted into the field; nil where the thread takes none.
    var pasteImages: (([NSItemProvider]) -> Void)?
    /// While dictation listens: the settling words (drawn `textTertiary`) and the caret after the heard words.
    var dictation: DictationDisplay? = nil
    /// Where the caret is, for dictation to put the words there.
    var caret: DictationCaret? = nil
    /// A hardware keyboard's key going down or up (iPad's hold-to-talk key); true when it was taken.
    var presses: ((UIKeyboardHIDUsage, Bool) -> Bool)? = nil
    /// The first words shown put the caret back where `caret` last had it.
    var restoresCaret = false
    /// A hardware keyboard's key the composer may take (↩ sends; ↩, Tab and Esc drive an open list), with whether an input method is composing; true when it did.
    var composerKey: ((SHComposerKey.Key, EventModifiers, Bool) -> Bool)? = nil
    /// The next prompt the empty field offers in the placeholder's place, with Use beside it (SuggestBPad) or, `suggestionFills`,
    /// at the row's end (SuggestBPhone).
    var suggestion: String? = nil
    var suggestionFills = false
    var useSuggestion: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Field(text: $text, focused: $focused, font: .sh(style, category: UIContentSizeCategory(dynamicTypeSize)),
              dark: colorScheme == .dark, label: label, pasteImages: pasteImages, dictation: dictation, caret: caret, presses: presses,
              restoresCaret: restoresCaret,
              composerKey: composerKey,
              tab: suggestion == nil ? nil : { useSuggestion(); return true })
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    if let suggestion {
                        SHTouchSuggestion(suggestion, fills: suggestionFills, use: useSuggestion)
                    } else {
                        Text(placeholder).font(.sh(style)).foregroundStyle(Color.sh.textTertiary)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            }
    }

    private struct Field: UIViewRepresentable {
        @Binding var text: String
        @Binding var focused: Bool
        let font: UIFont
        let dark: Bool
        let label: String
        let pasteImages: (([NSItemProvider]) -> Void)?
        let dictation: DictationDisplay?
        let caret: DictationCaret?
        let presses: ((UIKeyboardHIDUsage, Bool) -> Bool)?
        let restoresCaret: Bool
        let composerKey: ((SHComposerKey.Key, EventModifiers, Bool) -> Bool)?
        let tab: (() -> Bool)?

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeUIView(context: Context) -> ComposerPasteTextView {
            let view = ComposerPasteTextView()
            view.backgroundColor = .clear
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.isScrollEnabled = false
            view.delegate = context.coordinator
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return view
        }

        func updateUIView(_ view: ComposerPasteTextView, context: Context) {
            let coordinator = context.coordinator
            coordinator.parent = self
            view.pasteImages = pasteImages
            view.dark = dark
            view.presses = presses
            view.composerKey = composerKey
            view.tab = tab
            view.tintColor = UIColor(Color.sh.lantern)
            view.accessibilityLabel = label
            let restyled = coordinator.drawn != Drawn(font: font, dark: dark)
            if restyled, coordinator.drawn != nil, SHSkillChips.text(of: view.attributedText) == text {
                // A new appearance or text size redraws the words where they are, which keeps the caret and undo.
                coordinator.updating = true
                restyle(view.textStorage, attributes: coordinator.attributes)
                coordinator.updating = false
                coordinator.drawn = Drawn(font: font, dark: dark)
                coordinator.revision += 1
                view.invalidateIntrinsicContentSize()
            } else if restyled || SHSkillChips.text(of: view.attributedText) != text {
                // Read before the words are set, which moves the caret it records.
                let kept = coordinator.drawn == nil && restoresCaret ? self.caret?.range : nil
                coordinator.updating = true
                view.attributedText = SHSkillChips.attributed(text, tokens: ComposerSkillToken.ranges(in: text), name: ComposerSkillToken.name,
                                                              attributes: coordinator.attributes, dark: dark)
                    ?? NSAttributedString(string: text, attributes: coordinator.attributes)
                let length = view.attributedText.length
                // The range kept is the draft's; a chip in the field is one of its characters.
                view.selectedRange = kept.map { SHSkillChips.fieldRange($0, in: view.textStorage) }
                    .flatMap { NSMaxRange($0) <= length ? $0 : nil } ?? NSRange(location: length, length: 0)
                coordinator.recordCaret(view)
                coordinator.updating = false
                coordinator.drawn = Drawn(font: font, dark: dark)
                coordinator.revision += 1
                view.invalidateIntrinsicContentSize()
            }
            if dictation != nil || coordinator.dictationShown { showDictation(view, coordinator: coordinator) }
            view.typingAttributes = coordinator.attributes
            // First responder follows `focused` after this update, never during it.
            if focused != view.isFirstResponder {
                DispatchQueue.main.async { [weak view] in
                    guard let view, focused != view.isFirstResponder else { return }
                    if focused { view.becomeFirstResponder() } else { view.resignFirstResponder() }
                }
            }
        }

        /// The words' type and color, and their chips drawn for them.
        private func restyle(_ storage: NSTextStorage, attributes: [NSAttributedString.Key: Any]) {
            let whole = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.enumerateAttribute(.attachment, in: whole) { value, range, _ in
                guard let chip = value as? SHSkillChipAttachment else { return }
                storage.addAttribute(.attachment, value: SHSkillChipAttachment(token: chip.token, name: ComposerSkillToken.name(chip.token),
                                                                               font: font, dark: dark), range: range)
            }
            storage.addAttributes(attributes, range: whole)
            storage.endEditing()
        }

        /// Colors the settling words `textTertiary` (the rest as they are) and keeps the caret after the heard words; with
        /// dictation over, every word goes back to its own color.
        private func showDictation(_ view: ComposerPasteTextView, coordinator: Coordinator) {
            coordinator.dictationShown = dictation != nil
            let shown = NSMutableAttributedString(attributedString: view.attributedText)
            let whole = NSRange(location: 0, length: shown.length)
            shown.addAttribute(.foregroundColor, value: UIColor(Color.sh.textPrimary), range: whole)
            if let range = dictation?.settling.map({ SHSkillChips.fieldRange($0, in: shown) }), NSMaxRange(range) <= shown.length {
                shown.addAttribute(.foregroundColor, value: UIColor(Color.sh.textTertiary), range: range)
            }
            coordinator.updating = true
            view.attributedText = shown
            if let caret = dictation?.caret {
                view.selectedRange = SHSkillChips.fieldRange(NSRange(location: caret, length: 0), in: shown)
            }
            coordinator.updating = false
        }

        /// A layout pass asks for the field's size several times per edit: at its width, and at no width limit, where a stack
        /// only learns how far the field could stretch. Each answer lays the whole draft out, a draft on one line the slowest,
        /// so a height is kept for the edit and width it was measured for (`Coordinator.fits`), and an unlimited width is
        /// answered with the height at the width the field has.
        func sizeThatFits(_ proposal: ProposedViewSize, uiView view: ComposerPasteTextView, context: Context) -> CGSize? {
            let width = proposal.width ?? view.bounds.width
            guard width > 0 else { return nil }
            SHRenderProbe.tick("layout.composerFieldProbed")
            let coordinator = context.coordinator
            let wrapAt = width.isFinite || view.bounds.width <= 0 ? width : view.bounds.width
            let answer = coordinator.fits.answer(width: wrapAt, key: Fit(revision: coordinator.revision, font: font)) {
                SHRenderProbe.tick("layout.composerFieldMeasured")
                let fit = view.sizeThatFits(CGSize(width: wrapAt, height: .greatestFiniteMagnitude)).height
                let most = ceil(font.lineHeight * CGFloat(SHComposerMetrics.fieldMaxLines))
                return Fit.Answer(height: max(ceil(font.lineHeight), min(fit, most)), scrolls: fit > most)
            }
            if view.isScrollEnabled != answer.scrolls { view.isScrollEnabled = answer.scrolls }
            return CGSize(width: width, height: answer.height)
        }

        /// What a height depends on besides the width: the words, by `Coordinator.revision`, and the type they are set in.
        struct Fit: Equatable {
            var revision: Int
            var font: UIFont

            /// The field's height at a width, and whether its words run past it.
            struct Answer {
                var height: CGFloat
                var scrolls: Bool
            }
        }

        struct Drawn: Equatable {
            var font: UIFont
            var dark: Bool
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: Field
            var updating = false
            var drawn: Drawn?
            /// Bumped by every change to the words the field holds, by the reader's edits and by code's.
            var revision = 0
            var fits = SHComposerFitCache<Fit, Fit.Answer>()
            /// Dictation's colors are on the words.
            var dictationShown = false
            init(_ parent: Field) { self.parent = parent }

            var attributes: [NSAttributedString.Key: Any] {
                [.font: parent.font, .foregroundColor: UIColor(Color.sh.textPrimary)]
            }

            /// Typing, pasting, autocorrect and ⌫. A change code makes here, or an input method's (`ComposerPasteTextView`
            /// spaces those before they compose), goes in as it is, and so does undo's.
            func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText words: String) -> Bool {
                guard !updating, view.markedTextRange == nil, (view as? ComposerPasteTextView)?.composing != true,
                      view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true,
                      let spaced = SHSkillChips.spaced(words, replacing: range, in: view.textStorage, selection: view.selectedRange)
                else { return true }
                // ⌫ on the space a chip needs changes no words: only the caret moves.
                if (view.textStorage.string as NSString).substring(with: range) != spaced.words {
                    updating = true
                    view.typingAttributes = attributes
                    (view as? ComposerPasteTextView)?.put(spaced.words, at: range)
                    updating = false
                    textViewDidChange(view)
                }
                view.selectedRange = NSRange(location: spaced.caret, length: 0)
                // UIKit need not report a selection code sets.
                recordCaret(view)
                return false
            }

            func textViewDidChange(_ view: UITextView) {
                revision += 1
                guard !updating else { return }
                parent.text = SHSkillChips.text(of: view.attributedText)
            }

            /// The caret as a place in the draft, which dictation's words go to: a chip counts its whole token.
            func recordCaret(_ view: UITextView) {
                parent.caret?.range = SHSkillChips.draftRange(view.selectedRange, in: view.textStorage)
            }

            func textViewDidChangeSelection(_ view: UITextView) {
                recordCaret(view)
                // Words typed after a chip are words, not another chip.
                if !updating, view.markedTextRange == nil { view.typingAttributes = attributes }
            }

            func textViewDidBeginEditing(_ view: UITextView) {
                if !parent.focused { parent.focused = true }
            }

            func textViewDidEndEditing(_ view: UITextView) {
                if parent.focused { parent.focused = false }
            }
        }
    }
}
