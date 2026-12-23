import XCTest

/// What a person does inside a thread, each a real tap, swipe or key on the fixture app. The hosts of the `flow-*` screens
/// (Fixtures/ThreadFlowFixtures.swift) take a send, a queue change, an answer, a model and a steer, and stream a reply, so the
/// thread moves as it does against pi. Like ThreadFlows these check nothing themselves: the recording is analyzed afterwards.
///
/// A step an element is missing for fails the test and saves the screen's accessibility tree beside the run's events (`dump-*.txt`).
final class ThreadInteractionFlows: FlowCase {
    // MARK: Elements

    private func button(_ name: String, _ label: String) -> FlowElement {
        FlowElement(name: name) { $0.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", label, label + ",")).firstMatch }
    }

    private func anyElement(_ name: String, beginning label: String) -> FlowElement {
        FlowElement(name: name) { $0.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch }
    }

    private func anyElement(_ name: String, containing label: String) -> FlowElement {
        FlowElement(name: name) { $0.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch }
    }

    private var attach: FlowElement { .label("attach", "Attach and commands") }
    private var model: FlowElement { FlowElement(name: "model") { $0.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model,'")).firstMatch } }
    private var jump: FlowElement { .label("jump", "Jump to latest") }
    /// The first thinking or tool row that is folded, then the first that is open.
    private var folded: FlowElement {
        FlowElement(name: "folded-row") { $0.descendants(matching: .any).matching(NSPredicate(format: "value == 'Collapsed'")).firstMatch }
    }
    private var unfolded: FlowElement {
        FlowElement(name: "open-row") { $0.descendants(matching: .any).matching(NSPredicate(format: "value == 'Expanded'")).firstMatch }
    }

    /// Where a tap or a swipe that should reach the thread's own content goes.
    private func transcriptPoint(_ y: CGFloat = 0.4) -> XCUICoordinate {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: y))
    }

    private func dump(_ name: String) {
        let url = out.appendingPathComponent("dump-\(name).txt")
        try? app.debugDescription.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Taps `element`, or saves the tree and fails when it is not there.
    private func press(_ element: FlowElement) {
        let found = element.find(app)
        guard found.waitForExistence(timeout: 8) else {
            dump(element.name)
            return XCTFail("\(element.name) is not on screen")
        }
        tap(element)
    }

    private func type(_ text: String) {
        let field = composer.find(app)
        guard field.waitForExistence(timeout: 8) else { dump("composer"); return XCTFail("no composer") }
        field.typeText(text)
    }

    private func focusComposer() { press(composer) }

    private let sentence = "Please also add a test for the lease renewal, and check that a row is never sent twice when the broker restarts in the middle of a batch."

    // MARK: Find

    /// ⌘F on an iPad's hardware keyboard, from the composer: the thread's find bar takes the keyboard (not the field's own Find),
    /// ⇧↩ goes to the oldest of the two turns that say "speaker" and reads "2 of 2" (a plain ↩ would read "1 of 2"), ↩ goes on from there
    /// and keeps the keyboard for the next, and closing the bar gives the composer the keyboard back. Unlike the motion flows, this one
    /// asserts what it sees. Esc is not pressed: XCUITest delivers no Esc to the simulator's app (neither a focused text view's presses
    /// nor a key command sees one).
    func testFindInThread() {
        launch("flow-send", settle: 6)
        let field = FlowElement(name: "find-field") { $0.textFields["Find in thread"].firstMatch }
        step("focus", watching: [title, composer]) { focusComposer() }
        // The simulator shows the on-screen keyboard until a hardware key comes, and that first key only sends it away; an iPad
        // with a keyboard never shows it. An arrow in the empty composer moves nothing.
        step("hardware-keyboard", watching: [title, composer]) { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        step("command-f", watching: [title, composer, field]) { app.typeKey("f", modifierFlags: .command) }
        guard field.find(app).waitForExistence(timeout: 5) else { dump("find-field"); return XCTFail("⌘F did not open the find bar") }
        step("type", watching: [title, field]) { app.typeText("speaker") }
        XCTAssertEqual(field.find(app).value as? String, "speaker", "the find field has the keyboard")
        // Once text is typed, the Duo's simulator hands the app only modifier keys (logged in UIApplication.sendEvent): the bar's button
        // stands in for ⇧↩ there, and ↩ comes as typed text.
        let duo = environment["FLOW_DEVICE"] == "duo"
        step("shift-return", settle: 2, watching: [title, field]) {
            if duo { press(button("previous-match", "Previous match")) } else { app.typeKey("\n", modifierFlags: .shift) }
        }
        XCTAssertTrue(anyElement("count", beginning: "2 of 2").find(app).waitForExistence(timeout: 5), "⇧↩ goes to the oldest match")
        step("return", settle: 2, watching: [title, field]) { app.typeText("\n") }
        XCTAssertTrue(anyElement("count", beginning: "1 of 2").find(app).waitForExistence(timeout: 5), "↩ goes on to the next match, the newest")
        step("return-again", settle: 2, watching: [title, field]) {
            if duo { app.typeText("\n") } else { app.typeKey("\n", modifierFlags: []) }
        }
        XCTAssertTrue(anyElement("count", beginning: "2 of 2").find(app).waitForExistence(timeout: 5), "the field kept the keyboard after ↩")
        step("close", watching: [title, composer, field]) { press(button("close-find", "Close find")) }
        XCTAssertFalse(field.find(app).waitForExistence(timeout: 2), "the bar closes")
        step("type-in-composer", watching: [title, composer]) { app.typeText("ok") }
        XCTAssertEqual(composer.find(app).value as? String, "ok", "the composer has the keyboard back")
    }

    /// The same bar over a page in the Browser, which says "working" three times: ⇧↩ goes one match back, ↩ on again, and another ↩ one
    /// further. Which match the search starts on depends on how fast the letters came. Keys as in `testFindInThread`.
    func testFindInPage() {
        // On iPhone the browser covers the thread, whose snapshot the fixture waits for and else quits over.
        app.launchEnvironment["FIXTURE_FLOWS"] = "1"
        launch("browser-page", settle: 8)
        let duo = environment["FLOW_DEVICE"] == "duo"
        let field = FlowElement(name: "find-field") { $0.textFields["Find in Page"].firstMatch }
        func expect(_ count: String, _ why: String) {
            XCTAssertTrue(anyElement("count", beginning: count).find(app).waitForExistence(timeout: 5), why)
        }
        // ⌘F is the page's once the reader is in it; beside a thread on iPad it is the thread's until then.
        step("tap-page", watching: []) { app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).tap() }
        step("hardware-keyboard", watching: []) { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        step("command-f", watching: [field]) { app.typeKey("f", modifierFlags: .command) }
        guard field.find(app).waitForExistence(timeout: 5) else { dump("find-field"); return XCTFail("⌘F did not open the page's find bar") }
        step("type", watching: [field]) { app.typeText("working") }
        guard let start = (1...3).first(where: { anyElement("count", beginning: "\($0) of 3").find(app).waitForExistence(timeout: 3) }) else {
            dump("count")
            return XCTFail("the search found no match")
        }
        step("shift-return", settle: 2, watching: [field]) {
            if duo { press(button("previous-match", "Previous match")) } else { app.typeKey("\n", modifierFlags: .shift) }
        }
        expect("\((start + 1) % 3 + 1) of 3", "⇧↩ goes to the match before")
        step("return", settle: 2, watching: [field]) { app.typeText("\n") }
        expect("\(start) of 3", "↩ goes on to the next match")
        step("return-again", settle: 2, watching: [field]) {
            if duo { app.typeText("\n") } else { app.typeKey("\n", modifierFlags: []) }
        }
        expect("\(start % 3 + 1) of 3", "the field kept the keyboard after ↩")
        step("close", watching: [field]) { press(button("close-find", "Close find")) }
        XCTAssertFalse(field.find(app).waitForExistence(timeout: 2), "the bar closes")
    }

    // MARK: Sending

    /// The composer takes focus, grows as a long message is typed, the message is sent and appears, and the reply streams in
    /// (thinking, then words) while the transcript stays on its tail.
    func testSendMessage() {
        launch("flow-send", settle: 6)
        let sent = anyElement("sent-message", beginning: "Please also add a test")
        step("focus", watching: [title, composer, send]) { focusComposer() }
        step("type", settle: 1.5, watching: [title, composer, send]) { type(sentence) }
        step("send", settle: 2, watching: [title, composer, send, sent]) { press(button("send-button", "Send")) }
        step("reply-streams", settle: 9, watching: [title, composer, sent]) {}
    }

    /// ⇧↩ on a hardware keyboard adds a line and sends nothing; ↩ sends as the Send button does.
    func testHardwareReturnSends() {
        launch("flow-send", settle: 6)
        let sent = anyElement("sent-message", beginning: "first line")
        step("focus", watching: [title, composer, send]) { focusComposer() }
        // The first hardware key only sends the simulator's on-screen keyboard away (testFindInThread).
        step("hardware-keyboard", watching: [title, composer]) { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        step("type", settle: 1.5, watching: [title, composer]) { type("first line") }
        step("shift-return", settle: 1.5, watching: [title, composer]) {
            app.typeKey("\n", modifierFlags: .shift)
            app.typeText("second")
        }
        XCTAssertEqual(composer.find(app).value as? String, "first line\nsecond", "⇧↩ adds a line")
        step("return", settle: 3, watching: [title, composer, send, sent]) { app.typeKey("\n", modifierFlags: []) }
        XCTAssertTrue(sent.find(app).waitForExistence(timeout: 5), "↩ sends")
        XCTAssertNotEqual(composer.find(app).value as? String, "first line\nsecond", "the draft went")
    }

    /// The composer grows with a long message and shrinks back as the field empties.
    func testComposerGrowAndShrink() {
        launch("flow-send", settle: 6)
        step("focus", watching: [title, composer, send]) { focusComposer() }
        step("grow", settle: 1.5, watching: [title, composer, send]) { type(sentence + " " + sentence) }
        step("shrink", settle: 1.5, watching: [title, composer, send]) {
            let field = composer.find(app)
            field.press(forDuration: 1.0)
            if app.menuItems["Select All"].waitForExistence(timeout: 3) { app.menuItems["Select All"].tap() }
            app.typeText(XCUIKeyboardKey.delete.rawValue)
        }
    }

    // MARK: Rows

    func testExpandRows() {
        launch("flow-send", settle: 6)
        let watched = [title, composer, send]
        for index in 1...2 {
            step("expand-\(index)", settle: 1.5, watching: watched) { press(folded) }
            step("collapse-\(index)", settle: 1.5, watching: watched) { press(unfolded) }
        }
    }

    // MARK: Menus

    /// Exercise the real picker against a local host that accepts model changes.
    func testModelLogoRail() {
        app.launchEnvironment["FIXTURE_SCREEN"] = "flow-send"
        app.launchEnvironment["FIXTURE_RESTORED"] = "1"
        app.launchEnvironment["FIXTURE_SCHEME"] = scheme
        app.launch()
        let chip = model.find(app)
        XCTAssertTrue(chip.waitForExistence(timeout: 20))
        chip.tap()
        let recent = app.buttons["Recent"].firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 10))
        recent.tap()
        let pi = app.buttons["Pi"].firstMatch
        XCTAssertTrue(pi.waitForExistence(timeout: 5))
        pi.tap()
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("missing-model")
        let noMatch = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No match' OR label BEGINSWITH 'No model'")).firstMatch
        XCTAssertTrue(noMatch.waitForExistence(timeout: 5))
        pi.tap()
        let sonnet = anyElement("model-row", beginning: "Claude Sonnet").find(app)
        XCTAssertTrue(sonnet.waitForExistence(timeout: 5))
        sonnet.tap()
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
        let updated = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model,' AND label CONTAINS 'Claude Sonnet'")).firstMatch
        XCTAssertTrue(updated.waitForExistence(timeout: 10))
    }

    func testRecentHarnessIdentity() {
        app.launchEnvironment["FIXTURE_SCREEN"] = "newthread-models-recent"
        app.launchEnvironment["FIXTURE_SCHEME"] = scheme
        app.launch()
        let chip = app.buttons.matching(NSPredicate(format: "label IN %@", ["Model", "Model and thinking"])).firstMatch
        let recent = app.buttons["Recent"].firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 20))
        recent.tap()
        let kestrel = anyElement("recent-kestrel", beginning: "anthropic/claude-opus-5, Kestrel · Anthropic").find(app)
        let pi = anyElement("recent-pi", beginning: "anthropic/claude-opus-5, Pi · Anthropic").find(app)
        XCTAssertTrue(kestrel.waitForExistence(timeout: 5))
        if !pi.waitForExistence(timeout: 5) {
            dump("recent-sources")
            return XCTFail("Missing Pi source in Recent")
        }
        XCTAssertLessThan(kestrel.frame.minY, pi.frame.minY)
        kestrel.tap()
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
        chip.tap()
        XCTAssertTrue(app.buttons["Kestrel"].firstMatch.wait(for: \.isSelected, toEqual: true, timeout: 5))
        app.buttons["Claude Code"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Open Settings ▸ Claude Code"].firstMatch.waitForExistence(timeout: 5))
    }

    /// The picker sheet opens half height with the thinking levels first; a level is picked, then the list is scrolled to a model.
    func testModelMenu() {
        launch("flow-send", settle: 6)
        let watched = [title, composer, send, model]
        guard has(model) else { return XCTFail("no model chip") }
        step("model-open", settle: 2, watching: watched) { press(model) }
        let high = anyElement("thinking-row", beginning: "High")
        step("thinking-pick", settle: 2, watching: watched) { press(high) }
        step("model-scroll", settle: 1.5, watching: watched) {
            app.collectionViews.firstMatch.swipeUp()
        }
        let sonnet = anyElement("model-row", beginning: "Claude Sonnet")
        step("model-pick", settle: 2.5, watching: watched) { press(sonnet) }
        if has(model) {
            // A picker that stays up closes with its own button.
            step("model-close", settle: 2, watching: watched) {
                let done = app.buttons.matching(NSPredicate(format: "label IN %@", ["Done", "Close", "Cancel"])).firstMatch
                if done.exists { done.tap() }
            }
        }
    }

    func testSlashAndSkillsMenus() {
        launch("flow-send", settle: 6)
        let watched = [title, composer, send]
        step("commands-open", settle: 1.5, watching: watched) { press(attach) }
        step("commands-pick", settle: 2, watching: watched) { press(button("commands", "Commands")) }
        step("commands-type", settle: 1.5, watching: watched) { type("re") }
        step("commands-clear", settle: 1.5, watching: watched) { type(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3)) }
        step("skills-open", settle: 1.5, watching: watched) { type("$de") }
        step("skills-clear", settle: 1.5, watching: watched) { type(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3)) }
    }

    /// ↩ and Tab on a hardware keyboard pick the open list's first match and send nothing. (Esc can't be delivered here:
    /// see testFindInThread; `SHComposerKey`'s unit tests cover it.)
    func testKeyboardPicksFromList() {
        launch("flow-send", settle: 6)
        let watched = [title, composer, send]
        step("focus", watching: watched) { focusComposer() }
        step("hardware-keyboard", watching: watched) { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        step("type-command", settle: 1.5, watching: watched) { type("/re") }
        step("return-picks", settle: 1.5, watching: watched) { app.typeKey("\n", modifierFlags: []) }
        XCTAssertEqual(composer.find(app).value as? String, "/review ", "↩ picks the first command")
        step("clear", settle: 1.5, watching: watched) { type(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8)) }
        step("type-again", settle: 1.5, watching: watched) { type("/comp") }
        step("tab-picks", settle: 1.5, watching: watched) { app.typeKey(XCUIKeyboardKey.tab, modifierFlags: []) }
        XCTAssertEqual(composer.find(app).value as? String, "/compact ", "Tab picks the first command")
    }

    // MARK: Images

    /// An image attached the way the picker's result is (the system's picker is another process); the composer grows by the
    /// chip row and shrinks again when the message goes.
    func testAttachImage() throws {
        let log = out.appendingPathComponent("autopilot-attach.log")
        try? FileManager.default.removeItem(at: log)
        app.launchEnvironment["FIXTURE_AUTOPILOT"] = "attach:1:1:8"
        app.launchEnvironment["FIXTURE_AUTOPILOT_LOG"] = log.path
        launch("flow-send", settle: 3)
        Thread.sleep(forTimeInterval: 8 + 4)
        let stamps = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Double($0.split(separator: " ")[0]) }
        XCTAssertEqual(stamps.count, 1, "the app attached \(stamps.count) images")
        for stamp in stamps { logUntouched("untouched-attach", start: stamp, end: stamp + 2) }
        step("type", settle: 1.5, watching: [title, composer, send]) { focusComposer(); type("Match the spacing in this screenshot") }
        step("send-with-image", settle: 4, watching: [title, composer, send]) { press(button("send-button", "Send")) }
    }

    /// A card's picture opened full size in the image viewer, then closed.
    func testImageViewer() {
        launch("thread-boards", settle: 6)
        let card = FlowElement(name: "card-picture") { $0.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Open A'")).firstMatch }
        step("viewer-open", settle: 2, watching: []) { press(card) }
        step("viewer-close", settle: 2, watching: [title, composer, send]) {
            let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Close viewer"])).firstMatch
            guard close.waitForExistence(timeout: 5) else { dump("viewer"); return XCTFail("no close button") }
            actionStamp(close)
        }
    }

    private func actionStamp(_ element: XCUIElement) { element.tap() }

    // MARK: Up next

    /// A message sent while the agent works waits in Up next; a queued message is edited and another deleted.
    func testQueue() {
        launch("flow-queue", settle: 6)
        let watched = [title, composer, send]
        let row = anyElement("queued-row", containing: "Also cover partial refunds")
        step("focus", watching: watched) { focusComposer() }
        step("type", settle: 1.5, watching: watched) { type("Keep the PR title short") }
        step("queue-add", settle: 2.5, watching: watched) { press(anyElementButton("queue-button", labels: ["Wait for the turn to end", "Queue", "Send"])) }
        step("edit-swipe", settle: 1.5, watching: watched) {
            guard row.find(app).waitForExistence(timeout: 8) else { dump("queue"); return XCTFail("no queued row") }
            row.find(app).swipeLeft()
        }
        step("edit-open", settle: 2, watching: watched) { press(button("edit", "Edit")) }
        step("edit-save", settle: 2.5, watching: watched) {
            let field = app.textFields["Message"].firstMatch.exists ? app.textFields["Message"].firstMatch : app.textViews["Message"].firstMatch
            if field.waitForExistence(timeout: 5) { field.tap(); field.typeText(" and cover refunds") }
            press(button("save", "Save"))
        }
        step("delete-swipe", settle: 1.5, watching: watched) {
            guard row.find(app).waitForExistence(timeout: 8) else { dump("queue-2"); return XCTFail("no queued row") }
            row.find(app).swipeLeft()
        }
        step("delete", settle: 2.5, watching: watched) { press(button("delete", "Delete")) }
    }

    private func anyElementButton(_ name: String, labels: [String]) -> FlowElement {
        FlowElement(name: name) { $0.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch }
    }

    // MARK: Question

    func testQuestion() {
        launch("flow-question", settle: 6)
        let watched = [title, composer]
        let option = anyElement("answer-option", beginning: "Compare, keep")
        step("choose", settle: 1.5, watching: watched) { press(option) }
        if has(button("answer", "Answer")) { step("answer", settle: 6, watching: watched) { press(button("answer", "Answer")) } }
        else { step("reply", settle: 6, watching: watched) {} }
    }

    // MARK: Subagents

    func testSubagents() {
        launch("flow-subagents", settle: 6)
        let watched = [title, composer, send]
        let header = FlowElement(name: "tray-header") { $0.buttons.matching(NSPredicate(format: "label ENDSWITH 'the subagents'")).firstMatch }
        if has(header) {
            step("tray-collapse", settle: 1.5, watching: watched) { press(header) }
            step("tray-expand", settle: 1.5, watching: watched) { press(header) }
        }
        let worker = anyElement("worker-row", beginning: "Restyle the desktop native thread view")
        step("open-run", settle: 2.5, watching: []) { press(worker) }
        let steerField = FlowElement(name: "steer") { $0.textFields.matching(NSPredicate(format: "label BEGINSWITH 'Steer'")).firstMatch }
        step("steer-focus", settle: 1.5, watching: []) { press(steerField) }
        step("steer-type", settle: 1.5, watching: []) { steerField.find(app).typeText("Keep the sidebar at 232pt") }
        step("steer-send", settle: 2.5, watching: []) { steerField.find(app).typeText("\n") }
        let back = FlowElement(name: "back") { $0.navigationBars.buttons.firstMatch }
        if has(back) { step("run-back", settle: 2.5, watching: [title, composer, send]) { press(back) } }
    }

    // MARK: Long threads

    /// Away up a long thread by flings, then back down to its tail.
    func testLongScroll() {
        launch("flow-long", settle: 8)
        let watched = [title, composer, send]
        for index in 1...3 { step("scroll-up-\(index)", settle: 1.2, watching: watched) { swipe(.down, velocity: .fast) } }
        for index in 1...3 { step("scroll-down-\(index)", settle: 1.2, watching: watched) { swipe(.up, velocity: .fast) } }
    }

    /// A reply streaming in while the reader is up the thread; Jump to latest follows it to its tail.
    func testStreamWhileAway() {
        launch("flow-long", settle: 8)
        let watched = [title, composer, send]
        step("focus", watching: watched) { focusComposer() }
        step("type", settle: 1.5, watching: watched) { type("Now tighten that up.") }
        step("send", settle: 3, watching: watched) { press(button("send-button", "Send")) }
        step("scroll-away", settle: 1.2, watching: watched) { swipe(.down, velocity: .fast); swipe(.down, velocity: .fast) }
        step("jump-while-streaming", settle: 4, watching: watched) { press(jump) }
    }

    // MARK: Keyboard

    /// The keyboard comes up under the field and goes away again; the thread follows it and the title stays put.
    func testKeyboard() {
        launch("flow-send", settle: 6)
        let watched = [title, composer, send]
        step("keyboard-show", settle: 2, watching: watched) { focusComposer() }
        step("keyboard-hide", settle: 2, watching: watched) {
            // A drag down the thread dismisses it as a person's does.
            let from = transcriptPoint(0.3), to = transcriptPoint(0.6)
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0)
        }
        step("keyboard-show-again", settle: 2, watching: watched) { focusComposer() }
    }
}
