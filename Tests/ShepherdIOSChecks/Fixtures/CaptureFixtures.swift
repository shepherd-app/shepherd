import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FixtureCatalog {
    /// A screen capture sent from the Mac (MobileCapture): a video card (poster, ▶, duration) and the note, then the agent's answer.
    /// The fixture host serves no image bytes, so the poster is its placeholder.
    static var capture: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        return [FixtureScreen(name: "thread-capture", hosts: ThreadFixtures.hosts(preview: CaptureFixture.snapshot()), routes: [.thread(thread)])]
    }
}

enum CaptureFixture {
    typealias F = FixtureData

    static func snapshot() -> NativeThreadSnapshot {
        let summary = CaptureSummary(duration: 33, app: "Browser", window: "Checkout · acme-web", folder: "~/captures/7f3a.capture",
                                     frames: [.init(number: 1, at: 2, said: ["So this is checkout with the window narrow."]),
                                              .init(number: 2, at: 10, strokes: 1, pins: [1], said: ["But the pay button sticks out of the card."])],
                                     note: "Only on the narrow window. Wide is fine.")
        // The agent's images: the contact sheet and the marked frame. The person never sees them; the card's poster is cut from them.
        let sheet = NativeThreadBlock(kind: .unsupportedImage, text: "", imageID: "capture-sheet", mimeType: "image/png",
                                      width: 2000, height: 640, byteCount: 400_000)
        let frame = NativeThreadBlock(kind: .unsupportedImage, text: "", imageID: "capture-frame-02", mimeType: "image/png",
                                      width: 1600, height: 1000, byteCount: 300_000)
        let capture = NativeThreadMessage(entryID: "m1", role: "user", blocks: [NativeThreadBlock(kind: .text, text: summary.text), sheet, frame],
                                          timestamp: F.start)
        return F.snapshot([
            capture,
            F.assistant("m2", "In #2 (0:10) the pay button is 368 px wide inside the 360 px card: `width: 100%` adds the padding back. "
                        + "Fixing it in summary.css.", at: 60_000),
        ])
    }
}
