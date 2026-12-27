import SwiftUI
import ShepherdUI
import UniformTypeIdentifiers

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
    @ObservationIgnored private var visible = CGRect.zero
    @ObservationIgnored private var shown: [SidebarActivitySection] = []
    /// Cancelled while the pointer is still down: what is left of the gesture does nothing.
    @ObservationIgnored private var cancelled = false

    public init() {}

    func setTop(_ section: SidebarActivitySection, _ y: CGFloat?) { tops[section] = y }

    func setVisible(_ rect: CGRect) {
        let scrolled = rect.minY - visible.minY
        visible = rect
        // The pointer rests while the list moves under it.
        if section != nil, scrolled != 0 { move(to: CGPoint(x: pointer.x, y: pointer.y + scrolled)) }
    }

    /// The headers the list shows. A drag whose section goes away (its last thread left) ends with nothing changed.
    func setShown(_ sections: [SidebarActivitySection]) {
        guard shown != sections else { return }
        shown = sections
        if let section, !sections.contains(section) { end() }
    }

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
        guard let section else { return }
        if pointer != point { pointer = point }
        let inside = point.x >= visible.minX - Self.slack && point.x <= visible.maxX + Self.slack
        let next = inside && visible.height > 0
            ? SidebarSectionDrop.plan(section, at: point.y, shown: shown, tops: tops, visible: visible.minY...visible.maxY) : nil
        if drop != next { drop = next }
        let past = inside ? pastEdge(point.y) : nil
        if revealing != past { revealing = past }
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

    /// The pointer left the list; it may come back.
    func leave() {
        drop = nil
        revealing = nil
    }

    /// The pointer was let go: where the section lands, nil when nothing changes.
    public func finish() -> SidebarSectionOrder.Landing? {
        let landing = cancelled ? nil : drop?.landing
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
            .onGeometryChange(for: CGRect.self) { $0.bounds(of: .scrollView(axis: .vertical)) ?? CGRect(origin: .zero, size: $0.size) } action: {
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
            #if os(macOS)
            // On touch the system draws the chip under the finger (`SidebarSectionHeaderDrag`).
            if drag.section != nil {
                SHSidebarSectionChip(drag.title, count: drag.count)
                    .offset(x: drag.pointer.x - SHSidebarSectionChip.grab.width, y: drag.pointer.y - SHSidebarSectionChip.grab.height)
            }
            #endif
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
/// The Mac drags with the mouse, past the few points that tell a drag from the click that folds the section. Touch uses the system's
/// drag: a hold lifts the header, moving drags it, and letting go in place shows the menu.
private struct SidebarSectionHeaderDrag: ViewModifier {
    let section: SidebarActivitySection
    let count: Int
    let moves: [SidebarSectionMove]
    let drag: SidebarSectionDrag
    let apply: (SidebarSectionMove) -> Void
    let drop: (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void
    @State private var top: CGFloat?
    #if os(macOS)
    @GestureState private var dragging = false
    #endif

    func body(content: Content) -> some View {
        movable(content)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(SidebarSectionDragArea.space)).minY } action: {
                top = $0
                drag.setTop(section, $0)
            }
            .onAppear { if let top { drag.setTop(section, top) } }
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
                    .updating($dragging) { _, dragging, _ in dragging = true }
                    .onChanged { drag.update(section, count: count, at: $0.location) }
                    .onEnded { _ in if let landing = drag.finish() { drop(section, landing) } })
                // The system took the mouse away, which ends no gesture.
                .onChange(of: dragging) { if !dragging { drag.end() } }
            #else
            content
                .contentShape([.contextMenuPreview, .dragPreview], RoundedRectangle(cornerRadius: SH.Radius.l))
                .contextMenu { menu }
                .onDrag { SidebarSectionItem.provider(section) } preview: { SHSidebarSectionChip(section.title, count: count) }
                .onDragSessionUpdated { if case .ended = $0.phase { drag.end() } }
            #endif
        }
    }

    @ViewBuilder private var menu: some View {
        ForEach(moves) { move in
            if move.kind == .reset { Divider() }
            Button(move.title) { apply(move) }.disabled(move.result == nil)
        }
    }
}

#if os(iOS)
/// What a dragged header carries: the section's name, to this app only.
enum SidebarSectionItem {
    static let type = "com.bailycase.shepherd.sidebar-section"

    static func provider(_ section: SidebarActivitySection) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = section.rawValue
        // As plain data too: the list takes a type the system knows, then looks for this one.
        for type in [type, UTType.data.identifier] {
            provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { done in
                done(Data(section.rawValue.utf8), nil)
                return nil
            }
        }
        return provider
    }

    static func section(_ info: DropInfo) -> SidebarActivitySection? {
        let providers = info.itemProviders(for: [.data])
        guard providers.count == 1, providers[0].registeredTypeIdentifiers.contains(type) else { return nil }
        return providers[0].suggestedName.flatMap(SidebarActivitySection.init(rawValue:))
    }
}

private struct SidebarSectionDropDelegate: DropDelegate {
    let drag: SidebarSectionDrag
    let counts: [SidebarActivitySection: Int]
    let drop: (SidebarActivitySection, SidebarSectionOrder.Landing) -> Void

    func validateDrop(info: DropInfo) -> Bool { SidebarSectionItem.section(info) != nil }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { drag.leave() }

    func performDrop(info: DropInfo) -> Bool {
        guard let section = SidebarSectionItem.section(info) else { return false }
        update(info)
        guard let landing = drag.finish() else { return false }
        drop(section, landing)
        return true
    }

    private func update(_ info: DropInfo) {
        guard let section = SidebarSectionItem.section(info) else { return }
        drag.update(section, count: counts[section] ?? 0, at: info.location)
    }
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
        area.onDrop(of: [.data], delegate: SidebarSectionDropDelegate(drag: drag, counts: items.sectionCounts, drop: drop))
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
