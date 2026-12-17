import XCTest

/// Pictures in a thread, each a real tap on the fixture app (Fixtures/ImageFixtures.swift, the `flow-images` host: it takes a send with
/// its pictures, saves them under ids and serves them back, as pi's host does). Like the other flows these check nothing themselves:
/// the recording is analyzed afterwards for a shift, a blink or a blank where a picture lands.
///
/// The system's photo picker is another process, so the picture reaches the composer as the picker's result does (`attach` in
/// FIXTURE_AUTOPILOT, ThreadSimulatorFixture.swift); everything after is touched.
final class ImageFlows: FlowCase {
    override var threadTitle: String { "Fix pay button jump on iPhone" }

    /// The lowest button on screen that begins with `label`: the newest picture, as the thread is on its tail. A picture scrolled out
    /// of the window has a frame but no point to tap, and asking XCUITest whether it is hittable fails the test instead of answering
    /// no (a wide window keeps more of the thread's older pictures in the tree), so only those whose frame is in the window are asked.
    private func button(_ name: String, beginning label: String) -> FlowElement {
        FlowElement(name: name) { app in
            let window = app.windows.firstMatch.frame
            let found = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).allElementsBoundByIndex
            let inWindow = found.filter { $0.exists && !$0.frame.isEmpty && window.contains($0.frame) }
            return inWindow.filter(\.isHittable).max { $0.frame.minY < $1.frame.minY } ?? app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        }
    }

    private func dump(_ name: String) {
        try? app.debugDescription.write(to: out.appendingPathComponent("dump-\(name).txt"), atomically: true, encoding: .utf8)
    }

    private func press(_ element: FlowElement) {
        guard element.find(app).waitForExistence(timeout: 8) else {
            dump(element.name)
            return XCTFail("\(element.name) is not on screen")
        }
        tap(element)
    }

    /// A picture attached, the message sent, its picture in the bubble from the first frame, then opened full size and closed again.
    func testAttachSendOpen() throws {
        let log = out.appendingPathComponent("autopilot-attach.log")
        try? FileManager.default.removeItem(at: log)
        app.launchEnvironment["FIXTURE_AUTOPILOT"] = "attachshot:1:1:5"
        app.launchEnvironment["FIXTURE_AUTOPILOT_LOG"] = log.path
        launch("flow-images", settle: 7)
        let watched = [title, composer, send]
        let chip = FlowElement(name: "attached") { $0.buttons["Remove shot-1.png"].firstMatch }
        guard chip.find(app).waitForExistence(timeout: 12) else { dump("attached"); return XCTFail("the picture never reached the composer") }
        let removeFrame = chip.find(app).frame
        // Duo reports 43.99999999999994 for a 44pt button at a fractional screen origin.
        let rounding = max(removeFrame.maxX.ulp, removeFrame.maxY.ulp)
        XCTAssertGreaterThanOrEqual(min(removeFrame.width, removeFrame.height) + rounding, 44, "Remove attachment needs a full touch target")
        if let stamp = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").first.flatMap({ Double($0.split(separator: " ")[0]) }) {
            logUntouched("untouched-attach", start: stamp, end: stamp + 2)
        }
        Thread.sleep(forTimeInterval: 1.5)
        // The sent picture is watched from the moment it exists: it must land where it settles, and never be gone once drawn (the local copy,
        // then the host's saved one under another id).
        nonisolated(unsafe) var sent = false
        let lowest = button("sent-picture", beginning: "Open Image")
        let sentPicture = FlowElement(name: "sent-picture") { sent ? lowest.find($0) : $0.buttons["no such picture"] }
        step("send", settle: 3, watching: watched + [sentPicture]) {
            sent = true
            press(FlowElement(name: "send-button") { $0.buttons["Send"].firstMatch })
        }
        let picture = lowest
        guard has(picture) else { dump("picture"); return XCTFail("the sent picture is not in its bubble") }
        step("open", settle: 2.5, watching: [title]) { press(picture) }
        let close = FlowElement(name: "close") { $0.buttons["Close"].firstMatch }
        guard has(close) else { dump("viewer"); return XCTFail("the viewer did not open") }
        // The viewer covers the composer and the picture while it is up, so only the header is watched through closing it; once it is gone
        // the thread must stand exactly as it did.
        step("back", settle: 2.5, watching: [title]) { press(close) }
    }

    /// The thread's own pictures: the sent ones in their bubbles, the agent's, scrolled through and one opened; stepping to the next.
    func testScrollAndStep() {
        launch("images-received", settle: 7)
        let watched = [title, composer, send]
        step("scroll-up", settle: 1.5, watching: watched) { swipe(.up) }
        step("scroll-down", settle: 1.5, watching: watched) { swipe(.down) }
        let first = button("picture", beginning: "Open Image 1")
        if has(first) {
            step("open", settle: 2.5, watching: [title]) { press(first) }
            let next = FlowElement(name: "next") { $0.buttons["Next image"].firstMatch }
            if has(next) { step("next", settle: 2, watching: []) { press(next) } }
            step("back", settle: 2.5, watching: [title]) { press(FlowElement(name: "close") { $0.buttons["Close"].firstMatch }) }
        }
    }
}
