import SwiftUI
import ShepherdUI

extension GeometryProxy {
    /// iPhone Duo's fold while it splits this view into a leading and a trailing side (the inner
    /// display held upright, half open): its span across the view, in the view's coordinates.
    /// Nil fully open, closed, held sideways (the fold runs across, and scrolling content may pass
    /// under it), and on every other device.
    ///
    /// The system reports it a moment after the first frame (`HingeMemory`): until it has, the span the last launch saw stands in for
    /// it (`FoldMemory`), so the card is drawn at the fold from the first frame, not at its docked width and then grown to it.
    var verticalFold: ClosedRange<CGFloat>? {
        FoldMemory.shared.fold(system: systemVerticalFold, width: size.width)
    }

    /// What the system reports of the fold now: nil until it has said, and while there is none.
    var systemVerticalFold: ClosedRange<CGFloat>? {
        // Reserved regions arrive with the iOS 27.1 SDK (SwiftUI 8.0.85); an older SDK still builds,
        // and has no fold to report.
        #if canImport(SwiftUI, _version: 8.0.85)
        guard #available(iOS 27.1, *) else { return nil }
        let fold = reservedRegions(kind: .division).first {
            $0.frame.height > $0.frame.width && $0.frame.minX > 0 && $0.frame.maxX < size.width
        }
        return fold.map { $0.frame.minX...$0.frame.maxX }
        #else
        return nil
        #endif
    }
}

/// Where the fold lay across the window the last launch saw, and whether the hinge has reported this launch. The system delivers both a
/// moment after the first frame, and half open (the book pose) the sidebar card takes the display on the fold's left and the thread
/// starts on its right: drawn without the fold, the first frame had the card at its docked width and the thread beside it, and both then
/// slid to the fold. Remembered like `HingeMemory`, keyed by the hardware; a launch in another pose draws one corrected frame, as there.
@Observable
final class FoldMemory {
    static let shared = FoldMemory()

    private(set) var span: ClosedRange<CGFloat>?
    private var width: CGFloat = 0
    /// Whether the hinge is half open, once it has reported this launch; nil before.
    private(set) var partiallyOpen: Bool?

    init(defaults: UserDefaults = .standard) {
        if let saved = defaults.array(forKey: Self.key) as? [Double], saved.count == 3 {
            span = CGFloat(saved[0])...CGFloat(saved[1])
            width = CGFloat(saved[2])
        }
    }

    /// The fold as drawn: the system's when it has one, else what the last launch saw while this window is as wide as that one was and the
    /// hinge has not said it is no longer half open.
    func fold(system: ClosedRange<CGFloat>?, width current: CGFloat) -> ClosedRange<CGFloat>? {
        if let system { return system }
        guard partiallyOpen != false, let span, abs(width - current) < 1 else { return nil }
        return span
    }

    /// The system's fold, as it changes: kept for the next launch, and forgotten once the hinge says it is not half open.
    func remember(_ system: ClosedRange<CGFloat>?, width current: CGFloat, defaults: UserDefaults = .standard) {
        if let system {
            guard span != system || abs(width - current) >= 1 else { return }
            span = system
            width = current
            defaults.set([Double(system.lowerBound), Double(system.upperBound), Double(current)], forKey: Self.key)
        } else if partiallyOpen == false, span != nil {
            span = nil
            defaults.removeObject(forKey: Self.key)
        }
    }

    /// The hinge reported (`HingeWatch`).
    func hingeReported(partiallyOpen open: Bool) {
        if partiallyOpen != open { partiallyOpen = open }
    }

    static func forget(defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }

    private static var key: String { HingeMemory.key + ".fold" }
}

extension GeometryProxy {
    /// Where a flat inner display's halves meet: its middle, as wide as nothing, across the view in the view's own
    /// coordinates. The view is the display less what the system's bars take down its trailing side.
    var seam: ClosedRange<CGFloat> {
        let middle = (size.width + safeAreaInsets.leading + safeAreaInsets.trailing) / 2 - safeAreaInsets.leading
        return middle...middle
    }
}

extension GeometryProxy {
    /// iPhone Duo's fold while it splits this view into a top and a bottom part (the inner display
    /// held in portrait, half open: the laptop pose). Nil otherwise.
    var horizontalFold: ClosedRange<CGFloat>? {
        #if canImport(SwiftUI, _version: 8.0.85)
        guard #available(iOS 27.1, *) else { return nil }
        let fold = reservedRegions(kind: .division).first {
            $0.frame.width > $0.frame.height && $0.frame.minY > 0 && $0.frame.maxY < size.height
        }
        return fold.map { $0.frame.minY...$0.frame.maxY }
        #else
        return nil
        #endif
    }
}

extension View {
    /// Calls `action` with whether iPhone Duo is folded shut, at first and as its hinge moves;
    /// never on a device without a hinge, nor built with an SDK older than iOS 27.1's.
    func onHingeClosedChange(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(HingeWatch(action: action))
    }

    /// Exactly `width` when given, else as wide as it is offered. One modifier either way, so a
    /// pane keeps its identity (and its scroll position) as the fold comes and goes.
    func paneWidth(_ width: CGFloat?) -> some View {
        frame(minWidth: width ?? 0, maxWidth: width ?? .infinity)
    }
}

private struct HingeWatch: ViewModifier {
    let action: (Bool) -> Void

    func body(content: Content) -> some View {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, new in
                if let hinge = new.hinge {
                    FoldMemory.shared.hingeReported(partiallyOpen: hinge.status == .partiallyOpen)
                    action(hinge.status == .closed)
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// The hinge state this hardware last reported. The system delivers it a moment after the first frame, and what is laid out by
/// whether there is a hinge (the sidebar's width, the thread's bubbles, the bar's glyphs) was drawn for a device without one, then
/// redrawn: the thread shifted as it opened. Starting from what the last launch saw keeps the first frame the final one. Keyed by
/// the hardware, so a backup restored onto another device cannot make it a Duo.
enum HingeMemory {
    /// What the last launch saw, else, on the very first launch, what the display's shape says: the Duo's two displays are 466x678pt (shut)
    /// and 951x669pt (open), shapes no other device has, so the hinge is known in the first frame rather than a moment after it.
    static var last: Bool? {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? shapeGuess }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    private static var shapeGuess: Bool? {
        let size = UIScreen.main.bounds.size
        let (short, long) = (min(size.width, size.height).rounded(), max(size.width, size.height).rounded())
        if (short, long) == (466, 678) { return true }
        if (short, long) == (669, 951) { return false }
        return nil
    }

    /// FIXTURE_HINGE_MEMORY=forget (the screenshot and UI-flow harnesses) starts as a first launch does.
    static func forget() {
        UserDefaults.standard.removeObject(forKey: key)
        FoldMemory.forget()
    }

    fileprivate static var key: String {
        var machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        if machine.isEmpty {
            var info = utsname()
            uname(&info)
            machine = withUnsafeBytes(of: &info.machine) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        }
        return "shepherd.hinge.\(machine)"
    }
}

/// Whether the system draws this view's bars as a column at its side (iPhone Duo's outer display, and
/// its inner one in landscape; `toolbarVerticalEdge`). Always false before the iOS 27.1 SDK and system.
struct VerticalBars<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            VerticalBarsReader(content: content)
        } else {
            content(false)
        }
        #else
        content(false)
        #endif
    }
}

#if canImport(SwiftUI, _version: 8.0.85)
@available(iOS 27.1, *)
private struct VerticalBarsReader<Content: View>: View {
    let content: (Bool) -> Content
    @Environment(\.toolbarVerticalEdge) private var edge

    var body: some View { content(edge != nil) }
}
#endif

/// An iPad list beside its detail (Settings, Automations, Needs you, Hosts). Half open, the list
/// ends at the fold and the detail starts after it. Where the detail would be narrower than
/// `MobileLayout.splitDetailMinWidth` (an iPhone Duo's detail column beside the sidebar), the
/// screen shows `single`, the list alone, its rows pushing their detail.
struct PadListDetail<List: View, Detail: View, Single: View>: View {
    let listWidth: CGFloat
    @ViewBuilder let list: List
    @ViewBuilder let detail: Detail
    @ViewBuilder let single: Single
    /// Told whether the detail is drawn beside the list, as either arrangement appears.
    var drawn: (_ beside: Bool) -> Void = { _ in }

    var body: some View {
        GeometryReader { proxy in
            let fold = proxy.verticalFold
            if fold == nil, proxy.size.width < listWidth + MobileLayout.splitDetailMinWidth {
                single.onAppear { drawn(false) }
            } else {
                HStack(spacing: 0) {
                    list
                        .paneWidth(fold?.lowerBound ?? listWidth)
                        .padding(.trailing, fold.map { $0.upperBound - $0.lowerBound } ?? 0)
                    SHHairline(.vertical)
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .onAppear { drawn(true) }
            }
        }
    }
}

/// Where the bars run down the side (iPhone Duo's inner display) the screen's top edge holds nothing: a screen starts there, its head at the
/// edge, as the boards draw it (DuoOpenThread, DuoOpenSidePane, DuoOpenNeedsYou). Elsewhere the bar's room stays.
struct DuoTopEdge: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        VerticalBars { bars in
            let duo = bars && sizeClass == .regular
            // The bar's blur over the first 24pt goes with its room: nothing draws there.
            content
                .ignoresSafeArea(.container, edges: duo ? .top : [])
                .scrollEdgeEffectHidden(duo, for: .top)
                // The boards' heads sit 12pt below the edge (DuoOpenSettings, DuoOpenNeedsYou).
                .contentMargins(.top, duo ? SH.Space.l : 0, for: .scrollContent)
                .toolbarBackgroundVisibility(duo ? .hidden : .automatic, for: .navigationBar)
        }
    }
}

/// A screen's head drawn in its column where the bars run down the side (iPhone Duo), in place of the bar's title item, which
/// the system centres on more than the column. Centred as a phone's (DuoClosedPR); `leading` starts the column at the top edge
/// (DuoBookChanges).
struct DuoColumnHead<Head: View>: ViewModifier {
    let shown: Bool
    var leading = false
    /// Another bar is over the column (`ThreadArrangement`'s Changes), so the head sits under it, not at the top edge.
    var underBar = false
    @ViewBuilder let head: Head

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if shown {
                    head
                        .shBarTitleType()
                        .padding(.horizontal, leading ? MobileLayout.padThreadGutter : MobileLayout.gutter)
                        .padding(.vertical, leading ? 0 : SH.Space.s)
                        .frame(maxWidth: .infinity, minHeight: leading ? SHPadPaneMetrics.duoHeadHeight : nil,
                               alignment: leading ? .leading : .center)
                        .background(Color.sh.bgWindow)
                }
            }
            .ignoresSafeArea(.container, edges: shown && leading && !underBar ? .top : [])
    }
}

// MARK: The bars' column

extension MobileLayout {
    /// A glyph in the column iPhone Duo's bars make at its side. The system draws the glass (a 48pt-wide pill of 44pt buttons) and
    /// nothing in it can be resized; the boards' glyphs are lighter and smaller than the system's 17pt (DuoOpenOverview, DuoClosedHome:
    /// the magnifier, plus and compose measure 15pt against the system's 17), except the side pane's, which the board draws smaller (DuoOpenThread).
    static let stripGlyph: CGFloat = 15
    static let stripPaneGlyph: CGFloat = 14
}

/// A bar button's icon, drawn at the boards' size where the bars run down the side (iPhone Duo); the system's size elsewhere. A label style
/// does not reach it (the system draws the column's glyph itself), so it is the button's own label, a glyph with its font.
struct DuoStripLabel: View {
    let title: String
    let systemImage: String
    var size: CGFloat = MobileLayout.stripGlyph
    // The bar's own environment does not say which way it runs (`toolbarVerticalEdge` is not set for a toolbar's items), but only an
    // iPhone Duo has a hinge, and every pose of it draws the bars as the column at its side.
    @Environment(MobileNavigator.self) private var navigator

    init(_ title: String, systemImage: String, size: CGFloat = MobileLayout.stripGlyph) {
        self.title = title
        self.systemImage = systemImage
        self.size = size
    }

    var body: some View {
        if navigator.hingeClosed != nil {
            Image(systemName: systemImage).font(.system(size: size)).accessibilityLabel(title)
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

/// The Duo's outer display: the boards' column ends where their 100pt strip begins, 15pt before the system's does
/// (`MobileLayout.duoClosedStripExtra`). A screen takes it itself: the pages of a navigation stack are hosted by UIKit, which a
/// safe area set on the stack does not reach.
struct DuoClosedColumn: ViewModifier {
    @Environment(MobileNavigator.self) private var navigator

    func body(content: Content) -> some View {
        content.safeAreaPadding(.trailing, navigator.hingeClosed == true ? MobileLayout.duoClosedStripExtra : 0)
    }
}
