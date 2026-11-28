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
    var paneTabs: FlowElement { FlowElement(name: "pane-tabs") { $0.descendants(matching: .any).matching(identifier: "Side pane").firstMatch } }
    var navBar: FlowElement { FlowElement(name: "nav-bar") { $0.navigationBars.firstMatch } }
    var chrome: [FlowElement] { pushed ? [navBar] : [title, paneButton, paneTabs] }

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

    /// A swipe in the middle of the pane's column (the docked pane is the window's right side), or of the screen.
    func scroll(_ name: String, _ direction: Direction, velocity: XCUIGestureVelocity = .default, in element: FlowElement? = nil, watching: [FlowElement]? = nil) {
        step(name, settle: 1, watching: watching ?? chrome) {
            let target = element.map { $0.find(app) } ?? app.windows.firstMatch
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
        if pushed {
            // The list of files, then a file's diff.
            let row = prefix("file-row", "Ledger.swift", type: .button)
            tapStep("open-file", row, settle: 2)
        }
        scrollDiff()
        let picker = prefix("file-menu", "File:", type: .button)
        if has(picker) {
            tapStep("file-menu-open", picker)
            let second = FlowElement(name: "second-file") { $0.buttons.matching(NSPredicate(format: "label CONTAINS 'FleetView'")).firstMatch }
            tapStep("file-menu-pick", second)
        }
        for _ in 0..<2 { tapStep("next-file", button("next", "Next file")) }
        tapStep("previous-file", button("previous", "Previous file"))
        let unchanged = FlowElement(name: "fold") { $0.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'unchanged'")).firstMatch }
        tapStep("expand-unchanged", unchanged, settle: 1.5)
    }

    private func scrollDiff() {
        scroll("scroll-up-slow", .up)
        scroll("scroll-up-fast", .up, velocity: .fast)
        scroll("scroll-down-fast", .down, velocity: .fast)
        scroll("scroll-down-slow", .down)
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
        tapStep("commit-close", button("close", "Cancel", "Close"), settle: 2)
    }

    // MARK: Files

    /// A folder opened and closed, then a file opened.
    func testFiles() throws {
        launch(pushed ? "files-tree" : "duo-files", settle: 6, watching: [])
        dump("launched")
        let folder = prefix("folder", "Widgets", type: .button)
        tapStep("folder-open", folder)
        tapStep("folder-close", folder)
        tapStep("folder-open-again", folder)
        tapStep("file-open", prefix("file", "NeedsYouWidget", type: .button), settle: 2)
        scroll("scroll-file", .up)
    }

    // MARK: Browser

    /// The pane's tabs, the address field typed into, the console opened and closed.
    func testBrowser() throws {
        launch(pushed ? "browser-page" : "browser-tabs", settle: 8, watching: [])
        dump("launched")
        let tabs = FlowElement(name: "second-tab") { $0.buttons.matching(NSPredicate(format: "label CONTAINS 'Refund overview'")).firstMatch }
        tapStep("tab-switch", tabs, settle: 2)
        let address = FlowElement(name: "address") { $0.textFields["Address"].firstMatch }
        if has(address) {
            step("address-focus", settle: 1.5, watching: []) { tap(address) }
            dump("address-focus")
            step("address-type", settle: 1, watching: []) { app.typeText("3000") }
            step("address-cancel", settle: 1.5, watching: []) { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        }
        let console = FlowElement(name: "console") { $0.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'console'")).firstMatch }
        tapStep("console-open", console, settle: 1.5)
        tapStep("console-close", console, settle: 1.5)
    }

    // MARK: Subagents

    /// The run list, then a run opened.
    func testSubagents() throws {
        launch(pushed ? "subagents" : "duo-subagents", settle: 6, watching: [])
        dump("launched")
        tapStep("run-open", prefix("run", "Restyle", type: .any), settle: 2)
        scroll("scroll-run", .up)
    }

    // MARK: Issues & PRs

    /// The list of pull requests into one's detail, its tabs, its sheets.
    func testPullRequest() throws {
        launch("forge-pulls", settle: 6, watching: [])
        dump("launched")
        guard tapStep("open-pr", prefix("pr-row", "Add refund events", type: .button), settle: 2.5) else { return }
        for tab in ["Changes", "Checks", "Summary"] { tapStep("tab-\(tab.lowercased())", button("tab-\(tab)", tab), settle: 1.5) }
        tapStep("review-open", button("review", "Review\u{2026}"), settle: 2)
        tapStep("review-close", button("cancel", "Cancel", "Close"), settle: 2)
        tapStep("merge-open", prefix("merge", "Merge", type: .button), settle: 2)
        tapStep("merge-close", button("cancel", "Cancel", "Close"), settle: 2)
    }

    /// The issues list into an issue.
    func testIssue() throws {
        launch("forge-issues", settle: 6, watching: [])
        dump("launched")
        tapStep("open-issue", prefix("issue-row", "Refund", type: .button), settle: 2.5)
        tapStep("back", button("back", "Back"), settle: 2)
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
