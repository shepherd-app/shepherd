import Foundation

/// The order this device lists the Activity sidebar's sections in. Needs you isn't part of it: whenever it shows it is first, so no
/// drag, menu or saved order can put anything above it (`SidebarLists.sections`).
///
/// Every movable section has a place whether or not it shows now, so one that comes back is where it was left.
public struct SidebarSectionOrder: Equatable, Sendable {
    /// The order until the person changes it, and what Reset Section Order puts back.
    public static let standard: [SidebarActivitySection] = [
        .designs, .automations, .projects, .orchestrators, .groups, .working, .done, .pinned, .recents,
    ]

    /// Every movable section once.
    public private(set) var sections: [SidebarActivitySection]

    public var isStandard: Bool { sections == Self.standard }

    /// The order saved in preferences. A name this build doesn't know, a repeat and Needs you are dropped; a section the saved order
    /// doesn't name goes after the one it follows in the standard order.
    public init(saved: [String] = []) {
        var seen = Set<SidebarActivitySection>()
        sections = saved.compactMap(SidebarActivitySection.init(rawValue:)).filter { Self.standard.contains($0) && seen.insert($0).inserted }
        guard !sections.isEmpty else {
            sections = Self.standard
            return
        }
        for (index, section) in Self.standard.enumerated() where !seen.contains(section) {
            // The standard section before this one is placed by now, so only the first has none to follow.
            let after = index == 0 ? nil : sections.firstIndex(of: Self.standard[index - 1])
            sections.insert(section, at: after.map { $0 + 1 } ?? 0)
        }
    }

    /// What preferences keep; nil for the standard order, so a later build's standard reaches whoever never changed it.
    public var saved: [String]? { isStandard ? nil : sections.map(\.rawValue) }

    /// Where a moved section goes: beside one that shows, so the hidden ones keep their places.
    public enum Landing: Equatable, Sendable {
        case before(SidebarActivitySection)
        case after(SidebarActivitySection)
    }

    public func moving(_ section: SidebarActivitySection, to landing: Landing) -> SidebarSectionOrder {
        let (target, offset) = switch landing {
        case .before(let target): (target, 0)
        case .after(let target): (target, 1)
        }
        var next = self
        next.sections.removeAll { $0 == section }
        guard section != target, sections.contains(section), let index = next.sections.firstIndex(of: target) else { return self }
        next.sections.insert(section, at: index + offset)
        return next
    }
}

/// What a section header's menu, and its VoiceOver actions, do to the order.
public struct SidebarSectionMove: Equatable, Identifiable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case top = "Move to Top", up = "Move Up", down = "Move Down", reset = "Reset Section Order"
    }

    public let kind: Kind
    /// The order it makes; nil while it would change nothing, so it is off.
    public let result: SidebarSectionOrder?
    public var id: Kind { kind }
    public var title: String { kind.rawValue }
}

extension [SidebarSectionMove] {
    /// A header's moves among the sections that show now; none for Needs you, which never moves.
    public static func all(for section: SidebarActivitySection, shown: [SidebarActivitySection], order: SidebarSectionOrder) -> [SidebarSectionMove] {
        let movable = shown.filter { $0 != .needsYou }
        guard let index = movable.firstIndex(of: section) else { return [] }
        let above = index > 0, below = index + 1 < movable.count
        return [
            SidebarSectionMove(kind: .top, result: above ? order.moving(section, to: .before(movable[0])) : nil),
            SidebarSectionMove(kind: .up, result: above ? order.moving(section, to: .before(movable[index - 1])) : nil),
            SidebarSectionMove(kind: .down, result: below ? order.moving(section, to: .after(movable[index + 1])) : nil),
            SidebarSectionMove(kind: .reset, result: order.isStandard ? nil : SidebarSectionOrder()),
        ]
    }
}

/// Where a dragged section would land, and where the line that says so is drawn, in the list's own coordinates.
public struct SidebarSectionDrop: Equatable, Sendable {
    public let landing: SidebarSectionOrder.Landing
    public let line: CGFloat

    /// The landing for a pointer at `y`: before the first section whose middle is below it, else after the last. Needs you is never a
    /// target, so a pointer over it lands on the first section under it. nil while the section would stay where it is.
    ///
    /// `tops` has the headers that are built (the list is lazy); `visible` is the part of the list on screen. Only what is on screen of a
    /// section counts for its middle, so a long Recents is dropped under without scrolling to its end.
    public static func plan(_ section: SidebarActivitySection, at y: CGFloat, shown: [SidebarActivitySection],
                            tops: [SidebarActivitySection: CGFloat], visible: ClosedRange<CGFloat>) -> SidebarSectionDrop? {
        guard visible.lowerBound < visible.upperBound, section != .needsYou,
              let from = shown.firstIndex(of: section),
              let first = shown.firstIndex(where: { tops[$0] != nil }),
              let lastBuilt = shown.lastIndex(where: { tops[$0] != nil }) else { return nil }
        // Lazy headers can be absent at either end. A gap or inverted frames inside the measured
        // run mean layout is still changing; there is no reliable boundary to offer yet.
        for index in first..<lastBuilt {
            guard let a = tops[shown[index]], let b = tops[shown[index + 1]], a < b else { return nil }
        }
        // Hit-test inside the viewport even while resting beyond an edge for auto-scroll.
        // Otherwise every unseen section at that edge has the same midpoint and gets skipped.
        let y = min(max(y, visible.lowerBound), visible.upperBound.nextDown)
        func clamped(_ y: CGFloat) -> CGFloat { min(max(y, visible.lowerBound), visible.upperBound) }
        /// A header that isn't built is off screen: above it all before the first built one, else below.
        func top(_ index: Int) -> CGFloat {
            guard index < shown.count else { return visible.upperBound }
            return clamped(tops[shown[index]] ?? (index < first ? visible.lowerBound : visible.upperBound))
        }
        let movable = shown.indices.filter { shown[$0] != .needsYou }
        if let over = movable.first(where: { y < (top($0) + top($0 + 1)) / 2 }) {
            return over == from || over == from + 1 ? nil : SidebarSectionDrop(landing: .before(shown[over]), line: top(over))
        }
        guard let last = movable.last, last != from else { return nil }
        return SidebarSectionDrop(landing: .after(shown[last]), line: top(last + 1))
    }
}
