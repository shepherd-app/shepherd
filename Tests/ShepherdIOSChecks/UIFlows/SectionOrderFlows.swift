import XCTest

/// The sidebar's sections reordered with real touches (SectionOrder boards) on every touch layout: a header held and dragged, held and let
/// go for its menu, and an order from an earlier launch or build. Needs you stays first through all of it.
/// Run: -c iphone,duo-open,duo-closed,ipad-landscape -f SectionOrderFlows/SectionDrag,SectionOrderFlows/SectionMenu,
/// SectionOrderFlows/SectionRestored; and -c duo-open -f SectionOrderFlows/SectionPoses.
final class SectionOrderFlows: FlowCase {
    private static let titles = ["Needs you", "Designs", "Loops", "Projects", "Orchestrators", "Groups", "Working", "Done", "Pinned", "Recents"]

    private func header(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND (label CONTAINS ', expanded' OR label CONTAINS ', collapsed')", "\(title), ")).firstMatch
    }

    /// The sections on screen, from the top.
    private var shown: [String] {
        Self.titles.map { ($0, header($0)) }.filter { $0.1.exists && $0.1.frame.height > 0 }.sorted { $0.1.frame.minY < $1.1.frame.minY }.map(\.0)
    }

    private func open(order: String? = nil) {
        if let order { app.launchEnvironment["FIXTURE_SECTION_ORDER"] = order }
        launch("sidebar-real-home", watching: [])
        let show = app.buttons["Show sidebar"].firstMatch
        if show.exists && show.isHittable { show.tap() }
        XCTAssertTrue(header("Needs you").waitForExistence(timeout: 10))
        // Folded, every header is on screen at once.
        for title in Self.titles.dropFirst() {
            let header = header(title)
            if header.exists, header.label.contains(", expanded") { header.tap() }
        }
        Thread.sleep(forTimeInterval: 1)
    }

    /// The headers on screen are in `order`. The list is lazy and a Duo is short, so the last ones may not be built; the first five are.
    private func assertShown(_ order: [String], _ message: String, line: UInt = #line) {
        let now = shown
        XCTAssertGreaterThanOrEqual(now.count, min(5, order.count), message, line: line)
        let both = min(now.count, order.count)
        XCTAssertEqual(Array(now.prefix(both)), Array(order.prefix(both)), message, line: line)
    }

    /// Beside the recording, in the run's folder.
    private func picture(_ name: String) {
        try? app.screenshot().pngRepresentation.write(to: out.appendingPathComponent("\(name).png"))
    }

    private func drag(_ title: String, to end: XCUICoordinate) {
        header(title).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            .press(forDuration: 0.8, thenDragTo: end, withVelocity: 300, thenHoldForDuration: 0.4)
    }

    private func over(_ title: String, _ dy: CGFloat) -> XCUICoordinate {
        header(title).coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: dy))
    }

    func testSectionDrag() {
        open()
        let before = shown
        picture("order-standard")
        XCTAssertEqual(before, ["Needs you", "Designs", "Loops", "Projects", "Working", "Done", "Recents"].filter(before.contains))
        XCTAssertGreaterThan(before.count, 4)
        step("scroll-drag-loops", watching: []) { drag("Loops", to: over("Designs", 0.1)) }
        XCTAssertEqual(Array(shown.prefix(3)), ["Needs you", "Loops", "Designs"])
        XCTAssertTrue(header("Loops").label.contains(", collapsed"), "a drag folds nothing")
        step("scroll-drag-above-needs-you", watching: []) { drag("Recents", to: over("Needs you", 0.1)) }
        XCTAssertEqual(Array(shown.prefix(3)), ["Needs you", "Recents", "Loops"], "as high as a section goes")
        let custom = shown
        picture("order-custom")
        step("scroll-drag-needs-you", watching: []) { drag("Needs you", to: over("Designs", 0.9)) }
        assertShown(custom, "Needs you doesn't move")
        if app.buttons["Hide sidebar"].firstMatch.exists {
            step("scroll-drag-away", watching: []) {
                drag("Recents", to: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
            }
            assertShown(custom, "let go off the sidebar, nothing changes")
        }
        // Recents moved to the top, so Done is last. On a short Duo the lazy stack may end
        // at Working until we scroll; dropping there must not skip the unseen Done.
        if !header("Done").exists || !header("Done").isHittable {
            step("scroll-reveal-done", watching: []) {
                over("Projects", 0.5).press(forDuration: 0.05, thenDragTo: over("Recents", 0.5))
            }
        }
        XCTAssertTrue(header("Done").isHittable)
        step("scroll-drag-to-end", watching: []) { drag("Loops", to: over("Done", 0.95)) }
        XCTAssertEqual(shown.last, "Loops")
        let last = shown
        open(order: "keep")
        assertShown(last, "a relaunch keeps the order")
    }

    func testSectionMenu() {
        open()
        let before = shown
        func choose(_ item: String, on title: String) {
            header(title).press(forDuration: 1)
            let button = app.buttons[item].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 5), "\(title)'s menu has \(item)")
            button.tap()
            Thread.sleep(forTimeInterval: 1.5)
        }
        header("Designs").press(forDuration: 1)
        XCTAssertTrue(app.buttons["Move Down"].firstMatch.waitForExistence(timeout: 5))
        picture("order-menu")
        for off in ["Move to Top", "Move Up", "Reset Section Order"] { XCTAssertFalse(app.buttons[off].firstMatch.isEnabled, "\(off) is off") }
        step("scroll-menu-move-down", watching: []) { app.buttons["Move Down"].firstMatch.tap() }
        XCTAssertEqual(Array(shown.prefix(3)), ["Needs you", before[2], "Designs"])
        step("scroll-menu-move-top", watching: []) { choose("Move to Top", on: before.last!) }
        XCTAssertEqual(Array(shown.prefix(2)), ["Needs you", before.last!])
        step("scroll-menu-reset", watching: []) { choose("Reset Section Order", on: "Designs") }
        assertShown(before, "Reset puts the standard order back")
        header("Needs you").press(forDuration: 1)
        XCTAssertFalse(app.buttons["Move Down"].firstMatch.waitForExistence(timeout: 2), "Needs you has no menu to move it")
    }

    /// An order from another build: Needs you in it, a section this one doesn't have, and most missing.
    func testSectionRestored() {
        open(order: "recents,needsYou,later,designs,working")
        XCTAssertEqual(Array(shown.prefix(4)), ["Needs you", "Recents", "Designs", "Loops"], "sections it doesn't name follow their standard neighbors")
    }

    /// One order for both of the Duo's displays.
    func testSectionPoses() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "duo", "only the Duo has two displays")
        open()
        step("scroll-drag-loops", watching: []) { drag("Loops", to: over("Designs", 0.1)) }
        let custom = shown
        XCTAssertEqual(Array(custom.prefix(3)), ["Needs you", "Loops", "Designs"])
        for pose in environment["FLOW_POSE"] == "closed" ? ["open", "closed"] : ["closed", "open"] {
            step("scroll-pose-\(pose)", settle: 3, watching: []) { setPose(pose) }
            XCTAssertTrue(header("Needs you").waitForExistence(timeout: 10))
            assertShown(custom, "the \(pose) display has the same order")
        }
    }
}
