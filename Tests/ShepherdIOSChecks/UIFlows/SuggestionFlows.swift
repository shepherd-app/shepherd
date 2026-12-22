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

    private func clear(_ field: XCUIElement, _ count: Int) {
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count))
    }
}
