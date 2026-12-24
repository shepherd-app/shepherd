import SwiftUI

#if os(macOS)
import AppKit

/// A Project paragraph of plain words, set by the text system with no line-break strategy.
///
/// The boards wrap as CSS does, filling each line. SwiftUI's `Text` was observed to break "…a partner would / embed." as
/// "…a partner / would embed." at the same width and font, so a plain paragraph in a Project thread is an `NSTextField` label whose
/// paragraph style sets `lineBreakStrategy = []` (selectable, one static-text accessibility node, as `Text` is). Paragraphs with links,
/// task chips, code or emphasis keep `Text` and its chip hit targets.
struct SHPlainParagraph: View {
    let text: String
    let size: SHProseSize
    let lineSpacing: CGFloat
    @Environment(\.self) private var environment

    var body: some View {
        let scale = ThemeStore.shared.textScale
        let color = Color.sh.textPrimary.resolve(in: environment)
        SHPlainParagraphLabel(text: text, points: (SHTextStyle.body.size - size.step) * scale, lineSpacing: lineSpacing,
                              color: NSColor(cgColor: color.cgColor) ?? .labelColor)
    }

    /// The words are one run with nothing the styler added (no link, font, color, emphasis, code or strikethrough).
    static func isPlain(_ text: AttributedString) -> Bool {
        text.runs.count == 1 && text.runs.allSatisfy {
            $0.link == nil && $0.font == nil && $0.foregroundColor == nil && $0.backgroundColor == nil && $0.underlineStyle == nil
                && $0.strikethroughStyle == nil && $0.baselineOffset == nil && $0.inlinePresentationIntent == nil
        }
    }
}

private struct SHPlainParagraphLabel: NSViewRepresentable {
    let text: String
    let points: CGFloat
    let lineSpacing: CGFloat
    let color: NSColor

    func makeNSView(context: Context) -> NSTextField {
        let label = SHPlainParagraphField(wrappingLabelWithString: "")
        label.isSelectable = true
        // Without it, the field editor a click brings resets the label to the system font, one line height and no line-break strategy.
        label.allowsEditingTextAttributes = true
        label.drawsBackground = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) {
        let style = NSMutableParagraphStyle()
        style.lineBreakStrategy = []
        style.lineSpacing = lineSpacing
        let font = SHFonts.platform(mono: false, weight: .regular, size: points)
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        if label.attributedStringValue != attributed { label.attributedStringValue = attributed }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView label: NSTextField, context: Context) -> CGSize? {
        // A nil or infinite width is the paragraph on one line; a finite one wraps at it. The label measures itself either way.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let fitted = label.sizeThatFits(NSSize(width: width ?? .greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        return CGSize(width: width ?? fitted.width.rounded(.up), height: fitted.height.rounded(.up))
    }
}

/// Rich editing keeps the label's style through a click; its own field editor keeps what leaves it plain.
private final class SHPlainParagraphField: NSTextField {
    override class var cellClass: AnyClass? {
        get { SHPlainParagraphCell.self }
        set {}
    }

    lazy var editor: NSTextView = {
        let editor = SHPlainCopyTextView(frame: .zero)
        editor.isFieldEditor = true
        return editor
    }()
}

private final class SHPlainParagraphCell: NSTextFieldCell {
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        (controlView as? SHPlainParagraphField)?.editor
    }

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let editor = super.setUpFieldEditorAttributes(textObj)
        editor.usesFontPanel = false
        return editor
    }
}

private final class SHPlainCopyTextView: NSTextView {
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        // AppKit's own plain-string types; its `writeSelection` refuses a list that names only `.string`.
        super.writablePasteboardTypes.filter { $0 == .string || $0.rawValue == "NSStringPboardType" }
    }
}
#else
struct SHPlainParagraph: View {
    let text: String
    let size: SHProseSize
    let lineSpacing: CGFloat
    var body: some View { Text(text).shText(.body, size: size) }
    static func isPlain(_ text: AttributedString) -> Bool { false }
}
#endif
