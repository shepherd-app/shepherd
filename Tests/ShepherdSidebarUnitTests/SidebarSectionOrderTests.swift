import CoreGraphics
import ShepherdTestKit
import Testing
@testable import ShepherdSidebar

@Suite("Sidebar section order")
struct SidebarSectionOrderTests {
    private let standard: [SidebarActivitySection] = [.designs, .automations, .projects, .orchestrators, .groups, .working, .done, .pinned, .recents]

    @Test func theStandardOrderHoldsEverySectionButNeedsYouAndIsNotSaved() {
        #expect(SidebarSectionOrder().sections == standard)
        #expect(Set(standard) == Set(SidebarActivitySection.allCases).subtracting([.needsYou]))
        #expect(SidebarSectionOrder().saved == nil)
    }

    /// Orders written by another build: Needs you in them, names this build doesn't have, repeats, and sections it added since.
    @Test func aRestoredOrderIsMadeWholeWithNeedsYouLeftOut() {
        #expect(SidebarSectionOrder(saved: []).sections == standard)
        #expect(SidebarSectionOrder(saved: ["later", "needsYou"]).sections == standard)
        let restored = SidebarSectionOrder(saved: ["recents", "needsYou", "later", "designs", "recents", "working"])
        #expect(restored.sections == [.recents, .designs, .automations, .projects, .orchestrators, .groups, .working, .done, .pinned])
        #expect(SidebarSectionOrder(saved: ["working", "automations"]).sections.first == .designs, "the first standard section leads when the order never named it")
        for order in [restored, SidebarSectionOrder(saved: ["pinned"])] {
            #expect(order.sections.count == standard.count && Set(order.sections) == Set(standard))
            #expect(SidebarSectionOrder(saved: order.saved ?? []) == order)
        }
    }

    @Test func aMoveKeepsEveryOtherSectionInItsOrder() {
        let order = SidebarSectionOrder()
        #expect(order.moving(.automations, to: .before(.designs)).sections == [.automations, .designs, .projects, .orchestrators, .groups, .working, .done, .pinned, .recents])
        #expect(order.moving(.designs, to: .after(.recents)).sections == [.automations, .projects, .orchestrators, .groups, .working, .done, .pinned, .recents, .designs])
        #expect(order.moving(.done, to: .before(.done)) == order)
        #expect(order.moving(.needsYou, to: .before(.designs)) == order && order.moving(.recents, to: .before(.needsYou)) == order, "Needs you is no part of it")
        let back = order.moving(.automations, to: .before(.designs)).moving(.designs, to: .before(.automations))
        #expect(back.isStandard && back.saved == nil, "moved back is the standard order again")
    }

    /// Orchestrators, Groups and Working are hidden: Done moves past Projects in one step, and they stay between the two they were between.
    @Test func theMenuStepsOverHiddenSectionsAndLeavesThemInPlace() throws {
        let shown: [SidebarActivitySection] = [.needsYou, .designs, .projects, .done, .recents]
        func moves(_ section: SidebarActivitySection, _ order: SidebarSectionOrder = SidebarSectionOrder()) -> [SidebarSectionMove] {
            .all(for: section, shown: shown, order: order)
        }
        func result(_ kind: SidebarSectionMove.Kind, _ moves: [SidebarSectionMove]) -> [SidebarActivitySection]? {
            moves.first { $0.kind == kind }?.result?.sections
        }
        #expect(moves(.needsYou).isEmpty)
        #expect(moves(.done).map(\.title) == ["Move to Top", "Move Up", "Move Down", "Reset Section Order"])
        #expect(result(.up, moves(.done)) == [.designs, .automations, .done, .projects, .orchestrators, .groups, .working, .pinned, .recents])
        #expect(result(.down, moves(.projects)) == [.designs, .automations, .orchestrators, .groups, .working, .done, .projects, .pinned, .recents])
        #expect(result(.top, moves(.recents))?.first == .recents)
        #expect(result(.top, moves(.designs)) == nil && result(.up, moves(.designs)) == nil, "the first under Needs you is as high as one goes")
        #expect(result(.down, moves(.recents)) == nil)
        #expect(result(.reset, moves(.done)) == nil)
        let changed = try #require(moves(.done).first { $0.kind == .up }?.result)
        #expect(result(.reset, moves(.done, changed)) == standard)
    }

    // MARK: Drop

    private let shown: [SidebarActivitySection] = [.needsYou, .designs, .working, .recents]
    /// Needs you 0–100, Designs 100–140, Working 140–300, Recents from 300 to far below the screen, which ends at 500.
    private let tops: [SidebarActivitySection: CGFloat] = [.needsYou: 0, .designs: 100, .working: 140, .recents: 300]

    private func plan(_ section: SidebarActivitySection, _ y: CGFloat, tops: [SidebarActivitySection: CGFloat]? = nil,
                      visible: ClosedRange<CGFloat> = 0...500) -> SidebarSectionDrop? {
        .plan(section, at: y, shown: shown, tops: tops ?? self.tops, visible: visible)
    }

    @Test func aPointerOverOrAboveNeedsYouLandsUnderIt() {
        for y in [-200, 0, 40, 99] as [CGFloat] {
            #expect(plan(.recents, y) == SidebarSectionDrop(landing: .before(.designs), line: 100), "\(y)")
        }
    }

    @Test func theMiddleOfASectionDecidesTheSideAndStayingPutHasNoLanding() {
        #expect(plan(.recents, 121) == SidebarSectionDrop(landing: .before(.working), line: 140))
        #expect(plan(.designs, 219) == nil && plan(.designs, 110) == nil, "before itself and before the next are where it is")
        #expect(plan(.designs, 221) == SidebarSectionDrop(landing: .before(.recents), line: 300))
        #expect(plan(.recents, 450) == nil)
    }

    /// Recents runs off the screen: half of what shows is enough, and the line is drawn where it can be seen.
    @Test func aLongLastSectionIsDroppedUnderWithoutScrollingToItsEnd() {
        #expect(plan(.designs, 401) == SidebarSectionDrop(landing: .after(.recents), line: 500))
        #expect(plan(.designs, 399) == SidebarSectionDrop(landing: .before(.recents), line: 300))
    }

    /// Scrolled so Needs you and Designs are above the screen and their headers aren't built.
    @Test func headersThatAreNotBuiltAreOffScreen() {
        let built: [SidebarActivitySection: CGFloat] = [.working: 140, .recents: 300]
        #expect(plan(.recents, 125, tops: built, visible: 120...620) == SidebarSectionDrop(landing: .before(.designs), line: 120))
        #expect(plan(.recents, 135, tops: built, visible: 120...620) == SidebarSectionDrop(landing: .before(.working), line: 140))
        #expect(plan(.recents, 200, tops: [:]) == nil)
    }

    @Test func theEdgeStopsAtTheFirstUnseenSectionUntilScrolling() {
        let sections: [SidebarActivitySection] = [.projects, .working, .done, .pinned, .recents]
        for measured: [SidebarActivitySection: CGFloat] in [
            [.projects: 0, .working: 100],
            [.projects: 0, .working: 100, .done: 400, .pinned: 500, .recents: 600],
        ] {
            for y: CGFloat in [399, 400, 900] {
                let drop = SidebarSectionDrop.plan(.projects, at: y, shown: sections, tops: measured, visible: 0...400)
                #expect(drop == SidebarSectionDrop(landing: .before(.done), line: 400))
                #expect(SidebarSectionDrop.plan(.working, at: y, shown: sections, tops: measured, visible: 0...400) == nil)
            }
        }
        let scrolled: [SidebarActivitySection: CGFloat] = [.done: 400, .pinned: 500]
        #expect(SidebarSectionDrop.plan(.recents, at: 350, shown: sections, tops: scrolled, visible: 400...800)
            == SidebarSectionDrop(landing: .before(.done), line: 400))
        #expect(plan(.designs, 600) == SidebarSectionDrop(landing: .after(.recents), line: 500))
    }

    // MARK: Drag

    @MainActor private func drag() -> SidebarSectionDrag {
        let drag = SidebarSectionDrag()
        drag.setShown(shown)
        for (section, top) in tops { drag.setTop(section, top) }
        drag.setVisible(CGRect(x: 0, y: 0, width: 232, height: 500))
        return drag
    }

    @Test @MainActor func aDragLandsWhereItIsLetGoAndNeedsYouNeverDrags() {
        let drag = drag()
        drag.update(.recents, at: CGPoint(x: 50, y: 20))
        #expect(drag.section == .recents && drag.finish() == .before(.designs))
        #expect(drag.section == nil && drag.drop == nil)
        drag.update(.needsYou, at: CGPoint(x: 50, y: 400))
        #expect(drag.section == nil && drag.finish() == nil)
    }

    @Test @MainActor func escapeEndsTheDragForGoodAndTheNextOneWorks() {
        let drag = drag()
        drag.update(.recents, at: CGPoint(x: 50, y: 20))
        drag.cancel()
        drag.update(.recents, at: CGPoint(x: 50, y: 30))
        #expect(drag.section == nil, "the mouse is still down, but the drag is over")
        #expect(drag.finish() == nil)
        drag.update(.recents, at: CGPoint(x: 50, y: 20))
        #expect(drag.finish() == .before(.designs))
    }

    @Test @MainActor func lettingGoBesideTheListOrLosingTheSectionChangesNothing() {
        let drag = drag()
        drag.update(.recents, at: CGPoint(x: 260, y: 20))
        #expect(drag.section == .recents && drag.drop == nil && drag.finish() == nil)
        drag.update(.working, at: CGPoint(x: 50, y: 20))
        drag.setShown([.needsYou, .designs, .recents])
        #expect(drag.section == nil && drag.finish() == nil, "its last thread finished while it was dragged")
    }

    @Test @MainActor func releaseBeyondTheEdgeDoesNotCrossUnseenOrHiddenSections() throws {
        let drag = SidebarSectionDrag()
        drag.setShown([.projects, .working, .done, .recents])
        drag.setVisible(CGRect(x: 0, y: 0, width: 232, height: 400))
        drag.setTop(.projects, 0)
        drag.setTop(.working, 100)
        drag.update(.projects, at: CGPoint(x: 50, y: 450))
        #expect(drag.revealing == .done)
        let landing = try #require(drag.finish())
        #expect(SidebarSectionOrder().moving(.projects, to: landing).sections.suffix(5) == [.working, .projects, .done, .pinned, .recents])
    }

    @Test @MainActor func completionRelayoutUnderAStationaryPointerCancelsTheOldMove() {
        let drag = SidebarSectionDrag()
        drag.setShown([.projects, .working, .done, .recents])
        drag.setVisible(CGRect(x: 0, y: 0, width: 232, height: 400))
        drag.setTop(.projects, 0)
        drag.setTop(.working, 80)
        drag.setTop(.done, 200)
        drag.setTop(.recents, 300)
        drag.update(.recents, at: CGPoint(x: 50, y: 210))
        #expect(drag.drop == SidebarSectionDrop(landing: .before(.done), line: 200))
        drag.setShown([.projects, .done, .recents])
        drag.setTop(.working, nil)
        drag.setTop(.done, 80)
        drag.setTop(.recents, 260)
        #expect(drag.drop == nil)
        #expect(drag.finish() == nil, "already after Done; don't move across hidden Pinned")
    }

    @Test @MainActor func stationaryDropTracksHeadersVisibilityAndViewport() {
        let drag = drag()
        drag.update(.recents, at: CGPoint(x: 50, y: 130))
        #expect(drag.drop?.landing == .before(.working))
        drag.setTop(.working, 150)
        #expect(drag.drop == SidebarSectionDrop(landing: .before(.working), line: 150))
        drag.setShown([.needsYou, .working, .recents])
        #expect(drag.drop?.landing == .before(.working))
        drag.setVisible(CGRect(x: 0, y: 0, width: 10, height: 500))
        #expect(drag.drop == nil)
        drag.setVisible(CGRect(x: 0, y: 0, width: 232, height: 500))
        #expect(drag.finish() == .before(.working))
        drag.setShown(shown)
        drag.setTop(.designs, 100)
        drag.update(.recents, at: CGPoint(x: 50, y: 110))
        drag.setShown([.needsYou, .working, .recents])
        #expect(drag.drop?.landing == .before(.working))
        drag.setTop(.working, nil)
        #expect(drag.drop == nil && drag.finish() == nil, "missing interior header during layout")
    }

    /// Every section folded on a tall iPad: letting go at the lower edge of the last header is already under it.
    @Test @MainActor func aShortListEndsAtItsLastRow() {
        let drag = SidebarSectionDrag()
        drag.setShown([.needsYou, .designs, .recents])
        for (section, top) in [(SidebarActivitySection.needsYou, 0.0), (.designs, 100), (.recents, 140)] { drag.setTop(section, top, height: 40) }
        let screen = CGRect(x: 0, y: 0, width: 300, height: 900)
        drag.setVisible(SidebarSectionDrag.onScreen(screen, of: 188))
        drag.update(.designs, at: CGPoint(x: 50, y: 176))
        #expect(drag.drop == SidebarSectionDrop(landing: .after(.recents), line: 188))
        #expect(SidebarSectionDrag.onScreen(screen.offsetBy(dx: 0, dy: 50), of: 4000) == screen.offsetBy(dx: 0, dy: 50), "a long one is all the screen")
    }

    /// What a held finger lifts: a movable header, not the rows under it or Needs you.
    @Test @MainActor func aHoldLiftsOnlyAMovableHeader() {
        let drag = SidebarSectionDrag()
        drag.setShown([.needsYou, .designs, .recents])
        for (section, top) in [(SidebarActivitySection.needsYou, 0.0), (.designs, 100), (.recents, 200)] { drag.setTop(section, top, height: 30) }
        #expect(drag.header(at: 10) == nil && drag.header(at: 99) == nil && drag.header(at: 130) == nil)
        #expect(drag.header(at: 100) == .designs && drag.header(at: 229) == .recents)
        drag.setTop(.recents, nil)
        #expect(drag.header(at: 210) == nil, "scrolled out of the list")
    }

    /// The pointer rests at the bottom edge while the list scrolls under it.
    @Test @MainActor func scrollingUnderAStillPointerMovesTheLanding() {
        let drag = drag()
        drag.setVisible(CGRect(x: 0, y: 0, width: 232, height: 200))
        drag.update(.designs, at: CGPoint(x: 50, y: 190))
        #expect(drag.revealing == .recents, "the next header off screen is brought in")
        drag.setVisible(CGRect(x: 0, y: 200, width: 232, height: 200))
        #expect(drag.pointer.y == 390 && drag.drop?.landing == .after(.recents))
        #expect(drag.revealing == nil)
    }
}
