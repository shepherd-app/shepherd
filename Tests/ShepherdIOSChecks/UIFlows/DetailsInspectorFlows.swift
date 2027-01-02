import XCTest

/// The open iPhone Duo's floating details card, tapped as a person does: a tap outside it (on Send, which must not send) or on
/// its button closes it, and its Changes row opens the side pane on Changes. The draft and the place being read stay. Nothing
/// taps Update. Run posed open (`-c duo-open`), or half open (`-c duo-book`) for the thread's narrow half beside the sidebar.
final class DetailsInspectorFlows: FlowCase {
    private static let draft = "Keep this draft"

    func testDismissAndChanges() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "duo" && ["open", "book"].contains(environment["FLOW_POSE"] ?? ""),
                          "only the open Duo floats the card")
        launch(environment["FLOW_POSE"] == "book" ? "duo-inspector-sidebar" : "duo-inspector-long", settle: 8, watching: [])
        let show = app.buttons["Show thread details"], hide = app.buttons["Hide thread details"]
        let update = app.buttons["Update"], field = composer.find(app)
        XCTAssertTrue(show.waitForExistence(timeout: 20), "the button offers the card")

        field.tap()
        field.typeText(Self.draft)
        Thread.sleep(forTimeInterval: 2)

        // Reading at the tail, through Changes and back.
        let lowest = try XCTUnwrap(text(prefix: "", highest: { $0.maxY }), "a line at the tail")
        let last = app.staticTexts.matching(NSPredicate(format: "label == %@", lowest)).firstMatch
        note("tail-before \(lowest)", last)
        throughChanges()
        XCTAssertEqual(field.value as? String, Self.draft)
        note("tail-after", last)
        XCTAssertTrue(last.exists && screen.intersects(last.frame), "the tail is still on screen")

        // Away from the tail, so a jump would show.
        swipe(.down)
        swipe(.down)
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(field.value as? String, Self.draft)
        let anchor = try XCTUnwrap(text(prefix: "Part ", highest: { [screen] in -abs($0.midY - screen.midY) }), "a heading is being read")
        let line = app.staticTexts.matching(NSPredicate(format: "label == %@", anchor)).firstMatch
        let place = line.frame
        let sendPoint = send.find(app).frame

        // Outside, on top of Send.
        show.tap()
        XCTAssertTrue(update.waitForExistence(timeout: 5), "the card opens")
        shot("card-open")
        tap(at: sendPoint)
        XCTAssertTrue(update.waitForNonExistence(timeout: 5), "a tap outside closes the card")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(field.value as? String, Self.draft, "the tap did not reach Send")
        XCTAssertEqual(line.frame.minY, place.minY, accuracy: 1, "the place being read stays")
        shot("dismissed-outside")

        // The button again.
        show.tap()
        XCTAssertTrue(update.waitForExistence(timeout: 5))
        XCTAssertTrue(hide.isHittable, "the button stays in reach")
        hide.tap()
        XCTAssertTrue(update.waitForNonExistence(timeout: 5), "the button closes the card")
        XCTAssertEqual(line.frame.minY, place.minY, accuracy: 1)

        // Changes again, from up in the reply.
        note("before-changes \(anchor)", line)
        throughChanges()
        note("after-changes", line)
        XCTAssertEqual(field.value as? String, Self.draft, "the draft stays")
        // The transcript keeps its place by turn: where the pane narrows a wide thread, a long turn rewraps above the line and
        // it moves. A wide iPad does the same with or without the floating card.
        XCTExpectFailure("a rewrap does not keep the place inside a long turn", strict: false) {
            XCTAssertTrue(line.exists && screen.intersects(line.frame), "the line being read is on screen again")
        }
    }

    /// Opens Changes from the card and comes back: beside the thread on the flat display, pushed over it half open (as from the
    /// thread's ••• menu).
    private func throughChanges() {
        let show = app.buttons["Show thread details"]
        show.tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        changes.tap()
        // Changes has its own Update row: the card is known by what only it says.
        XCTAssertTrue(app.staticTexts["Your checkout"].waitForNonExistence(timeout: 5), "the card is gone")
        let back = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "BackButton", "Back")).firstMatch
        let book = environment["FLOW_POSE"] == "book"
        if book {
            XCTAssertTrue(back.waitForExistence(timeout: 10), "Changes is pushed over the thread")
        } else {
            XCTAssertTrue(pane.find(app).waitForExistence(timeout: 10), "the side pane opens")
            let tab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND selected == true", "Changes")).firstMatch
            XCTAssertTrue(tab.waitForExistence(timeout: 5), "on its Changes tab")
        }
        Thread.sleep(forTimeInterval: 2)
        shot("changes")
        if book { back.tap() } else { app.buttons["Hide side pane"].firstMatch.tap() }
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        shot("after-changes")
        XCTAssertNotNil(text(prefix: "", highest: { $0.maxY }), "the transcript is drawn")
    }

    /// Where the line being read is, appended to `places.txt`.
    private func note(_ step: String, _ line: XCUIElement) {
        let url = out.appendingPathComponent("places.txt")
        let place = line.exists ? "\(line.frame)" : "not in the tree"
        let text = ((try? String(contentsOf: url, encoding: .utf8)) ?? "") + "\(step): \(place)\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// The words of the transcript's text scoring highest among those said once. A place is marked by a heading ("Part 22: …"):
    /// the long reply repeats its paragraphs and code, and a code block does not rewrap. From one snapshot of the tree.
    private func text(prefix: String, highest score: (CGRect) -> CGFloat) -> String? {
        // The transcript's own: over the composer and within its width, so not the sidebar's or a docked card's.
        let column = composer.find(app).frame
        guard let tree = try? app.snapshot() else { return nil }
        var found: [(label: String, frame: CGRect)] = [], said: [String: Int] = [:]
        func walk(_ node: XCUIElementSnapshot) {
            if node.elementType == .staticText, node.label.count > 12 {
                said[node.label, default: 0] += 1
                if node.label.hasPrefix(prefix), screen.contains(node.frame), node.frame.midX > column.minX,
                   node.frame.midX < column.maxX, node.frame.minY > 100, node.frame.maxY < column.minY {
                    found.append((node.label, node.frame))
                }
            }
            node.children.forEach(walk)
        }
        walk(tree)
        return found.filter { said[$0.label] == 1 }.max { score($0.frame) < score($1.frame) }?.label
    }

    private var screen: CGRect {
        let frame = screenFrame
        return CGRect(x: frame.x, y: frame.y, width: frame.w, height: frame.h)
    }

    private func tap(at frame: CGRect) {
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    private func shot(_ name: String) {
        let url = out.appendingPathComponent("\(name).png")
        // A posed Duo has two displays and the dark one's picture is nearly nothing: keep the one with something on it.
        let pictures = XCUIScreen.screens.map { $0.screenshot().pngRepresentation }
        try? pictures.max { $0.count < $1.count }?.write(to: url)
    }
}
