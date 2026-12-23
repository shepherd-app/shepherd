import XCTest

/// The suggested prompt in the empty composer (SuggestBPhone, SuggestBPad), with real taps on the fixture app.
final class SuggestionFlows: FlowCase {
    private let words = "Start on slash commands"
    private var use: FlowElement { .label("use", "Use suggestion: Start on slash commands") }

    func testUseFillsTheFieldAndClearingItOffersItAgain() throws {
        launch("thread-suggestion", settle: 5, watching: [composer])
        XCTAssertTrue(has(use), "Use is on screen and can be tapped")
        step("use", settle: 2, watching: [composer]) { tap(use) }
        let field = app.textViews["Message to agent"].firstMatch
        XCTAssertEqual(field.value as? String, words)
        XCTAssertFalse(has(use), "a filled field offers nothing")
        XCTAssertTrue(app.buttons["Send"].firstMatch.isEnabled)

        // After the words, where a person taps to go on: `tap()` aims at the field's first letter.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        field.typeText("Z")
        XCTAssertEqual(field.value as? String, words + "Z")
        clear(field, words.count + 1)
        XCTAssertTrue(has(use), "an empty field offers it again")
        field.typeText("Something else")
        XCTAssertEqual(field.value as? String, "Something else")
        XCTAssertFalse(has(use))
        // The device keeps a thread's draft for the next run.
        clear(field, "Something else".count)
        XCTAssertTrue(has(use))
    }

    /// Settings, Models ▸ Suggested prompts, off and on again: the open thread stops offering one and starts again. The phone's tabs
    /// lead from one to the other.
    func testTheSwitchTakesItOutOfAnOpenThread() throws {
        launch("settings-suggestions", settle: 5, watching: [])
        let toggle = FlowElement(name: "switch") { $0.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)",
            "Suggested prompts", XCUIElement.ElementType.switch.rawValue, XCUIElement.ElementType.button.rawValue)).firstMatch }
        XCTAssertTrue(has(toggle))
        func open(_ tab: String) throws {
            let button = app.tabBars.buttons[tab].firstMatch
            try XCTSkipUnless(button.waitForExistence(timeout: 3), "this layout has no tab bar")
            button.tap()
        }
        try open("Home")
        let row = FlowElement(name: "thread-row") { $0.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", self.threadTitle)).firstMatch }
        XCTAssertTrue(has(row))
        tap(row)
        XCTAssertTrue(has(use), "on, the thread offers one")
        // The thread covers the tab bar: back out, switch it off, and look again.
        for (on, offered) in [("off", false), ("on", true)] {
            app.navigationBars.buttons.firstMatch.exists ? app.navigationBars.buttons.firstMatch.tap() : app.buttons["Back"].firstMatch.tap()
            try open("Settings")
            XCTAssertTrue(has(toggle), "Settings keeps its page")
            tap(toggle)
            try open("Home")
            XCTAssertTrue(has(row))
            tap(row)
            XCTAssertTrue(has(composer))
            XCTAssertEqual(has(use), offered, "after turning it \(on)")
        }
    }

    private func clear(_ field: XCUIElement, _ count: Int) {
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count))
    }
}
