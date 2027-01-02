import CoreGraphics
import Testing
@testable import ShepherdRemote

/// The iPad split view's shape: the sidebar slides over the thread only in a window taller than
/// it is wide; the side pane docks by the Mac's rule.
@Suite("Pad split layout")
struct PadSplitLayoutTests {
    @Test(arguments: [
        (CGSize(width: 1032, height: 1376), true),  // 13-inch iPad, portrait
        (CGSize(width: 1376, height: 1032), false), // 13-inch iPad, landscape
        (CGSize(width: 507, height: 1032), true),   // half of a landscape iPad in Split View
        (CGSize(width: 1032, height: 1032), false), // a square Stage Manager window
        (CGSize.zero, false),                       // before the first layout
    ])
    func theSidebarOverlaysOnlyATallWindow(window: CGSize, overlays: Bool) {
        #expect(PadSplitLayout.sidebarOverlays(window: window) == overlays)
    }

    @Test(arguments: [
        (CGFloat(951), CGFloat(300), false),  // iPhone Duo's inner display: the sidebar steps aside
        (CGFloat(875), CGFloat(300), false),  // the same, less its vertical bar column
        (CGFloat(1376), CGFloat(300), true),  // 13-inch iPad, landscape: both fit
        (CGFloat(1180), CGFloat(300), true),  // 11-inch iPad, landscape
        (CGFloat(1082), CGFloat(300), true),  // exactly 300 + 1 + 400 + 1 + 380
        (CGFloat(1081), CGFloat(300), false),
    ])
    func theSidebarStaysOnlyWhereThreadAndPaneKeepTheirMinimums(window: CGFloat, sidebar: CGFloat, fits: Bool) {
        #expect(PadSplitLayout.sidebarFitsBesidePane(window: window, sidebar: sidebar) == fits)
    }

    @Test func thePaneDocksAtHalfTheColumnWithinItsBounds() {
        // The Duo's inner display, sidebar hidden: thread and pane each about half.
        #expect(PadSplitLayout.pane(column: 951) == .beside(width: 475.5))
        // A 13-inch iPad beside its sidebar: half the detail.
        #expect(PadSplitLayout.pane(column: 1075) == .beside(width: 537.5))
        // Wider than 1200: capped at the default 600.
        #expect(PadSplitLayout.pane(column: 1600) == .beside(width: 600))
        // Just wide enough: the thread keeps 400, the pane its 380.
        #expect(PadSplitLayout.pane(column: 781) == .beside(width: 380))
        #expect(PadSplitLayout.pane(column: 800) == .beside(width: 399))
    }

    @Test func aColumnTooNarrowForBothGivesThePaneTheColumn() {
        #expect(PadSplitLayout.pane(column: 780) == .alone)
        #expect(PadSplitLayout.pane(column: 0) == .alone)
    }

    @Test(arguments: [
        (CGFloat(669), false),  // the Duo open and upright: the pane takes the column
        (CGFloat(780), false),
        (CGFloat(781), true),
        (CGFloat(875), true),   // held wide, less its vertical bar column
    ])
    func aFlatHingedDisplaySplitsAtItsMiddleOnlyWhereThePaneDocks(column: CGFloat, splits: Bool) {
        #expect(PadSplitLayout.splitsAtMiddle(column: column) == splits)
    }

    @Test func unfoldingMovesTheTopTabScreensIntoThePane() {
        // A diff over the changes: both are the Changes tab, and the stack empties.
        #expect(PadSplitLayout.unfold([.changes, .changes])! == (0, .changes))
        // A run over Automations: Automations stays, the pane opens on Subagents.
        #expect(PadSplitLayout.unfold([nil, .subagents])! == (1, .subagents))
        // Terminal pushed over Changes: the top one's tab opens.
        #expect(PadSplitLayout.unfold([.changes, .terminal])! == (0, .terminal))
    }

    @Test func unfoldingKeepsAStackWhoseTopIsNoTab() {
        #expect(PadSplitLayout.unfold([]) == nil)
        #expect(PadSplitLayout.unfold([nil]) == nil)
        #expect(PadSplitLayout.unfold([.changes, nil]) == nil)
    }

    @Test(arguments: [
        // translation, velocity, opening, takes
        (120.0, 0.0, true, true),
        (30, 0, true, false),
        (30, 800, true, true),
        (120, -800, true, false),
        (-120, 0, true, false),
        (-120, 0, false, true),
        (-30, -800, false, true),
        (-120, 800, false, false),
        (120, 0, false, false),
    ])
    func aSidebarSwipeTakesByDistanceOrFlick(translation: Double, velocity: Double, opening: Bool, takes: Bool) {
        #expect(PadSplitLayout.sidebarSwipeTakes(translation: translation, velocity: velocity, opening: opening) == takes)
    }

    @Test func onlyALeftwardDragStartsHidingTheSidebar() {
        #expect(PadSplitLayout.sidebarSwipeBegins(velocity: CGPoint(x: -400, y: 100)))
        #expect(!PadSplitLayout.sidebarSwipeBegins(velocity: CGPoint(x: -100, y: 400)), "a scroll of the list")
        #expect(!PadSplitLayout.sidebarSwipeBegins(velocity: CGPoint(x: 400, y: 0)))
    }

    @Test(arguments: [
        // shows, Duo inner display, thread width, placement
        (true, true, 855.0, ThreadDetailsPlacement.inspector),  // Duo open, sidebar hidden: wide enough to dock, never docked
        (true, true, 555, .inspector),                          // Duo open beside the sidebar: no pill either
        (true, true, 420, .inspector),                          // half open, or beside the side pane
        (true, false, 855, .dock),                              // a wide iPad
        (true, false, 840, .dock),
        (true, false, 700, .pill),                              // a narrower iPad, a phone, the Duo shut
        (false, true, 855, .hidden),
        (false, false, 1000, .hidden),
    ])
    func theDetailsCardKeepsOffTheOpenDuosThread(shows: Bool, inner: Bool, width: Double, placement: ThreadDetailsPlacement) {
        #expect(ThreadDetailsPlacement(shows: shows, innerDisplay: inner, width: width, dockWidth: 840) == placement)
    }

    @Test func onlyFileChangesMarkTheInspectorButton() {
        #expect(!ThreadDetailsPlacement.marksChanges(additions: 0, deletions: 0, changedFiles: 0), "incoming commits alone")
        #expect(ThreadDetailsPlacement.marksChanges(additions: 3, deletions: 0, changedFiles: 0))
        #expect(ThreadDetailsPlacement.marksChanges(additions: 0, deletions: 2, changedFiles: 0))
        #expect(ThreadDetailsPlacement.marksChanges(additions: 0, deletions: 0, changedFiles: 1), "uncommitted, no line counts")
    }
}
