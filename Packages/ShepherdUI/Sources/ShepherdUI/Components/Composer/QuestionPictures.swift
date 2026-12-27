import SwiftUI

// Questions with pictures (AskPics, AskPicsCloser, AskPicsPhone, AskPicsPhoneCloser): when the asker
// gives its options pictures, they stand side by side as cards (the picture, "Recommended" over its
// top left, ↗ at its top right, then the option's key or radio, its name and one line of description),
// and ↗ looks closer: inside the Mac's dock, tabs over a large picture (which opens full screen over the
// window, `SHQuestionPictureFullScreen`); on iPhone and iPad, a full-screen view with segments and
// "Pick <name>". Clicking a card's picture picks it; only ↗ enlarges. Pictures arrive as values: nothing
// here fetches one.

/// An option's picture: still being drawn, or drawn.
public enum SHQuestionPicture {
    case loading
    /// The picture and its size (any unit: only its shape is read).
    case picture(Image, size: CGSize)

    /// Width over height, once drawn.
    var aspect: CGFloat? {
        guard case .picture(_, let size) = self, size.width > 0, size.height > 0 else { return nil }
        return size.width / size.height
    }
}

public enum SHQuestionPictureMetrics {
    /// Mac: a picture question's headline and cards sit 4pt inside the card's 8pt padding (12pt from its edge), as AskPics
    /// draws them; a question without pictures keeps the dock's usual inset.
    public static let macInset: CGFloat = SH.Space.xs
    /// Mac cards: the picture 110pt tall, cards 8pt apart, the label 10pt in, a 2pt ink line once picked.
    public static let cardPicture: CGFloat = 110
    public static let cardSpacing: CGFloat = SH.Space.m
    public static let cardLabelPadding = EdgeInsets(top: 10, leading: 10, bottom: SH.Space.l, trailing: 10)
    public static let pickedLine: CGFloat = 2
    /// The description under a card's name: one line on the board, two before it truncates.
    public static let descriptionLines = 2
    /// Touch cards are narrower than the board's text at larger sizes: a third line before it truncates.
    public static let touchDescriptionLines = 3
    /// "Recommended" and ↗ sit 8pt in from the picture's corners; ↗ is a 24pt square holding a 10pt glyph.
    public static let cornerInset: CGFloat = SH.Space.m
    public static let lookButton: CGFloat = SH.Height.controlS
    public static let lookGlyph: CGFloat = 10
    public static let tagHeight: CGFloat = 22
    /// Up to four cards share the row; more scroll, three and a half in view so names stay readable.
    public static let cardsAcross = 4
    public static let scrollCount = 7
    public static let scrollSpan = 2
    /// Touch: the narrowest card that holds "Recommended", ↗ and a name side by side with the others.
    public static let wideCardMin: CGFloat = 150

    /// Whether a row `width` across gives every card in view `wideCardMin`; else the cards are swiped.
    public static func rowFits(_ count: Int, width: CGFloat) -> Bool {
        let across = CGFloat(max(1, min(count, cardsAcross)))
        return (width - cardSpacing * (across - 1)) / across >= wideCardMin
    }
    /// The closer look: 30pt tabs, the picture 340pt tall, a 1.5pt ink line round the tab in view.
    public static let tabHeight: CGFloat = 30
    public static let tabLine: CGFloat = 1.5
    public static let closerPicture: CGFloat = 340
    /// Touch: a card takes 62% of the row so the next one shows; its picture is 118pt; ↗ a 30pt circle.
    public static let touchCardShare: CGFloat = 0.62
    public static let touchPicture: CGFloat = 118
    /// Side by side, the cards' picture is never shorter than ↗ and its insets.
    public static let touchPictureFloor: CGFloat = touchLookButton + cornerInset * 2
    public static let touchLookButton: CGFloat = 30
    public static let touchLookGlyph: CGFloat = 12
    /// The page dots under the cards.
    public static let pageDot: CGFloat = 6
    /// Touch, full screen: from this width the title, the tabs, the zoom and Pick share one row.
    public static let viewerWide: CGFloat = 760
    public static let viewerTabs: CGFloat = 360
}

// MARK: A card

/// One option as a card. A click on the card picks it; ↗ (`look`) enlarges it.
public struct SHQuestionPictureCard: View {
    let option: SHQuestionDockOption
    let picture: SHQuestionPicture?
    let picked: Bool
    let pick: () -> Void
    let look: (() -> Void)?
    @State private var hovering = false
    /// Touch, side by side: the height the row's pictures share; nil is the card's own.
    var rowPictureHeight: CGFloat?

    public init(_ option: SHQuestionDockOption, picture: SHQuestionPicture?, picked: Bool, pick: @escaping () -> Void,
                look: (() -> Void)?) {
        self.option = option
        self.picture = picture
        self.picked = picked
        self.pick = pick
        self.look = look
    }

    public var body: some View {
        let sh = Color.sh
        let M = SHQuestionPictureMetrics.self
        let shape = RoundedRectangle(cornerRadius: Self.radius)
        Button(action: pick) {
            VStack(alignment: .leading, spacing: 0) {
                // The picture fills its box around its centre, as the boards draw it: no bands.
                SHQuestionPictureField(picture: picture, hasPicture: option.hasPicture, fill: true)
                    .frame(maxWidth: .infinity)
                    .frame(height: rowPictureHeight ?? Self.pictureHeight)
                    .clipped()
                    .overlay(alignment: .topLeading) {
                        if option.recommended { SHQuestionPictureTag().padding(M.cornerInset) }
                    }
                SHHairline()
                label
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .background(sh.bgRaised)
            .clipShape(shape)
            .shBorder(picked ? sh.primary : hovering ? sh.lineStrong : sh.lineSubtle, in: shape, width: picked ? M.pickedLine : nil)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        // On the button, which VoiceOver lands on; the container keeps "Look closer" its own.
        .accessibilityLabel(option.title)
        .accessibilityValue(option.detail ?? "")
        .accessibilityHint(option.recommended ? "Recommended" : "")
        .accessibilityAddTraits(picked ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            if let look, option.hasPicture { lookButton(look).padding(M.cornerInset) }
        }
        .onHover { hovering = $0 }
        .shAnimation(.hover, value: hovering)
        .shAnimation(.hover, value: picked)
        .accessibilityElement(children: .contain)
        #if os(macOS)
        .help("\(option.title) (\(option.number))")
        #endif
    }

    private static var radius: CGFloat {
        #if os(macOS)
        SH.Radius.m
        #else
        SH.Radius.xxl
        #endif
    }

    private static var pictureHeight: CGFloat {
        #if os(macOS)
        SHQuestionPictureMetrics.cardPicture
        #else
        SHQuestionPictureMetrics.touchPicture
        #endif
    }

    @ViewBuilder private var label: some View {
        let sh = Color.sh
        let M = SHQuestionPictureMetrics.self
        #if os(macOS)
        let B = SHQuestionBoardMetrics.self
        HStack(alignment: .top, spacing: SH.Space.m) {
            SHQuestionKeyChip(number: option.number, on: picked)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(option.title).font(.sh(.body, weight: .medium)).foregroundStyle(sh.textPrimary).lineLimit(1)
                if let detail = option.detail {
                    Text(detail).font(.shSans(B.descriptionSize)).lineSpacing(B.descriptionLineSpacing).foregroundStyle(sh.textSecondary)
                        .lineLimit(M.descriptionLines)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, B.bodyTop)
            .multilineTextAlignment(.leading)
        }
        .padding(M.cardLabelPadding)
        #else
        HStack(alignment: .top, spacing: SH.Space.l) {
            SHQuestionLineRadio(picked: picked, font: .sh(.title))
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(option.title).font(.sh(.title)).foregroundStyle(sh.textPrimary).lineLimit(1)
                if let detail = option.detail {
                    Text(detail).font(.shSans(SHTouchQuestionMetrics.detailSize)).foregroundStyle(sh.textSecondary)
                        .lineLimit(M.touchDescriptionLines)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.leading)
        }
        .padding(SH.Space.l)
        #endif
    }

    private func lookButton(_ look: @escaping () -> Void) -> some View {
        let sh = Color.sh
        let M = SHQuestionPictureMetrics.self
        #if os(macOS)
        let shape = RoundedRectangle(cornerRadius: SH.Radius.s)
        let side = M.lookButton
        let glyph = M.lookGlyph
        #else
        let shape = Circle()
        let side = M.touchLookButton
        let glyph = M.touchLookGlyph
        #endif
        return Button(action: look) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: glyph, weight: .medium))
                .foregroundStyle(sh.textSecondary)
                .frame(width: side, height: side)
                .background(sh.bgRaised, in: shape)
                .shBorder(sh.lineSubtle, in: shape)
                #if os(iOS)
                .shTouchTarget(height: SH.Height.touch, width: SH.Height.touch)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Look closer at \(option.title)")
        .accessibilityLabel("Look closer at \(option.title)")
    }
}

/// The picture's field: the picture fitted on `bgSunken`, a shimmering word while it is drawn, or a quiet
/// "No picture" for an option whose picture couldn't be drawn.
struct SHQuestionPictureField: View {
    let picture: SHQuestionPicture?
    let hasPicture: Bool
    /// Where a picture shorter than the field sits (full screen: at the top, as the board draws it).
    var alignment: Alignment = .center
    /// The picture fills the field from its centre (cut evenly at the edges, as the boards draw it) instead of fitting it.
    var fill = false

    var body: some View {
        let sh = Color.sh
        ZStack(alignment: alignment) {
            sh.bgSunken
            switch picture {
            case .picture(let image, _)? where fill:
                Color.clear
                    .overlay { image.resizable().interpolation(.high).scaledToFill() }
                    .clipped()
                    .accessibilityHidden(true)
            case .picture(let image, _)?:
                image.resizable().interpolation(.high).scaledToFit()
                    .accessibilityHidden(true)
            case .loading?:
                SHBusyLabel("Drawing…").foregroundStyle(sh.textTertiary)
            case nil:
                if !hasPicture {
                    Text("No picture").font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                }
            }
        }
    }
}

/// "Recommended" over a picture's top left: a small raised tag.
struct SHQuestionPictureTag: View {
    var body: some View {
        let sh = Color.sh
        let shape = RoundedRectangle(cornerRadius: SH.Radius.xs)
        Text("Recommended").font(.sh(.caption)).foregroundStyle(sh.textSecondary)
            .lineLimit(1).fixedSize()
            .padding(.horizontal, SH.Space.s)
            .frame(minHeight: SHQuestionPictureMetrics.tagHeight)
            .background(sh.bgRaised, in: shape)
            .shBorder(sh.lineSubtle, in: shape)
            .accessibilityHidden(true)
    }
}

// MARK: The row (Mac, and iPad when wide)

/// The cards side by side at equal widths, up to four; more scroll sideways.
public struct SHQuestionPictureRow: View {
    let options: [SHQuestionDockOption]
    let pictures: [Int: SHQuestionPicture]
    let picked: Int?
    let pick: (Int) -> Void
    let look: (Int) -> Void
    /// Touch: the row's measured width, which sets the pictures' shared height.
    @State private var width: CGFloat = 0

    public init(options: [SHQuestionDockOption], pictures: [Int: SHQuestionPicture], picked: Int?, pick: @escaping (Int) -> Void,
                look: @escaping (Int) -> Void) {
        self.options = options
        self.pictures = pictures
        self.picked = picked
        self.pick = pick
        self.look = look
    }

    /// Touch: the height that shows the widest picture whole in a card of the shared width, so none loses its
    /// sides; nil until both are known, and on the Mac.
    private var pictureHeight: CGFloat? {
        #if os(iOS)
        let M = SHQuestionPictureMetrics.self
        guard width > 0, options.count <= M.cardsAcross, !options.isEmpty,
              let widest = options.compactMap({ pictures[$0.number]?.aspect }).max() else { return nil }
        let card = (width - M.cardSpacing * CGFloat(options.count - 1)) / CGFloat(options.count)
        return min(M.touchPicture, max(M.touchPictureFloor, card / widest))
        #else
        return nil
        #endif
    }

    public var body: some View {
        let M = SHQuestionPictureMetrics.self
        if options.count <= M.cardsAcross {
            HStack(alignment: .top, spacing: M.cardSpacing) { cards(scrolling: false) }
                .fixedSize(horizontal: false, vertical: true)
                #if os(iOS)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                #endif
        } else {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: M.cardSpacing) { cards(scrolling: true) }
                    .fixedSize(horizontal: false, vertical: true)
            }
            .scrollIndicators(.automatic)
        }
    }

    @ViewBuilder private func cards(scrolling: Bool) -> some View {
        let M = SHQuestionPictureMetrics.self
        let height = pictureHeight
        ForEach(options) { option in
            let card = sized(SHQuestionPictureCard(option, picture: pictures[option.number], picked: picked == option.number,
                                                   pick: { pick(option.number) }, look: { look(option.number) }), height)
            if scrolling {
                card.containerRelativeFrame(.horizontal, count: M.scrollCount, span: M.scrollSpan, spacing: M.cardSpacing)
                    .frame(maxHeight: .infinity)
            } else {
                card.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func sized(_ card: SHQuestionPictureCard, _ height: CGFloat?) -> SHQuestionPictureCard {
        var card = card
        card.rowPictureHeight = height
        return card
    }
}

#if os(macOS)
// MARK: The Mac's closer look

/// AskPicsCloser: a row of tabs (key and name, the one in view outlined) with Open whole board and Back on
/// the right, the large picture, and the option's description. The tabs only switch what is looked at; the pick's
/// key stays filled, and words typed for the answer stay.
struct SHQuestionPictureCloser: View {
    let options: [SHQuestionDockOption]
    let pictures: [Int: SHQuestionPicture]
    let looking: Int
    let picked: Int?
    let view: (Int) -> Void
    let openBoard: ((Int) -> Void)?
    /// Opens the picture over the window; nil draws no way in.
    let fullScreen: ((Int) -> Void)?
    let back: () -> Void
    /// The room across, measured: the picture's box takes the picture's shape within it.
    @State private var width: CGFloat = 0

    /// The large picture's box: the whole width at the picture's shape, no taller than `closerPicture` (a taller
    /// picture is fitted, narrower); the full width at that height while it has no shape yet.
    static func box(width: CGFloat, aspect: CGFloat?) -> CGSize {
        let tallest = SHQuestionPictureMetrics.closerPicture
        guard width > 0, let aspect else { return CGSize(width: max(width, 0), height: tallest) }
        let height = width / aspect
        return height <= tallest ? CGSize(width: width, height: height) : CGSize(width: tallest * aspect, height: tallest)
    }

    var body: some View {
        let sh = Color.sh
        let M = SHQuestionPictureMetrics.self
        let B = SHQuestionBoardMetrics.self
        let option = options.first { $0.number == looking } ?? options[0]
        let shape = RoundedRectangle(cornerRadius: SH.Radius.m)
        VStack(alignment: .leading, spacing: SH.Space.m) {
            HStack(spacing: SH.Space.s) {
                ScrollView(.horizontal) {
                    HStack(spacing: SH.Space.s) {
                        ForEach(options) { tab($0) }
                    }
                    .padding(M.tabLine)
                }
                .scrollIndicators(.never)
                if option.opensBoard, let openBoard {
                    Button("Open whole board") { openBoard(option.number) }
                        .buttonStyle(.sh(.ghost, size: .s))
                        .help("Open \(option.title)'s board in its design")
                }
                Button("Back", action: back)
                    .buttonStyle(.sh(.ghost, size: .s))
                    .help("Back to the options")
            }
            // A picture to look at: the number keys, the cards (after Back) and full screen's Pick this pick.
            let picture = pictures[option.number]
            let box = Self.box(width: width, aspect: picture?.aspect)
            let field = SHQuestionPictureField(picture: picture, hasPicture: option.hasPicture, fill: true)
                .frame(width: box.width, height: box.height)
                .clipShape(shape)
                .shBorder(sh.lineSubtle, in: shape)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Picture of \(option.title)")
                .accessibilityAddTraits(.isImage)
            let opens = option.hasPicture ? fullScreen : nil
            Group {
                if let opens {
                    Button { opens(option.number) } label: { field.contentShape(shape) }
                        .buttonStyle(.plain)
                        .shFocusRing(radius: SH.Radius.m)
                        .pointerStyle(.zoomIn)
                        .help("Show this picture full screen")
                        .accessibilityHint("Shows this picture full screen")
                } else {
                    field
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            if let opens {
                // The description and, across from it, the other way in.
                HStack(spacing: SH.Space.l) {
                    description(option).frame(maxWidth: .infinity, alignment: .leading)
                    Button { opens(option.number) } label: {
                        Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(SHQuestionOutlinePill())
                    .accessibilityLabel("Full screen")
                }
            } else {
                description(option).padding(.leading, B.chip + B.rowSpacing)
            }
        }
    }

    @ViewBuilder private func description(_ option: SHQuestionDockOption) -> some View {
        if let detail = option.detail {
            Text(detail).font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tab(_ option: SHQuestionDockOption) -> some View {
        SHQuestionPictureTab(option: option, current: option.number == looking, picked: picked == option.number, titled: true) {
            view(option.number)
        }
    }
}

/// An option as a tab over its picture: its key and name, the one in view outlined, the pick's key filled.
struct SHQuestionPictureTab: View {
    let option: SHQuestionDockOption
    let current: Bool
    let picked: Bool
    /// Draws the name (a narrow full screen leaves the others as their numbers).
    let titled: Bool
    let view: () -> Void

    var body: some View {
        let sh = Color.sh
        let M = SHQuestionPictureMetrics.self
        let shape = RoundedRectangle(cornerRadius: SH.Radius.s)
        Button(action: view) {
            HStack(spacing: SH.Space.m) {
                SHQuestionKeyChip(number: option.number, on: picked)
                if titled {
                    Text(option.title).font(.sh(.ui)).foregroundStyle(current ? sh.textPrimary : sh.textSecondary).lineLimit(1)
                }
            }
            .padding(.leading, SH.Space.xs)
            .padding(.trailing, titled ? SH.Space.m : SH.Space.xs)
            .frame(height: M.tabHeight)
            .shBorder(current ? sh.primary : sh.lineSubtle, in: shape, width: current ? M.tabLine : nil)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(option.title)
        .accessibilityLabel(option.title)
        // In view and picked are not the same thing.
        .accessibilityValue(picked ? "Picked" : "")
        .accessibilityAddTraits(current ? [.isButton, .isSelected] : .isButton)
    }
}

extension SHQuestionDock {
    /// The options as cards (AskPics), or one of them closer (AskPicsCloser); then Something else….
    @ViewBuilder var pictureChoice: some View {
        let inset = SHQuestionPictureMetrics.macInset
        VStack(alignment: .leading, spacing: SH.Space.s) {
            Group {
                if let looking = selection.looking, content.options.contains(where: { $0.number == looking }) {
                    SHQuestionPictureCloser(options: content.options, pictures: pictures, looking: looking, picked: selection.picked,
                                            view: { number in look(number) },
                                            openBoard: openBoard, fullScreen: fullScreen, back: { selection.looking = nil })
                } else {
                    SHQuestionPictureRow(options: content.options, pictures: pictures, picked: selection.picked,
                                         pick: { number in if enabled { selection.picked = number } },
                                         look: { number in look(number) })
                }
            }
            .padding(.horizontal, inset)
            if content.allowsText {
                SHQuestionTextRow(text: $selection.text, focus: focus, number: content.lastNumber)
            }
        }
    }

    /// Looks closer at option `number`. Nothing is picked, so what is picked or typed stays.
    private func look(_ number: Int) {
        selection.looking = number
    }
}
#endif

// MARK: Touch

#if os(iOS)
/// AskPicsPhone: the cards in a row you swipe, a page at a time with the next one showing, and page dots
/// under them; `wide` (a panel with room) lays them out as the Mac's row instead.
public struct SHQuestionPictureCarousel: View {
    let options: [SHQuestionDockOption]
    let pictures: [Int: SHQuestionPicture]
    let picked: Int?
    let wide: Bool
    let pick: (Int) -> Void
    let look: (Int) -> Void
    /// The row's frame reaches the sheet's edges; the first card starts `margin` in, and the rest are cut at the edge.
    let margin: CGFloat
    @State private var page: Int?

    public init(options: [SHQuestionDockOption], pictures: [Int: SHQuestionPicture], picked: Int?, wide: Bool, margin: CGFloat = 0,
                pick: @escaping (Int) -> Void, look: @escaping (Int) -> Void) {
        self.margin = margin
        self.options = options
        self.pictures = pictures
        self.picked = picked
        self.wide = wide
        self.pick = pick
        self.look = look
    }

    public var body: some View {
        let M = SHQuestionPictureMetrics.self
        if wide {
            SHQuestionPictureRow(options: options, pictures: pictures, picked: picked, pick: pick, look: look)
        } else {
            VStack(spacing: SH.Space.m) {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: M.cardSpacing) {
                        ForEach(options) { option in
                            SHQuestionPictureCard(option, picture: pictures[option.number], picked: picked == option.number,
                                                  pick: { pick(option.number) }, look: { look(option.number) })
                                .containerRelativeFrame(.horizontal) { width, _ in (width - margin) * M.touchCardShare }
                                .frame(maxHeight: .infinity)
                                .id(option.number)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .contentMargins(.horizontal, margin, for: .scrollContent)
                dots
            }
        }
    }

    private var dots: some View {
        let sh = Color.sh
        let current = page ?? options.first?.number
        let index = options.firstIndex { $0.number == current } ?? 0
        return HStack(spacing: SH.Space.m) {
            ForEach(options) { option in
                Circle().fill(option.number == current ? sh.textPrimary : sh.lineStrong)
                    .frame(width: SHQuestionPictureMetrics.pageDot, height: SHQuestionPictureMetrics.pageDot)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Option \(index + 1) of \(options.count)")
    }
}

/// AskFullTouch (from AskPicsPhoneCloser): one option's picture full screen over the thread. × closes it, the
/// question is its title, segments switch which option is looked at, the picture pinches and drags, and
/// "Pick <name>" picks it and closes. A narrow screen (a phone, a folded Duo) puts the segments under the title
/// and Fit, Fill, 100% and Pick at the foot; a wide one puts everything in one row. A tap on the picture hides
/// the controls, leaving ×.
public struct SHQuestionPictureViewer: View {
    let question: String
    let options: [SHQuestionDockOption]
    let pictures: [Int: SHQuestionPicture]
    /// A sharper drawing of the option looked at, where the caller has one; nil zooms the option's own picture.
    let image: CGImage?
    /// That picture, rasterized.
    @State private var own: SHQuestionPictureDrawing?
    @Binding var looking: Int
    /// × is in the system's bar (iPhone Duo, whose bars are the strip down its side) and not beside the title.
    let closeInBar: Bool
    /// nil where picks can't be taken.
    let pick: ((Int) -> Void)?
    let close: () -> Void
    /// The zoom chosen for the option looked at; nil opens it (`SHPictureZoom.opening`).
    @State private var chosen: SHPictureZoom?
    @State private var bare = false
    @State private var width: CGFloat = 0

    public init(question: String, options: [SHQuestionDockOption], pictures: [Int: SHQuestionPicture], image: CGImage? = nil,
                looking: Binding<Int>, closeInBar: Bool = false, pick: ((Int) -> Void)?, close: @escaping () -> Void) {
        self.question = question
        self.options = options
        self.pictures = pictures
        self.image = image
        _looking = looking
        self.closeInBar = closeInBar
        self.pick = pick
        self.close = close
    }

    private var option: SHQuestionDockOption? { options.first { $0.number == looking } ?? options.first }
    private var narrow: Bool { width < SHQuestionPictureMetrics.viewerWide }

    private var source: SHQuestionPictureDrawing.Source? { SHQuestionPictureDrawing.source(of: looking, in: pictures) }
    private var drawing: CGImage? { SHQuestionPictureDrawing.shown(given: image, own: own, source: source) }

    private var zoom: Binding<SHPictureZoom> {
        let natural = drawing.map { SHPictureZoom.natural(width: $0.width, height: $0.height) } ?? .zero
        return Binding(get: { chosen ?? .opening(narrow: narrow, natural: natural) }, set: { chosen = $0 })
    }

    public var body: some View {
        framed.onChange(of: image == nil ? source : nil, initial: true) { _, source in
            own = source.flatMap(SHQuestionPictureDrawing.init)
        }
    }

    @ViewBuilder private var framed: some View {
        if closeInBar {
            NavigationStack {
                content.toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: close) { Image(systemName: "xmark") }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityLabel("Exit full screen")
                    }
                }
            }
        } else {
            content
        }
    }

    private var content: some View {
        let sh = Color.sh
        return VStack(spacing: 0) {
            if !bare { header }
            // The Duo's side strip stays the system's: its status items can't be read over a picture.
            stage
                .ignoresSafeArea(edges: !bare ? [] : closeInBar ? .vertical : .all)
            if !bare, narrow { foot }
        }
        .overlay(alignment: .topLeading) {
            if bare, !closeInBar { closeButton.padding(.horizontal, SH.Space.xl).padding(.vertical, SH.Space.s) }
        }
        .background(sh.bgWindow)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: looking) { chosen = nil }
        .statusBarHidden(bare)
    }

    private var closeButton: some View {
        let sh = Color.sh
        return Button(action: close) {
            Image(systemName: "xmark").font(.system(size: SHTouchQuestionMetrics.hideGlyph, weight: .medium))
                .foregroundStyle(sh.textPrimary)
                .frame(width: SH.Height.touch, height: SH.Height.touch)
                .background(sh.bgRaised, in: Circle())
                .shBorder(sh.lineSubtle, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Exit full screen")
    }

    private var header: some View {
        VStack(spacing: SH.Space.m) {
            HStack(spacing: SH.Space.m) {
                if !closeInBar { closeButton }
                Text(SHProseInline.unrouted(question)).font(.sh(.title)).foregroundStyle(Color.sh.textPrimary)
                    .lineLimit(narrow ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                if !narrow {
                    tabs.frame(maxWidth: SHQuestionPictureMetrics.viewerTabs)
                    zoomSegments.fixedSize()
                    if let pick, let option {
                        Button("Pick \(option.title)") { pick(option.number) }
                            .buttonStyle(.shTouchPrimaryCompact)
                    }
                }
            }
            if narrow { tabs }
        }
        .padding(.horizontal, SH.Space.l)
        .padding(.vertical, SH.Space.m)
    }

    private var tabs: some View {
        SHTouchSegments("Look at", selection: $looking, options: options.map { ($0.number, $0.title) })
    }

    private var zoomSegments: some View {
        var choices: [(SHPictureZoom, String)] = [(.fit, "Fit")]
        if narrow { choices.append((.fill, "Fill")) }
        choices.append((.actual, "100%"))
        return SHTouchSegments("Zoom", selection: zoom, options: choices)
    }

    @ViewBuilder private var stage: some View {
        ZStack {
            Color.sh.bgSunken
            if let drawing {
                SHZoomablePicture(image: drawing, zoom: zoom, label: "Picture of \(option?.title ?? "")") { bare.toggle() }
                    // Each option is its own picture: it opens centred.
                    .id(looking)
            } else {
                // Fitted at once, until it can be zoomed; a shimmer while there is no picture yet.
                SHQuestionPictureField(picture: pictures[looking] ?? ((option?.hasPicture ?? false) ? .loading : nil),
                                       hasPicture: option?.hasPicture ?? false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var foot: some View {
        HStack(spacing: SH.Space.m) {
            zoomSegments.fixedSize()
            Spacer(minLength: 0)
            if let pick, let option {
                Button { pick(option.number) } label: {
                    Text("Pick \(option.title)").frame(maxWidth: .infinity)
                }
                .buttonStyle(.shTouchPrimaryCompact)
            }
        }
        .padding(.horizontal, SH.Space.l)
        .padding(.vertical, SH.Space.m)
    }
}
#endif

// MARK: Previews

#if DEBUG
private enum SHQuestionPicturePreviewData {
    static let options = [
        SHQuestionDockOption(number: 1, title: "Words in the box", detail: "They appear in the message as you talk", recommended: true,
                             hasPicture: true, opensBoard: true),
        SHQuestionDockOption(number: 2, title: "Floating pill", detail: "They wait in a pill until you let go", hasPicture: true, opensBoard: true),
        SHQuestionDockOption(number: 3, title: "Talk mode", detail: "The composer becomes a voice panel", hasPicture: true, opensBoard: true),
    ]
    static let pictures: [Int: SHQuestionPicture] = [1: .loading, 3: .loading]
}

#Preview("Question pictures") {
    SHQuestionPictureRow(options: SHQuestionPicturePreviewData.options, pictures: SHQuestionPicturePreviewData.pictures, picked: 1,
                         pick: { _ in }, look: { _ in })
        .padding()
        .frame(width: 700)
        .background(Color.sh.bgRaised)
}

#if os(iOS)
/// A caller of the viewer as it was before `image`: it compiles only while that signature holds.
#Preview("Question picture full screen · own pictures") {
    SHQuestionPictureViewer(question: "How should the composer show dictation?", options: SHQuestionPicturePreviewData.options,
                            pictures: SHQuestionPicturePreviewData.pictures, looking: .constant(2), pick: { _ in }, close: {})
}
#endif

#Preview("Question pictures · dark") {
    SHQuestionPictureRow(options: SHQuestionPicturePreviewData.options, pictures: SHQuestionPicturePreviewData.pictures, picked: 2,
                         pick: { _ in }, look: { _ in })
        .padding()
        .frame(width: 700)
        .background(Color.sh.bgRaised)
        .preferredColorScheme(.dark)
}
#endif
