import XCTest

/// Home's thread rows swiped with real touches, on the iPhone and the closed Duo (rows boards): left uncovers Mute and Delete,
/// Delete asks first, a long swipe does nothing more, right uncovers Pin or Unpin, and what has nothing to uncover does not move:
/// a section's header, an edge without actions, and any row at an accessibility text size.
/// Run: -c iphone,duo-closed -f RowSwipeFlows/RowSwipes,RowSwipeFlows/RowSwipesPinOnly,RowSwipeFlows/RowSwipesLargeText.
final class RowSwipeFlows: FlowCase {
    private var row: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fix remote subagent deletion")).firstMatch
    }

    private func requirePhoneRows() throws {
        let device = environment["FLOW_DEVICE"] ?? "iphone"
        try XCTSkipUnless(device == "iphone" || (device == "duo" && environment["FLOW_POSE"] == "closed"),
                          "only the iPhone's and the closed Duo's rows swipe")
    }

    /// Home is lazy and longer than a screen, and pinning moves the row to another section: scrolls until a touch can reach it.
    private func revealRow() {
        _ = row.waitForExistence(timeout: 5)
        for _ in 0..<8 where !rowIsReachable { app.swipeUp() }
        for _ in 0..<8 where !rowIsReachable { app.swipeDown() }
        XCTAssertTrue(rowIsReachable, "the finished thread's row is not on Home")
    }

    /// A row behind the pinned footer still counts as hittable, but the footer takes its touches.
    private var rowIsReachable: Bool {
        guard row.exists, row.isHittable else { return false }
        let footer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fleet")).firstMatch
        return !footer.exists || row.frame.maxY <= footer.frame.minY
    }

    /// A drag up or down that starts on the row.
    private func dragRow(by dy: CGFloat) {
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
    }

    /// A drag most of the row's width and beyond, as a full swipe is made.
    private func swipeFarLeft() {
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let end = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 2, dy: row.frame.midY))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// The system can leave a swiped element out of place and disabled with nothing uncovered: it has to be back where it was.
    /// Nothing takes such a swipe, so it ends as the button's own tap: the row opens its thread, and the header folds its section.
    private func assertStays(_ element: XCUIElement, _ what: String, _ swipe: () -> Void) {
        let rest = element.frame
        swipe()
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Back'")).firstMatch
        if back.waitForExistence(timeout: 2) { back.tap() }
        XCTAssertTrue(element.waitForExistence(timeout: 5), "\(what) is still on Home")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(element.frame.minX, rest.minX, accuracy: 0.5, "\(what) does not move")
        XCTAssertEqual(element.frame.width, rest.width, accuracy: 0.5, "\(what) does not move")
        XCTAssertTrue(element.isEnabled, "\(what) still takes touches")
    }

    private func assertMenuOpens() {
        revealRow()
        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 5), "a long press opens the row's menu")
    }

    func testRowSwipes() throws {
        try requirePhoneRows()
        launch("home", watching: [])
        revealRow()
        // Home can already be at one end, so either direction may be the one that moves.
        let top = row.frame.minY
        step("scroll-row-drag-up", watching: []) { dragRow(by: -120) }
        if row.exists && abs(row.frame.minY - top) < 20 {
            step("scroll-row-drag-down", watching: []) { dragRow(by: 120) }
        }
        XCTAssertTrue(!row.exists || abs(row.frame.minY - top) >= 20, "a drag that starts on a row scrolls Home")
        revealRow()
        let header = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Done, ")).firstMatch
        for _ in 0..<4 where !header.isHittable { dragRow(by: 120) }
        assertStays(header, "a section's header swiped left") { header.swipeLeft() }
        assertStays(header, "a section's header swiped right") { header.swipeRight() }
        revealRow()
        let delete = app.buttons["Delete"]
        let cancel = app.buttons["Cancel"]

        step("scroll-row-swipe-left", watching: []) { row.swipeLeft() }
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "a swipe left uncovers Delete")
        XCTAssertTrue(app.buttons["Mute"].exists, "and Mute")
        step("scroll-row-delete", watching: []) { delete.tap() }
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Delete opens its confirmation")
        step("scroll-row-delete-cancel", watching: []) { cancel.tap() }
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Cancel keeps the thread")

        step("scroll-row-swipe-far", watching: []) { swipeFarLeft() }
        XCTAssertFalse(cancel.waitForExistence(timeout: 2), "a long swipe deletes nothing and opens nothing")
        XCTAssertTrue(delete.exists, "it only leaves the actions showing")
        step("scroll-row-swipe-close", watching: []) { row.swipeRight() }

        let pin = app.buttons["Pin"], unpin = app.buttons["Unpin"]
        // The swipe that closes the row can carry on and uncover Pin, which leaves this one nothing to move.
        if !pin.exists && !unpin.exists {
            step("scroll-row-swipe-right", watching: []) { row.swipeRight() }
        }
        // A run that stopped part way leaves the thread pinned on this simulator.
        if unpin.waitForExistence(timeout: 2) {
            unpin.tap()
            revealRow()
            row.swipeRight()
        }
        XCTAssertTrue(pin.waitForExistence(timeout: 5), "a swipe right uncovers Pin")
        step("scroll-row-pin", watching: []) { pin.tap() }
        revealRow()
        step("scroll-row-swipe-pinned", watching: []) { row.swipeRight() }
        XCTAssertTrue(unpin.waitForExistence(timeout: 5), "a pinned thread's swipe says Unpin")
        step("scroll-row-unpin", watching: []) { unpin.tap() }
    }

    /// Hosts that take neither Mute nor Delete, as while they are offline.
    func testRowSwipesPinOnly() throws {
        try requirePhoneRows()
        launch("home-pin-only", watching: [])
        revealRow()
        assertStays(row, "a row with nothing on its right") { row.swipeLeft() }
        assertMenuOpens()
    }

    func testRowSwipesLargeText() throws {
        try requirePhoneRows()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        launch("home", watching: [])
        revealRow()
        assertStays(row, "a row swiped left at an accessibility text size") { row.swipeLeft() }
        XCTAssertFalse(app.buttons["Delete"].exists, "and uncovers nothing")
        revealRow()
        assertStays(row, "a row swiped right at an accessibility text size") { row.swipeRight() }
        XCTAssertFalse(app.buttons["Pin"].exists, "and uncovers nothing")
        assertMenuOpens()
    }
}
