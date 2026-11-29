import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FixtureCatalog {
    /// A screen capture sent from the Mac (MobileCapture): the card with its contact sheet, label and note, then the agent's answer.
    /// The fixture host serves no image bytes, so the sheet is its sized placeholder.
    static var capture: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        return [FixtureScreen(name: "thread-capture", hosts: ThreadFixtures.hosts(preview: CaptureFixture.snapshot()), routes: [.thread(thread)])]
    }
}

enum CaptureFixture {
    typealias F = FixtureData

    static func snapshot() -> NativeThreadSnapshot {
        let summary = CaptureSummary(duration: 14, app: "Browser", window: "Checkout · acme-web", folder: "~/captures/7f3a.capture",
                                     frames: [.init(number: 1, at: 14, strokes: 1, pins: [1])], note: "Only on the narrow window. Wide is fine.")
        let sheet = NativeThreadBlock(kind: .unsupportedImage, text: "", imageID: "capture-sheet", mimeType: "image/png",
                                      width: 2000, height: 1250, byteCount: 400_000)
        let capture = NativeThreadMessage(entryID: "m1", role: "user", blocks: [NativeThreadBlock(kind: .text, text: summary.text), sheet],
                                          timestamp: F.start)
        return F.snapshot([
            capture,
            F.assistant("m2", "In #1 (0:14) the pay button is 368 px wide inside the 360 px card: `width: 100%` adds the padding back. "
                        + "Fixing it in summary.css.", at: 60_000),
        ])
    }
}
