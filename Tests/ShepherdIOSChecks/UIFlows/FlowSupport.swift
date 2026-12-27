import XCTest

/// A rectangle in the app window's points, as the accessibility tree reports it.
struct FlowRect: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    init(_ frame: CGRect) {
        x = Double(frame.minX)
        y = Double(frame.minY)
        w = Double(frame.width)
        h = Double(frame.height)
    }
}

/// One thing that should stay still while a step runs: where it was before the step and where it settled.
/// The analyzer (analyze-flow.swift) finds it again in every recorded frame of the step.
struct FlowWatch: Codable {
    var name: String
    var before: FlowRect?
    var after: FlowRect?
    /// The step tapped this element: its press highlight is the system's, so it may change look while it is pressed.
    var tapped: Bool = false
}

struct FlowStep: Codable {
    var flow: String
    var name: String
    /// Wall-clock seconds since 1970 when the step's action began (a tap: just before it was sent).
    var start: Double
    /// When the step ended, after its settle wait.
    var end: Double
    /// Seconds the step waited after its action for the screen to settle.
    var settle: Double
    /// A first launch, before the app knows the hinge: the analyzer reports it but does not count it.
    var firstLaunch: Bool
    /// The step scrolls: the screen is meant to pass through states between its first and last frame.
    var scrolls: Bool
    /// False for a step the app ran itself (`logUntouched`): its frame timing has nothing of XCUITest's in it.
    var touched: Bool
    var watches: [FlowWatch]
    /// The screen's window when the step ended. A step that turns the screen or changes the Duo's pose ends in another shape than
    /// it began in; run-ui-flows.sh analyzes each shape of window on its own.
    var window: FlowRect?
}

struct FlowLog: Codable {
    var device: String
    var pose: String
    var scheme: String
    var window: FlowRect?
    var steps: [FlowStep] = []
}

/// How a step finds an element to watch. Looked up before and after the action, never while it runs
/// (a lookup snapshots the app, which would slow the very frames being recorded).
struct FlowElement {
    let name: String
    let find: (XCUIApplication) -> XCUIElement

    static func label(_ name: String, _ labels: String...) -> FlowElement {
        FlowElement(name: name) { app in
            app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        }
    }

    /// The match nearest the window's top: a thread's title is in its header and again in the sidebar's row.
    static func topmost(_ name: String, type: XCUIElement.ElementType, label: String) -> FlowElement {
        FlowElement(name: name) { app in
            let matches = app.descendants(matching: type).matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex
            return matches.filter { $0.exists && $0.frame.height > 0 }.min { $0.frame.minY < $1.frame.minY } ?? app.descendants(matching: type)[label]
        }
    }
}

/// Launches the fixture app (Tests/ShepherdIOSChecks/ThreadSimulatorFixture.swift) and drives it with real taps and swipes while
/// `run-ui-flows.sh` records the screen. Every step is logged with its wall-clock start and the watched elements' frames before and
/// after, so the analyzer can tell what moved and what blinked between recorded frames.
///
/// Environment (TEST_RUNNER_ prefix on the xcodebuild command line): FLOW_OUT (the run's directory), FLOW_DEVICE, FLOW_POSE,
/// FLOW_SCHEME (light or dark), FLOW_THREAD (the open thread's title).
class FlowCase: XCTestCase {
    static let bundleID = "com.shepherd.ios-fixture"

    let environment = ProcessInfo.processInfo.environment
    var app: XCUIApplication!
    var windowFrame: FlowRect?
    /// Whether this process has run the app once already (the hinge it saw is remembered).
    nonisolated(unsafe) private static var primed = false
    private var isFirstLaunch = false
    /// When the last tap was sent: the step's start, as nearly as the log can say (the element lookup before it is not motion).
    private var actionMark: Double?
    private var tappedNames: Set<String> = []

    var threadTitle: String { environment["FLOW_THREAD"] ?? "Investigate SwiftUI live preview" }
    var scheme: String { environment["FLOW_SCHEME"] ?? "dark" }
    var out: URL { URL(fileURLWithPath: environment["FLOW_OUT"] ?? NSTemporaryDirectory()) }

    // The watched elements.
    var title: FlowElement { .topmost("title", type: .staticText, label: threadTitle) }
    var composer: FlowElement { FlowElement(name: "composer") { $0.textViews["Message to agent"].firstMatch } }
    var send: FlowElement { FlowElement(name: "send") { $0.buttons["Send"].firstMatch } }
    var paneButton: FlowElement { .label("pane-button", "Show side pane", "Hide side pane") }
    var sidebarButton: FlowElement { .label("sidebar-button", "Show sidebar", "Hide sidebar") }
    var more: FlowElement { .label("more", "More") }
    var pane: FlowElement { FlowElement(name: "pane") { $0.descendants(matching: .any).matching(identifier: "Side pane").firstMatch } }

    /// A button in a scroll view (a sidebar or Home row) whose label starts with `title`.
    func row(_ title: String) -> FlowElement {
        FlowElement(name: "row-\(title)") { app in
            app.scrollViews.descendants(matching: .button).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
    }

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: Self.bundleID)
        // An iPad turns with the device; a posed Duo turns itself (duopose), so only a landscape iPad or phone is asked to.
        if environment["FLOW_ORIENTATION"] == "landscape" { XCUIDevice.shared.orientation = .landscapeLeft }
    }

    // MARK: Steps

    /// Starts the fixture app on `screen` (a name from `run-simulator.sh --list`), as a logged step. By default as a returning
    /// user's launch: the app has run before on this device (one throwaway launch first). `firstLaunch` starts it knowing nothing.
    func launch(_ screen: String, settle: TimeInterval = 5, watching: [FlowElement]? = nil, firstLaunch: Bool = false) {
        if !firstLaunch, !Self.primed {
            Self.primed = true
            app.launchEnvironment["FIXTURE_SCREEN"] = "home"
            app.launch()
            Thread.sleep(forTimeInterval: 4)
        }
        app.launchEnvironment["FIXTURE_SCREEN"] = screen
        app.launchEnvironment["FIXTURE_SCHEME"] = scheme
        // The screen is already open in the first frame, as a relaunch restores it, not opened once the hosts answer.
        app.launchEnvironment["FIXTURE_RESTORED"] = "1"
        app.launchEnvironment["FIXTURE_HINGE_MEMORY"] = firstLaunch ? "forget" : "keep"
        isFirstLaunch = firstLaunch
        // The previous run's screen is gone before the step starts, so the recording shows the launch alone.
        app.terminate()
        Thread.sleep(forTimeInterval: 1.5)
        record("launch", settle: settle, watching: watching ?? [title, composer, send, paneButton], before: false) {
            app.launch()
        }
        windowFrame = screenFrame
    }

    /// Runs `action`, waits `settle` seconds, and logs the step with the watched elements' frames either side of it.
    func step(_ name: String, settle: TimeInterval = 1.5, watching: [FlowElement], _ action: () -> Void) {
        record(name, settle: settle, watching: watching, before: true, action)
    }

    func tap(_ element: FlowElement) {
        let found = element.find(app)
        XCTAssertTrue(found.waitForExistence(timeout: 10), "\(element.name) is not on screen")
        actionMark = Date().timeIntervalSince1970
        tappedNames.insert(element.name)
        found.tap()
    }

    /// Whether the element is on screen and can be tapped, for flows that only some poses have (the side pane needs regular width;
    /// a sidebar that is away still has its buttons in the accessibility tree, off to the side).
    func has(_ element: FlowElement) -> Bool {
        let found = element.find(app)
        return found.waitForExistence(timeout: 3) && found.isHittable
    }

    private func record(_ name: String, settle: TimeInterval, watching: [FlowElement], before: Bool, _ action: () -> Void) {
        let started = before ? measure(watching) : watching.map { FlowWatch(name: $0.name, before: nil, after: nil) }
        actionMark = nil
        tappedNames = []
        let began = Date().timeIntervalSince1970
        action()
        let start = actionMark ?? began
        Thread.sleep(forTimeInterval: settle)
        let end = Date().timeIntervalSince1970
        let ended = measure(watching)
        let watches = zip(started, ended).map { FlowWatch(name: $0.name, before: $0.before, after: $1.before, tapped: tappedNames.contains($0.name)) }
        let window = screenFrame
        append(FlowStep(flow: flowName, name: name, start: start, end: end, settle: settle, firstLaunch: name == "launch" && isFirstLaunch, scrolls: name.hasPrefix("scroll"), touched: true, watches: watches, window: window), window: window)
    }

    /// The screen: the app's largest window (a window the fixture frames at Split View's width is narrower than the screen).
    var screenFrame: FlowRect {
        FlowRect(app.windows.allElementsBoundByIndex.map(\.frame).max { $0.width * $0.height < $1.width * $1.height } ?? app.windows.firstMatch.frame)
    }

    private func measure(_ watching: [FlowElement]) -> [FlowWatch] {
        watching.map { element in
            let found = element.find(app)
            return FlowWatch(name: element.name, before: found.exists ? FlowRect(found.frame) : nil, after: nil)
        }
    }

    var flowName: String {
        name.replacingOccurrences(of: "-[", with: "").replacingOccurrences(of: "]", with: "").split(separator: " ").last.map(String.init) ?? name
    }

    /// Logs a step the app made itself (`FIXTURE_AUTOPILOT`), which the test never touched: nothing of the test's own (taps,
    /// accessibility snapshots) is running while it moves.
    func logUntouched(_ name: String, start: Double, end: Double) {
        append(FlowStep(flow: flowName, name: name, start: start, end: end, settle: end - start, firstLaunch: false, scrolls: false, touched: false, watches: [], window: screenFrame),
               window: screenFrame)
    }

    private func append(_ step: FlowStep, window: FlowRect) {
        let file = out.appendingPathComponent("events.json")
        var log = (try? JSONDecoder().decode(FlowLog.self, from: Data(contentsOf: file)))
            ?? FlowLog(device: environment["FLOW_DEVICE"] ?? "", pose: environment["FLOW_POSE"] ?? "", scheme: scheme, window: nil)
        log.window = window
        log.steps.append(step)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? encoder.encode(log).write(to: file)
    }

    // MARK: Poses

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

    // MARK: Gestures

    func swipe(_ direction: Direction, velocity: XCUIGestureVelocity = .default) {
        let window = app.windows.firstMatch
        // Within the thread's column: the middle of the right half of the window.
        let point = window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        let from = direction == .up ? CGVector(dx: 0, dy: 160) : CGVector(dx: 0, dy: -160)
        let start = point.withOffset(from)
        let end = point.withOffset(CGVector(dx: 0, dy: -from.dy))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
    }

    enum Direction { case up, down }
}
