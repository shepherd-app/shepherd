import ImageIO
import SwiftUI

/// The sidebar panel (the redesign boards' `.side`): a 14pt rounded glass panel with a 1px line,
/// a 1px shine along its top and a soft shadow, holding the 44pt top bar (room for the window
/// controls, then Hide sidebar and Search; it drags the window), the destinations and lists, and
/// the 44pt footer. The caller insets it from the window.
public struct SHSidebar<TopBar: View, Content: View, Footer: View>: View {
    let topBar: TopBar
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    /// `topBar` is the Mac's `SHSidebarTopBar`, or the touch client's own bar of the same height.
    public init(topBar: TopBar, @ViewBuilder content: @escaping () -> Content,
                @ViewBuilder footer: @escaping () -> Footer) {
        self.topBar = topBar
        self.content = content
        self.footer = footer
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBar
            content()
                .frame(maxHeight: .infinity, alignment: .top)
            footer()
        }
        .shGlassPanel()
    }
}

extension View {
    /// The boards' glass panel (`.side`): `bgGlass` in a 14pt rounded rectangle, a 1px `lineSubtle`
    /// border, a 1px shine inside its top edge, and the far `lift` shadow (light only). No live
    /// blur: nothing scrolls behind the sidebar, so the fill alone looks the same and costs nothing.
    #if os(iOS)
    /// On iOS the card's corners are concentric with the display (`SHSidebarMetrics.touchPanelShape`), so the display's rounded corners
    /// never cut the glass or its border.
    public func shGlassPanel(radius: CGFloat = SHSidebarMetrics.panelRadius) -> some View {
        let shape = SHSidebarMetrics.touchPanelShape(radius: radius)
        return clipShape(shape)
            .background {
                shape.fill(Color.sh.bgGlass)
                    .shadow(color: .sh.liftFar, radius: SHSidebarMetrics.panelShadowRadius, y: SHSidebarMetrics.panelShadowOffset)
            }
            .overlay {
                // `strokeBorder` needs an insettable shape: a stroke twice as wide, clipped to the shape, is the same inside border.
                shape.stroke(Color.sh.glassShine, lineWidth: 2).clipShape(shape)
                    .mask(alignment: .top) { Rectangle().frame(height: radius / 2) }
                    .allowsHitTesting(false)
            }
            .overlay { shape.stroke(Color.sh.lineSubtle, lineWidth: 2).clipShape(shape).allowsHitTesting(false) }
    }
    #else
    public func shGlassPanel(radius: CGFloat = SHSidebarMetrics.panelRadius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return clipShape(shape)
            .background {
                #if os(macOS)
                // From a path set at layout, so dragging the sidebar's edge draws no shadow offscreen.
                SHShadowFill(shape: shape, fill: .sh.bgGlass,
                             shadows: [SHShadowSpec(color: .sh.liftFar, radius: SHSidebarMetrics.panelShadowRadius, y: SHSidebarMetrics.panelShadowOffset)])
                #else
                shape.fill(Color.sh.bgGlass)
                    .shadow(color: .sh.liftFar, radius: SHSidebarMetrics.panelShadowRadius, y: SHSidebarMetrics.panelShadowOffset)
                #endif
            }
            .overlay {
                shape.strokeBorder(Color.sh.glassShine, lineWidth: 1)
                    .mask(alignment: .top) { Rectangle().frame(height: radius / 2) }
                    .allowsHitTesting(false)
            }
            .overlay { shape.strokeBorder(Color.sh.lineSubtle, lineWidth: 1).allowsHitTesting(false) }
    }
    #endif
}

extension SHSidebar where Footer == EmptyView {
    public init(topBar: TopBar, @ViewBuilder content: @escaping () -> Content) {
        self.init(topBar: topBar, content: content, footer: { EmptyView() })
    }
}

/// The sidebar's fixed measures (SHNavigation). Row heights follow `SHDensity`.
public enum SHSidebarMetrics {
    /// The panel sits this far in from the window's leading, top and bottom edges.
    public static let panelInset: CGFloat = 8
    /// The panel's corner: 14pt on the Mac, the touch boards' 20pt.
    #if os(iOS)
    public static let panelRadius: CGFloat = touchPanelRadius
    #else
    public static let panelRadius: CGFloat = SH.Radius.xl
    #endif
    /// The panel's soft shadow (the boards' 0 6 20).
    public static let panelShadowRadius: CGFloat = 10
    public static let panelShadowOffset: CGFloat = 6
    /// The top bar: room for the window controls, unified with the title bar (the toolbar
    /// beside it is as tall).
    public static let topBarHeight: CGFloat = 44
    /// The top bar's Hide sidebar and Search buttons: 28pt rounded squares 4pt apart, 10pt from the edge.
    public static let topBarButton: CGFloat = 28
    public static let topBarButtonGap: CGFloat = 4
    public static let topBarTrailing: CGFloat = 10
    /// The destinations and lists sit 8pt in from the column's sides, rows 1pt apart.
    public static let listInset: CGFloat = 8
    #if os(iOS)
    /// The touch boards' rows follow one another (DuoOpenOverview, iPadSidebar).
    public static let rowSpacing: CGFloat = 0
    #else
    /// The Mac's follow one another too: the boards' nav rows are 28pt apart.
    public static let rowSpacing: CGFloat = 0
    #endif
    /// The destinations' stack is padded 2pt above and below.
    public static let destinationsPadding: CGFloat = 2
    /// A destination is as tall as a list row.
    public static let destinationExtra: CGFloat = 0
    /// A destination's 16pt icon slot.
    public static let destinationIconSlot: CGFloat = 16
    /// More's rows (Hosts, Extensions) lead 22pt in instead of 8.
    public static let destinationChildLeading: CGFloat = 22
    /// A list row's leading slot (a dot or a kind's glyph).
    public static let rowSlot: CGFloat = 14
    /// The footer's buttons.
    public static let footerAvatar: CGFloat = 28
    /// The footer line: 44pt, padded 16 before and 10 after.
    #if os(iOS)
    public static let footerHeight: CGFloat = touchBarHeight
    #else
    public static let footerHeight: CGFloat = 44
    #endif
    public static let footerLeading: CGFloat = 16
    public static let footerGlyph: CGFloat = 16
    /// A row with a second line is padded this much above and below, at least 38pt tall.
    public static let subtitleRowPadding: CGFloat = 5
    public static let subtitleRowHeight: CGFloat = 38
    /// A thread under the thread that sent it sits this far in.
    public static let sentLeading: CGFloat = 26
    /// GXSidebarSent: the child's text begins 23pt beyond its parent's text.
    public static let branchIndent: CGFloat = 23
    /// The trailing reason a Needs you row shows ("retention?") is cut to this many characters.
    public static let reasonLength = 14

    /// The touch boards' measures (DuoOpenOverview, iPadSidebar): rows 40pt tall, a section's header 34pt with its text 22pt under a 12pt
    /// margin, the top bar and the footer 52pt, the top bar's buttons 40pt, the card's corner 20pt.
    public static let touchRowHeight: CGFloat = 40
    public static let touchHeaderTop: CGFloat = 12
    public static let touchHeaderText: CGFloat = 22
    public static let touchBarHeight: CGFloat = 52
    public static let touchBarButton: CGFloat = 40
    public static let touchPanelRadius: CGFloat = 20
    #if os(iOS)
    /// The card's shape: a corner inside the display's rounded corner is concentric with it at the card's inset (the iPhone Duo's
    /// inner display is 55pt, so 47pt at 8pt in); the corners beside the thread keep the board's 20pt.
    public static func touchPanelShape(radius: CGFloat = touchPanelRadius) -> ConcentricRectangle {
        ConcentricRectangle(corners: .concentric(minimum: .fixed(radius)), isUniform: false)
    }
    #endif
    /// The touch footer's side inset and its gear's slot.
    public static let touchFooterInset: CGFloat = 18
    public static let touchFooterGlyph: CGFloat = 14

    /// The iPad board's roomier list (iPadSidebar): destinations 42pt, thread rows 38pt, a section's header 18pt under the row above and
    /// 4pt over the one below. Set by the iPad's sidebar (`shSidebarRoomy`); the Mac and the iPhone Duo keep the measures above.
    public static let padDestinationHeight: CGFloat = 42
    public static let padRowHeight: CGFloat = 38
    public static let padHeaderTop: CGFloat = 18
    /// The iPad board's rows sit 11pt in from the card's edge (iPadSidebar: the list's 10pt and the card's 1pt line), 282 wide in 304.
    public static let padListInset: CGFloat = 11
    /// The touch boards' card: a row's text sits 10pt in from the list (`.gduo-it`, `.gpad-it`: padding 0 10), not the Mac's 8.
    public static let touchRowPadding: CGFloat = 10
    /// The Duo's list is 8pt in from the card's 1pt line (`.gduo-sbl`), as the iPad's 10 is (`padListInset`).
    public static let touchCardListInset: CGFloat = 9
    /// A destination's icon slot and the gap after it: the Duo's 22 and 10 (`.gduo-it`), the iPad's 24 and 12 (`.gpad-it`).
    public static let touchDestinationIconSlot: CGFloat = 22
    public static let padDestinationIconSlot: CGFloat = 24
    public static let touchDestinationGap: CGFloat = 10
    public static let padDestinationGap: CGFloat = 12
    /// A destination's glyph: the boards' ink is 14.5pt wide, a 15pt symbol.
    public static let touchDestinationIcon: CGFloat = 15
    /// The footer's gear and its slot: the boards' 22pt slot holds a gear 15pt wide (a 14pt symbol), 10pt before "Settings". The slot starts
    /// 18pt (the iPad's 20) in from the card's line.
    public static let touchFooterSlot: CGFloat = 22
    public static let touchFooterGap: CGFloat = 10
    public static let padFooterInset: CGFloat = 20
    /// The Fleet line's Mac glyph: the boards' ink is 14.5pt wide.
    public static let touchFooterLineGlyph: CGFloat = 12.5
    /// The iPad's bar holds its buttons in a capsule: the card's fill at 60% (`.gpad-cap`), the bar 10pt in from the card's line.
    public static let padBarCapsuleFill: Double = 0.6
    public static let padBarTrailing: CGFloat = 11
    /// The list fades out over its last 28pt, into the footer (`.gduo-sbl:after`).
    public static let touchListFade: CGFloat = 28

    /// A row's height: the density's; on a touch screen the boards' 40pt.
    @MainActor public static func rowHeight(_ density: SHDensity) -> CGFloat {
        #if os(iOS)
        touchRowHeight
        #else
        density.rowHeight
        #endif
    }
}

private struct SHSidebarRoomyKey: EnvironmentKey { static let defaultValue = false }
private struct SHSidebarCardKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// The rows sit in the touch boards' glass card (the iPad's and the Duo's inner display's sidebar), 10pt in from the list rather than
    /// the Mac's 8. The iPhone's Home, which has no card, keeps the Mac's. Only the iOS build reads it.
    public var shSidebarCard: Bool {
        get { self[SHSidebarCardKey.self] }
        set { self[SHSidebarCardKey.self] = newValue }
    }

    /// The sidebar takes the iPad board's row heights and header margin (`SHSidebarMetrics.padRowHeight`), and sets the open thread's name
    /// as any other row's, as iPadSidebar does.
    public var shSidebarRoomy: Bool {
        get { self[SHSidebarRoomyKey.self] }
        set { self[SHSidebarRoomyKey.self] = newValue }
    }
}

/// The measures that change with the row density: Standard is the boards' value, Compact the
/// Compact sample's; Comfortable takes Standard's spacing at its own height.
extension SHDensity {
    @MainActor public var sidebarThreadHeight: CGFloat {
        rowHeight + SH.Height.scaled(22)
    }

    /// A row's side padding and the gap after its leading slot.
    public var sidebarRowPadding: CGFloat { self == .compact ? SH.Space.s : SH.Space.m }
    public var sidebarRowGap: CGFloat { self == .compact ? SH.Space.s : SH.Space.m }
    /// `sidebarRowPadding` in the touch boards' card (iOS), else the same.
    public func sidebarRowPadding(card: Bool) -> CGFloat {
        #if os(iOS)
        card ? SHSidebarMetrics.touchRowPadding : sidebarRowPadding
        #else
        sidebarRowPadding
        #endif
    }
    /// A section header's top margin.
    public var sidebarHeaderTop: CGFloat {
        #if os(iOS)
        SHSidebarMetrics.touchHeaderTop
        #else
        self == .compact ? SH.Space.m : 10
        #endif
    }
    /// A destination's title and icon.
    @MainActor public var destinationFont: Font { self == .compact ? .shSans(12) : .sh(.ui) }
    @MainActor public func destinationFont(weight: Font.Weight) -> Font {
        self == .compact ? .shSans(12, weight) : .sh(.ui, weight: weight)
    }
    public var destinationIcon: CGFloat { self == .compact ? 13 : 15 }
    /// A list row's glyph (an automation's bolt).
    public var rowGlyph: CGFloat { self == .compact ? 11 : 13 }
    /// A destination's height at the current density scale.
    @MainActor public var destinationHeight: CGFloat { SHSidebarMetrics.rowHeight(self) + SHSidebarMetrics.destinationExtra }
}

// MARK: Top bar

/// The 44pt top bar: the window controls' room, a spacer that drags the window, then Hide
/// sidebar (⇧⌘S) and Search (⌘K) as 28pt icon buttons.
public struct SHSidebarTopBar: View {
    let searchShortcut: String?
    let hideShortcut: String?
    let search: (() -> Void)?
    let hide: (() -> Void)?

    public init(searchShortcut: String? = nil, hideShortcut: String? = nil, search: (() -> Void)?, hide: (() -> Void)?) {
        self.searchShortcut = searchShortcut
        self.hideShortcut = hideShortcut
        self.search = search
        self.hide = hide
    }

    public var body: some View {
        HStack(spacing: SHSidebarMetrics.topBarButtonGap) {
            Color.clear
                .contentShape(Rectangle())
                .shWindowDrag()
            if let hide {
                button("sidebar.left", label: "Hide sidebar", shortcut: hideShortcut, action: hide)
            }
            if let search {
                button("magnifyingglass", label: "Search", shortcut: searchShortcut, action: search)
            }
        }
        .padding(.trailing, SHSidebarMetrics.topBarTrailing)
        .frame(height: SHSidebarMetrics.topBarHeight)
    }

    private func button(_ symbol: String, label: String, shortcut: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.shIcon(size: SHSidebarMetrics.topBarButton))
            .shHelp(label, shortcut: shortcut)
            .accessibilityLabel(label)
    }
}

// MARK: Destinations

/// A destination (the boards' nav rows): New thread with its chord, Designs, Automations, Issues &
/// PRs. A row tall (28), radius 7, a 16pt icon slot in `textSecondary`, the title in `ui`. The
/// selected one is `bgSelected`; hover is `bgHover`. A button; compared without its action.
public struct SHSidebarDestination: View, Equatable {
    public enum Icon: Equatable, Sendable {
        /// A 15pt (13) stroke in `textSecondary`.
        case symbol(String)
        /// New thread's compose glyph.
        case newThread
        /// More's chevron in `textTertiary`: right while closed, down while open.
        case disclosure(open: Bool)
    }

    public enum Trailing: Equatable, Sendable {
        case none
        /// A chord ("⌘N") in `caption` `textTertiary`.
        case keycaps(String)
        /// A problem in mono 10 `failed` ("1 offline").
        case alert(String)
        /// Things not opened yet (Automations' unread runs), as a neutral count badge; on the touch sidebar what a destination holds.
        case count(Int)
        /// What needs you ("2 need you"), medium in `lanternText`: Issues & PRs on the touch sidebar (DuoOpenOverview's `.v.q`).
        case attention(String)
    }

    let title: String
    let icon: Icon
    let selected: Bool
    let child: Bool
    let trailing: Trailing
    let action: () -> Void
    @Environment(\.shDensity) private var density
    @Environment(\.shSidebarRoomy) private var roomy
    @Environment(\.shSidebarCard) private var card
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hovering = false

    /// `child` indents one of More's rows.
    public init(_ title: String, icon: Icon, selected: Bool = false, child: Bool = false, trailing: Trailing = .none,
                action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.selected = selected
        self.child = child
        self.trailing = trailing
        self.action = action
    }

    public nonisolated static func == (a: SHSidebarDestination, b: SHSidebarDestination) -> Bool {
        a.title == b.title && a.icon == b.icon && a.selected == b.selected && a.child == b.child && a.trailing == b.trailing
    }

    public var body: some View {
        let _ = SHRenderProbe.tick("sidebar.destination")
        Button(action: action) {
            HStack(spacing: gap) {
                iconView
                    .frame(width: iconSlot, height: SHSidebarMetrics.destinationIconSlot)
                Text(title)
                    .font(density.destinationFont(weight: titleWeight))
                    .foregroundStyle(.sh.textPrimary)
                    // From the accessibility sizes the name wraps rather than losing its end to the chord beside it.
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                Spacer(minLength: SH.Space.xs)
                trailingView
            }
            .padding(.leading, child ? SHSidebarMetrics.destinationChildLeading : density.sidebarRowPadding(card: card))
            .padding(.trailing, density.sidebarRowPadding(card: card))
            .frame(maxWidth: .infinity, minHeight: roomy ? SHSidebarMetrics.padDestinationHeight : density.destinationHeight, alignment: .leading)
            .shRowBackground(selected: selected, hovering: hovering, radius: SH.Radius.s)
            .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
        }
        .buttonStyle(SHPlainPressStyle())
        .onHover { hovering = $0 }
        .shAnimation(.hover, value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The gap after the icon, its slot's width and the title's weight: the Mac's, or the touch boards' (the Duo's `.gduo-it`, the iPad's
    /// `.gpad-it`, whose titles are medium).
    private var gap: CGFloat {
        #if os(iOS)
        card ? (roomy ? SHSidebarMetrics.padDestinationGap : SHSidebarMetrics.touchDestinationGap) : density.sidebarRowGap
        #else
        density.sidebarRowGap
        #endif
    }

    private var iconSlot: CGFloat {
        #if os(iOS)
        card ? (roomy ? SHSidebarMetrics.padDestinationIconSlot : SHSidebarMetrics.touchDestinationIconSlot) : SHSidebarMetrics.destinationIconSlot
        #else
        SHSidebarMetrics.destinationIconSlot
        #endif
    }

    private var titleWeight: Font.Weight {
        #if os(iOS)
        card && roomy ? .medium : .regular
        #else
        .regular
        #endif
    }

    private var symbolSize: CGFloat {
        #if os(iOS)
        card ? SHSidebarMetrics.touchDestinationIcon : density.destinationIcon - 1
        #else
        density.destinationIcon - 1
        #endif
    }

    @ViewBuilder private var iconView: some View {
        switch icon {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: symbolSize, weight: .regular))
                .foregroundStyle(Color.sh.textSecondary)
                .accessibilityHidden(true)
        case .newThread:
            Image(systemName: "square.and.pencil")
                .font(.system(size: symbolSize, weight: .regular))
                .foregroundStyle(Color.sh.textSecondary)
                .accessibilityHidden(true)
        case .disclosure(let open):
            Image(systemName: "chevron.right")
                .font(.system(size: density.destinationIcon - 5, weight: .semibold))
                .foregroundStyle(.sh.textTertiary)
                .rotationEffect(.degrees(open ? 90 : 0))
                .shAnimation(.disclosure, value: open)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var trailingView: some View {
        switch trailing {
        case .none:
            EmptyView()
        case .keycaps(let chord):
            Text(chord).font(.sh(.caption)).foregroundStyle(.sh.textTertiary).fixedSize()
        case .alert(let text):
            Text(text).font(.sh(.caption)).foregroundStyle(.sh.failed).lineLimit(1).fixedSize()
                .shContentTransition(.numeric())
        case .attention(let text):
            Text(text).font(.sh(.caption, weight: .medium)).foregroundStyle(.sh.lanternText).lineLimit(1).fixedSize()
                .shContentTransition(.numeric())
        case .count(let count):
            // The touch boards' count is the quiet `.v` (`textTertiary`); the Mac's neutral badge is `textSecondary`.
            #if os(iOS)
            Text("\(count)").font(.sh(.caption)).foregroundStyle(.sh.textTertiary).monospacedDigit().fixedSize()
                .shContentTransition(.numeric())
            #else
            Text("\(count)").font(.sh(.caption)).foregroundStyle(.sh.textSecondary).monospacedDigit().fixedSize()
                .shContentTransition(.numeric())
            #endif
        }
    }
}

// MARK: Lists

/// A list's header (SHNavigation, `SHSidebarSection`): "Needs you" in Geist 11.5 medium
/// `lanternText` with its count in mono 10.5, or "Pinned" or "Recents" in `textTertiary`; in the project tree
/// grouped by host, a host's name in `textTertiary` with "unreachable" in mono 10 `failed` while
/// it is not connected (SidebarTree, `SHSidebarSection(host)`). Padded 14pt (10) above, 4pt
/// below, and 8pt (6) at the sides.
public struct SHSidebarSection: View, Equatable {
    public enum Kind: Equatable, Sendable {
        case needsYou(count: Int)
        /// The threads the user pinned, above Recents (SidebarPinned).
        case pinned
        case recents
        case host(String, unreachable: Bool)
    }

    let kind: Kind
    @Environment(\.shDensity) private var density
    @Environment(\.shSidebarRoomy) private var roomy

    public init(_ kind: Kind) { self.kind = kind }

    public nonisolated static func == (a: SHSidebarSection, b: SHSidebarSection) -> Bool { a.kind == b.kind }

    public var body: some View {
        let _ = SHRenderProbe.tick("sidebar.header")
        let attention = if case .needsYou = kind { true } else { false }
        let tone = attention ? Color.sh.lanternText : Color.sh.textTertiary
        HStack(spacing: SH.Space.s) {
            Text(title)
                .font(.shSans(11.5, .medium))
                .foregroundStyle(tone)
                .lineLimit(1)
            Spacer(minLength: SH.Space.xs)
            switch kind {
            case .needsYou(let count):
                Text("\(count)")
                    .font(.shMono(10.5))
                    .foregroundStyle(tone)
                    .monospacedDigit()
                    .shContentTransition(.numeric())
                    .shAnimation(.content, value: count)
            case .host(_, unreachable: true):
                Text("unreachable").font(.shMono(10)).foregroundStyle(.sh.failed).lineLimit(1).fixedSize()
            case .pinned, .recents, .host:
                EmptyView()
            }
        }
        .padding(EdgeInsets(top: roomy ? SHSidebarMetrics.padHeaderTop : density.sidebarHeaderTop, leading: density.sidebarRowPadding, bottom: SH.Space.xs,
                            trailing: density.sidebarRowPadding))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var title: String {
        switch kind {
        case .needsYou: "Needs you"
        case .pinned: "Pinned"
        case .recents: "Recents"
        case .host(let name, _): name
        }
    }
}

private actor SidebarThumbnailCache {
    static let shared = SidebarThumbnailCache()
    private let images = NSCache<NSData, CGImage>()

    func image(_ png: Data) -> CGImage? {
        guard png.count <= 16 * 1024 else { return nil }
        if let hit = images.object(forKey: png as NSData) { return hit }
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == 48, info[kCGImagePropertyPixelHeight] as? Int == 48,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        images.countLimit = 256
        images.setObject(image, forKey: png as NSData)
        return image
    }
}

private struct SHSidebarSpaceIcon: View {
    let space: String
    let png: Data?
    let size: CGFloat
    @State private var loaded: (data: Data, image: CGImage)?

    var body: some View {
        Group {
            if let loaded, loaded.data == png {
                Image(decorative: loaded.image, scale: 1).resizable().scaledToFit()
            } else {
                Text(verbatim: space.prefix(2).uppercased())
                    .font(.sh(.micro))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(width: size, height: size)
                    .background(Color.sh.bgSelected, in: RoundedRectangle(cornerRadius: SH.Radius.xs))
            }
        }
        .frame(width: size, height: size)
        .task(id: png) {
            guard let png else { loaded = nil; return }
            let image = await SidebarThumbnailCache.shared.image(png)
            if !Task.isCancelled { loaded = image.map { (png, $0) } }
        }
    }
}

/// One thread in a list (the boards' `.row.thr`): the title in the row font (semibold while it is
/// unseen) and one trailing accessory in `caption`. No leading slot: the section says the state,
/// and the accessory says why ("retention?", "failed", "2m"). The density's height (a minimum),
/// radius 7; hover `bgHover`, selected `bgSelected`. Interaction is the caller's.
public struct SHSidebarRow: View, Equatable {
    public struct ThreadContext: Equatable, Sendable {
        public let space: String?
        public let engine: String

        public let icon: Data?

        public init(space: String?, engine: String, icon: Data? = nil) {
            self.icon = space == nil ? nil : icon
            self.space = space
            self.engine = engine
        }

        public var accessibilityValue: String {
            [space, harness].compactMap { $0 }.joined(separator: ", ")
        }

        public var harness: String {
            switch engine {
            case "pi": "Pi"
            case "kestrel": "Kestrel"
            default: engine
            }
        }
    }

    public enum Leading: Equatable, Sendable {
        /// The state dot: hollow while idle, glowing while it needs you.
        case dot(AgentState)
        /// A kind's glyph (an automation's bolt): `lanternText` while it needs you, else
        /// `textTertiary`.
        case glyph(String, attention: Bool)        /// A clock in `textSecondary`: a restored agent the first launch's copy from your pi holds
        /// (PiAuthStates' `.waiting`).
        case waiting
    }

    public enum Accessory: Equatable, Sendable {
        case none
        /// Why it needs you, in mono 10 `lanternText` ("retention?", "ASK").
        case reason(String)
        /// Live elapsed time since a moment ("4m"), in `textTertiary`.
        case elapsed(since: Date)
        /// Completion age, using the same bounded minute/hour schedule as elapsed time.
        case age(since: Date)
        /// Measured activity, a 28 × 12 blue sparkline.
        case activity([Double])
        /// A word in mono 10, `textTertiary` or its tone's color ("done", "failed").
        case text(String, tone: AgentState? = nil)
        /// A remote host's name as a tag: mono 10 `textTertiary` in a 1pt `lineSubtle` border.
        case tag(String)
        /// The ⌘-digit hint while ⌘ is held.
        case shortcut(String)
    }

    /// A short mono 10 label before the accessory, in its own color: a thread's pull request ("#31").
    public struct Badge: Equatable, Sendable {
        public let text: String
        public let color: Color

        public init(_ text: String, color: Color) {
            self.text = text
            self.color = color
        }
    }

    /// A second line under the title in `caption` (FleetSubthreads): "3 sent · 1 back", "mini · delivering". Sans, `textTertiary` unless its
    /// tone says more.
    public struct Subtitle: Equatable, Sendable {
        public enum Tone: Equatable, Sendable {
            case quiet
            /// Work in progress: `running`.
            case running
            /// Waiting on you: `lanternText`.
            case attention
            case failed
        }

        public let text: String
        public let tone: Tone
        /// When set, the line ends with how long since then ("mini · running 4m"), counting on by itself.
        public let since: Date?

        public init(_ text: String, tone: Tone = .quiet, since: Date? = nil) {
            self.text = text
            self.tone = tone
            self.since = since
        }
    }

    /// A chevron at the row's trailing edge that folds what is under it (a thread's sent threads): its own button, so a tap on it never opens the
    /// row. Compared by `open` alone.
    public struct Fold: Equatable {
        public let open: Bool
        public let toggle: () -> Void

        public init(open: Bool, toggle: @escaping () -> Void) {
            self.open = open
            self.toggle = toggle
        }

        public nonisolated static func == (a: Fold, b: Fold) -> Bool { a.open == b.open }
    }

    let title: String
    let leading: Leading
    let selected: Bool
    let dimmed: Bool
    let accessory: Accessory
    let hasGoal: Bool
    let nested: Bool
    let badge: Badge?
    let elbow: Bool
    let continuesBranch: Bool
    let showsBranch: Bool
    let childHost: String?
    let groupMember: Bool
    let subtitle: Subtitle?
    let context: ThreadContext?
    let fold: Fold?
    let unseen: Bool
    @Environment(\.shDensity) private var density
    @Environment(\.shSidebarRoomy) private var roomy
    @Environment(\.shSidebarCard) private var card
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hovering = false

    /// `nested` is a thread inside a project of the project tree: its title sits under the
    /// project's (`SHDensity.treeChildLeading`). `elbow` marks a thread under the thread that sent it
    /// to another Mac: it sits `sentLeading` in. `unseen` sets the title semibold (a finished thread not opened yet).
    public init(_ title: String, leading: Leading, selected: Bool = false, dimmed: Bool = false, accessory: Accessory = .none,
                hasGoal: Bool = false, nested: Bool = false, badge: Badge? = nil, elbow: Bool = false, subtitle: Subtitle? = nil,
                fold: Fold? = nil, unseen: Bool = false, context: ThreadContext? = nil, continuesBranch: Bool = false,
                childHost: String? = nil, groupMember: Bool = false, showsBranch: Bool = false) {
        self.showsBranch = showsBranch
        self.childHost = childHost
        self.groupMember = groupMember
        self.continuesBranch = continuesBranch
        self.context = context
        self.unseen = unseen
        self.subtitle = subtitle
        self.fold = fold
        self.elbow = elbow
        self.badge = badge
        self.title = title
        self.leading = leading
        self.selected = selected
        self.dimmed = dimmed
        self.accessory = accessory
        self.hasGoal = hasGoal
        self.nested = nested
    }

    /// A thread's row: its state dot.
    public init(_ title: String, state: AgentState, selected: Bool = false, dimmed: Bool = false, accessory: Accessory = .none,
                hasGoal: Bool = false, nested: Bool = false, badge: Badge? = nil, elbow: Bool = false, subtitle: Subtitle? = nil,
                fold: Fold? = nil, unseen: Bool = false) {
        self.init(title, leading: .dot(state), selected: selected, dimmed: dimmed, accessory: accessory, hasGoal: hasGoal, nested: nested,
                  badge: badge, elbow: elbow, subtitle: subtitle, fold: fold, unseen: unseen)
    }

    public nonisolated static func == (a: SHSidebarRow, b: SHSidebarRow) -> Bool {
        a.title == b.title && a.leading == b.leading && a.selected == b.selected && a.dimmed == b.dimmed
            && a.accessory == b.accessory && a.hasGoal == b.hasGoal && a.nested == b.nested && a.badge == b.badge && a.elbow == b.elbow
            && a.showsBranch == b.showsBranch && a.continuesBranch == b.continuesBranch
            && a.childHost == b.childHost && a.groupMember == b.groupMember
            && a.context == b.context && a.subtitle == b.subtitle && a.fold == b.fold && a.unseen == b.unseen
    }

    /// The goal glyph, the badge and the accessory at a row's trailing end (under its title from the accessibility sizes).
    @ViewBuilder private var accessories: some View {
        // The touch boards draw no goal glyph (DuoOpenOverview): a goal is said by VoiceOver and shown on the thread's own screen.
        if hasGoal, !Self.touch { SHGoalGlyph().foregroundStyle(Color.sh.textTertiary) }
        if let badge {
            Text(badge.text).font(.sh(.caption)).foregroundStyle(badge.color).monospacedDigit().lineLimit(1).fixedSize()
                .shAnimation(.content, value: badge)
        }
        if elbow, let childHost {
            // Keep the status readable when there isn't room for the Mac's name.
            ViewThatFits(in: .horizontal) {
                Text(verbatim: childHost).lineLimit(1)
                Image(systemName: "desktopcomputer").accessibilityHidden(true)
            }
            .font(.sh(.caption))
            .foregroundStyle(.sh.textTertiary)
            .layoutPriority(-1)
        }
        if let trailingSubtitle, childHost == nil || accessory == .none {
            SHSidebarSubtitleView(subtitle: trailingSubtitle)
        }
        SHSidebarAccessoryView(accessory: accessory)
            .shAnimation(.content, value: accessory.motionKey)
    }

    // Groups spanning multiple spaces already supplied the space as a subtitle.
    private var trailingSubtitle: Subtitle? {
        guard hasDetails || elbow, let subtitle, subtitle.text != context?.space else { return nil }
        return subtitle
    }

    private var limitsTrailingWidth: Bool {
        // A fixed accessory (such as "asks you") and the host glyph need their full width.
        if elbow, childHost != nil { return accessory == .none }
        if case .tag = accessory { return true }
        return trailingSubtitle != nil
    }

    /// A child in its starter's project, whose name the lists leave out: one line, with the harness as its logo alone.
    private var compactChild: Bool { elbow && context?.space == nil }
    private var hasDetails: Bool { context != nil || childHost != nil }
    private var phoneThread: Bool { Self.touch && !card && hasDetails }

    private var threadFont: Font {
        let weight: Font.Weight = unseen || boldsWhenSelected ? .semibold : .regular
        return phoneThread ? .shSans(17, weight) : density.rowTitleFont(weight: weight)
    }

    private var minimumHeight: CGFloat {
        if compactChild { return SHSidebarMetrics.rowHeight(density) }
        if hasDetails {
            return Self.touch ? (card ? 56 : 68) : density.sidebarThreadHeight
        }
        if subtitle != nil { return SHSidebarMetrics.subtitleRowHeight }
        return roomy ? SHSidebarMetrics.padRowHeight : SHSidebarMetrics.rowHeight(density)
    }

    private func contextLine(_ context: ThreadContext?, stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: SH.Space.xxs))
                             : AnyLayout(HStackLayout(spacing: SH.Space.xs))
        let size: CGFloat = Self.touch ? 17 : 16
        return layout {
            if !elbow, let childHost {
                Image(systemName: "desktopcomputer").frame(width: size).accessibilityHidden(true)
                Text(verbatim: childHost)
            } else if let space = context?.space {
                HStack(spacing: SH.Space.xs) {
                    SHSidebarSpaceIcon(space: space, png: context?.icon, size: size)
                        .accessibilityHidden(true)
                    Text(verbatim: space)
                }
            }
            if !stacked { Spacer(minLength: 0) }
            if let context {
                SHHarnessLogo(id: context.engine)
                    .frame(width: size - SH.Space.xs, height: size - SH.Space.xs)
                    .accessibilityHidden(true)
                    .layoutPriority(1)
            }
        }
        .font(.sh(.caption))
        .foregroundStyle(Self.touch ? Color.sh.textSecondary : Color.sh.textTertiary)
        .lineLimit(stacked ? nil : 1)
    }

    private static var touch: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    /// The touch boards set the open thread's name in semibold (DuoOpenThread's `.sel .t`).
    private var boldsWhenSelected: Bool {
        #if os(iOS)
        selected && !roomy
        #else
        false
        #endif
    }

    public var body: some View {
        let _ = SHRenderProbe.tick("sidebar.row")
        // A status report, a settled name, or ⌘ held changes one part in place (`.content`);
        // selection is not animated here, so it lands at once.
        let stacked = typeSize.isAccessibilitySize
        let inset = phoneThread ? SH.Space.xl : density.sidebarRowPadding(card: card)
        let guide = inset + SH.Space.m
        let childInset = inset + SHSidebarMetrics.branchIndent
        let selectionInset = groupMember || elbow ? guide + SH.Space.xs : 0
        VStack(alignment: .leading, spacing: SH.Space.xxs) {
            HStack(spacing: density.sidebarRowGap) {
                let titleColumn = VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(threadFont)
                        .anchorPreference(key: SHBranchAnchor.self, value: .bounds) { elbow ? $0 : nil }
                        .foregroundStyle(.sh.textPrimary)
                        // From the accessibility sizes the title wraps and its accessory goes under it, so neither is cut.
                        .lineLimit(stacked ? 3 : 1)
                        .truncationMode(.tail)
                        .shContentTransition(.crossFade)
                        .shAnimation(.content, value: title)
                    if !elbow, !hasDetails, let subtitle { SHSidebarSubtitleView(subtitle: subtitle) }
                    if stacked { HStack(spacing: density.sidebarRowGap) { accessories } }
                }
                // Let a Mac name use a third of the row, or sent progress up to half.
                if !stacked, (elbow || hasDetails || Self.touch) && limitsTrailingWidth {
                    SHRowEnds(gap: SH.Space.xs, share: trailingSubtitle == nil ? 1.0 / 3 : 0.5) {
                        titleColumn
                        HStack(spacing: density.sidebarRowGap) { accessories }
                    }
                } else {
                    titleColumn
                    Spacer(minLength: SH.Space.xs)
                    if !stacked { accessories }
                }
                if compactChild, let context {
                    SHHarnessLogo(id: context.engine)
                        .frame(width: SH.Space.m + SH.Space.xs, height: SH.Space.m + SH.Space.xs)
                        .accessibilityHidden(true)
                }
                // An open sender's chevron shows while the pointer is over it, so its title keeps its room.
                if let fold, !fold.open || hovering || SHPlatform.showsHoverDetails {
                    Button(action: fold.toggle) {
                        SHTurningChevron(isOpen: fold.open)
                            .font(.sh(.micro, weight: .semibold))
                            .foregroundStyle(.sh.textSecondary)
                            .frame(width: SHSidebarMetrics.rowSlot, height: SHSidebarMetrics.rowSlot)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(fold.open ? "Hide threads it started" : "Show threads it started")
                }
            }
            if hasDetails, !compactChild {
                contextLine(context, stacked: stacked)
                    .anchorPreference(key: SHBranchAnchor.self, value: .bounds) { showsBranch ? $0 : nil }
            }
        }
        .padding(.leading, elbow ? childInset - selectionInset : groupMember ? SH.Space.m + SH.Space.xxs : nested ? density.treeChildLeading : inset)
        .padding(.trailing, inset)
        .padding(.vertical, compactChild ? 0 : hasDetails ? SH.Space.xs : subtitle == nil ? 0 : SHSidebarMetrics.subtitleRowPadding)
        .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .leading)
        .shRowBackground(selected: selected, hovering: hovering, radius: SH.Radius.s)
        .padding(.leading, selectionInset)
        .overlay(alignment: .leading) {
            if groupMember {
                Rectangle().fill(Color.sh.lineSubtle).frame(width: 1)
                    .padding(.leading, guide)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlayPreferenceValue(SHBranchAnchor.self) { anchor in
            if let anchor {
                GeometryReader { proxy in
                    // Adjacent rows meet at their edges, even as lazy loading removes a sibling.
                    let bounds = proxy[anchor]
                    Path { path in
                        if showsBranch {
                            path.move(to: CGPoint(x: guide, y: min(bounds.maxY + 2.5, proxy.size.height)))
                            path.addLine(to: CGPoint(x: guide, y: proxy.size.height))
                        } else if elbow {
                            let turn = CGPoint(x: guide, y: bounds.midY)
                            let end = CGPoint(x: childInset - 5.5, y: bounds.midY)
                            path.move(to: CGPoint(x: guide, y: 0))
                            path.addArc(tangent1End: turn, tangent2End: end, radius: 3)
                            path.addLine(to: end)
                            if continuesBranch {
                                path.move(to: CGPoint(x: guide, y: turn.y - 3))
                                path.addLine(to: CGPoint(x: guide, y: proxy.size.height))
                            }
                        }
                    }
                    .stroke(Color.sh.textPrimary.opacity(0.12), lineWidth: 1)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
        .onHover { hovering = $0 }
        .shAnimation(.hover, value: hovering)
        .opacity(dimmed ? SHListMetrics.dimmedOpacity : 1)
    }
}

/// Bounds of the parent's second line or the child's title in GXSidebarSent.
private struct SHBranchAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// A row's two ends: the title column leads and takes what the end leaves, the end (a Mac's name) takes its own width up to `share` of the
/// row and truncates before the title does.
private struct SHRowEnds: Layout {
    var gap: CGFloat
    var share: CGFloat = 1.0 / 3

    private func widths(_ subviews: Subviews, in width: CGFloat?) -> (lead: CGFloat, end: CGFloat) {
        let end = subviews[1].sizeThatFits(.unspecified).width
        guard let width else { return (subviews[0].sizeThatFits(.unspecified).width, end) }
        let capped = min(end, width * share)
        return (max(0, width - gap - capped), capped)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (lead, end) = widths(subviews, in: proposal.width)
        let height = max(subviews[0].sizeThatFits(.init(width: lead, height: nil)).height,
                         subviews[1].sizeThatFits(.init(width: end, height: nil)).height)
        return CGSize(width: proposal.width ?? lead + gap + end, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (lead, end) = widths(subviews, in: bounds.width)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .init(width: lead, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .init(width: end, height: bounds.height))
    }
}

/// A row's second line.
private struct SHSidebarSubtitleView: View {
    let subtitle: SHSidebarRow.Subtitle
    /// While the sidebar cannot be seen its clock stops ticking, and starts again when it shows.
    @Environment(\.shMotionPaused) private var motionPaused

    var body: some View {
        if let since = subtitle.since {
            TimelineView(SHElapsedSchedule(start: since, aligned: true, paused: motionPaused)) { context in
                let _ = SHRenderProbe.tick("sidebar.clock")
                text("\(subtitle.text) \(SHDuration.text(max(0, context.date.timeIntervalSince(since))))")
            }
        } else {
            text(subtitle.text)
        }
    }

    private func text(_ string: String) -> some View {
        Text(string)
            .font(.sh(.caption, weight: .regular))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// The boards set every second line in `textTertiary`; a failure keeps its red.
    private var color: Color {
        subtitle.tone == .failed ? .sh.failed : .sh.textTertiary
    }
}

/// The row dot: hollow while idle or queued, glowing while it needs you.
struct SHSidebarDot: View {
    let state: AgentState

    /// A ZStack, so a hollow dot and a filled one cross-fade in one place.
    var body: some View {
        ZStack {
            if state == .idle || state == .queued {
                Circle().strokeBorder(Color.sh.textTertiary, lineWidth: 1)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            } else {
                SHStatusDot(state)
            }
        }
    }
}

extension SHSidebarRow.Accessory {
    /// The accessory as far as motion is concerned. A sparkline redrawn with new samples is not
    /// a change to ease (its path does not animate), so every sparkline reads the same.
    var motionKey: Self {
        if case .activity = self { .activity([]) } else { self }
    }
}

private struct SHSidebarAccessoryView: View {
    let accessory: SHSidebarRow.Accessory
    /// While the sidebar cannot be seen its clocks stop ticking, and start again when it shows.
    @Environment(\.shMotionPaused) private var motionPaused

    /// A ZStack, so the old and new accessory cross-fade in one slot; nothing at all without
    /// one, so the row's spacing leaves the title its room.
    var body: some View {
        if accessory != .none {
            ZStack(alignment: .trailing) { content }
        }
    }

    @ViewBuilder private var content: some View {
        switch accessory {
        case .none, .activity:
            // The boards draw nothing after a working thread: its section already says it works.
            EmptyView()
        case .reason(let text):
            #if os(iOS)
            word(text == "ASK" ? "Asks you" : text, color: .sh.lanternText)
            #else
            word(text == "ASK" ? "asks you" : text, color: .sh.textSecondary)
            #endif
        case .elapsed(let since):
            TimelineView(SHElapsedSchedule(start: since, aligned: true, paused: motionPaused)) { context in
                let _ = SHRenderProbe.tick("sidebar.clock")
                word(SHDuration.text(context.date.timeIntervalSince(since))).monospacedDigit()
            }
        case .age(let since):
            TimelineView(SHElapsedSchedule(start: since, aligned: true, paused: motionPaused)) { context in
                let _ = SHRenderProbe.tick("sidebar.clock")
                word(SHDuration.text(max(0, context.date.timeIntervalSince(since)))).monospacedDigit()
            }
        case .text(let text, .failed):
            word(text, color: .sh.failed)
        case .text(let text, let tone):
            #if os(iOS)
            word(text, color: tone == .attention ? .sh.lanternText : .sh.textTertiary)
            #else
            word(text, color: tone == .attention ? .sh.textSecondary : .sh.textTertiary)
            #endif
        case .tag(let name):
            // Cut by the row (`SHRowEnds`) rather than holding its full width.
            Text(name).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1).truncationMode(.tail)
        case .shortcut(let text):
            word(text)
        }
    }

    /// The boards' `.ac`: `caption` in `textTertiary` (`textSecondary` when it asks you).
    private func word(_ text: String, color: Color? = nil) -> some View {
        Text(text).font(.sh(.caption)).foregroundStyle(color ?? .sh.textTertiary).lineLimit(1).fixedSize()
    }
}

// MARK: Footer

/// The sidebar's footer (the boards' `.foot`): a 44pt line with the Mac glyph, where it runs in
/// `caption` `textSecondary` ("This Mac · demo-mac"), and the Settings gear. While an update is
/// ready (`updateVersion`), `SHUpdateButton` takes the gear's place.
public struct SHSidebarFooter: View, Equatable {
    let name: String
    let detail: String
    let settingsShortcut: String?
    let updateVersion: String?
    let settings: () -> Void
    let update: () -> Void
    /// The detail line as a button (the iPhone and iPad's Fleet line opens Fleet); the Mac's is plain text.
    let openDetail: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.shSidebarRoomy) private var roomy

    public init(name: String, detail: String, settingsShortcut: String? = nil, updateVersion: String? = nil,
                openDetail: (() -> Void)? = nil, settings: @escaping () -> Void, update: @escaping () -> Void = {}) {
        self.openDetail = openDetail
        self.name = name
        self.detail = detail
        self.settingsShortcut = settingsShortcut
        self.updateVersion = updateVersion
        self.settings = settings
        self.update = update
    }

    public nonisolated static func == (a: SHSidebarFooter, b: SHSidebarFooter) -> Bool {
        a.name == b.name && a.detail == b.detail && a.settingsShortcut == b.settingsShortcut && a.updateVersion == b.updateVersion
    }

    /// The avatar's letter: the name's first, capitalized.
    public static func initial(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? ""
    }

    public var body: some View {
        #if os(iOS)
        // The touch boards' footer (DuoOpenOverview, iPadSidebar): Settings leads, the Fleet line ends it. Where the two do not fit on one
        // line (a large text size, the iPhone Duo's narrow card) the Fleet line goes under Settings, each whole.
        ViewThatFits(in: .horizontal) {
            touchFooter(stacked: false)
            touchFooter(stacked: true)
        }
        #else
        HStack(spacing: SH.Space.m) {
            if detail.isEmpty {
                EmptyView()
            } else if let openDetail {
                Button(action: openDetail) { line }
                    .buttonStyle(.plain)
            } else {
                line
            }
            Spacer(minLength: 0)
            if let updateVersion {
                SHUpdateButton(version: updateVersion, action: update)
            } else {
                Button(action: settings) { Image(systemName: "gearshape") }
                    .buttonStyle(.shIcon(size: SHSidebarMetrics.footerAvatar))
                    .shHelp("Settings", shortcut: settingsShortcut)
                    .accessibilityLabel("Settings")
            }
        }
        .padding(.leading, SHSidebarMetrics.footerLeading)
        .padding(.trailing, SHSidebarMetrics.topBarTrailing)
        .frame(height: SHSidebarMetrics.footerHeight)
        #endif
    }
}

extension SHSidebarFooter {
    @ViewBuilder fileprivate func touchFooter(stacked: Bool) -> some View {
        #if os(iOS)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: SH.Space.l))
        layout {
            if let updateVersion {
                SHUpdateButton(version: updateVersion, action: update)
            } else {
                Button(action: settings) {
                    HStack(spacing: SHSidebarMetrics.touchFooterGap) {
                        Image(systemName: "gearshape")
                            .font(.system(size: SHSidebarMetrics.touchFooterGlyph))
                            .foregroundStyle(.sh.textSecondary)
                            .frame(width: SHSidebarMetrics.touchFooterSlot)
                        Text("Settings").font(.sh(.ui)).foregroundStyle(.sh.textPrimary).lineLimit(1)
                    }
                    .frame(minHeight: SHSidebarMetrics.footerHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
            }
            if !stacked { Spacer(minLength: SH.Space.m) }
            if detail.isEmpty {
                EmptyView()
            } else if let openDetail {
                Button(action: openDetail) { line }
                    .buttonStyle(.plain)
            } else {
                line
            }
        }
        // The slot starts inside the card's 1pt line: 18pt in on the Duo, 20 on the iPad.
        .padding(.leading, (roomy ? SHSidebarMetrics.padFooterInset : SHSidebarMetrics.touchFooterInset) + 1)
        .padding(.trailing, SHSidebarMetrics.touchFooterInset)
        .frame(maxWidth: stacked ? .infinity : nil, minHeight: SHSidebarMetrics.footerHeight, alignment: .leading)
        .frame(height: stacked ? nil : SHSidebarMetrics.footerHeight)
        #endif
    }
}

extension SHSidebarFooter {
    /// The Mac glyph's size: the touch boards' ink is 14.5pt wide.
    fileprivate var lineGlyph: CGFloat {
        #if os(iOS)
        SHSidebarMetrics.touchFooterLineGlyph
        #else
        SHSidebarMetrics.footerGlyph - 2
        #endif
    }

    /// The Mac glyph and the detail words.
    @ViewBuilder fileprivate var line: some View {
        HStack(spacing: SH.Space.m) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: lineGlyph))
                .foregroundStyle(.sh.textSecondary)
                .frame(width: SHSidebarMetrics.footerGlyph)
                .accessibilityHidden(true)
            Text(detail).font(.sh(.caption)).foregroundStyle(.sh.textSecondary).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .accessibilityLabel(name.isEmpty ? detail : "\(name), \(detail)")
        }
        .frame(minHeight: SHSidebarMetrics.footerHeight)
        .contentShape(Rectangle())
    }
}

/// An update is ready (UpdateFooterStates, UpdateButton): `square.and.arrow.down` in the attention orange, on the
/// hover fill when hovered, in the footer gear's 28pt place. It stands in for the gear in `SHSidebarFooter`
/// and the Fleet corner; the action brings up the update.
public struct SHUpdateButton: View {
    let version: String
    let action: () -> Void

    public init(version: String, action: @escaping () -> Void) {
        self.version = version
        self.action = action
    }

    public var body: some View {
        Button(action: action) { Image(systemName: "square.and.arrow.down") }
            .buttonStyle(.shIcon(size: SHSidebarMetrics.footerAvatar, tint: .sh.lantern))
            .shHelp("Update to \(version)…")
            .accessibilityLabel("Update Shepherd to \(version)")
    }
}

// MARK: Shared

/// The 2pt drop line a reorder drag shows at a row's top or bottom edge (`lantern` in the
/// composer's queue).
public struct SHDropIndicator: View {
    /// The line's height.
    public static let thickness: CGFloat = 2

    let color: Color?

    public init(color: Color? = nil) { self.color = color }

    public var body: some View {
        Rectangle().fill(color ?? Color.sh.running).frame(height: Self.thickness)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// A plain button that dims while pressed and draws the focus ring; for rows and fields that
/// carry their own chrome.
struct SHPlainPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
            .shFocusRing(radius: SH.Radius.s)
    }
}

extension View {
    /// Drags the window from this view's empty area (a title bar region). No-op off macOS.
    @ViewBuilder func shWindowDrag() -> some View {
        #if os(macOS)
        gesture(WindowDragGesture())
        #else
        self
        #endif
    }
}
