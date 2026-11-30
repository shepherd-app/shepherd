import XCTest

/// The sidebar flows on the real person's shape (`sidebar-real`: two Macs, one named "Baily's MacBook Pro", seven Designs, a Project, three
/// Automations one of them running, a goal thread, long titles): the same taps as ThreadFlows' and NavigationFlows' sidebar flows, so a sidebar
/// that lists the counts and trims long names is held to zero shift, blink and blank too. Run: -f SidebarRealFlows/SidebarReal,
/// SidebarRealFlows/SidebarRepeatReal, SidebarRealFlows/LaunchThreadReal.
final class SidebarRealFlows: FlowCase {
    private var hideSidebar: FlowElement { .label("hide-sidebar", "Hide sidebar") }
    private var showSidebar: FlowElement { .label("show-sidebar", "Show sidebar") }

    func testLaunchThreadReal() {
        launch("sidebar-real", settle: 6)
    }

    func testSidebarReal() throws {
        launch("sidebar-real", settle: 5)
        let watched = [title, composer, send]
        // The card is up (landscape, the Duo's inner display): hide it, then show it. Away (portrait): show it, then hide it.
        let (first, second) = has(hideSidebar) ? (hideSidebar, showSidebar) : (showSidebar, hideSidebar)
        try XCTSkipUnless(has(first), "this pose has no sidebar")
        step("sidebar-real-\(first.name == "hide-sidebar" ? "hide" : "show")", watching: watched) { tap(first) }
        if has(second) { step("sidebar-real-\(second.name == "hide-sidebar" ? "hide" : "show")-again", watching: watched) { tap(second) } }
    }

    func testSidebarRepeatReal() throws {
        launch("sidebar-real", settle: 5)
        let (first, second) = has(hideSidebar) ? (hideSidebar, showSidebar) : (showSidebar, hideSidebar)
        try XCTSkipUnless(has(first), "this pose has no sidebar")
        for round in 1...4 {
            step("sidebar-real-\(first.name)-\(round)", settle: 1.3, watching: [title, composer, send]) { tap(first) }
            step("sidebar-real-\(second.name)-\(round)", settle: 1.3, watching: [title, composer, send]) { tap(second) }
        }
    }
}
