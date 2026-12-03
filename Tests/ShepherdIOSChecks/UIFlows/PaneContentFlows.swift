import XCTest

/// What is inside the side pane and the review screens, each a real tap, swipe or typed key on the fixture app: Changes (a file
/// picked, stepped with the arrows, unchanged lines opened, a long diff scrolled), the commit sheet, Files, Terminal (output streaming
/// and then scrolled), Browser, Subagents, Issues & PRs and a pull request's sheets, and the line comments. Where the pane is a card
/// beside the thread (regular width) the flows work in it; on a phone and on a Duo's outer display the same screens are pushed.
/// Every step also dumps the accessibility tree to `trees/` in the run's folder, after it has been analyzed, so a label can be found.
final class PaneContentFlows: FlowCase {
    /// The screens are pushed, not docked: a phone, or a Duo closed.
    var pushed: Bool { environment["FLOW_DEVICE"] == "iphone" || environment["FLOW_POSE"] == "closed" }

    // MARK: Elements

    func button(_ name: String, _ labels: String...) -> FlowElement {
        FlowElement(name: name) { app in app.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch }
    }

    func prefix(_ name: String, _ prefix: String, type: XCUIElement.ElementType = .any) -> FlowElement {
        FlowElement(name: name) { app in app.descendants(matching: type).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch }
    }

    func contains(_ name: String, _ text: String) -> FlowElement {
        FlowElement(name: name) { app in app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }
    }

    /// The pane's tab strip (docked) or the navigation bar (pushed): what must not move while the content under it does.
    /// The pane's ⋯ stays where it is whichever tab is open (the tab strip itself reflows as the selected tab widens).
    var paneOptions: FlowElement { button("pane-options", "Pane options") }
    var navBar: FlowElement { FlowElement(name: "nav-bar") { $0.navigationBars.firstMatch } }
    var chrome: [FlowElement] { pushed ? [navBar] : [title, paneButton, paneOptions] }

    // MARK: Helpers

    /// The tree as the accessibility service reports it, for finding a label; written between steps.
    func dump(_ name: String) {
        let folder = out.appendingPathComponent("trees")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? app.debugDescription.write(to: folder.appendingPathComponent("\(flowNameForDump)-\(name).txt"), atomically: true, encoding: .utf8)
    }

    private var flowNameForDump: String {
        name.replacingOccurrences(of: "-[", with: "").replacingOccurrences(of: "]", with: "").split(separator: " ").last.map(String.init) ?? name
    }

    /// A step that taps `element` if it is there; false (and a note in the run's folder) when this pose has no such control.
    @discardableResult
    func tapStep(_ name: String, _ element: FlowElement, settle: TimeInterval = 1.5, watching: [FlowElement]? = nil) -> Bool {
        guard has(element) else {
            note("\(name): \(element.name) is not on screen")
            dump("missing-\(name)")
            return false
        }
        step(name, settle: settle, watching: watching ?? chrome) { tap(element) }
        dump(name)
        return true
    }

    func note(_ text: String) {
        let file = out.appendingPathComponent("notes.txt")
        let line = "\(flowNameForDump): \(text)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? line.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    /// A swipe in the middle of the pane, or of the screen when the content is pushed.
    func scroll(_ name: String, _ direction: Direction, velocity: XCUIGestureVelocity = .default, in element: FlowElement? = nil, watching: [FlowElement]? = nil) {
        step(name, settle: 1, watching: watching ?? chrome) {
            // Docked, the swipe lands inside the pane (the middle of the window is the seam, and the thread would scroll too).
            let sidePane = self.pane.find(app)
            let target = element.map { $0.find(app) } ?? (pushed || !sidePane.exists ? app.windows.firstMatch : sidePane)
            let start = target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: direction == .up ? 0.7 : 0.3))
            let end = target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: direction == .up ? 0.3 : 0.7))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
        }
    }

    // MARK: Changes

    /// A file picked from the file menu, stepped with the arrows, the unchanged lines opened, a long diff scrolled.
    func testChanges() throws {
        launch("pane-changes-long", settle: 6, watching: [])
        dump("launched")
        // The file strip's arrows and Commit… hold their places whatever file is shown.
        let anchors = chrome + [button("previous", "Previous file"), button("next", "Next file"), button("commit", "Commit\u{2026}")]
        if pushed {
            // The list of files, then a file's diff.
            let row = prefix("file-row", "Ledger.swift", type: .button)
            tapStep("open-file", row, settle: 2)
        }
        scrollDiff(anchors)
        let picker = prefix("file-menu", "File:", type: .button)
        if has(picker) {
            tapStep("file-menu-open", picker, watching: anchors)
            let second = FlowElement(name: "second-file") { $0.buttons.matching(NSPredicate(format: "label CONTAINS 'FleetView'")).firstMatch }
            tapStep("file-menu-pick", second, watching: anchors)
        }
        for _ in 0..<2 { tapStep("next-file", button("next", "Next file"), watching: anchors) }
        tapStep("previous-file", button("previous", "Previous file"), watching: anchors)
        let unchanged = FlowElement(name: "fold") { $0.buttons.matching(NSPredicate(format: "label CONTAINS 'more unchanged lines' OR label BEGINSWITH 'Show ' AND label ENDSWITH 'unchanged lines'")).firstMatch }
        tapStep("expand-unchanged", unchanged, settle: 1.5, watching: anchors)
    }

    private func scrollDiff(_ watching: [FlowElement]) {
        scroll("scroll-up-slow", .up, watching: watching)
        scroll("scroll-up-fast", .up, velocity: .fast, watching: watching)
        scroll("scroll-down-fast", .down, velocity: .fast, watching: watching)
        scroll("scroll-down-slow", .down, watching: watching)
    }

    // MARK: Terminal

    /// The shell prints a line every 40 ms: first the output scrolling itself, then the terminal swiped.
    func testTerminal() throws {
        launch("pane-terminal-stream", settle: 5, watching: [])
        dump("launched")
        step("stream-output", settle: 3, watching: chrome) {}
        scroll("scroll-back", .down, velocity: .fast)
        scroll("scroll-forward", .up, velocity: .fast)
    }

    // MARK: Commit

    /// Commit… opened over the changes, the message edited, the sheet closed.
    func testCommit() throws {
        launch("pane-commit", settle: 6, watching: [])
        dump("launched")
        guard tapStep("commit-open", button("commit", "Commit\u{2026}"), settle: 2.5) else { return }
        let summary = FlowElement(name: "summary") { $0.textFields["Commit summary"].firstMatch }
        if has(summary) {
            step("commit-edit-summary", settle: 1.5, watching: []) { tap(summary); app.typeText(" now") }
            dump("commit-edit-summary")
        }
        // The popover closes with its Cancel, or a tap outside it when the keyboard has pushed Cancel out of reach.
        if !tapStep("commit-close", button("close", "Cancel", "Close"), settle: 2) {
            step("commit-dismiss", settle: 2, watching: chrome) {
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.9)).tap()
            }
            dump("commit-dismiss")
        }
    }

    /// Typing in the commit message takes the keyboard's room from the popover (444pt to 301 on an iPad Air), and Cancel and Commit
    /// scrolled out of it with the form. Checks, not only records: after typing, both buttons are inside the popover and tappable.
    func testCommitActionsStayReachable() throws {
        launch("pane-commit", settle: 6, watching: [])
        guard tapStep("commit-open", button("commit", "Commit\u{2026}"), settle: 2.5) else { return }
        let popover = app.popovers.firstMatch
        try XCTSkipUnless(popover.waitForExistence(timeout: 5), "the commit is a sheet here, not a popover")
        let summary = FlowElement(name: "summary") { $0.textFields["Commit summary"].firstMatch }
        step("commit-type", settle: 1.5, watching: []) { tap(summary); app.typeText(" now") }
        dump("commit-type")
        let frame = popover.frame
        for label in ["Cancel", "Commit"] {
            let found = popover.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
            XCTAssertTrue(found.exists && found.isHittable, "\(label) is not tappable after typing (popover \(frame))")
            XCTAssertTrue(frame.insetBy(dx: -1, dy: -1).contains(found.frame), "\(label) \(found.frame) is outside the popover \(frame)")
        }
    }

    // MARK: Files

    /// A folder opened and closed, then a file opened.
    func testFiles() throws {
        launch(pushed ? "files-tree" : "duo-files", settle: 6, watching: [])
        dump("launched")
        let folder = prefix("folder", "Widgets, folder", type: .button)
        let filter = FlowElement(name: "filter") { $0.textFields["Filter files"].firstMatch }
        tapStep("folder-open", folder, watching: chrome + [filter])
        tapStep("folder-close", folder)
        tapStep("folder-open-again", folder)
        tapStep("file-open", prefix("file", "NeedsYouWidget.swift", type: .button), settle: 2)
        scroll("scroll-file", .up)
    }

    // MARK: Browser

    /// The pane's tabs, the address field typed into, the console opened and closed.
    func testBrowser() throws {
        launch(pushed ? "browser-page" : "browser-tabs", settle: 8, watching: [])
        dump("launched")
        let anchors = chrome + [button("back", "Back"), button("reload", "Reload", "Stop loading"), button("select", "Select an element")]
        tapStep("tab-switch", button("checkout-tab", "Checkout"), settle: 2, watching: anchors)
        tapStep("tab-switch-back", button("overview-tab", "Refund overview"), settle: 2, watching: anchors)
        // The URL: a tap on the address shows its field, then a typed port, then back out.
        if tapStep("address-focus", prefix("address", "Address,", type: .button), settle: 1.5, watching: []) {
            let field = FlowElement(name: "address-field") { $0.textFields.matching(NSPredicate(format: "placeholderValue == 'Port or URL'")).firstMatch }
            if has(field) { step("address-type", settle: 1, watching: []) { app.typeText("3000") } }
            dump("address-type")
            step("address-cancel", settle: 1.5, watching: []) {
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap()
            }
            dump("address-cancel")
        }
        let console = button("console", "Hide console", "Show console")
        tapStep("console-toggle", console, settle: 1.5, watching: anchors)
        tapStep("console-toggle-again", console, settle: 1.5, watching: anchors)
    }

    // MARK: Subagents

    /// The run list, then a run opened.
    func testSubagents() throws {
        launch(pushed ? "subagents" : "duo-subagents", settle: 6, watching: [])
        dump("launched")
        // The run's row in the list (the thread's tray has one of the same name, further left).
        let run = FlowElement(name: "run") { app in
            let rows = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'worker'")).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
            return rows.max { $0.frame.minX < $1.frame.minX } ?? app.buttons["worker"]
        }
        tapStep("run-open", run, settle: 2)
        scroll("scroll-run", .up)
        tapStep("run-next", button("next", "Next subagent"), settle: 1.5)
        tapStep("run-previous", button("previous", "Previous subagent"), settle: 1.5)
        tapStep("run-list", button("all", "All subagents"), settle: 1.5)
    }

    // MARK: Issues & PRs

    /// The list of pull requests into one's detail, its tabs, its sheets.
    func testPullRequest() throws {
        launch("forge-pulls", settle: 6, watching: [])
        dump("launched")
        guard tapStep("open-pr", prefix("pr-row", "Add refund events to the ledger outbox, Changes requested", type: .button), settle: 2.5) else { return }
        for tab in ["Changes", "Checks", "Summary"] { tapStep("tab-\(tab.lowercased())", prefix("tab-\(tab)", "\(tab)", type: .button), settle: 1.5) }
        tapStep("review-open", button("review", "Review\u{2026}"), settle: 2)
        tapStep("review-close", button("cancel", "Cancel", "Close"), settle: 2)
        tapStep("merge-open", button("merge", "Merge\u{2026}"), settle: 2)
        tapStep("merge-close", button("cancel", "Cancel", "Close"), settle: 2)
    }

    /// On the Duo held half open the merge sheet covers the pull request's own column (DuoBookPRMerge), not the left half.
    func testMergeSheetColumn() throws {
        try XCTSkipUnless(environment["FLOW_POSE"] == "book", "only the half-open Duo splits the window into columns")
        launch("forge-pr-merge", settle: 8, watching: [])
        dump("launched")
        let title = app.staticTexts["Merge #31"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the merge sheet is not showing")
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(title.frame.midX, window.midX, "the merge sheet's title \(title.frame) is over the left half of \(window)")
        tapStep("merge-close", button("cancel", "Cancel", "Close"), settle: 2)
        XCTAssertFalse(title.exists, "the merge sheet did not close")
    }

    /// The issues list into an issue.
    func testIssue() throws {
        launch("forge-issues", settle: 6, watching: [])
        dump("launched")
        tapStep("open-issue", prefix("issue-row", "Payout CSV has no currency column", type: .button), settle: 2.5)
        tapStep("back", FlowElement(name: "back") { $0.buttons["BackButton"].firstMatch }, settle: 2)
    }

    /// The list's top (IssueSidebarA3): Pull requests and back by their tabs, then Filter opened, Everything picked from it,
    /// and the chip's Clear back to what's waiting on you.
    func testForgeListControls() throws {
        launch("forge-issues", settle: 6, watching: [])
        dump("launched")
        XCTAssertTrue(tapStep("tab-pulls", prefix("tab-pulls", "Pull requests", type: .button), settle: 2), "no Pull requests tab")
        XCTAssertTrue(has(prefix("authored", "Authored by me")), "Pull requests' sections did not show")
        XCTAssertTrue(tapStep("tab-issues", prefix("tab-issues", "Issues", type: .button), settle: 2), "no Issues tab")
        XCTAssertTrue(tapStep("filter-open", button("filter", "Filter"), settle: 1.5), "no Filter in the search field")
        for item in ["Waiting on me", "All repositories"] {
            XCTAssertTrue(has(button(item, item)), "Filter has no \(item)")
        }
        // The system caps a menu's height and scrolls the rest, so Refresh, last, may be below the fold.
        XCTAssertTrue(app.buttons["Refresh"].waitForExistence(timeout: 3), "Filter has no Refresh")
        XCTAssertTrue(tapStep("everything", prefix("everything", "Everything", type: .button), settle: 2), "no Everything in Filter")
        XCTAssertTrue(tapStep("clear", button("clear", "Clear"), settle: 2), "no Clear beside the filter chips")
        XCTAssertTrue(has(prefix("assigned", "Assigned to me")), "Clear did not return to what's waiting on you")
    }

    // MARK: Line comments

    /// A pull request's file with two line comments under it, scrolled.
    func testLineComments() throws {
        launch("forge-pr-line-comments", settle: 8, watching: [])
        dump("launched")
        scroll("scroll-up", .up)
        scroll("scroll-down", .down)
    }
}
