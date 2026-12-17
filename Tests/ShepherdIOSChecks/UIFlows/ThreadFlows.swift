import XCTest

/// The thread view's interactions, each a real tap or swipe on the fixture app (data from Tests/ShepherdIOSChecks/Fixtures, no
/// pairing). They check nothing themselves: the run's recording is analyzed afterwards (analyze-flow.swift), frame by frame.
/// A flow a pose does not have (the side pane on a phone) skips.
final class ThreadFlows: FlowCase {
    /// The app starts on the thread, as a person opens it from a link or after a relaunch.
    func testLaunchThread() {
        launch("thread", settle: 6)
    }

    /// The very first launch on this device, before the app has learned whether it has a hinge: reported, never counted.
    func testLaunchThreadFirstTime() {
        launch("thread", settle: 6, firstLaunch: true)
    }

    /// The app starts on the home screen and a thread is opened with a tap.
    func testTapOpenThread() throws {
        launch("home", settle: 4, watching: [])
        let row = FlowElement(name: "thread-row") { $0.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", self.threadTitle)).firstMatch }
        step("open-thread", settle: 3, watching: [title, composer, send, paneButton]) { tap(row) }
    }

    func testSidePaneToggle() throws {
        launch("thread", settle: 5)
        try XCTSkipUnless(has(paneButton), "this pose has no side pane")
        let watched = [title, composer, send, paneButton]
        step("pane-open", watching: watched) { tap(paneButton) }
        step("pane-close", watching: watched) { tap(paneButton) }
        step("pane-open-again", watching: watched) { tap(paneButton) }
        step("pane-close-again", watching: watched) { tap(paneButton) }
    }

    func testPaneTabs() throws {
        launch("thread", settle: 5)
        try XCTSkipUnless(has(paneButton), "this pose has no side pane")
        step("pane-open", watching: [title, composer, send]) { tap(paneButton) }
        let watched = [title, composer, send, pane, paneButton]
        for tab in ["Files", "Terminal", "Subagents", "Browser", "Changes"] {
            let button = FlowElement(name: "tab-\(tab)") { $0.buttons[tab].firstMatch }
            if has(button) { step("tab-\(tab.lowercased())", settle: 1.5, watching: watched) { tap(button) } }
        }
    }

    func testSidebar() throws {
        launch("thread", settle: 5)
        let hide = FlowElement.label("hide-sidebar", "Hide sidebar"), show = FlowElement.label("show-sidebar", "Show sidebar")
        let watched = [title, composer, send]
        // The card is up (landscape, the Duo's inner display): hide it, then show it. Away (portrait): show it, then hide it.
        let (first, second) = has(hide) ? (hide, show) : (show, hide)
        try XCTSkipUnless(has(first), "this pose has no sidebar")
        step("sidebar-\(first.name == "hide-sidebar" ? "hide" : "show")", watching: watched) { tap(first) }
        if has(second) { step("sidebar-\(second.name == "hide-sidebar" ? "hide" : "show")-again", watching: watched) { tap(second) } }
    }

    /// The side pane toggled by the app itself, the test touching nothing while it moves: what a person's tap does without
    /// XCUITest's accessibility round trips on the app's main thread. The stalls here are the app's own.
    func testPaneToggleUntouched() throws {
        let log = out.appendingPathComponent("autopilot.log")
        try? FileManager.default.removeItem(at: log)
        app.launchEnvironment["FIXTURE_AUTOPILOT"] = "pane:6:3:9"
        app.launchEnvironment["FIXTURE_AUTOPILOT_LOG"] = log.path
        launch("thread", settle: 3)
        try XCTSkipUnless(has(paneButton), "this pose has no side pane")
        Thread.sleep(forTimeInterval: 9 + 6 * 3 + 2)
        let stamps = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Double($0.split(separator: " ")[0]) }
        XCTAssertEqual(stamps.count, 6, "the app toggled the pane \(stamps.count) times")
        for (index, stamp) in stamps.enumerated() { logUntouched("untouched-pane-\(index % 2 == 0 ? "open" : "close")-\(index / 2 + 1)", start: stamp, end: stamp + 2.5) }
    }

    func testScroll() {
        launch("thread-long-reply", settle: 6)
        let watched = [title, composer, send]
        step("scroll-up-slow", settle: 1, watching: watched) { swipe(.up) }
        step("scroll-down-fast", settle: 1, watching: watched) { swipe(.down, velocity: .fast) }
        step("scroll-up-fast", settle: 1, watching: watched) { swipe(.up, velocity: .fast) }
        step("scroll-down-slow", settle: 1, watching: watched) { swipe(.down) }
    }

    /// The pane's tabs switched by the app itself (see `testPaneToggleUntouched`).
    func testPaneTabsUntouched() throws {
        let log = out.appendingPathComponent("autopilot-tabs.log")
        try? FileManager.default.removeItem(at: log)
        app.launchEnvironment["FIXTURE_AUTOPILOT"] = "tabs:5:2:9"
        app.launchEnvironment["FIXTURE_AUTOPILOT_LOG"] = log.path
        launch("thread", settle: 3)
        try XCTSkipUnless(has(paneButton), "this pose has no side pane")
        Thread.sleep(forTimeInterval: 9 + 6 * 2 + 2)
        let rows = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        for row in rows where row.count == 2 {
            guard let stamp = Double(row[0]) else { continue }
            logUntouched("untouched-tab-\(row[1])", start: stamp, end: stamp + 1.8)
        }
        XCTAssertGreaterThanOrEqual(rows.count, 5, "the app switched \(rows.count) tabs")
    }

    func testComposerMenus() {
        launch("thread", settle: 5)
        let attach = FlowElement.label("attach", "Attach and commands")
        let model = FlowElement(name: "model") { $0.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model,'")).firstMatch }
        let watched = [title, composer, send]
        for menu in [attach, model] {
            guard has(menu) else { continue }
            step("menu-\(menu.name)-open", settle: 1.5, watching: watched) { tap(menu) }
            step("menu-\(menu.name)-close", settle: 1.5, watching: watched) {
                if menu.name == model.name {
                    tap(.label("cancel", "Cancel"))
                } else {
                    // Tap the transcript, not the status bar, which leaves the menu open.
                    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.3)).tap()
                }
            }
            XCTAssertTrue(has(menu), "The composer must be reachable after closing \(menu.name)")
        }
    }
}
