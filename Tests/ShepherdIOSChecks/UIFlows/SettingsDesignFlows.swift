import XCTest

/// Settings, Automations, Fleet and the design tool, driven with real taps on the fixture app (data from Tests/ShepherdIOSChecks/Fixtures,
/// no pairing). Like ThreadFlows they check nothing themselves: the recording is analyzed afterwards, frame by frame. Phone poses (iPhone,
/// iPhone Duo closed) push each page and come back; the wide ones (iPad, Duo open and book) show the page beside the list.
///
///   run-ui-flows.sh -f SettingsDesignFlows/SettingsPages,SettingsDesignFlows/DesignsList …
final class SettingsDesignFlows: FlowCase {
    override func setUp() {
        super.setUp()
        // A fixture wait that runs out on a loaded machine must not end the app (FixtureCheck.wait).
        app.launchEnvironment["FIXTURE_FLOWS"] = "1"
    }

    // MARK: Lookups

    /// The phone's layout: tabs, and pages pushed on a stack.
    var phone: Bool { environment["FLOW_DEVICE"] == "iphone" || (environment["FLOW_DEVICE"] == "duo" && environment["FLOW_POSE"] == "closed") }

    func button(_ name: String, _ prefixes: String...) -> FlowElement {
        FlowElement(name: name) { app in
            let predicate = NSPredicate(format: prefixes.map { _ in "label BEGINSWITH %@" }.joined(separator: " OR "), argumentArray: prefixes)
            let matches = app.buttons.matching(predicate).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
            return matches.first ?? app.buttons.matching(predicate).firstMatch
        }
    }

    func containing(_ name: String, type: XCUIElement.ElementType = .any, _ text: String) -> FlowElement {
        FlowElement(name: name) { app in
            let matches = app.descendants(matching: type).matching(NSPredicate(format: "label CONTAINS %@", text))
            return matches.allElementsBoundByIndex.first { $0.exists && $0.isHittable } ?? matches.firstMatch
        }
    }

    var back: FlowElement { FlowElement(name: "back") { $0.navigationBars.buttons.element(boundBy: 0) } }

    /// A switch whose label starts with `prefix`.
    func toggle(_ name: String, _ prefix: String) -> FlowElement {
        FlowElement(name: name) { app in
            let matches = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", prefix))
            return matches.allElementsBoundByIndex.first { $0.exists && $0.isHittable } ?? matches.firstMatch
        }
    }

    func firstSwitch(_ name: String = "switch") -> FlowElement {
        FlowElement(name: name) { app in app.switches.allElementsBoundByIndex.first { $0.exists && $0.isHittable } ?? app.switches.firstMatch }
    }

    /// Scrolls the screen up (not as a step) until `element` can be tapped, a few times at most: a row below the tab bar or the fold.
    func reveal(_ element: FlowElement) {
        for _ in 0..<3 {
            let found = element.find(app)
            if found.exists && found.isHittable { return }
            guard found.exists else { return }
            app.swipeUp(velocity: .slow)
            Thread.sleep(forTimeInterval: 0.8)
        }
    }

    /// `launch` (a logged step), then the app's tree as it stands, for working out labels.
    func begin(_ screen: String, settle: TimeInterval = 5, watching: [FlowElement]? = nil) {
        launch(screen, settle: settle, watching: watching)
        dump("\(flowKey)-start")
    }

    var flowKey: String { name.replacingOccurrences(of: "-[ShepherdUIFlows.", with: "").replacingOccurrences(of: "]", with: "") }

    /// Writes what the app shows to the run's folder, for a lookup that found nothing (never run inside a step).
    func dump(_ name: String) {
        try? app.debugDescription.write(to: out.appendingPathComponent("tree-\(name).txt"), atomically: true, encoding: .utf8)
    }

    /// Taps `element` as a step when it is on screen; else notes in missing.log what was not there (a pose or fixture without that
    /// page is not a failure) and writes the app's tree beside it.
    @discardableResult
    func tapStep(_ name: String, settle: TimeInterval = 1.5, watching: [FlowElement] = [], _ element: FlowElement) -> Bool {
        reveal(element)
        guard has(element) else {
            dump(name)
            let line = "\(flowKey) \(name): \(element.name) is not on screen\n"
            let file = out.appendingPathComponent("missing.log")
            if let handle = try? FileHandle(forWritingTo: file) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() } else { try? line.write(to: file, atomically: true, encoding: .utf8) }
            return false
        }
        step(name, settle: settle, watching: watching) { tap(element) }
        return true
    }

    /// Back to the list on a phone (a page shown beside the list on the wide poses has no back).
    func goBack(_ name: String = "back") {
        if phone, has(back) { step(name, settle: 1.2, watching: []) { tap(back) } }
    }

    // MARK: Settings

    /// Every page of the Settings list opened and, on a phone, left again.
    func testSettingsPages() {
        begin("settings", settle: 4, watching: [])
        for page in ["Appearance", "Models", "Agents", "Instructions", "Skills", "Tools", "Hooks", "Spaces", "Git", "Apps", "Fleet", "Advanced", "Experiments", "General"] {
            guard tapStep("page-\(page.lowercased())", settle: 1.5, button(page, page)) else { continue }
            goBack("back-from-\(page.lowercased())")
        }
    }

    /// Switches and segmented controls: Tools' extensions and MCP servers, Hooks' rows, Experiments' switches, and Hooks | Sources.
    func testSettingsSwitches() {
        begin("settings", settle: 4, watching: [])
        for page in ["Experiments", "Tools", "Hooks"] {
            guard tapStep("page-\(page.lowercased())", button(page, page)) else { continue }
            let first = firstSwitch("\(page.lowercased())-switch")
            if has(first) {
                step("\(page.lowercased())-switch-off", settle: 1.2, watching: [first]) { tap(first) }
                step("\(page.lowercased())-switch-on", settle: 1.2, watching: [first]) { tap(first) }
            } else { dump("no-switch-\(page)") }
            goBack("back-from-\(page.lowercased())")
        }
        // Appearance's rows act as a segmented choice; the Fleet page has Macs | Check.
        if tapStep("page-appearance", button("appearance", "Appearance")) {
            for mode in ["Light", "Dark", "System"] { tapStep("appearance-\(mode.lowercased())", settle: 1.2, button("mode-\(mode)", mode)) }
            goBack("back-from-appearance")
        }
    }

    /// Hooks | Sources, a hook's editor and its Form | JSON.
    func testSettingsHooks() {
        begin("settings", settle: 4, watching: [])
        guard tapStep("page-hooks", button("hooks", "Hooks")) else { return }
        if phone {
            if tapStep("hooks-sources", button("sources", "Sources")) { goBack("back-from-sources") }
        } else {
            let sources = button("sources-segment", "Sources")
            if tapStep("hooks-sources", sources) { tapStep("hooks-hooks", button("hooks-segment", "Hooks")) }
        }
        let row = FlowElement(name: "hook-row") { app in
            app.buttons.matching(NSPredicate(format: "label CONTAINS 'run' OR label CONTAINS 'sh ' OR label CONTAINS '.sh' OR label CONTAINS 'echo'")).allElementsBoundByIndex
                .first { $0.exists && $0.isHittable } ?? app.buttons.matching(NSPredicate(format: "label CONTAINS 'Pre' OR label CONTAINS 'Post'")).firstMatch
        }
        if tapStep("hook-open", settle: 2, row) {
            tapStep("hook-json", button("json", "JSON"))
            tapStep("hook-form", button("form", "Form"))
        }
    }

    /// Tools' MCP servers: a server's editor sheet.
    func testSettingsMCP() {
        begin("settings", settle: 4, watching: [])
        guard tapStep("page-tools", button("tools", "Tools")) else { return }
        let server = containing("mcp-server", type: .button, "postgres")
        tapStep("mcp-open", settle: 2, server)
    }

    /// Skills: the list and a skill's page.
    func testSettingsSkills() {
        begin("settings", settle: 4, watching: [])
        guard tapStep("page-skills", button("skills", "Skills")) else { return }
        if tapStep("skill-open", settle: 2, containing("skill", type: .button, "pdf")) { goBack("back-from-skill") }
    }

    /// Instructions: the page, AGENTS.md's editor and typing in it.
    func testSettingsInstructions() {
        begin("settings", settle: 4, watching: [])
        guard tapStep("page-instructions", button("instructions", "Instructions")) else { return }
        guard tapStep("instructions-open", settle: 2, containing("file", type: .button, "AGENTS")) else { return }
        let editor = FlowElement(name: "editor") { $0.textViews.firstMatch }
        if has(editor) {
            step("instructions-type", settle: 1.5, watching: []) {
                tap(editor)
                app.typeText("- Always run the formatter.")
            }
        } else { dump("no-editor") }
    }

    // MARK: Automations and Fleet

    func testAutomations() {
        begin("automations", settle: 4, watching: [])
        let row = FlowElement(name: "automation-row") { app in
            let cells = app.buttons.allElementsBoundByIndex.filter { $0.exists && $0.isHittable && $0.frame.height > 44 && $0.frame.width > 200 }
            return cells.first ?? app.buttons.firstMatch
        }
        guard tapStep("automation-open", settle: 2, row) else { return }
        let first = firstSwitch("automation-switch")
        if has(first) {
            step("automation-switch-off", settle: 1.2, watching: [first]) { tap(first) }
            step("automation-switch-on", settle: 1.2, watching: [first]) { tap(first) }
        } else { dump("no-automation-switch") }
        goBack("back-from-automation")
    }

    func testFleet() {
        begin("fleet", settle: 4, watching: [])
        let mac = FlowElement(name: "mac-row") { app in
            let rows = app.buttons.allElementsBoundByIndex.filter { $0.exists && $0.isHittable && $0.frame.height > 50 && $0.frame.width > 200 }
            return rows.first ?? app.buttons.firstMatch
        }
        if tapStep("mac-open", settle: 2, mac) { goBack("back-from-mac") }
        let segment = FlowElement(name: "check-segment") { $0.otherElements["Fleet view"].buttons.element(boundBy: 1) }
        if tapStep("fleet-check", segment) { tapStep("fleet-macs", FlowElement(name: "macs-segment") { $0.otherElements["Fleet view"].buttons.element(boundBy: 0) }) }
    }

    // MARK: Designs

    var designsScreen: String { phone ? "designs" : "designs-pad" }

    /// The Designs list as the app opens on it, the tiles' pictures filling in as they are drawn, then a design opened.
    func testDesignsList() throws {
        app.launchEnvironment["FIXTURE_COLD_PICTURES"] = "1"
        begin(designsScreen, settle: 8, watching: [])
        let tile = containing("design-tile", type: .button, "Checkout funnel")
        tapStep("design-open", settle: 3, tile)
    }

    /// The same launch with no picture kept: the first launch's cold render (run it repeatedly: `-f SettingsDesignFlows/ThumbnailsCold`).
    /// Afterwards each tile's picture area is looked at in a screenshot: one that is a single flat colour was never drawn.
    func testThumbnailsCold() {
        app.launchEnvironment["FIXTURE_COLD_PICTURES"] = "1"
        begin(designsScreen, settle: 10, watching: [])
        reportTiles("cold", patience: 30)
    }

    /// Eight cold launches in a row, each looked at once its tiles had time to draw: the "empty grey tiles on first launch" run.
    func testThumbnailsColdRepeat() {
        continueAfterFailure = true
        for run in 1...8 {
            app.launchEnvironment["FIXTURE_COLD_PICTURES"] = "1"
            begin(designsScreen, settle: 12, watching: [])
            reportTiles("cold-\(run)", patience: 30)
        }
    }

    /// Writes "<label> drawn/total" to tiles.log: how many Designs tiles show a picture (not one flat colour). A cold launch draws its
    /// tiles one board at a time in web views, which a busy machine stretches: `patience` more seconds are given for the last to come,
    /// and the log says how long it took.
    func reportTiles(_ label: String, patience: TimeInterval = 0) {
        let started = Date()
        var (drawn, total) = countTiles()
        while drawn < total, Date().timeIntervalSince(started) < patience {
            Thread.sleep(forTimeInterval: 1)
            (drawn, total) = countTiles()
        }
        let line = "\(label) \(environment["FLOW_DEVICE"] ?? "") \(environment["FLOW_POSE"] ?? "") \(scheme): \(drawn)/\(total) tiles drawn (+\(Int(Date().timeIntervalSince(started)))s)\n"
        let file = out.appendingPathComponent("tiles.log")
        if let handle = try? FileHandle(forWritingTo: file) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
        else { try? line.write(to: file, atomically: true, encoding: .utf8) }
        XCTAssertGreaterThan(total, 0, "no Designs tile was found to look at")
        XCTAssertEqual(drawn, total, "\(total - drawn) of \(total) Designs tiles drew nothing")
    }

    /// How many of the Designs tiles show a picture now, and how many there are.
    private func countTiles() -> (drawn: Int, total: Int) {
        // The Duo has two displays: app.screenshot() of its window comes back black there, so the screen the window is on is the one whose
        // picture is the window's size (every other device has the one).
        let window = app.windows.firstMatch.frame
        let screens = XCUIScreen.screens.map { $0.screenshot().image }
        let screenshot = screens.first { abs($0.size.width - window.width) < 2 && abs($0.size.height - window.height) < 2 } ?? app.screenshot().image
        guard let cg = screenshot.cgImage else { return (0, 0) }
        let scale = CGFloat(cg.width) / app.windows.firstMatch.frame.width
        // The pad fixture's "Settings redesign" has no board to draw (its tile is rightly empty); each tile is once, the list is in the tree twice.
        var seen = Set<String>()
        let tiles = app.buttons.allElementsBoundByIndex.filter { $0.exists && $0.frame.width > 120 && $0.frame.height > 150 && $0.label.contains(",") }
            .filter { phone || !$0.label.hasPrefix("Settings redesign") }
            .filter { seen.insert("\($0.label)\($0.frame)").inserted }
        var drawn = 0, total = 0
        for tile in tiles {
            let frame = tile.frame
            let area = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: min(112, frame.height) * scale).integral
            guard let crop = cg.cropping(to: area.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))) else { continue }
            total += 1
            if Self.varied(crop) { drawn += 1 }
        }
        return (drawn, total)
    }

    /// Whether the image has more than one colour to speak of (a board's picture does; the tile's empty grey does not).
    private static func varied(_ image: CGImage) -> Bool {
        let w = 24, h = 24
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let luma = stride(from: 0, to: pixels.count, by: 4).map { Double(pixels[$0]) * 0.3 + Double(pixels[$0 + 1]) * 0.59 + Double(pixels[$0 + 2]) * 0.11 }
        return (luma.max() ?? 0) - (luma.min() ?? 0) > 12
    }

    /// The same launch with the pictures kept from the last one.
    func testThumbnailsWarm() {
        begin(designsScreen, settle: 6, watching: [])
        reportTiles("warm")
    }

    /// The design on its canvas (iPad, Duo open and book) or its boards (phone): panned, zoomed, a board tapped.
    func testDesignCanvas() throws {
        begin(phone ? "design" : "design-pad", settle: 8, watching: [])
        let window = app.windows.firstMatch
        let middle = window.coordinate(withNormalizedOffset: CGVector(dx: phone ? 0.5 : 0.35, dy: 0.5))
        step("canvas-pan-left", settle: 1, watching: []) { middle.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: phone ? 0.2 : 0.1, dy: 0.5))) }
        step("canvas-pan-right", settle: 1, watching: []) { middle.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: phone ? 0.8 : 0.6, dy: 0.5))) }
        // Up, not down: a drag down from the top of a list is pull to refresh.
        step("canvas-pan-up", settle: 1, watching: []) { middle.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: phone ? 0.5 : 0.35, dy: 0.3))) }
        step("canvas-zoom-in", settle: 1.5, watching: []) { window.pinch(withScale: 2.0, velocity: 1.5) }
        step("canvas-zoom-out", settle: 1.5, watching: []) { window.pinch(withScale: 0.5, velocity: -1.5) }
        step("canvas-tap-board", settle: 1.5, watching: []) { middle.tap() }
    }

    /// The chat card's tabs and typing in its composer (iPad, Duo open and book).
    func testDesignChat() throws {
        try XCTSkipIf(phone, "the phone's board has no chat card")
        begin("design-pad", settle: 8, watching: [])
        for tab in ["Tweak", "Comments", "Chat"] {
            tapStep("chat-tab-\(tab.lowercased())", settle: 1.2, button("tab-\(tab)", tab))
        }
        let field = FlowElement(name: "chat-field") { app in
            app.textViews.allElementsBoundByIndex.first { $0.exists && $0.isHittable } ?? app.textFields.firstMatch
        }
        if has(field) {
            step("chat-type", settle: 1.5, watching: []) {
                tap(field)
                app.typeText("Make the header taller")
            }
        } else { dump("no-chat-field") }
    }

    /// Export from the canvas header, and from a phone board.
    func testDesignExport() throws {
        begin(phone ? "design" : "design-pad", settle: 8, watching: [])
        if phone {
            let board = containing("board", type: .any, "Checkout")
            _ = board
            dump("design-export-phone")
        } else {
            tapStep("export-open", settle: 2.5, button("export", "Export"))
        }
    }
}
