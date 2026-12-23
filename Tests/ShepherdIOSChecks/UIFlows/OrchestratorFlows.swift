import XCTest

/// Orchestrators from Home, with real taps: the first one is started from its section's button, and a working one is stopped from its
/// row's menu, says so on its own page, and is resumed there. The fixture host changes its state as a Mac would.
final class OrchestratorFlows: FlowCase {
    override func setUp() {
        super.setUp()
        app.launchEnvironment["FIXTURE_FLOWS"] = "1"
    }

    private func orchestratorRow(_ words: String) -> FlowElement {
        FlowElement(name: "orchestrator-row") { app in
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Storefront", words)).firstMatch
        }
    }

    /// An iPad or an open Duo may start with its sidebar away.
    private func showList(_ element: FlowElement) {
        if !has(element), has(sidebarButton) { step("show-sidebar", settle: 2, watching: []) { tap(sidebarButton) } }
        XCTAssertTrue(has(element), "\(element.name) is on screen and can be tapped")
    }

    func testStopFromTheRowAndResumeFromThePage() throws {
        launch("sidebar-orchestrators", settle: 5, watching: [])
        let working = orchestratorRow("needs you")
        showList(working)
        step("open-menu", settle: 2, watching: []) { working.find(app).press(forDuration: 1.2) }
        let stop = app.buttons["Stop all work"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "the row's menu offers Stop all work")
        step("stop", settle: 2, watching: []) { stop.tap() }
        let stopped = orchestratorRow("Stopped")
        XCTAssertTrue(stopped.find(app).waitForExistence(timeout: 5), "the row says it is stopped")
        step("open-page", settle: 3, watching: []) { tap(stopped) }
        XCTAssertTrue(app.staticTexts["Work stopped"].waitForExistence(timeout: 5), "its page says the work is stopped")
        let resume = app.buttons["Resume work"].firstMatch
        XCTAssertTrue(resume.isHittable, "Resume work can be reached")
        step("resume", settle: 2, watching: []) { resume.tap() }
        XCTAssertTrue(app.staticTexts["Work stopped"].waitForNonExistence(timeout: 5), "resuming takes the banner away")
    }

    func testStartTheFirstOneFromItsSection() throws {
        launch("home-orchestrators-none", settle: 5, watching: [])
        let new = FlowElement(name: "new-orchestrator") { $0.buttons["New Orchestrator"].firstMatch }
        showList(new)
        step("open-form", settle: 3, watching: []) { tap(new) }
        XCTAssertTrue(app.navigationBars["New Orchestrator"].waitForExistence(timeout: 5), "the form is for an Orchestrator")
        let prompt = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Prompt")).firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        step("type", settle: 1, watching: []) { prompt.tap(); prompt.typeText("Keep the cart after sign-in") }
        let start = app.buttons.matching(NSPredicate(format: "label IN %@", ["Send", "Start thread"])).firstMatch
        XCTAssertTrue(start.isEnabled, "it can be started")
        step("start", settle: 3, watching: []) { start.tap() }
        XCTAssertTrue(app.navigationBars["New Orchestrator"].waitForNonExistence(timeout: 8), "the form closes")
        let thread = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Keep the cart after sign-in")).firstMatch
        XCTAssertTrue(thread.waitForExistence(timeout: 5), "the new Orchestrator's thread is shown")
    }
}
