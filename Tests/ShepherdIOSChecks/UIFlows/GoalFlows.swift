import XCTest

/// The goal chip above the composer (GoalChip board), with real taps on the fixture app: the chip opens the goal's panel, the
/// panel offers its state's controls, and a control reaches the host. The still fixture host refuses every goal request, so the press
/// shows its refusal: proof the tap went out, not that a goal changed.
final class GoalFlows: FlowCase {
    override func setUp() {
        super.setUp()
        // The fixture host refuses a goal control rather than ending the app (FixtureHost.mutation).
        app.launchEnvironment["FIXTURE_FLOWS"] = "1"
    }

    private func chip(_ state: String) -> FlowElement {
        FlowElement(name: "goal-chip") { $0.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Goal, \(state)")).firstMatch }
    }

    private func expectButtons(_ labels: [String], absent: [String] = []) {
        for label in labels { XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 5), "\(label) is in the goal panel") }
        for label in absent { XCTAssertFalse(app.buttons[label].exists, "\(label) is not offered") }
    }

    func testRestingChipOpensItsPanelAndWakeNowReachesTheHost() throws {
        launch("thread-goal-resting", settle: 5, watching: [composer])
        let resting = chip("Resting")
        XCTAssertTrue(has(resting), "the resting chip is on screen and can be tapped")
        step("open-panel", settle: 2, watching: [composer]) { tap(resting) }
        XCTAssertTrue(app.staticTexts["Waiting for CI on #482"].waitForExistence(timeout: 5), "the panel says what it waits for")
        expectButtons(["Pause", "Turn off", "Wake now"], absent: ["Resume"])
        step("wake-now", settle: 2, watching: [composer]) { tap(.label("wake-now", "Wake now")) }
        let refused = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "changes nothing")).firstMatch
        XCTAssertTrue(refused.waitForExistence(timeout: 5), "Wake now sent a goal request to the host")
    }

    func testGoalProgressSurvivesWake() throws {
        launch("flow-goal-wake", watching: [composer])
        let progress = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "All five ledger tests passed locally")).firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        step("open-panel", watching: [composer]) { tap(chip("Resting")) }
        step("wake-now", watching: [composer]) { tap(.label("wake-now", "Wake now")) }
        // Wake now leaves the panel open over the chip and the end of the transcript: a tap outside closes it.
        XCTAssertTrue(chip("Working").find(app).waitForExistence(timeout: 5), "the goal is working again")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        XCTAssertTrue(app.buttons["Pause"].waitForNonExistence(timeout: 5), "the panel closed")
        XCTAssertTrue(has(chip("Working")))
        XCTAssertTrue(progress.isHittable, "the progress is still in view")
        XCTAssertFalse(app.buttons["Jump to latest"].exists)
    }

    func testNeedsYouChipOffersResumeAndTurnOff() throws {
        launch("thread-goal-needs-you", settle: 5, watching: [composer])
        let needsYou = chip("Needs you")
        XCTAssertTrue(has(needsYou))
        step("open-panel", settle: 2, watching: [composer]) { tap(needsYou) }
        expectButtons(["Turn off", "Resume"], absent: ["Pause", "Wake now"])
        step("turn-off", settle: 2, watching: [composer]) { tap(.label("turn-off", "Turn off")) }
        XCTAssertFalse(app.buttons["Resume"].waitForExistence(timeout: 2), "Turn off closes the panel")
    }

    func testReadyChipOffersOnlyTurnOff() throws {
        launch("thread-goal-ready", settle: 5, watching: [composer])
        let ready = chip("Ready")
        XCTAssertTrue(has(ready))
        step("open-panel", settle: 2, watching: [composer]) { tap(ready) }
        expectButtons(["Turn off"], absent: ["Pause", "Resume", "Wake now"])
    }
}
