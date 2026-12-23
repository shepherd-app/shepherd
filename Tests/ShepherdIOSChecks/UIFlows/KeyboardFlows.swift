import XCTest

/// Single-key list navigation on iPad (`SidebarContent`): a row tap engages the list, plain
/// keys move the cursor without opening, Return opens the cursor thread, and while the composer
/// holds focus the same keys type (focus moving to the composer resigns the list container, so
/// the two never hold the keyboard at once). Esc cannot be delivered by XCUITest (see
/// ThreadInteractionFlows.testFindInThread), so engage/disengage by Esc is covered by the
/// classifier tests, not here.
final class KeyboardFlows: FlowCase {
    let otherTitle = "Plan shepherd extensions"

    /// A button in a scroll view (the sidebar) whose label starts with `title`.
    func row(_ title: String) -> FlowElement {
        FlowElement(name: "row-\(title)") { app in
            app.scrollViews.descendants(matching: .button).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
    }

    // Both names also exist as static text inside the two-line sidebar buttons.
    // Only a heading in the detail pane proves which thread Return opened.
    func showsDetailHeading(_ title: String, timeout: TimeInterval) -> Bool {
        let edge = row(otherTitle).find(app).frame.maxX
        let matches = app.staticTexts.matching(NSPredicate(format: "label == %@", title))
        let visible = NSPredicate { _, _ in
            matches.allElementsBoundByIndex.contains { $0.exists && $0.frame.minX > edge && $0.isHittable }
        }
        // Check the current frame before XCTest schedules its first poll. On a busy simulator
        // the initial polling delay plus the accessibility queries can consume the entire wait.
        if visible.evaluate(with: app) { return true }
        let expectation = XCTNSPredicateExpectation(predicate: visible, object: app)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
    /// The thread below the other in the fixture sidebar (Working, then Done), which j reaches.
    var nextTitle: String { "Fix remote subagent deletion" }

    /// Every sidebar thread row currently marked selected (the open thread's row is selected by
    /// the derivation; the list cursor adds a second).
    private func selectedThreadRows() -> [XCUIElement] {
        app.scrollViews.descendants(matching: .button)
            .matching(NSPredicate(format: "isSelected == true"))
            .allElementsBoundByIndex.filter { $0.exists }
    }

    func testPadListKeys() {
        launch("flow-send", settle: 6)
        let openRow = row(threadTitle)
        let otherRow = row(otherTitle)

        // The gate first, on the launch thread: with the composer focused, plain keys type.
        step("focus-composer", watching: [title, composer]) { tap(composer) }
        step("type-jk", watching: [title, composer]) { composer.find(app).typeText("jk") }
        // HID-synthesized typing can repeat into this custom composer ("jkjk"); the gate proof
        // is that the keys landed in the composer at all, not how many times.
        let typed = composer.find(app).value as? String ?? ""
        XCTAssertTrue(typed.contains("jk"), "plain keys type while the composer holds focus (composer: \(typed))")

        // Engage the list by tapping the other thread (it opens, and its row takes the cursor).
        // Opening focuses the thread's composer, as a touch app should, so the list engagement
        // hands the keyboard back — tapping the already-open row again engages the list itself.
        step("tap-other", watching: [title, openRow, otherRow]) { tap(otherRow) }
        XCTAssertTrue(showsDetailHeading(otherTitle, timeout: 5), "the tapped thread opened")
        step("tap-other-again", watching: [title, openRow, otherRow]) { tap(otherRow) }

        // j draws a second selected row (the cursor) without opening it; Return opens it. No
        // sacrificial key first: with no text field focused there is no on-screen keyboard to
        // send away, and in the simulator that key resigns the container's focus.
        step("move-j", watching: [title, openRow, otherRow]) { app.typeKey("j", modifierFlags: []) }
        XCTAssertEqual(selectedThreadRows().count, 2, "j drew the cursor on a second row")
        XCTAssertTrue(showsDetailHeading(otherTitle, timeout: 2), "j moved the cursor without opening it")
        step("open-return", watching: [title, openRow, otherRow]) { app.typeKey("\n", modifierFlags: []) }
        XCTAssertTrue(showsDetailHeading(nextTitle, timeout: 5), "Return opened the cursor thread")
        XCTAssertFalse(showsDetailHeading(otherTitle, timeout: 2), "the previous thread is no longer open")

        // Discoverability, exercised as XCUITest allows: this XCTest rejects a lone-Command
        // key press ("Input key '' is an empty string"), so the hold-⌘ overlay itself cannot be
        // summoned from here; ⌘K opens the palette that lists the same commands with their
        // chords, screenshotted as evidence. The overlay proper is drawn by the system from
        // these same SwiftUI commands.
        step("command-palette", settle: 2, watching: [title]) {
            app.typeKey("k", modifierFlags: .command)
            Thread.sleep(forTimeInterval: 1.2)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        step("close-palette", watching: [title]) { tap(FlowElement.label("close-palette", "Close")) }
    }

    /// The list scrolls with the cursor: more threads than the sidebar holds, walked past its last visible row.
    func testPadListKeysScrollToTheCursor() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "ipad", "the list keys are the iPad sidebar's")
        let rows = app.scrollViews.descendants(matching: .button).matching(NSPredicate(format: "label BEGINSWITH %@", "Pinned thread"))
        let first = FlowElement(name: "first-pinned") { _ in rows.firstMatch }
        launch("sidebar-many", settle: 6, watching: [first])
        // The first tap opens the thread and its composer takes the keyboard; the second engages the list on the row.
        step("tap-first", watching: [first]) { tap(first) }
        let opened = rows.firstMatch.label
        step("tap-first-again", watching: [first]) { tap(first) }
        // A "scroll" name tells the analyzer the list is meant to move.
        step("scroll-cursor", watching: []) {
            for _ in 0..<35 { app.typeKey("j", modifierFlags: []) }
        }
        XCTAssertTrue(selectedThreadRows().contains { $0.label != opened && $0.isHittable }, "the cursor's row is on screen")
    }

    /// The thread walked away from stays mounted behind the next one: it gives up the keyboard, so what is typed and ↩
    /// pressed after the walk never reach its agent.
    func testPadHiddenThreadSendsNothing() {
        launch("flow-send", settle: 6)
        let watched = [title, composer]
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "first line")).firstMatch
        let leaked = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "qz")).firstMatch
        step("focus-composer", watching: watched) { tap(composer) }
        // The first hardware key only sends the simulator's on-screen keyboard away (testFindInThread).
        step("hardware-keyboard", watching: watched) { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        step("send", settle: 6, watching: watched) {
            composer.find(app).typeText("first line")
            app.typeKey("\n", modifierFlags: [])
        }
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "↩ sends from the thread shown")
        step("next-thread", settle: 3, watching: watched) {
            app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [.command, .control])
        }
        XCTAssertFalse(showsDetailHeading(threadTitle, timeout: 2), "the walk left the thread")
        step("type-return", settle: 3, watching: watched) {
            for key in ["q", "z", "\n"] { app.typeKey(key, modifierFlags: []) }
        }
        step("previous-thread", settle: 3, watching: watched) {
            app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [.command, .control])
        }
        XCTAssertTrue(showsDetailHeading(threadTitle, timeout: 5), "back on the first thread")
        XCTAssertFalse(leaked.exists, "nothing was sent or queued to the hidden thread")
        let draft = composer.find(app).value as? String ?? ""
        XCTAssertFalse(draft.localizedCaseInsensitiveContains("q"), "nothing was typed into it (draft: \(draft))")
    }

    /// In a window too narrow for both, the side pane covers the thread: the composer under it gives up the keyboard, so
    /// nothing typed for the terminal reaches it, and ⌘/, ↩ and ⌘↩ send nothing.
    func testPadCoveredComposerSendsNothing() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "ipad", "a framed window is the iPad's")
        app.launchEnvironment["FIXTURE_FRAME_WIDTH"] = "700"
        launch("flow-send", settle: 6)
        let watched = [composer]
        let leaked = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "qz")).firstMatch
        step("focus-composer", watching: watched) { tap(composer) }
        // The first hardware key only sends the simulator's on-screen keyboard away (testFindInThread).
        step("hardware-keyboard", watching: watched) { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        step("draft", watching: watched) { composer.find(app).typeText("qz") }
        let draft = composer.find(app).value as? String ?? ""
        XCTAssertTrue(draft.contains("qz"), "the draft is in the composer (\(draft))")

        step("open-terminal", settle: 3, watching: [pane]) { app.typeKey("j", modifierFlags: .command) }
        XCTAssertTrue(pane.find(app).waitForExistence(timeout: 5), "⌘J opened the terminal")
        XCTAssertGreaterThan(pane.find(app).frame.width, 600, "the pane covers the thread")
        step("type-return", settle: 3, watching: [pane]) {
            for key in ["x", "\n"] { app.typeKey(key, modifierFlags: []) }
            app.typeKey("\n", modifierFlags: .command)
        }
        step("focus-composer-command", settle: 3, watching: [pane]) {
            app.typeKey("/", modifierFlags: .command)
            for key in ["x", "\n"] { app.typeKey(key, modifierFlags: []) }
        }

        step("close-terminal", settle: 3, watching: watched) { app.typeKey("j", modifierFlags: .command) }
        XCTAssertTrue(composer.find(app).waitForExistence(timeout: 5), "the thread is back")
        XCTAssertFalse(leaked.exists, "nothing was sent or queued from the covered composer")
        XCTAssertEqual(composer.find(app).value as? String, draft, "nothing was typed into it")
    }

    /// The Project task list (`ProjectTaskList`, the `project-tasks` fixture screen): a row tap
    /// opens the task and remembers the cursor; Back re-engages the list on it, j moves, and
    /// Return opens the next task.
    func testProjectTaskListKeys() {
        launch("project-tasks", settle: 6)
        let first = row("Choose the release target")
        let second = row("Build the adaptive layout")
        let firstHeading = FlowElement.topmost("task-title", type: .staticText, label: "Choose the release target")
        let secondHeading = FlowElement.topmost("next-title", type: .staticText, label: "Build the adaptive layout")
        step("tap-first", watching: [first, second]) { tap(first) }
        XCTAssertTrue(firstHeading.find(app).waitForExistence(timeout: 5), "the tapped task opened")
        step("back", watching: [first, second]) { app.navigationBars.firstMatch.buttons.firstMatch.tap() }
        XCTAssertTrue(first.find(app).waitForExistence(timeout: 5), "back on the task list")
        step("move-j", watching: [first, second]) { app.typeKey("j", modifierFlags: []) }
        step("open-return", watching: [first, second]) { app.typeKey("\n", modifierFlags: []) }
        XCTAssertTrue(secondHeading.find(app).waitForExistence(timeout: 5), "Return opened the next task")
    }
}
