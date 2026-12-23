import XCTest

/// Getting around the app (nav lane): the sidebar, the destinations, pushing into a thread and back, switching threads, the window
/// changing width (Split View, Slide Over), turning, and iPhone Duo's pose changing under the open app. Real taps on the fixture app,
/// recorded and analyzed like ThreadFlows. A flow a layout does not have (a sidebar on the phone layout) skips.
final class NavigationFlows: FlowCase {
    /// The other thread the fixture's Studio host has, for switching.
    var otherTitle: String { "Plan shepherd extensions" }

    // MARK: Layout

    /// The phone layout (iPhone, the Duo's outer display) has tabs; the pad layout has the sidebar's card and its Show/Hide sidebar.
    var phoneLayout: Bool { !hideSidebar.find(app).exists && !showSidebar.find(app).exists }

    // MARK: Elements

    var hideSidebar: FlowElement { .label("hide-sidebar", "Hide sidebar") }
    var showSidebar: FlowElement { .label("show-sidebar", "Show sidebar") }

    /// A button in a scroll view (a sidebar or Home row) whose label starts with `title`.
    func row(_ title: String) -> FlowElement {
        FlowElement(name: "row-\(title)") { app in
            app.scrollViews.descendants(matching: .button).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
    }

    /// A button outside the lists (the footer's, a bar's) whose label starts with `title`.
    func button(_ title: String) -> FlowElement {
        FlowElement(name: "button-\(title)") { app in
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
    }

    func tab(_ title: String) -> FlowElement {
        // A tab bar along the bottom, or on the Duo's outer display the column at the side, whose buttons are not in a tab bar: the
        // rightmost button of that name (the footer has a Settings of its own, at the left).
        FlowElement(name: "tab-\(title)") { app in
            let bar = app.tabBars.buttons[title].firstMatch
            if bar.exists { return bar }
            return app.buttons.matching(NSPredicate(format: "label == %@", title)).allElementsBoundByIndex.filter { $0.exists }.max { $0.frame.minX < $1.frame.minX }
                ?? app.buttons[title].firstMatch
        }
    }

    func threadRow(_ title: String) -> FlowElement {
        FlowElement(name: "thread-\(title)") { app in
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
    }

    /// What stays still while a screen changes: the tab bar's buttons on the phone layout, the sidebar's footer on the pad one.
    var chrome: [FlowElement] {
        phoneLayout ? ["Home", "Settings"].map(tab) : [button("Settings")]
    }

    // MARK: Moves

    /// Brings the pad layout's sidebar up if it is away (portrait: it slides over the thread).
    func ensureSidebar() {
        if has(hideSidebar) { return }
        if has(showSidebar) { tap(showSidebar); Thread.sleep(forTimeInterval: 1) }
    }

    /// The leading bar button that pops the screen on top (Back), when there is one.
    var backButton: FlowElement {
        FlowElement(name: "back") { app in
            let back = app.buttons["BackButton"].firstMatch
            if back.exists { return back }
            let bar = app.navigationBars.firstMatch
            return bar.buttons.allElementsBoundByIndex.first { $0.isHittable && $0.frame.minX < 120 } ?? bar.buttons.firstMatch
        }
    }

    /// Asks the harness's host loop (run-ui-flows.sh) to sweep the hinge to `position`, and returns once it has. Only on a Duo.
    func setPose(_ position: String, seconds: Double = 1) {
        posed = true
        let request = out.appendingPathComponent("pose-request"), done = out.appendingPathComponent("pose-done")
        try? FileManager.default.removeItem(at: done)
        let staging = out.appendingPathComponent("pose-request.tmp")
        try? "\(position) \(seconds)".write(to: staging, atomically: true, encoding: .utf8)
        try? FileManager.default.moveItem(at: staging, to: request)
        let deadline = Date().addingTimeInterval(120)
        while !FileManager.default.fileExists(atPath: done.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "the pose did not change to \(position)")
    }

    /// Set once a flow has changed the pose: the run's device is put back as it was for the flows after it.
    private var posed = false

    override func tearDown() {
        if posed, let pose = environment["FLOW_POSE"], ["closed", "book", "open"].contains(pose) { setPose(pose, seconds: 0) }
        super.tearDown()
    }

    /// The poses after the one the run started in, round to it and on once more: every change (closed to open, open to book, book to
    /// closed, and back the other way where a sweep goes) with the app open.
    var poseSequence: [String] {
        let order = ["closed", "open", "book"]
        let start = order.firstIndex(of: environment["FLOW_POSE"] ?? "") ?? 0
        return (1...4).map { order[(start + $0) % 3] }
    }


    // MARK: Sidebar

    /// The sidebar opened and closed again and again, on a thread.
    func testSidebarRepeat() throws {
        launch("thread", settle: 5)
        try XCTSkipIf(phoneLayout, "the phone layout has no sidebar")
        let (first, second) = has(hideSidebar) ? (hideSidebar, showSidebar) : (showSidebar, hideSidebar)
        try XCTSkipUnless(has(first), "this pose has no sidebar")
        for round in 1...4 {
            step("sidebar-\(first.name)-\(round)", settle: 1.3, watching: [title, composer, send]) { tap(first) }
            step("sidebar-\(second.name)-\(round)", settle: 1.3, watching: [title, composer, send]) { tap(second) }
        }
    }

    /// The same on the overview, no thread chosen.
    func testSidebarRepeatHome() throws {
        launch("home", settle: 5, watching: [])
        try XCTSkipIf(phoneLayout, "the phone layout has no sidebar")
        let (first, second) = has(hideSidebar) ? (hideSidebar, showSidebar) : (showSidebar, hideSidebar)
        try XCTSkipUnless(has(first), "this pose has no sidebar")
        for round in 1...4 {
            step("sidebar-\(first.name)-\(round)", settle: 1.3, watching: []) { tap(first) }
            step("sidebar-\(second.name)-\(round)", settle: 1.3, watching: []) { tap(second) }
        }
    }

    /// Where the sidebar overlays (iPad in portrait), a swipe in from the leading edge shows it, and a swipe left on its card
    /// or on the scrim puts it away.
    func testSidebarSwipe() throws {
        launch("thread", settle: 5)
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "ipad" && environment["FLOW_ORIENTATION"] == "portrait", "the sidebar sits beside the thread")
        XCTAssertTrue(has(showSidebar), "the sidebar starts away")
        let window = app.windows.firstMatch
        let width = window.frame.width
        func drag(from: CGFloat, to: CGFloat) {
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.6))
            edge.withOffset(CGVector(dx: from, dy: 0)).press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: to, dy: 0)))
        }
        step("swipe-open", settle: 1.3, watching: []) { drag(from: 1, to: 320) }
        XCTAssertTrue(has(hideSidebar), "a swipe from the edge shows the sidebar")
        step("swipe-close-card", settle: 1.3, watching: []) { drag(from: 260, to: 20) }
        XCTAssertTrue(has(showSidebar), "a swipe left on the card puts it away")
        step("swipe-open-again", settle: 1.3, watching: []) { drag(from: 1, to: 320) }
        step("swipe-close-scrim", settle: 1.3, watching: []) { drag(from: width - 40, to: width - 400) }
        XCTAssertTrue(has(showSidebar), "a swipe left on the scrim puts it away")
    }

    /// The thread's Changes full screen: the boards draw no sidebar beside it; "‹ Thread" brings the thread back.
    func testFullReview() throws {
        launch("review-full", settle: 6, watching: [])
        try XCTSkipIf(phoneLayout, "the phone layout has no sidebar")
        try XCTSkipUnless(environment["FLOW_ORIENTATION"] == "landscape" || environment["FLOW_DEVICE"] == "duo", "the sidebar slides over in portrait")
        XCTAssertFalse(hideSidebar.find(app).exists && hideSidebar.find(app).isHittable, "the sidebar is beside the full screen review")
        // Back to the thread, its pane still open: the sidebar steps aside for the pane as it does whenever the pane is open.
        step("review-back", settle: 2, watching: []) { tap(button("Back to the thread")) }
    }

    /// The iPad's column bars sit where the boards draw them (iPadInbox: the title's middle 45pt from the top), not under an empty bar.
    func testColumnBarPlace() throws {
        launch("needsyou", settle: 5, watching: [])
        try XCTSkipIf(phoneLayout, "the phone layout has the system's large title")
        try XCTSkipIf(environment["FLOW_DEVICE"] == "duo", "the Duo's bars run down its side")
        let heading = app.staticTexts.matching(NSPredicate(format: "label == 'Needs you'")).allElementsBoundByIndex.filter { $0.isHittable }.min { $0.frame.minX < $1.frame.minX }
        // The sidebar has a Needs you header of its own; the column's is the next one right of it.
        let column = app.staticTexts.matching(NSPredicate(format: "label == 'Needs you'")).allElementsBoundByIndex.filter { $0.exists && $0.frame.minX > 320 }.min { $0.frame.minY < $1.frame.minY }
        XCTAssertNotNil(heading)
        let y = column?.frame.midY ?? .infinity
        try? "needs-you heading midY \(y)".write(to: out.appendingPathComponent("column-bar.txt"), atomically: true, encoding: .utf8)
        XCTAssertLessThan(y, 62, "the column's title is \(y)pt from the top; the board draws it at 45")
    }

    /// The iPad sidebar's rows are the board's 282pt of the card's 304 (iPadSidebar), 11pt in from the card's edge.
    func testSidebarRowInset() throws {
        launch("thread", settle: 5, watching: [])
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "ipad", "the Duo's card keeps its own measures")
        ensureSidebar()
        let row = threadRow("Plan shepherd extensions").find(app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        try? "row \(row.frame)".write(to: out.appendingPathComponent("sidebar-row.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(row.frame.width, 282, accuracy: 2, "the sidebar's rows are \(row.frame.width)pt wide; the board's are 282")
        XCTAssertEqual(row.frame.minX, 19, accuracy: 2, "the sidebar's rows start \(row.frame.minX)pt in; the board's start at 19")
    }

    /// A device that has never seen its hinge (the very first launch) draws the first frame as the remembered one does: Needs you's list
    /// on the left of the fold in the book pose, not the sidebar card.
    func testFirstLaunchNeedsYou() throws {
        launch("needsyou", settle: 6, watching: [FlowElement(name: "needs-you") { app in
            app.staticTexts.matching(NSPredicate(format: "label == 'Needs you'")).allElementsBoundByIndex.filter { $0.exists && $0.frame.height > 0 }
                .min { $0.frame.minY < $1.frame.minY } ?? app.staticTexts["Needs you"].firstMatch
        }], firstLaunch: true)
        try XCTSkipIf(phoneLayout, "the phone layout has no fold")
    }

    // MARK: Destinations

    /// Each destination of the sidebar (the phone's Home list) in turn, and out of it again: New thread and Search are sheets on the
    /// pad layout and screens on the phone's; the rest are screens.
    func testDestinations() throws {
        // The fixture whose host serves designs, so the Designs row is there.
        launch("home-designs", settle: 5, watching: [])
        let phone = phoneLayout
        // Home itself is the phone's first tab and the pad's overview: reached by leaving the others (`close-` steps), not by a row.
        let destinations: [(String, FlowElement)] = [
            ("needs-you", phone ? button("Answer in Needs you") : row("Needs you")),
            ("search", button("Search")),
            ("new-thread", phone ? button("New thread") : row("New thread")),
            ("designs", phone ? tab("Designs") : row("Designs")),
            ("automations", phone ? tab("Loops") : row("Loops")),
            ("issues-prs", row("Issues")),
            ("fleet", button("Fleet")),
            ("settings", phone ? tab("Settings") : button("Settings")),
        ]
        for (name, element) in destinations {
            if !phone { ensureSidebar() }
            // Needs you's screen has no row on the pad layout (its header folds the list): the overview's column opens it.
            guard has(element) else { print("NAV not reachable here: \(name)"); continue }
            step("open-\(name)", settle: 2, watching: chrome) { tap(element) }
            step("close-\(name)", settle: 1.8, watching: chrome) { leave(to: phone) }
        }
    }

    /// Leaves what a destination opened: a sheet is dismissed, a pushed screen popped, another tab left for Home.
    func leave(to phone: Bool) {
        if app.sheets.firstMatch.exists || app.buttons["Cancel"].exists || app.buttons["Close"].exists { dismiss(); return }
        let back = backButton.find(app)
        if back.exists, back.isHittable { back.tap(); return }
        if phone, tab("Home").find(app).exists { tab("Home").find(app).tap() }
    }

    func dismiss() {
        for label in ["Cancel", "Close", "Done"] where app.buttons[label].firstMatch.exists {
            app.buttons[label].firstMatch.tap()
            return
        }
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
    }

    // MARK: Threads

    /// Pushing into a thread and popping back, on the phone layout; the row, and so the list's scroll, must be where it was.
    func testThreadPushPop() throws {
        launch("home", settle: 5, watching: [])
        try XCTSkipUnless(phoneLayout, "the pad layout selects a thread rather than pushing it")
        let row = threadRow(threadTitle)
        for round in 1...3 {
            XCTAssertTrue(row.find(app).waitForExistence(timeout: 10), "the thread's row is not on screen")
            let before = row.find(app).frame
            step("push-\(round)", settle: 1.8, watching: chrome) { tap(row) }
            step("pop-\(round)", settle: 1.8, watching: chrome) { tap(backButton) }
            XCTAssertTrue(row.find(app).waitForExistence(timeout: 10), "the list did not come back")
            XCTAssertEqual(row.find(app).frame.minY, before.minY, accuracy: 1, "the list moved while the thread was open (round \(round))")
        }
    }

    /// Two threads, one after the other, quickly: the phone layout pushes and pops, the pad layout selects.
    func testThreadSwitch() throws {
        launch("home", settle: 5, watching: [])
        let phone = phoneLayout
        let titles = [threadTitle, otherTitle, threadTitle, otherTitle, threadTitle]
        for (index, name) in titles.enumerated() {
            let element = threadRow(name)
            if !phone { ensureSidebar() }
            if phone, environment["FLOW_POSE"] == "closed", index == 0 {
                // Recents now starts below the fixed Fleet footer on the closed Duo.
                step("reveal-recents", settle: 1, watching: chrome) { app.swipeUp(velocity: .slow) }
            }
            guard has(element) else { XCTFail("\(name) is not on screen"); continue }
            step("open-\(index + 1)", settle: 0.9, watching: [composer, send]) { tap(element) }
            if phone { step("back-\(index + 1)", settle: 0.9, watching: chrome) { tap(backButton) } }
        }
    }

    // MARK: Window width and turning

    /// Split View and Slide Over: the window takes narrower and wider widths while the app runs, the app's own doing (the harness
    /// cannot drag a divider): the fixture resizes its window, as the system does, with the thread open.
    func testWindowWidths() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "ipad", "Split View and Slide Over are the iPad's")
        let log = out.appendingPathComponent("autopilot-widths.log")
        try? FileManager.default.removeItem(at: log)
        let widths = [700, 500, 375, 320, 500, 700, 1000]
        app.launchEnvironment["FIXTURE_FRAME_WIDTH"] = "1000"
        app.launchEnvironment["FIXTURE_AUTOPILOT"] = "width:\(widths.count):3:9"
        app.launchEnvironment["FIXTURE_AUTOPILOT_WIDTHS"] = widths.map(String.init).joined(separator: ",")
        app.launchEnvironment["FIXTURE_AUTOPILOT_LOG"] = log.path
        launch("thread", settle: 3)
        Thread.sleep(forTimeInterval: 9 + Double(widths.count) * 3 + 2)
        let rows = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        for row in rows where row.count == 2 {
            guard let stamp = Double(row[0]) else { continue }
            logUntouched("untouched-width-\(row[1])", start: stamp, end: stamp + 2.7)
        }
        XCTAssertEqual(rows.count, widths.count, "the app took \(rows.count) widths")
    }

    /// The iPad turned portrait and landscape again, on a thread.
    func testRotation() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "ipad", "a posed Duo turns itself")
        launch("thread", settle: 5)
        let landscape = environment["FLOW_ORIENTATION"] == "landscape"
        let there: UIDeviceOrientation = landscape ? .portrait : .landscapeLeft, back: UIDeviceOrientation = landscape ? .landscapeLeft : .portrait
        for round in 1...2 {
            step("turn-\(round)", settle: 2.5, watching: []) { XCUIDevice.shared.orientation = there }
            step("turn-back-\(round)", settle: 2.5, watching: []) { XCUIDevice.shared.orientation = back }
        }
    }

    // MARK: iPhone Duo's pose

    /// The pose changes under the open app, on a thread.
    func testPoseThread() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "duo", "only the Duo has poses")
        launch("thread", settle: 5)
        for pose in poseSequence { step("pose-\(pose)", settle: 3.5, watching: []) { setPose(pose) } }
    }

    /// The same part way down a long reply: the reading position survives every change.
    func testPoseThreadScrolled() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "duo", "only the Duo has poses")
        launch("thread-long-reply", settle: 6)
        step("scroll-up", settle: 1, watching: []) { swipe(.up) }
        step("scroll-up-again", settle: 1, watching: []) { swipe(.up) }
        var anchor = readingAnchor()
        for pose in poseSequence {
            step("pose-\(pose)", settle: 3.5, watching: []) { setPose(pose) }
            if let text = anchor {
                let found = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
                let screen = CGRect(x: screenFrame.x, y: screenFrame.y, width: screenFrame.w, height: screenFrame.h)
                XCTAssertTrue(found.exists && screen.intersects(found.frame), "the text being read (\(text)) left the screen at the \(pose) pose")
            }
            anchor = readingAnchor() ?? anchor
        }
    }

    /// The first words of the text nearest the middle of the screen. One snapshot of the tree: a long reply has hundreds of texts,
    /// and a lookup each is minutes.
    func readingAnchor() -> String? {
        guard let tree = try? app.snapshot() else { return nil }
        let window = screenFrame
        let screen = CGRect(x: window.x, y: window.y, width: window.w, height: window.h)
        var best: (label: String, distance: CGFloat)?
        func walk(_ node: XCUIElementSnapshot) {
            if node.elementType == .staticText, node.label.count > 30, screen.contains(node.frame) {
                let distance = abs(node.frame.midY - screen.midY)
                if best == nil || distance < best!.distance { best = (node.label, distance) }
            }
            node.children.forEach(walk)
        }
        walk(tree)
        return best.map { String($0.label.prefix(30)) }
    }

    /// The pose changes on the home screen: the phone's list, the pad's overview.
    func testPoseHome() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "duo", "only the Duo has poses")
        launch("home", settle: 5, watching: [])
        for pose in poseSequence { step("pose-\(pose)", settle: 3.5, watching: []) { setPose(pose) } }
    }

    /// The pose changes with the side pane open wherever the pose has one.
    func testPoseSidePane() throws {
        try XCTSkipUnless(environment["FLOW_DEVICE"] == "duo", "only the Duo has poses")
        launch("thread", settle: 5)
        func openPane() {
            let show = FlowElement.label("show-pane", "Show side pane")
            if has(show) { step("pane-open", settle: 2, watching: []) { tap(show) } }
        }
        openPane()
        for pose in poseSequence {
            step("pose-\(pose)", settle: 3.5, watching: []) { setPose(pose) }
            openPane()
        }
    }
}
