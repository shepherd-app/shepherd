import XCTest

/// What a launch and a first open must not move: Home with a Mac that turns out offline, the composer's + on a host that takes no images,
/// and how long a design's tiles take to draw on a cold first open.
///
///   run-ui-flows.sh -f LaunchLeftoverFlows/LaunchHomeOffline,LaunchLeftoverFlows/ComposerPlus,SettingsDesignFlows/ThumbnailsColdTiming …
final class LaunchLeftoverFlows: FlowCase {
    /// A thread's row, the first thing under the offline notice: it must stay where the first frame put it.
    var threadRow: FlowElement {
        FlowElement(name: "thread-row") { app in
            let matches = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", self.threadTitle))
            return matches.allElementsBoundByIndex.filter { $0.exists && $0.frame.height > 0 }.min { $0.frame.minY < $1.frame.minY } ?? matches.firstMatch
        }
    }

    /// The home screen with the laptop offline (it fails its connection a moment after launch): the rows keep their place.
    func testLaunchHomeOffline() {
        launch("home", settle: 8, watching: [threadRow])
    }

    /// The same launch, looked at by the test as it starts (positions.log): the row's place from the first look to the last.
    func testLaunchHomeOfflinePositions() {
        launch("home", settle: 0.2, watching: [])
        sample("home", seconds: 8, [threadRow])
    }

    /// Looks at the watched elements every quarter second for `seconds` and writes each change of their frames, with the time it was
    /// first seen (seconds after the call), to positions.log: where things were while the screen settled, in numbers.
    func sample(_ label: String, seconds: TimeInterval, _ elements: [FlowElement]) {
        let started = Date()
        var last: [String] = []
        var changes: [String] = []
        repeat {
            let now = elements.map { element -> String in
                let found = element.find(app)
                guard found.exists else { return "\(element.name) none" }
                let f = found.frame
                return "\(element.name) x=\(Int(f.minX.rounded())) y=\(Int(f.minY.rounded())) w=\(Int(f.width.rounded()))"
            }
            if now != last { last = now; changes.append(String(format: "%.1fs: ", Date().timeIntervalSince(started)) + now.joined(separator: "; ")) }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date().timeIntervalSince(started) < seconds
        let line = "\(label) \(environment["FLOW_DEVICE"] ?? "") \(environment["FLOW_POSE"] ?? "") \(scheme): \(changes.joined(separator: " | "))\n"
        let file = out.appendingPathComponent("positions.log")
        if let handle = try? FileHandle(forWritingTo: file) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
        else { try? line.write(to: file, atomically: true, encoding: .utf8) }
    }

    /// The + of the thread's composer: where it is, and the message box beside it.
    var plus: FlowElement { .label("plus", "Attach images", "Attach and commands") }

    /// The thread of a host that takes no images and has no commands (build-01's), opened from launch: it has no + from the first frame, and
    /// the message box starts where it stays.
    func testComposerPlusNoImages() {
        launch("thread-no-images", settle: 8, watching: [titleOf("Fix terminal output buffer"), composer, send, plus])
    }

    func testComposerPlusNoImagesPositions() {
        launch("thread-no-images", settle: 0.2, watching: [])
        sample("no-images", seconds: 8, [composer, plus])
    }

    /// A thread of a host that takes images, whose agent is still starting (the saved session first, pi's own a few seconds on): the +
    /// is there from the first frame to the last.
    func testComposerPlusStarting() {
        launch("thread-starting", settle: 9, watching: [title, composer, send, plus])
    }

    func testComposerPlusStartingPositions() {
        launch("thread-starting", settle: 0.2, watching: [])
        sample("starting", seconds: 10, [composer, plus])
    }

    func titleOf(_ text: String) -> FlowElement { .topmost("title", type: .staticText, label: text) }
}

extension SettingsDesignFlows {
    /// The Designs tiles' frames, in points.
    func tileRects() -> [CGRect] {
        var seen = Set<String>()
        return app.buttons.allElementsBoundByIndex.filter { $0.exists && $0.frame.width > 120 && $0.frame.height > 150 && $0.label.contains(",") }
            .filter { phone || !$0.label.hasPrefix("Settings redesign") }
            .filter { seen.insert("\($0.label)\($0.frame)").inserted }.map(\.frame)
    }

    /// How many of `tiles` show a picture in the screen now, and how many there are (`countTiles`, without looking the tiles up).
    func drawnTiles(_ tiles: [CGRect]) -> (drawn: Int, total: Int) {
        let window = app.windows.firstMatch.frame
        let screens = XCUIScreen.screens.map { $0.screenshot().image }
        let screenshot = screens.first { abs($0.size.width - window.width) < 2 && abs($0.size.height - window.height) < 2 } ?? app.screenshot().image
        guard let cg = screenshot.cgImage else { return (0, 0) }
        let scale = CGFloat(cg.width) / window.width
        var drawn = 0
        for frame in tiles {
            let area = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: min(112, frame.height) * scale).integral
            guard let crop = cg.cropping(to: area.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))) else { continue }
            if Self.varied(crop) { drawn += 1 }
        }
        return (drawn, tiles.count)
    }

    /// A cold first open of the Designs list: how many seconds from launch until the first tile has a picture and until every tile does
    /// (tiles.log, "timing"). The pictures are looked at in screenshots about every half second, so a figure is good to about a second.
    func testThumbnailsColdTiming() {
        app.launchEnvironment["FIXTURE_COLD_PICTURES"] = "1"
        begin(designsScreen, settle: 0.5, watching: [])
        // From the end of the launch step (the app was started half a second before).
        let started = Date()
        var first: TimeInterval?
        var counts: [String] = []
        var last = ""
        // The tiles' frames once (looking them up is slow); afterwards only the screen is looked at.
        let tiles = tileRects()
        var (drawn, total) = drawnTiles(tiles)
        while Date().timeIntervalSince(started) < 90 {
            let seconds = Date().timeIntervalSince(started)
            if last != "\(drawn)/\(total)" { last = "\(drawn)/\(total)"; counts.append("\(last)@\(String(format: "%.1f", seconds))s") }
            if first == nil, drawn > 0 { first = seconds }
            if total > 0, drawn == total { break }
            (drawn, total) = drawnTiles(tiles)
        }
        let all = Date().timeIntervalSince(started)
        let line = "timing \(environment["FLOW_DEVICE"] ?? "") \(environment["FLOW_POSE"] ?? "") \(scheme): first tile \(first.map { String(format: "%.1f", $0) } ?? "never")s, "
            + "\(drawn)/\(total) drawn at \(String(format: "%.1f", all))s; \(counts.joined(separator: " "))\n"
        let file = out.appendingPathComponent("tiles.log")
        if let handle = try? FileHandle(forWritingTo: file) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
        else { try? line.write(to: file, atomically: true, encoding: .utf8) }
        XCTAssertGreaterThan(total, 0, "no Designs tile was found to look at")
        XCTAssertEqual(drawn, total, "\(total - drawn) of \(total) Designs tiles drew nothing")
    }
}
