import SwiftUI

#if os(macOS)
import AppKit
#endif

/// Groups contiguous text-only Markdown blocks so macOS can render them in one selectable
/// `NSTextView` and let a drag selection cross headings, paragraphs, lists, and quotes.
enum SHProseCoalescing {
    enum PartSegment: Equatable, Identifiable {
        case single(SHProsePart)
        case coalesced(id: SHProsePart.ID, blocks: [SHProseBlock])

        var id: SHProsePart.ID {
            switch self {
            case .single(let part): part.id
            case .coalesced(let id, _): id
            }
        }
    }

    enum BlockSegment: Equatable {
        case single(index: Int, block: SHProseBlock)
        case coalesced(firstIndex: Int, blocks: [SHProseBlock])
    }

    /// Whether `block` can be rendered as attributed text inside a coalesced prose view.
    /// Interactive or custom blocks (code, tables, images, rules, disclosures, footnotes,
    /// task checkboxes, and paragraphs with active task/thread chips) break the run.
    static func isCoalescable(_ block: SHProseBlock, voice: SHProseVoice,
                              hasTaskLinks: Bool, hasThreadLinks: Bool) -> Bool {
        switch block {
        case .heading:
            return true
        case .paragraph(let text):
            return !hasActiveChip(text, voice: voice, hasTaskLinks: hasTaskLinks, hasThreadLinks: hasThreadLinks)
        case .list(_, _, let items):
            return !items.isEmpty && items.allSatisfy { item in
                item.task == nil
                    && !hasActiveChip(item.text, voice: voice, hasTaskLinks: hasTaskLinks, hasThreadLinks: hasThreadLinks)
                    && item.children.allSatisfy {
                        isCoalescable($0, voice: voice, hasTaskLinks: hasTaskLinks, hasThreadLinks: hasThreadLinks)
                    }
            }
        case .quote(let inner):
            let innerVoice: SHProseVoice = voice == .thinking ? .thinking : .quoted
            return !inner.isEmpty && inner.allSatisfy {
                isCoalescable($0, voice: innerVoice, hasTaskLinks: hasTaskLinks, hasThreadLinks: hasThreadLinks)
            }
        case .code, .rule, .table, .image, .details, .footnotes:
            return false
        }
    }

    /// Whether a single coalescable block contains multiple internal text blocks (e.g., a list
    /// with multiple items or nested children, or a multi-block quote) and therefore benefits
    /// from coalesced selection even on its own.
    static func hasMultipleTextBlocks(_ block: SHProseBlock) -> Bool {
        switch block {
        case .list(_, _, let items):
            return items.count > 1 || items.contains { !$0.children.isEmpty }
        case .quote(let inner):
            return inner.count > 1 || inner.contains(where: hasMultipleTextBlocks)
        default:
            return false
        }
    }

    static func segments(of parts: [SHProsePart], voice: SHProseVoice = .reply,
                         hasTaskLinks: Bool, hasThreadLinks: Bool) -> [PartSegment] {
        var result: [PartSegment] = []
        var run: [SHProsePart] = []

        func flush() {
            guard !run.isEmpty else { return }
            if run.count >= 2 || (run.count == 1 && hasMultipleTextBlocks(run[0].block)) {
                result.append(.coalesced(id: run[0].id, blocks: run.map(\.block)))
            } else {
                result.append(.single(run[0]))
            }
            run.removeAll(keepingCapacity: true)
        }

        for part in parts {
            if isCoalescable(part.block, voice: voice, hasTaskLinks: hasTaskLinks, hasThreadLinks: hasThreadLinks) {
                run.append(part)
            } else {
                flush()
                result.append(.single(part))
            }
        }
        flush()
        return result
    }

    static func segments(of blocks: [SHProseBlock], voice: SHProseVoice,
                         hasTaskLinks: Bool, hasThreadLinks: Bool) -> [BlockSegment] {
        var result: [BlockSegment] = []
        var runStart = 0
        var run: [SHProseBlock] = []

        func flush() {
            guard !run.isEmpty else { return }
            if run.count >= 2 || (run.count == 1 && hasMultipleTextBlocks(run[0])) {
                result.append(.coalesced(firstIndex: runStart, blocks: run))
            } else {
                result.append(.single(index: runStart, block: run[0]))
            }
            run.removeAll(keepingCapacity: true)
        }

        for (index, block) in blocks.enumerated() {
            if isCoalescable(block, voice: voice, hasTaskLinks: hasTaskLinks, hasThreadLinks: hasThreadLinks) {
                if run.isEmpty { runStart = index }
                run.append(block)
            } else {
                flush()
                result.append(.single(index: index, block: block))
            }
        }
        flush()
        return result
    }

    private static func hasActiveChip(_ text: AttributedString, voice: SHProseVoice,
                                      hasTaskLinks: Bool, hasThreadLinks: Bool) -> Bool {
        guard voice == .reply else { return false }
        return (hasTaskLinks && SHProseTaskLinks.hasReference(text))
            || (hasThreadLinks && SHThreadLinks.hasReference(text))
    }
}

#if os(macOS)

extension NSAttributedString.Key {
    /// Resolved local file URL on a link run, used for editor click and context menu actions.
    static let shLocalFileURL = NSAttributedString.Key("sh.prose.localFileURL")
    /// Quote nesting depth (1-based) for drawing vertical quote rules in `drawBackground(in:)`.
    static let shQuoteDepth = NSAttributedString.Key("sh.prose.quoteDepth")
}

/// Builds one `NSAttributedString` for a contiguous run of coalescable prose blocks.
@MainActor
enum SHCoalescedProseBuilder {
    struct Palette {
        let textPrimary: NSColor
        let textSecondary: NSColor
        let running: NSColor
        let lineSubtle: NSColor
        let lineStrong: NSColor
        let bgSelected: NSColor
        let lanternTint: NSColor

        @MainActor static func resolved(in environment: EnvironmentValues) -> Palette {
            let sh = Color.sh
            func ns(_ color: Color, fallback: NSColor) -> NSColor {
                NSColor(cgColor: color.resolve(in: environment).cgColor) ?? fallback
            }
            return Palette(
                textPrimary: ns(sh.textPrimary, fallback: .labelColor),
                textSecondary: ns(sh.textSecondary, fallback: .secondaryLabelColor),
                running: ns(sh.running, fallback: .linkColor),
                lineSubtle: ns(sh.lineSubtle, fallback: .quaternaryLabelColor),
                lineStrong: ns(sh.lineStrong, fallback: .separatorColor),
                bgSelected: ns(sh.bgSelected, fallback: .selectedContentBackgroundColor),
                lanternTint: ns(sh.lanternTint, fallback: .systemYellow.withAlphaComponent(0.2))
            )
        }
    }

    struct Context {
        let voice: SHProseVoice
        let size: SHProseSize
        let halfLeading: Bool
        let nested: Bool
        let depth: Int
        let scale: CGFloat
        let palette: Palette
        let environment: EnvironmentValues
        let fileRoot: URL?
        let fileLinks: SHProseFileLinks?
    }

    static func build(_ blocks: [SHProseBlock], context: Context) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var isFirst = true
        let defaultSpacing: CGFloat = context.nested ? SH.Space.m : SH.Space.l
        appendBlocks(blocks, to: result, isFirst: &isFirst, spacingBefore: defaultSpacing,
                     voice: context.voice, nested: context.nested, listDepth: context.depth,
                     quoteDepth: 0, context: context)
        return result
    }

    private static func appendBlocks(_ blocks: [SHProseBlock], to result: NSMutableAttributedString,
                                     isFirst: inout Bool, spacingBefore: CGFloat,
                                     voice: SHProseVoice, nested: Bool, listDepth: Int, quoteDepth: Int,
                                     context: Context) {
        for (index, block) in blocks.enumerated() {
            let gap = isFirst ? 0 : (index == 0 ? spacingBefore : (nested ? SH.Space.m : SH.Space.l))
            switch block {
            case .heading(_, let text):
                let headingGap = gap + (isFirst || nested || voice == .thinking ? 0 : SH.Space.xs)
                let cleaned = SHProseWords.withoutThreadLinks(text)
                appendText(cleaned, to: result, isFirst: &isFirst, isHeading: true,
                           spacingBefore: headingGap, voice: voice, listDepth: listDepth,
                           quoteDepth: quoteDepth, marker: nil, context: context)
            case .paragraph(let text):
                let cleaned = SHProseWords.withoutThreadLinks(
                    SHProseTaskLinks.hasReference(text) ? SHProseTaskLinks.inert(text) : text
                )
                appendText(cleaned, to: result, isFirst: &isFirst, isHeading: false,
                           spacingBefore: gap, voice: voice, listDepth: listDepth,
                           quoteDepth: quoteDepth, marker: nil, context: context)
            case .list(let ordered, let start, let items):
                for (itemIndex, item) in items.enumerated() {
                    let itemGap = itemIndex == 0 ? gap : SH.Space.xs
                    let marker = ordered ? "\(start + itemIndex)." : SHProseWords.bullet(depth: listDepth)
                    if !item.text.characters.isEmpty || item.children.isEmpty {
                        let cleaned = SHProseWords.withoutThreadLinks(
                            SHProseTaskLinks.hasReference(item.text) ? SHProseTaskLinks.inert(item.text) : item.text
                        )
                        appendText(cleaned, to: result, isFirst: &isFirst, isHeading: false,
                                   spacingBefore: itemGap, voice: voice, listDepth: listDepth + 1,
                                   quoteDepth: quoteDepth, marker: (marker, ordered), context: context)
                    }
                    if !item.children.isEmpty {
                        appendBlocks(item.children, to: result, isFirst: &isFirst, spacingBefore: SH.Space.xs,
                                     voice: voice, nested: true, listDepth: listDepth + 1,
                                     quoteDepth: quoteDepth, context: context)
                    }
                }
            case .quote(let inner):
                let innerVoice: SHProseVoice = voice == .thinking ? .thinking : .quoted
                appendBlocks(inner, to: result, isFirst: &isFirst, spacingBefore: gap,
                             voice: innerVoice, nested: true, listDepth: listDepth,
                             quoteDepth: quoteDepth + 1, context: context)
            default:
                break
            }
        }
    }

    private static func appendText(_ source: AttributedString, to result: NSMutableAttributedString,
                                   isFirst: inout Bool, isHeading: Bool, spacingBefore: CGFloat,
                                   voice: SHProseVoice, listDepth: Int, quoteDepth: Int,
                                   marker: (text: String, ordered: Bool)?, context: Context) {
        if !isFirst {
            result.append(NSAttributedString(string: "\n"))
        }
        isFirst = false

        let start = result.length
        let paragraphStyle = makeParagraphStyle(isHeading: isHeading, spacingBefore: spacingBefore,
                                                voice: voice, listDepth: listDepth, quoteDepth: quoteDepth,
                                                hasMarker: marker != nil, context: context)
        let tone = voice == .reply ? context.palette.textPrimary : context.palette.textSecondary

        if let marker {
            let markerFont = baseFont(isHeading: false, voice: voice, monospacedDigits: marker.ordered, context: context)
            let markerColor = voice == .thinking ? context.palette.textSecondary : context.palette.textPrimary
            let markerAttrs: [NSAttributedString.Key: Any] = [
                .font: markerFont,
                .foregroundColor: markerColor,
                .paragraphStyle: paragraphStyle,
            ]
            result.append(NSAttributedString(string: "\(marker.text)\t", attributes: markerAttrs))
        }

        let content = source.characters.isEmpty ? AttributedString(" ") : source
        for run in content.runs {
            let slice = String(content[run.range].characters)
            guard !slice.isEmpty else { continue }
            let attrs = attributes(for: run, isHeading: isHeading, voice: voice, tone: tone,
                                   paragraphStyle: paragraphStyle, context: context)
            result.append(NSAttributedString(string: slice, attributes: attrs))
        }

        if quoteDepth > 0, result.length > start {
            result.addAttribute(.shQuoteDepth, value: quoteDepth, range: NSRange(location: start, length: result.length - start))
        }
    }

    private static func makeParagraphStyle(isHeading: Bool, spacingBefore: CGFloat, voice: SHProseVoice,
                                           listDepth: Int, quoteDepth: Int, hasMarker: Bool,
                                           context: Context) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = spacingBefore
        if voice == .thinking {
            style.lineSpacing = SHThinking.lineSpacing
        } else if isHeading {
            style.lineSpacing = SHTextStyle.headline.lineSpacing(context.size)
        } else {
            style.lineSpacing = SHTextStyle.body.lineSpacing(context.size)
        }
        if context.halfLeading && voice == .reply && !isHeading {
            style.lineBreakStrategy = []
        }

        let quoteIndent = CGFloat(quoteDepth) * SH.Space.l
        let listIndent = CGFloat(listDepth) * SHThreadMetrics.listIndent
        let bodyIndent = quoteIndent + listIndent

        if hasMarker && listDepth > 0 {
            let markerLeading = quoteIndent + CGFloat(listDepth - 1) * SHThreadMetrics.listIndent + SH.Space.xs
            style.firstLineHeadIndent = markerLeading
            style.headIndent = bodyIndent
            style.tabStops = [NSTextTab(textAlignment: .left, location: bodyIndent)]
        } else {
            style.firstLineHeadIndent = bodyIndent
            style.headIndent = bodyIndent
        }
        return style
    }

    private static func baseFont(isHeading: Bool, voice: SHProseVoice, monospacedDigits: Bool = false,
                                 context: Context) -> NSFont {
        let scale = context.scale
        let base: NSFont
        if voice == .thinking {
            let pts = SHTextStyle.ui.size * scale
            base = SHFonts.platform(mono: false, weight: isHeading ? .semibold : .regular, size: pts)
        } else if isHeading {
            let pts = (SHTextStyle.headline.size - context.size.step) * scale
            base = SHFonts.platform(mono: false, weight: .semibold, size: pts)
        } else {
            let pts = (SHTextStyle.body.size - context.size.step) * scale
            base = monospacedDigits
                ? .monospacedDigitSystemFont(ofSize: pts, weight: .regular)
                : SHFonts.platform(mono: false, weight: .regular, size: pts)
        }
        if voice == .quoted && !isHeading {
            return NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        }
        return base
    }

    private static func attributes(for run: AttributedString.Runs.Run, isHeading: Bool, voice: SHProseVoice,
                                   tone: NSColor, paragraphStyle: NSParagraphStyle,
                                   context: Context) -> [NSAttributedString.Key: Any] {
        let intent = run.inlinePresentationIntent ?? []
        let scale = context.scale
        var font: NSFont

        if intent.contains(.code) {
            font = SHFonts.platform(mono: true, weight: .regular, size: SHTextStyle.code.size * scale)
        } else if let swiftFont = run.font, swiftFont == Font.sh(.micro) {
            font = SHFonts.platform(mono: true, weight: .medium, size: SHTextStyle.micro.size * scale)
        } else if let swiftFont = run.font, swiftFont == Font.sh(.caption) {
            font = SHFonts.platform(mono: false, weight: .regular, size: SHTextStyle.caption.size * scale)
        } else if let swiftFont = run.font, swiftFont == Font.sh(.ui) {
            font = SHFonts.platform(mono: false, weight: .regular, size: SHTextStyle.ui.size * scale)
        } else {
            font = baseFont(isHeading: isHeading, voice: voice, context: context)
        }

        if intent.contains(.stronglyEmphasized) {
            font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        }
        if intent.contains(.emphasized) {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: tone,
            .paragraphStyle: paragraphStyle,
        ]

        if let fg = run.foregroundColor {
            attrs[.foregroundColor] = NSColor(cgColor: fg.resolve(in: context.environment).cgColor) ?? tone
        }

        if let bg = run.backgroundColor {
            attrs[.backgroundColor] = NSColor(cgColor: bg.resolve(in: context.environment).cgColor) ?? context.palette.lineSubtle
        } else if intent.contains(.code) {
            attrs[.backgroundColor] = context.palette.lineSubtle
        }

        if intent.contains(.strikethrough) || run.strikethroughStyle != nil {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if run.underlineStyle != nil {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if let offset = run.baselineOffset {
            attrs[.baselineOffset] = NSNumber(value: Double(offset))
        }

        if let link = run.link {
            if SHProseFileLinks.isLocal(link) {
                if let resolved = SHProseFileLinks.resolve(link, root: context.fileRoot) {
                    attrs[.link] = resolved
                    attrs[.shLocalFileURL] = resolved
                    attrs[.foregroundColor] = context.palette.running
                } else {
                    // Remote host or unresolvable local path: plain words, no link.
                    attrs[.foregroundColor] = tone
                }
            } else if SHLinkSchemes.opens(link) {
                attrs[.link] = link
                attrs[.foregroundColor] = context.palette.running
            } else {
                attrs[.foregroundColor] = tone
            }
        }

        return attrs
    }
}

/// Renders a contiguous run of prose blocks in one read-only `NSTextView` so users can
/// highlight and copy across headings, paragraphs, lists, and quotes seamlessly.
struct SHCoalescedProseView: View, Equatable {
    let blocks: [SHProseBlock]
    var voice: SHProseVoice = .reply
    var nested: Bool = false
    var depth: Int = 0

    @Environment(\.self) private var environment
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.shProseSize) private var size
    @Environment(\.shProseHalfLeading) private var halfLeading
    @Environment(\.shProseFileRoot) private var fileRoot
    @Environment(\.shProseFileLinks) private var fileLinks
    @Environment(\.shProseLinkRouter) private var linkRouter

    nonisolated static func == (lhs: SHCoalescedProseView, rhs: SHCoalescedProseView) -> Bool {
        lhs.blocks == rhs.blocks && lhs.voice == rhs.voice && lhs.nested == rhs.nested && lhs.depth == rhs.depth
    }

    private var firstIsTopHeading: Bool {
        guard !nested, voice != .thinking, case .heading = blocks.first else { return false }
        return true
    }

    var body: some View {
        let _ = SHRenderProbe.tick("prose.block")
        let _ = colorScheme
        let scale = ThemeStore.shared.textScale
        let palette = SHCoalescedProseBuilder.Palette.resolved(in: environment)
        let context = SHCoalescedProseBuilder.Context(
            voice: voice, size: size, halfLeading: halfLeading, nested: nested, depth: depth,
            scale: scale, palette: palette, environment: environment, fileRoot: fileRoot, fileLinks: fileLinks
        )
        let attributed = SHCoalescedProseBuilder.build(blocks, context: context)
        SHCoalescedProseRepresentable(
            attributed: attributed,
            runningColor: palette.running,
            quoteRuleColor: palette.lineStrong,
            fileLinks: fileLinks,
            linkRouter: linkRouter
        )
        .padding(.top, firstIsTopHeading ? SH.Space.xs : 0)
    }
}

private struct SHCoalescedProseRepresentable: NSViewRepresentable {
    let attributed: NSAttributedString
    let runningColor: NSColor
    let quoteRuleColor: NSColor
    let fileLinks: SHProseFileLinks?
    let linkRouter: SHProseLinkRouter?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SHCoalescedProseTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(containerSize: NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        let textView = SHCoalescedProseTextView(frame: .zero, textContainer: container)
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.usesFontPanel = false
        textView.usesInspectorBar = false
        textView.allowsUndo = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainerInset = .zero
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        return textView
    }

    func updateNSView(_ textView: SHCoalescedProseTextView, context: Context) {
        textView.fileLinks = fileLinks
        textView.linkRouter = linkRouter
        textView.quoteRuleColor = quoteRuleColor
        textView.linkTextAttributes = [
            .foregroundColor: runningColor,
            .cursor: NSCursor.pointingHand,
        ]

        guard let storage = textView.textStorage else { return }
        if !storage.isEqual(to: attributed) {
            let preserveSelection = textView.window?.firstResponder === textView && textView.selectedRange().length > 0
            let savedRanges = preserveSelection ? textView.selectedRanges : nil
            storage.setAttributedString(attributed)
            if let savedRanges {
                let maxLength = storage.length
                let clamped = savedRanges.compactMap { value -> NSValue? in
                    let r = value.rangeValue
                    let loc = min(r.location, maxLength)
                    let len = min(r.length, maxLength - loc)
                    return len > 0 ? NSValue(range: NSRange(location: loc, length: len)) : nil
                }
                if !clamped.isEmpty { textView.selectedRanges = clamped }
            }
            textView.invalidateIntrinsicContentSize()
            textView.needsDisplay = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: SHCoalescedProseTextView, context: Context) -> CGSize? {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        container.containerSize = NSSize(width: width ?? CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return CGSize(width: width ?? used.width.rounded(.up), height: max(1, used.height.rounded(.up)))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let proseView = textView as? SHCoalescedProseTextView else { return false }
            if let storage = textView.textStorage, charIndex >= 0, charIndex < storage.length,
               let localURL = storage.attribute(.shLocalFileURL, at: charIndex, effectiveRange: nil) as? URL,
               let fileLinks = proseView.fileLinks {
                fileLinks.open(localURL, nil)
                return true
            }
            let url: URL? = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            if let url {
                if let router = proseView.linkRouter {
                    router.open(url)
                } else if SHLinkSchemes.opens(url) {
                    NSWorkspace.shared.open(url)
                }
                return true
            }
            return true
        }
    }
}

/// Read-only `NSTextView` for coalesced prose: copies plain text only, draws vertical quote rules,
/// and provides local-file context menus matching `SHFileLinkMenu`.
final class SHCoalescedProseTextView: NSTextView {
    var quoteRuleColor: NSColor = .separatorColor {
        didSet { if oldValue != quoteRuleColor { needsDisplay = true } }
    }
    var fileLinks: SHProseFileLinks?
    weak var linkRouter: SHProseLinkRouter?

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        // Plain-string types only, matching SHPlainCopyTextView.
        super.writablePasteboardTypes.filter { $0 == .string || $0.rawValue == "NSStringPboardType" }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layoutManager, let container = textContainer, storage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        quoteRuleColor.setFill()
        storage.enumerateAttribute(.shQuoteDepth, in: fullRange, options: []) { value, range, _ in
            guard let depth = value as? Int, depth > 0 else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let firstLine = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let lastLine = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphRange) - 1, effectiveRange: nil)
            let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let topOffset = range.location == 0 ? 0 : (style?.paragraphSpacingBefore ?? 0)
            let barTop = firstLine.minY + topOffset
            let barHeight = max(0, lastLine.maxY - barTop)
            guard barHeight > 0 else { return }
            for level in 1...depth {
                let x = CGFloat(level - 1) * SH.Space.l
                let bar = NSRect(x: x, y: barTop, width: SHThreadMetrics.ruleWidth, height: barHeight)
                if bar.intersects(rect) { bar.fill() }
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let fileLinks, let url = localFileURL(at: event) {
            return makeFileLinkMenu(url: url, actions: fileLinks)
        }
        guard let menu = super.menu(for: event) else { return nil }
        for item in menu.items where item.title == "Font" {
            menu.removeItem(item)
        }
        return menu
    }

    private func localFileURL(at event: NSEvent) -> URL? {
        guard let storage = textStorage, let layoutManager, let container = textContainer, storage.length > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: &fraction)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: container)
        guard glyphRect.contains(point) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length else { return nil }
        return storage.attribute(.shLocalFileURL, at: charIndex, effectiveRange: nil) as? URL
    }

    private func makeFileLinkMenu(url: URL, actions: SHProseFileLinks) -> NSMenu {
        let menu = NSMenu()
        let openDefault = NSMenuItem(title: "Open in \(actions.editorName(url))", action: #selector(handleFileMenuAction(_:)), keyEquivalent: "")
        openDefault.target = self
        openDefault.representedObject = FileMenuAction.open(url, nil)
        menu.addItem(openDefault)

        let openWithItem = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for editor in actions.editors() {
            let item = NSMenuItem(title: editor.name, action: #selector(handleFileMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = FileMenuAction.open(url, editor.id)
            submenu.addItem(item)
        }
        openWithItem.submenu = submenu
        menu.addItem(openWithItem)

        menu.addItem(.separator())

        let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(handleFileMenuAction(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = FileMenuAction.reveal(url)
        menu.addItem(reveal)

        let copyPath = NSMenuItem(title: "Copy Path", action: #selector(handleFileMenuAction(_:)), keyEquivalent: "")
        copyPath.target = self
        copyPath.representedObject = FileMenuAction.copyPath(url.path)
        menu.addItem(copyPath)

        if selectedRange().length > 0 {
            menu.addItem(.separator())
            let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        }
        return menu
    }

    private enum FileMenuAction {
        case open(URL, String?)
        case reveal(URL)
        case copyPath(String)
    }

    @objc private func handleFileMenuAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? FileMenuAction else { return }
        switch action {
        case .open(let url, let editor): fileLinks?.open(url, editor)
        case .reveal(let url): fileLinks?.reveal(url)
        case .copyPath(let path): SHPasteboard.copy(path)
        }
    }
}

#endif
