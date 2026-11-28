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
        try XCTSkipUnless(has(sidebarButton), "this pose has no sidebar button")
        let watched = [title, composer, send, sidebarButton]
        step("sidebar-toggle", watching: watched) { tap(sidebarButton) }
        if has(sidebarButton) { step("sidebar-toggle-back", watching: watched) { tap(sidebarButton) } }
    }

    func testScroll() {
        launch("thread", settle: 5)
        let watched = [title, composer, send]
        step("scroll-up-slow", settle: 1, watching: watched) { swipe(.up) }
        step("scroll-down-fast", settle: 1, watching: watched) { swipe(.down, velocity: .fast) }
        step("scroll-up-fast", settle: 1, watching: watched) { swipe(.up, velocity: .fast) }
        step("scroll-down-slow", settle: 1, watching: watched) { swipe(.down) }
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
                // A tap outside the menu closes it, on the thread's top edge where nothing is tappable.
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.02)).tap()
            }
        }
    }
}
