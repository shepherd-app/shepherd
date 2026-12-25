import SwiftUI
#if canImport(AppKit)
import AppKit
private typealias PlatformColor = NSColor
private typealias PlatformImage = NSImage
#else
import UIKit
private typealias PlatformColor = UIColor
private typealias PlatformImage = UIImage
#endif

/// The composer's inline skill chip ("fix the login bug [debug] and add a test"), drawn in the
/// field's own text on the Mac and on iPhone and iPad: `SHGlyph.skill` in `textSecondary` at
/// caption size, the name in Geist Mono at code size in `textPrimary`, on `bgSunken` with a 1px
/// `lineStrong` line at radius 4, 6pt sides, 4pt between, 2pt above and below the name.
public enum SHSkillChipMetrics {
    /// A long skill name truncates here (at 100% text size).
    public static let nameMaxWidth: CGFloat = 200
}

/// One skill in a composer field's text: a single attachment character drawn as the chip, so it
/// moves, selects and deletes as one piece and the caret never lands inside it. `token` is what
/// the draft spells for it ("/skill:debug").
public final class SHSkillChipAttachment: NSTextAttachment {
    public let token: String

    /// Drawn for `font`, the field's text font, in `dark` or light (iOS bakes its colors; the
    /// Mac's follow the field's appearance as they draw).
    @MainActor public init(token: String, name: String, font: SHPlatformFont, dark: Bool) {
        self.token = token
        super.init(data: nil, ofType: nil)
        let sh = Color.sh
        let scale = font.pointSize / SHTextStyle.body.size
        let monoSize = SHTextStyle.code.size * scale
        let mono = SHFonts.platform(mono: true, weight: .regular, size: monoSize)
        #if canImport(AppKit)
        func color(_ color: Color) -> PlatformColor { PlatformColor(color) }
        let glyph = PlatformImage(systemSymbolName: SHGlyph.skill.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: SHTextStyle.caption.size * scale, weight: .medium)
                .applying(.init(paletteColors: [color(sh.textSecondary)])))
        #else
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        func color(_ color: Color) -> PlatformColor { PlatformColor(color).resolvedColor(with: traits) }
        let glyph = PlatformImage(systemName: SHGlyph.skill.symbolName,
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: SHTextStyle.caption.size * scale, weight: .medium))?
            .withTintColor(color(sh.textSecondary), renderingMode: .alwaysOriginal)
        #endif
        let label = NSAttributedString(string: name, attributes: [.font: mono, .foregroundColor: color(sh.textPrimary)])
        let fill = color(sh.bgSunken), line = color(sh.lineStrong)
        let pad = SH.Space.s, gap = SH.Space.xs
        let glyphSize = glyph?.size ?? .zero
        let textWidth = min(ceil(label.size().width), SHSkillChipMetrics.nameMaxWidth * scale)
        let textHeight = ceil(mono.ascender - mono.descender)
        let size = CGSize(width: pad + glyphSize.width + gap + textWidth + pad, height: textHeight + 2 * SH.Space.xxs)
        // Top-down coordinates on both platforms.
        func draw(_ rect: CGRect) {
            let shape = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: SH.Radius.xs).cgPath
            #if canImport(AppKit)
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            #else
            guard let context = UIGraphicsGetCurrentContext() else { return }
            #endif
            context.addPath(shape)
            context.setFillColor(fill.cgColor)
            context.fillPath()
            context.addPath(shape)
            context.setStrokeColor(line.cgColor)
            context.setLineWidth(1)
            context.strokePath()
            glyph?.draw(in: CGRect(x: pad, y: (rect.height - glyphSize.height) / 2, width: glyphSize.width, height: glyphSize.height))
            label.draw(with: CGRect(x: pad + glyphSize.width + gap, y: (rect.height - textHeight) / 2, width: textWidth, height: textHeight),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        #if canImport(AppKit)
        image = NSImage(size: size, flipped: true) { rect in draw(rect); return true }
        image?.accessibilityDescription = "Skill \(name)"
        #else
        image = UIGraphicsImageRenderer(size: size).image { _ in draw(CGRect(origin: .zero, size: size)) }
        image?.accessibilityLabel = "Skill \(name)"
        #endif
        // Centered on the words' x-height, so the chip sits in the line, not on its baseline.
        bounds = CGRect(x: 0, y: (font.xHeight - size.height) / 2, width: size.width, height: size.height)
    }

    required init?(coder: NSCoder) { nil }
}

/// A composer field's text with its skills as chips, and back: the draft stays plain text and
/// the field shows `tokens` (the draft's skill ranges) each as one `SHSkillChipAttachment`.
public enum SHSkillChips {
    /// `text` with each of `tokens` as a chip named by `name`, in `attributes` (which must hold
    /// the field's `.font`); nil when there are none.
    @MainActor public static func attributed(_ text: String, tokens: [Range<String.Index>], name: (Substring) -> String,
                                             attributes: [NSAttributedString.Key: Any], dark: Bool = false) -> NSAttributedString? {
        guard !tokens.isEmpty, let font = attributes[.font] as? SHPlatformFont else { return nil }
        let result = NSMutableAttributedString()
        var at = text.startIndex
        for range in tokens {
            result.append(NSAttributedString(string: String(text[at..<range.lowerBound]), attributes: attributes))
            let chip = NSMutableAttributedString(attachment: SHSkillChipAttachment(token: String(text[range]), name: name(text[range]),
                                                                                    font: font, dark: dark))
            chip.addAttributes(attributes, range: NSRange(location: 0, length: chip.length))
            result.append(chip)
            at = range.upperBound
        }
        result.append(NSAttributedString(string: String(text[at...]), attributes: attributes))
        return result
    }

    /// The draft the field's text spells: each chip as its token. A native string, each run of the
    /// storage read in one bulk copy: Swift walks and compares a bridged UTF-16 string on the slow
    /// path, and transcodes one character at a time.
    public static func text(of attributed: NSAttributedString) -> String {
        var text = ""
        let string = attributed.string as NSString
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            if let chip = value as? SHSkillChipAttachment {
                text += String(repeating: chip.token, count: range.length)
            } else {
                text += native(string, range)
            }
        }
        return text
    }

    private static func native(_ string: NSString, _ range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        let units = [UInt16](unsafeUninitializedCapacity: range.length) { buffer, count in
            string.getCharacters(buffer.baseAddress!, range: range)
            count = range.length
        }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: A chip is a whole word

    /// A change to the field's words with the spaces that keep it apart from the chips beside it.
    public struct Spaced: Equatable, Sendable {
        /// What goes in where the change asked, its spaces included.
        public let words: String
        /// Where the caret lands once `words` is in, in the field's offsets.
        public let caret: Int
    }

    /// A chip's token is a word of the draft: words typed, pasted, dictated or closed up against it would join the
    /// skill's name ("/skill:debugq"), so a space stays between them. For `words` (empty for a deletion) replacing
    /// `range` of `attributed`, with `selection` as it was before the change: nil when it goes in as it is, else what goes
    /// in instead and where the caret lands. ⌫ on the space beside a chip moves the caret past it; `words` can then be
    /// what `range` already holds.
    public static func spaced(_ words: String, replacing range: NSRange, in attributed: NSAttributedString,
                              selection: NSRange) -> Spaced? {
        // A chip coming in (an attachment character) is the field's own.
        guard !words.contains("\u{FFFC}") else { return nil }
        let (lead, trail) = spaces(for: words, replacing: range, in: attributed)
        guard !lead.isEmpty || !trail.isEmpty else { return nil }
        let caret: Int
        if words.isEmpty {
            // ⌫ lands before the space it could not take; a forward delete, after it.
            let forward = selection == NSRange(location: range.location, length: 0)
            caret = range.location + (forward ? 1 : 0)
        } else {
            caret = range.location + lead.utf16.count + words.utf16.count
        }
        return Spaced(words: lead + words + trail, caret: caret)
    }

    /// The spaces `words` needs before and after it in place of `range` to stay apart from the chips beside it; each is
    /// " " or empty. An input method asks before it composes, with any letters for `words`.
    public static func spaces(for words: String, replacing range: NSRange,
                              in attributed: NSAttributedString) -> (lead: String, trail: String) {
        let text = attributed.string as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= text.length else { return ("", "") }
        let before = range.location > 0 ? range.location - 1 : nil
        let after = NSMaxRange(range) < text.length ? NSMaxRange(range) : nil
        func isChip(_ at: Int?) -> Bool {
            at.map { attributed.attribute(.attachment, at: $0, effectiveRange: nil) is SHSkillChipAttachment } ?? false
        }
        func character(_ at: Int?) -> Character? {
            at.flatMap { text.substring(with: text.rangeOfComposedCharacterSequence(at: $0)).first }
        }
        func joins(_ character: Character?) -> Bool { character.map { !$0.isWhitespace } ?? false }
        let lead = isChip(before) && joins(words.first ?? character(after)) ? " " : ""
        var trail = isChip(after) && joins(words.last ?? character(before)) ? " " : ""
        // A deletion between two chips leaves one space.
        if words.isEmpty, !lead.isEmpty { trail = "" }
        return (lead, trail)
    }

    // MARK: Copied chips

    /// Marks copied words that held a skill chip, beside their plain text (each chip as its token): a composer pasting
    /// them makes the chips again, and anything else reads the words.
    public static let pasteboardType = "com.shepherd.composer.skill-chips"

    /// `chips` (pasted words, as `attributed` makes them) ready to replace `range` of `attributed`, with the spaces, in
    /// `attributes`, that keep every chip it meets or brings apart from the words around it; `caret` is where it lands
    /// once they are in.
    public static func placing(_ chips: NSAttributedString, replacing range: NSRange, in attributed: NSAttributedString,
                               attributes: [NSAttributedString.Key: Any]) -> (words: NSAttributedString, caret: Int) {
        let spaces = spaces(for: chips.string, replacing: range, in: attributed)
        let text = attributed.string as NSString
        func isWord(at: Int) -> Bool {
            at >= 0 && at < text.length && Character(text.substring(with: text.rangeOfComposedCharacterSequence(at: at))).isWhitespace == false
        }
        func isChip(at: Int) -> Bool { at >= 0 && at < chips.length && chips.attribute(.attachment, at: at, effectiveRange: nil) != nil }
        let lead = !spaces.lead.isEmpty || isChip(at: 0) && isWord(at: range.location - 1)
        let trail = !spaces.trail.isEmpty || isChip(at: chips.length - 1) && isWord(at: NSMaxRange(range))
        let words = NSMutableAttributedString(attributedString: chips)
        if lead { words.insert(NSAttributedString(string: " ", attributes: attributes), at: 0) }
        let caret = range.location + words.length
        if trail { words.append(NSAttributedString(string: " ", attributes: attributes)) }
        return (words, caret)
    }

    /// A field range as a range of the draft: a chip spans its whole token.
    public static func draftRange(_ range: NSRange, in attributed: NSAttributedString) -> NSRange {
        let start = draftOffset(range.location, in: attributed)
        return NSRange(location: start, length: draftOffset(NSMaxRange(range), in: attributed) - start)
    }

    /// A draft range as a range of the field: an offset inside a chip's token lands after it.
    public static func fieldRange(_ range: NSRange, in attributed: NSAttributedString) -> NSRange {
        let start = fieldOffset(range.location, in: attributed)
        return NSRange(location: start, length: max(0, fieldOffset(NSMaxRange(range), in: attributed) - start))
    }

    private static func draftOffset(_ offset: Int, in attributed: NSAttributedString) -> Int {
        var extra = 0
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: min(offset, attributed.length))) { value, range, _ in
            if let chip = value as? SHSkillChipAttachment { extra += ((chip.token as NSString).length - 1) * range.length }
        }
        return offset + extra
    }

    private static func fieldOffset(_ offset: Int, in attributed: NSAttributedString) -> Int {
        var extra = 0, result: Int?
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, range, stop in
            guard let chip = value as? SHSkillChipAttachment else { return }
            for location in range.location..<NSMaxRange(range) {
                let draftStart = location + extra, length = (chip.token as NSString).length
                if offset <= draftStart { result = offset - extra; stop.pointee = true; return }
                if offset < draftStart + length { result = location + 1; stop.pointee = true; return }
                extra += length - 1
            }
        }
        return min(result ?? offset - extra, attributed.length)
    }
}

#if canImport(UIKit)
extension UIFont {
    /// A ramp style as a UIKit font, for a UIKit field beside SwiftUI text: the same face and size
    /// (`Font.sh`), scaled for `category` as Dynamic Type scales body text.
    @MainActor public static func sh(_ style: SHTextStyle, category: UIContentSizeCategory) -> UIFont {
        let size = style.size * ThemeStore.shared.textScale
        let base = SHFonts.platform(mono: style.isMonospaced, weight: style.weight, size: size)
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: base, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
    }
}
#endif
