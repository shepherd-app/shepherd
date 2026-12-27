import SwiftUI
import ShepherdUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A section header being dragged in the Activity sidebar: which section, where the pointer is, and where it would land. Presentation
/// state of one list; the order changes only when the drag ends on a landing.
@MainActor
@Observable
public final class SidebarSectionDrag {
    /// How near the list's top or bottom edge the pointer brings the next header into view.
    static let edge: CGFloat = 28
    /// How long it rests there first, and between headers.
    static let edgeDelay: Duration = .milliseconds(450)
    /// How far beside the list the pointer may stray before letting go changes nothing.
    static let slack: CGFloat = SH.Space.xl

    public private(set) var section: SidebarActivitySection?
    public private(set) var drop: SidebarSectionDrop?
    /// The pointer in the list, for the chip that follows it.
    public private(set) var pointer = CGPoint.zero
    /// The header past the edge the pointer rests at.
    private(set) var revealing: SidebarActivitySection?
    public private(set) var title = ""
    public private(set) var count = 0

    /// The headers that are built, as measured in the list, and what of the list is on screen. Not observed: nothing draws from them.
    @ObservationIgnored private var tops: [SidebarActivitySection: CGFloat] = [:]
    @ObservationIgnored private var heights: [SidebarActivitySection: CGFloat] = [:]
    @ObservationIgnored private var visible = CGRect.zero
    @ObservationIgnored private var shown: [SidebarActivitySection] = []
    /// Cancelled while the pointer is still down: what is left of the gesture does nothing.
    @ObservationIgnored private var cancelled = false

    public init() {}

    func setTop(_ section: SidebarActivitySection, _ y: CGFloat?, height: CGFloat = 0) {
        heights[section] = height
        guard tops[section] != y else { return }
        tops[section] = y
        if self.section != nil { move(to: pointer) }
    }

    /// The movable section whose header is at `y`.
    func header(at y: CGFloat) -> SidebarActivitySection? {
        shown.first { section in
            guard section != .needsYou, let top = tops[section], let height = heights[section] else { return false }
            return y >= top && y < top + height
        }
    }

    /// What of a list `height` tall the scroll view shows: a short list ends at its last row, not at the bottom of the screen, or its last
    /// section would reach down over the empty space and take half of it to drop under.
    nonisolated static func onScreen(_ bounds: CGRect, of height: CGFloat) -> CGRect {
        CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, min(bounds.maxY, height) - bounds.minY))
    }

    func setVisible(_ rect: CGRect) {
        guard rect != visible else { return }
        let scrolled = rect.minY - visible.minY
        visible = rect
        // The pointer rests while the list moves under it.
        if section != nil { move(to: CGPoint(x: pointer.x, y: pointer.y + scrolled)) }
    }

    /// The headers the list shows. A drag whose section goes away (its last thread left) ends with nothing changed.
    func setShown(_ sections: [SidebarActivitySection]) {
        guard shown != sections else { return }
        shown = sections
        guard let section else { return }
        guard sections.contains(section) else { return end() }
        move(to: pointer)
    }

    #if os(macOS)
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var mouse: NSPoint?

    /// Follows the mouse until its button is up. The header's gesture starts the drag, but the list is lazy: once the header has scrolled
    /// away its gesture reports nothing more, not even the end.
    func follow(drop: @escaping (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void) {
        guard monitor == nil else { return }
        mouse = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.followed(event, drop: drop) }
            return event
        }
    }

    private func followed(_ event: NSEvent, drop: (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void) {
        let now = event.locationInWindow
        if event.type == .leftMouseDragged {
            if let mouse, section != nil { move(to: CGPoint(x: pointer.x + now.x - mouse.x, y: pointer.y - (now.y - mouse.y))) }
            mouse = now
            return
        }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        // A press here means the release went elsewhere: that drag is over, with nothing changed.
        guard event.type == .leftMouseUp, let section else { return end() }
        if let landing = finish() { drop(section, landing) }
    }
    #endif

    #if os(iOS)
    /// The header whose menu is about to open.
    fileprivate(set) var menu: SidebarActivitySection?

    func openMenu(_ section: SidebarActivitySection) { menu = section }
    #endif

    /// The pointer moved with `section`'s header.
    public func update(_ section: SidebarActivitySection, count: Int = 0, at point: CGPoint) {
        guard section != .needsYou, shown.contains(section), !cancelled else { return }
        if self.section != section {
            self.section = section
            title = section.title
            self.count = count
        }
        move(to: point)
    }

    private func move(to point: CGPoint) {
        if pointer != point { pointer = point }
        let (next, past) = targets()
        if drop != next { drop = next }
        if revealing != past { revealing = past }
    }

    private func targets() -> (drop: SidebarSectionDrop?, reveal: SidebarActivitySection?) {
        guard let section, !visible.isEmpty,
              pointer.x >= visible.minX - Self.slack, pointer.x <= visible.maxX + Self.slack else { return (nil, nil) }
        let next = SidebarSectionDrop.plan(section, at: pointer.y, shown: shown, tops: tops, visible: visible.minY...visible.maxY)
        return (next, pastEdge(pointer.y))
    }

    /// The nearest header off screen past the edge `y` is at.
    private func pastEdge(_ y: CGFloat) -> SidebarActivitySection? {
        guard let first = shown.firstIndex(where: { tops[$0] != nil }), let last = shown.lastIndex(where: { tops[$0] != nil }) else { return nil }
        if y < visible.minY + Self.edge {
            return shown.lastIndex { tops[$0].map { $0 < self.visible.minY } ?? false }.map { shown[$0] } ?? (first > 0 ? shown[first - 1] : nil)
        }
        if y > visible.maxY - Self.edge {
            return shown.first { tops[$0].map { $0 > self.visible.maxY - Self.edge } ?? false } ?? (last + 1 < shown.count ? shown[last + 1] : nil)
        }
        return nil
    }

    /// The pointer was let go: where the section lands, nil when nothing changes.
    public func finish() -> SidebarSectionOrder.Landing? {
        // Never commit a different boundary from the one indicated.
        let landing = !cancelled && targets().drop == drop ? drop?.landing : nil
        end()
        return landing
    }

    /// Escape: nothing changes, and what is left of the gesture is ignored.
    public func cancel() {
        guard section != nil else { return }
        end()
        cancelled = true
    }

    /// The gesture is over, whoever ended it.
    public func end() {
        section = nil
        drop = nil
        revealing = nil
        cancelled = false
    }
}

/// The list the sections are in: its coordinates, what of it is on screen, the line where a dragged section would land, and the next
/// header brought into view while the pointer rests at an edge.
private struct SidebarSectionDragArea: ViewModifier {
    let drag: SidebarSectionDrag
    let shown: [SidebarActivitySection]
    let reveal: (String) -> Void

    func body(content: Content) -> some View {
        content
            .coordinateSpace(.named(SidebarSectionDragArea.space))
            .onGeometryChange(for: CGRect.self) {
                SidebarSectionDrag.onScreen($0.bounds(of: .scrollView(axis: .vertical)) ?? CGRect(origin: .zero, size: $0.size), of: $0.size.height)
            } action: {
                drag.setVisible($0)
            }
            .onChange(of: shown, initial: true) { drag.setShown(shown) }
            .overlay(alignment: .topLeading) { SidebarSectionDropMark(drag: drag) }
            .background { SidebarSectionEdgeReveal(drag: drag, reveal: reveal) }
    }

    static let space = "sidebar.sections"
}

/// Views of their own, so a moving pointer redraws them and never the list.
private struct SidebarSectionDropMark: View {
    let drag: SidebarSectionDrag

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let line = drag.drop?.line {
                SHDropIndicator()
                    .padding(.horizontal, SH.Space.xs)
                    .offset(y: line - SHDropIndicator.thickness / 2)
            }
            if drag.section != nil {
                SHSidebarSectionChip(drag.title, count: drag.count)
                    .offset(x: drag.pointer.x - SHSidebarSectionChip.grab.width, y: drag.pointer.y - SHSidebarSectionChip.grab.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SidebarSectionEdgeReveal: View {
    let drag: SidebarSectionDrag
    let reveal: (String) -> Void

    var body: some View {
        Color.clear.task(id: drag.revealing) {
            guard let next = drag.revealing else { return }
            try? await Task.sleep(for: SidebarSectionDrag.edgeDelay)
            guard !Task.isCancelled, drag.section != nil else { return }
            withSHAnimation(.scroll) { reveal(next.headerID) }
        }
    }
}

/// A movable section's header: where it is, its drag, and its menu. Needs you gets none of them (`moves` is empty).
///
/// The Mac drags with the mouse, past the few points that tell a drag from the click that folds the section. Touch holds the header
/// first (`SidebarSectionHold`, on the whole list); this only has the menu that letting go in place opens.
private struct SidebarSectionHeaderDrag: ViewModifier {
    let section: SidebarActivitySection
    let count: Int
    let moves: [SidebarSectionMove]
    let drag: SidebarSectionDrag
    let apply: (SidebarSectionMove) -> Void
    let drop: (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void
    @State private var frame: CGRect?

    func body(content: Content) -> some View {
        movable(content)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SidebarSectionDragArea.space)) } action: {
                frame = $0
                drag.setTop(section, $0.minY, height: $0.height)
            }
            .onAppear { if let frame { drag.setTop(section, frame.minY, height: frame.height) } }
            .onDisappear { drag.setTop(section, nil) }
    }

    @ViewBuilder private func movable(_ content: Content) -> some View {
        if moves.isEmpty {
            content
        } else {
            #if os(macOS)
            content
                .contextMenu { menu }
                // Over the header's button, which keeps its clicks: the gesture starts only once the mouse has moved.
                .highPriorityGesture(DragGesture(minimumDistance: SH.Space.xs, coordinateSpace: .named(SidebarSectionDragArea.space))
                    .onChanged {
                        drag.update(section, count: count, at: $0.location)
                        drag.follow(drop: drop)
                    }
                    // The monitor has usually landed it by now; this is for a release it didn't see.
                    .onEnded { _ in if let landing = drag.finish() { drop(section, landing) } })
            #else
            content.background { SidebarSectionMenu(section: section, moves: moves, drag: drag, apply: apply).accessibilityHidden(true) }
            #endif
        }
    }

    #if os(macOS)
    @ViewBuilder private var menu: some View {
        ForEach(moves) { move in
            if move.kind == .reset { Divider() }
            Button(move.title) { apply(move) }.disabled(move.result == nil)
        }
    }
    #endif
}

#if os(iOS)
/// A held header lifts, follows the finger, and lands where it is let go; let go in place, it opens its menu. The system's drag and context menu can't do this: the
/// menu opens during the hold and keeps a short drag, and folded headers are a short drag apart.
private struct SidebarSectionHold: UIGestureRecognizerRepresentable {
    static let duration: TimeInterval = 0.4
    /// How far the finger goes before letting go means a place, not the menu.
    static let slop: CGFloat = SH.Space.m

    let drag: SidebarSectionDrag
    let counts: [SidebarActivitySection: Int]
    let drop: (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let drag: SidebarSectionDrag
        let converter: CoordinateSpaceConverter
        var held: (section: SidebarActivitySection, start: CGPoint)?
        var moved = false
        /// Where the finger went down, in the recognizer's view (the window's own coordinates don't turn with a landscape screen).
        private var down: CGPoint?

        init(drag: SidebarSectionDrag, converter: CoordinateSpaceConverter) {
            self.drag = drag
            self.converter = converter
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            down = touch.location(in: recognizer.view)
            return true
        }

        /// Where the finger went down, in the list. The hold may be told late, with the finger already over the next header.
        func start(_ recognizer: UIGestureRecognizer) -> CGPoint {
            let now = converter.localLocation, held = recognizer.location(in: recognizer.view)
            guard let down else { return now }
            return CGPoint(x: now.x - (held.x - down.x), y: now.y - (held.y - down.y))
        }

        /// Only over a movable header: every other touch is the row's, or the scroll's.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool { drag.header(at: start(recognizer).y) != nil }

        /// The header's button waits for the hold to give up, which it does when the finger lifts early; it would win otherwise. Scrolling
        /// doesn't wait.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            recognizer is UILongPressGestureRecognizer && !(other is UIPanGestureRecognizer) && drag.header(at: start(recognizer).y) != nil
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(drag: drag, converter: converter) }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = Self.duration
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        let hold = context.coordinator, point = context.converter.localLocation
        switch recognizer.state {
        case .began:
            let start = hold.start(recognizer)
            guard let section = drag.header(at: start.y) else { return }
            hold.held = (section, start)
            hold.moved = hypot(point.x - start.x, point.y - start.y) >= Self.slop
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            drag.update(section, count: counts[section] ?? 0, at: point)
        case .changed:
            guard let held = hold.held else { return }
            if hypot(point.x - held.start.x, point.y - held.start.y) >= Self.slop { hold.moved = true }
            drag.update(held.section, count: counts[held.section] ?? 0, at: point)
        case .ended:
            guard let held = hold.held else { return }
            hold.held = nil
            let lifted = drag.section != nil
            let landing = drag.finish()
            if !hold.moved { if lifted { drag.openMenu(held.section) } } else if let landing { drop(held.section, landing) }
        case .cancelled, .failed:
            hold.held = nil
            drag.end()
        default: break
        }
    }
}

/// A pointer's right click on a header opens its menu, as on the Mac.
private struct SidebarSectionSecondaryClick: UIGestureRecognizerRepresentable {
    let drag: SidebarSectionDrag

    func makeCoordinator(converter: CoordinateSpaceConverter) -> SidebarSectionHold.Coordinator { .init(drag: drag, converter: converter) }

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.buttonMaskRequired = .secondary
        recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        if recognizer.state == .ended, let section = drag.header(at: context.converter.localLocation.y) { drag.openMenu(section) }
    }
}

/// The header's system menu, opened from code. It is behind the header and takes no touches.
private struct SidebarSectionMenu: UIViewRepresentable {
    let section: SidebarActivitySection
    let moves: [SidebarSectionMove]
    let drag: SidebarSectionDrag
    let apply: (SidebarSectionMove) -> Void

    final class Anchor: UIButton {
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }

    func makeUIView(context: Context) -> Anchor {
        let button = Anchor(type: .custom)
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        return button
    }

    func updateUIView(_ button: Anchor, context: Context) {
        func actions(_ moves: [SidebarSectionMove]) -> [UIAction] {
            moves.map { move in UIAction(title: move.title, attributes: move.result == nil ? .disabled : []) { _ in apply(move) } }
        }
        button.menu = UIMenu(children: actions(moves.filter { $0.kind != .reset })
            + [UIMenu(options: .displayInline, children: actions(moves.filter { $0.kind == .reset }))])
        guard drag.menu == section else { return }
        // Not while the view updates: opening it lays out the window.
        Task { @MainActor in
            guard drag.menu == section else { return }
            drag.menu = nil
            button.performPrimaryAction()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Anchor, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions(by: .zero) }
}
#endif

extension View {
    /// The list whose sections can be reordered. `reveal` scrolls to a header (`SidebarActivitySection.headerID`); `drop` moves a section
    /// that was let go on a landing.
    @ViewBuilder
    public func sidebarSectionDragArea(_ drag: SidebarSectionDrag, items: [SidebarActivityItem], reveal: @escaping (String) -> Void,
                                       drop: @escaping (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void) -> some View {
        let area = modifier(SidebarSectionDragArea(drag: drag, shown: items.shownSections, reveal: reveal))
        #if os(iOS)
        area
            .gesture(SidebarSectionHold(drag: drag, counts: items.sectionCounts, drop: drop))
            .gesture(SidebarSectionSecondaryClick(drag: drag))
        #else
        area
        #endif
    }

    public func sidebarSectionHeader(_ section: SidebarActivitySection, count: Int, moves: [SidebarSectionMove], drag: SidebarSectionDrag,
                                     apply: @escaping (SidebarSectionMove) -> Void,
                                     drop: @escaping (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void) -> some View {
        modifier(SidebarSectionHeaderDrag(section: section, count: count, moves: moves, drag: drag, apply: apply, drop: drop))
    }
}

extension [SidebarActivityItem] {
    var sectionCounts: [SidebarActivitySection: Int] {
        reduce(into: [:]) { if case .header(let section, let count, _) = $1 { $0[section] = count } }
    }
}

extension [SidebarSectionMove] {
    /// The same moves as named VoiceOver actions on the header, those that would change something.
    public func accessibilityActions(_ apply: @escaping (SidebarSectionMove) -> Void) -> [SHSidebarSectionHeader.NamedAction] {
        filter { $0.result != nil }.map { move in .init(title: move.title) { apply(move) } }
    }
}
