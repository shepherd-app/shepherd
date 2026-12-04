import AppKit
import Foundation
import Testing
import ShepherdCore
import ShepherdRemote
@testable import ShepherdApp

/// Screen capture's pure parts: the both-⌘ gesture, its binding, pins against strokes, where a
/// mark lands on the frame, the manifest, and the suggested thread.
@Suite("Screen capture")
@MainActor
struct CaptureTests {
    // Measured on a Mac: 0x100108 with left ⌘ only, 0x100118 with both.
    static let none: UInt64 = 0x100
    static let left: UInt64 = 0x100108
    static let both: UInt64 = 0x100118
    static let right: UInt64 = 0x100110
    static let shift: UInt64 = 1 << 17

    // MARK: Both ⌘ keys

    /// The detector, fed one change at a time.
    final class Feed {
        var detector = BothCommandDetector()
        func callAsFunction(_ flags: UInt64, _ time: TimeInterval) -> Bool { detector.update(flags: flags, at: time) }
    }

    @Test func firesOnceWhenTheSecondCommandGoesDown() {
        let detector = Feed()
        #expect(!detector(Self.left, 0))
        #expect(detector(Self.both, 0.05))
        // Held, released one, pressed again: no second fire until both are up.
        #expect(!detector(Self.both, 0.1))
        #expect(!detector(Self.right, 0.2))
        #expect(!detector(Self.both, 0.6))
        #expect(!detector(Self.none, 0.7))
        #expect(detector(Self.both, 0.8))
    }

    @Test func anotherModifierIsAnotherChord() {
        let detector = Feed()
        #expect(!detector(Self.both | Self.shift, 0))
        // Shift let go with both ⌘ still down: still not, until they are released.
        #expect(!detector(Self.both, 0.1))
        #expect(!detector(Self.none, 0.2))
        #expect(detector(Self.both, 0.3))
    }

    @Test func aSecondPressWithinTheDebounceIsIgnored() {
        let detector = Feed()
        #expect(detector(Self.both, 10))
        #expect(!detector(Self.none, 10.1))
        #expect(!detector(Self.both, 10.3))
        #expect(!detector(Self.none, 10.35))
        #expect(detector(Self.both, 10.5))
    }

    @Test func oneCommandAloneNeverFires() {
        let detector = Feed()
        for (index, flags) in [Self.left, Self.none, Self.right, Self.none, Self.left].enumerated() {
            #expect(!detector(flags, Double(index)))
        }
    }

    // MARK: The binding

    @Test func theDefaultIsBothCommandKeys() {
        let keys = KeybindingsStore(store: Fixture.defaults())
        #expect(keys.chord(for: .screenCapture) == .bothCommand)
        #expect(keys.display(.screenCapture) == "⌘ ⌘")
        #expect(ShortcutAction.screenCapture.title == "Start or Finish Screen Capture")
        #expect(ShortcutAction.screenCapture.scope == .global)
        #expect(!ShortcutAction.screenCapture.reachesPastTerminals)
        #expect(ChordCaps.keys("⌘ ⌘") == ["⌘", "⌘"])
        #expect(ChordCaps.keys("⌥⇧C") == ["⌥", "⇧", "C"])
    }

    @Test func aRebindingPersistsAndResetRestoresBothCommand() throws {
        let store = Fixture.defaults()
        let keys = KeybindingsStore(store: store)
        let chord = KeyChord(key: "c", command: true, shift: true, option: true)
        #expect(keys.assign(chord, to: .screenCapture) == nil)
        #expect(KeybindingsStore(store: store).chord(for: .screenCapture) == chord)
        #expect(keys.reset(.screenCapture) == nil)
        #expect(keys.isDefault(.screenCapture))
        #expect(KeybindingsStore(store: store).chord(for: .screenCapture) == .bothCommand)
        // Back to both ⌘ by recording it: the default again, nothing stored.
        keys.assign(chord, to: .screenCapture)
        #expect(keys.assign(.bothCommand, to: .screenCapture) == nil)
        #expect(store.data(forKey: KeybindingsStore.defaultsKey) == nil)
        // The reserved key survives an encode and decode.
        let decoded = try JSONDecoder().decode(KeyChord.self, from: JSONEncoder().encode(KeyChord.bothCommand))
        #expect(decoded.isBothCommand && decoded.display == "⌘ ⌘")
    }

    @Test func bothCommandIsScreenCapturesAlone() {
        let keys = KeybindingsStore(store: Fixture.defaults())
        #expect(keys.validate(.bothCommand, for: .newAgent) == .reservedChord)
        // A chord Carbon can't register is refused for it; every app chord meets it.
        #expect(keys.validate(KeyChord(key: "k", command: true), for: .screenCapture) == .conflict(.commandPalette))
        #expect(CarbonKeyCode.code(for: "c") == 8)
        #expect(CarbonKeyCode.code(for: "return") == 36)
        #expect(CarbonKeyCode.code(for: "bothCommand") == nil)
    }

    // MARK: Pins and strokes

    @Test func aShortStillPressIsAPin() {
        let start = CGPoint(x: 100, y: 100)
        #expect(CaptureGesture.classify([start, CGPoint(x: 105, y: 108)], duration: 0.3) == .pin(start))
        #expect(CaptureGesture.classify([start], duration: 0.1) == .pin(start))
    }

    @Test func movingFarOrHoldingLongIsAStroke() {
        let start = CGPoint(x: 100, y: 100)
        let far = [start, CGPoint(x: 106, y: 100), CGPoint(x: 112, y: 100)]
        #expect(CaptureGesture.classify(far, duration: 0.2) == .stroke(far))
        // Moved 11.9pt then back: never 12 from the start, so still a pin.
        #expect(CaptureGesture.classify([start, CGPoint(x: 111.9, y: 100), start], duration: 0.2) == .pin(start))
        let slow = [start, CGPoint(x: 103, y: 100)]
        #expect(CaptureGesture.classify(slow, duration: 1.0) == .stroke(slow))
        #expect(CaptureGesture.classify([start], duration: 2) == nil)
        #expect(CaptureGesture.classify([], duration: 0) == nil)
    }

    @Test func marksCountUndoAndNumberPins() {
        var marks = CaptureMarks()
        #expect(marks.summary == nil)
        marks.add(.stroke([.zero, CGPoint(x: 30, y: 0)]), at: 1)
        marks.add(.pin(CGPoint(x: 5, y: 5)), at: 2)
        marks.add(.pin(CGPoint(x: 9, y: 9)), at: 3)
        #expect(marks.summary == "1 mark, 2 pins")
        #expect(marks.pins.map(\.number) == [1, 2])
        marks.undo()
        #expect(marks.summary == "1 mark, 1 pin")
        marks.add(.pin(CGPoint(x: 1, y: 1)), at: 4)
        #expect(marks.pins.map(\.number) == [1, 2])
    }

    // MARK: Mapping

    @Test func overlayPointsLandOnTheRetinaFrame() {
        let screen = CGSize(width: 1512, height: 982)
        let pixels = CGSize(width: 3024, height: 1964)
        #expect(CaptureMapping.pixel(CGPoint(x: 100, y: 50), screen: screen, pixels: pixels) == CGPoint(x: 200, y: 100))
        #expect(CaptureMapping.pixel(CGPoint(x: 1512, y: 982), screen: screen, pixels: pixels) == CGPoint(x: 3024, y: 1964))
        #expect(CaptureMapping.scale(screen: screen, pixels: pixels) == 2)
        #expect(CaptureMapping.pixel(.zero, screen: .zero, pixels: pixels) == .zero)
    }

    @Test func globalPointsBecomeTheScreensTopLeftPoints() {
        // A second screen to the right of and above the main one.
        let frame = CGRect(x: 1512, y: 200, width: 1920, height: 1080)
        #expect(CaptureMapping.local(CGPoint(x: 1512, y: 1280), screenFrame: frame) == .zero)
        #expect(CaptureMapping.local(CGPoint(x: 1612, y: 1180), screenFrame: frame) == CGPoint(x: 100, y: 100))
    }

    @Test func inkIsDrawnWhereItWasMarked() throws {
        // A white 200×100 frame of a 100×50pt screen: a pin at (50, 25)pt lands at (100, 50)px.
        let context = try #require(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let white = try #require(context.makeImage())
        var marks = CaptureMarks()
        marks.add(.pin(CGPoint(x: 50, y: 25)), at: 0)
        let ink = CaptureShot.Ink(color: CGColor(red: 1, green: 0, blue: 0, alpha: 1), pinText: .white,
                                  pinRing: CGColor(gray: 1, alpha: 1), lineWidth: 4, pinDiameter: 10, fontSize: 6)
        let drawn = CaptureShot.draw(marks, on: white, screen: CGSize(width: 100, height: 50), ink: ink)
        #expect(Self.redness(drawn, x: 100 - 7, y: 50) > 0.8)
        #expect(Self.redness(drawn, x: 20, y: 80) < 0.2)
    }

    /// How red the pixel at (x, y) from the top-left is: red minus green.
    static func redness(_ image: CGImage, x: Int, y: Int) -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return (Double(pixel[0]) - Double(pixel[1])) / 255
    }

    // MARK: Manifest and routing

    @Test func aManifestWithMissingFieldsStillReads() throws {
        let manifest = try JSONDecoder().decode(CaptureManifest.self, from: Data(#"{"id":"7f3a","target":{"app":"Browser"}}"#.utf8))
        #expect(manifest.id == "7f3a" && manifest.target.app == "Browser" && manifest.target.mode == "screen")
        #expect(manifest.frames.isEmpty && manifest.pins.isEmpty && manifest.version == 1)
    }

    @Test func theManifestWritesTheSummary() {
        var marks = CaptureMarks()
        marks.add(.stroke([.zero, CGPoint(x: 40, y: 0)]), at: 3, start: 2)
        marks.add(.pin(CGPoint(x: 1, y: 1)), at: 4)
        let manifest = CaptureManifest(id: "a", createdAt: Date(timeIntervalSince1970: 0), duration: 9,
                                       target: .init(app: "Browser", window: "Checkout"),
                                       frames: [.init(number: 1, at: 0, file: "frames/frame-01.png", reasons: [.start]),
                                                .init(number: 2, at: 4, file: "frames/frame-02.png", reasons: [.mark, .click]),
                                                .init(number: 3, at: 9, file: "frames/frame-03.png", reasons: [.end])],
                                       strokes: marks.strokes, pins: marks.pins,
                                       events: [.init(at: 0, kind: .front, text: "Checkout", app: "Browser"),
                                                .init(at: 3.5, kind: .click, x: 10, y: 10, text: "Apply", app: "Browser")])
        #expect(manifest.summary(folder: "~/c/a.capture", note: "Look").text == """
            [capture 0:09 · Browser “Checkout” · ~/c/a.capture]
            Look at the contact sheet first: the marks and clicks only make sense on the images.
            - #1 (0:00)
            - #2 (0:04) [clicked “Apply”] ✎① pin 1
            - #3 (0:09)
            Timeline:
            0:00 Browser “Checkout” in front
            0:03 drew ✎①
            0:03 clicked “Apply”
            0:04 dropped pin 1

            Look
            """)
        #expect(manifest.frameLines().map(\.text) == ["The start.", "Clicked “Apply”. Drew ✎① pin 1.", "The end."])
        #expect(manifest.frameLines().map(\.marked) == [false, true, false])
    }

    @Test func theSuggestionFollowsSendTo() {
        let a = AgentID(rawValue: "a"), b = AgentID(rawValue: "b"), c = AgentID(rawValue: "c")
        let now = Date(timeIntervalSince1970: 10_000)
        let recent = [a, b, c]
        #expect(CaptureRouting.suggestion(rule: .current, focused: b, lastSent: (c, now), recent: recent, now: now) == b)
        #expect(CaptureRouting.suggestion(rule: .lastSent, focused: b, lastSent: (c, now.addingTimeInterval(-60)), recent: recent, now: now) == c)
        // Over half an hour ago, or gone: the focused thread.
        #expect(CaptureRouting.suggestion(rule: .lastSent, focused: b, lastSent: (c, now.addingTimeInterval(-31 * 60)), recent: recent, now: now) == b)
        #expect(CaptureRouting.suggestion(rule: .lastSent, focused: b, lastSent: (AgentID(rawValue: "gone"), now), recent: recent, now: now) == b)
        #expect(CaptureRouting.suggestion(rule: .current, focused: nil, lastSent: nil, recent: recent, now: now) == a)
        #expect(CaptureRouting.suggestion(rule: .current, focused: nil, lastSent: nil, recent: [], now: now) == nil)
    }

    /// The review's To field: a Project is offered beside the threads, chosen only when nothing else is, and named as itself.
    @Test func aProjectIsADestinationButNeverTheDefaultOverAThread() throws {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let result = CaptureResult(id: "c1", folder: URL(fileURLWithPath: "/tmp/c1.capture"),
                                   manifest: CaptureManifest(id: "c1", createdAt: Date(), duration: 3, target: .init(), frames: [], strokes: [], pins: []),
                                   thumbnails: [], sheetImage: image, images: [], commands: nil, poster: image)
        let space = SpaceID(rawValue: "payments"), thread = AgentID(rawValue: "a")
        let ref = LogicalProjectRef(home: .local, id: ProjectID())
        let project = CaptureReviewModel.Project(id: ref, name: "Sample App", detail: "Paused, the capture waits until you resume")

        let model = CaptureReviewModel(result: result)
        model.fill(threads: [.init(id: thread, name: "Fix the checkout layout", detail: "payments, running", spaceID: space)],
                   spaces: [.init(id: space, name: "payments")], projects: [project], suggested: nil)
        #expect(model.destination == .thread(thread), "a thread stays the default")
        model.destination = .project(ref)
        #expect(model.destinationTitle == "Sample App")
        #expect(model.destinationDetail == "Paused, the capture waits until you resume")
        #expect(!model.destinationIsSuggested && model.canSend)

        let projectsOnly = CaptureReviewModel(result: result)
        projectsOnly.fill(threads: [], spaces: [], projects: [project], suggested: nil)
        #expect(projectsOnly.destination == .project(ref), "with no thread or space, the first Project")
    }

    @Test func theSwitchIsOffAndDecodesWithDefaults() {
        let store = Fixture.defaults()
        let settings = AppSettings(store: store)
        #expect(!settings.screenCaptureEnabled)
        #expect(settings.captureSendTo == .current)
        settings.screenCaptureEnabled = true
        settings.captureSendTo = .lastSent
        let reloaded = AppSettings(store: store)
        #expect(reloaded.screenCaptureEnabled && reloaded.captureSendTo == .lastSent)
        store.set("nonsense", forKey: AppSettings.Key.captureSendTo)
        #expect(AppSettings(store: store).captureSendTo == .current)
    }
}
