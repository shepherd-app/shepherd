import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdUI

/// Screen capture (CapturePermissions, CaptureStart, CaptureRecording, CaptureReview,
/// CaptureDestination, CaptureSettings, CaptureThread), in both appearances. The frame is a page the
/// test draws, with marks drawn on it by the same code a finished capture uses, and the thread's
/// card is read from the text a capture sends.
@Suite("Screen capture previews", .mainActorExclusive,
       .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR (without SHEPHERD_LIVE_MODEL) to render previews"))
@MainActor
struct CapturePreviewTests {
    /// A made-up checkout page, as a 1200×750pt screen at 2x.
    static let screen = CGSize(width: 1200, height: 750)

    static func page() -> CGImage {
        let width = Int(screen.width * 2), height = Int(screen.height * 2)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Top-left origin, as a screen reads.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        func fill(_ gray: CGFloat, _ rect: CGRect, _ radius: CGFloat) {
            context.setFillColor(CGColor(gray: gray, alpha: 1))
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }
        fill(0.97, CGRect(x: 0, y: 0, width: width, height: height), 0)
        fill(1, CGRect(x: 120, y: 120, width: 2160, height: 1260), 24)
        for row in 0..<5 { fill(0.88, CGRect(x: 240, y: 300 + row * 170, width: 1100, height: 96), 12) }
        fill(0.93, CGRect(x: 1500, y: 300, width: 660, height: 760), 20)
        fill(0.12, CGRect(x: 1560, y: 900, width: 680, height: 110), 14)
        return context.makeImage()!
    }

    /// A circle around the pay button, which sticks out of its card, and a pin on its edge.
    static func marks() -> CaptureMarks {
        var marks = CaptureMarks()
        let center = CGPoint(x: 950, y: 478), radius = CGSize(width: 220, height: 62)
        let ring = (0...48).map { step -> CGPoint in
            let angle = Double(step) / 48 * 2 * .pi + 0.3
            return CGPoint(x: center.x + radius.width * cos(angle), y: center.y + radius.height * sin(angle))
        }
        marks.add(.stroke(ring), at: 9)
        marks.add(.pin(CGPoint(x: 1122, y: 478)), at: 12)
        return marks
    }

    /// A finished capture made the way `CaptureController.finish` makes one, written to a scratch folder.
    static func result() throws -> CaptureResult {
        let marks = marks()
        let frame = CaptureShot.draw(marks, on: page(), screen: screen, ink: CaptureController.ink())
        let sheet = CaptureShot.contactSheet(frame, chip: CaptureController.sheetChip())
        let manifest = CaptureManifest(id: "7f3a2c1e9b04", createdAt: Date(timeIntervalSince1970: 0), duration: 14,
                                       target: .init(app: "Browser", bundleID: "com.example.browser", window: "Checkout · acme-web",
                                                     display: "Built-in Display", screenWidth: screen.width, screenHeight: screen.height,
                                                     pixelWidth: frame.width, pixelHeight: frame.height),
                                       frames: [.init(number: 1, at: 14, file: "frames/frame-01.png")], strokes: marks.strokes, pins: marks.pins)
        let captures = try makeScratchDirectory()
        let (folder, image) = try CaptureShot.write(frame: frame, sheet: sheet, manifest: manifest, into: captures)
        return CaptureResult(id: manifest.id, folder: folder, manifest: manifest, frame: frame, sheet: image)
    }

    static func review(note: String = "Only on the narrow window. Wide is fine.") throws -> CaptureReviewModel {
        let model = CaptureReviewModel(result: try result())
        let payments = SpaceID(rawValue: "payments"), docs = SpaceID(rawValue: "docs")
        model.fill(threads: [
            .init(id: AgentID(rawValue: "a"), name: "Fix the checkout layout", detail: "payments, running", spaceID: payments),
            .init(id: AgentID(rawValue: "b"), name: "Refactor price formatting", detail: "payments, 12m", spaceID: payments),
            .init(id: AgentID(rawValue: "c"), name: "Onboarding docs pass", detail: "docs, yesterday", spaceID: docs),
        ], spaces: [.init(id: payments, name: "payments"), .init(id: docs, name: "docs")], suggested: AgentID(rawValue: "a"))
        model.note = note
        return model
    }

    static func backdrop<V: View>(_ size: CGSize, @ViewBuilder _ content: () -> V) -> some View {
        content()
            .frame(width: size.width, height: size.height)
            .background(Color.sh.bgWindow)
    }

    @Test(arguments: ["start", "recording", "keys"])
    func capsule(_ state: String) async throws {
        let size = CGSize(width: 760, height: 150)
        let started = Date(timeIntervalSince1970: 1000)
        let marks = state == "start" ? nil : Self.marks().summary
        try await Preview.renderMatrix("capture-capsule-\(state)", size: size) {
            Self.backdrop(size) {
                VStack(spacing: SH.Space.s) {
                    CaptureCapsule(state: .init(startedAt: started, showsModes: state == "start", marks: marks,
                                                canUndo: marks != nil, shortcut: KeyChord.bothCommand.display),
                                   now: started.addingTimeInterval(state == "start" ? 1 : 14), undo: {}, cancel: {}, finish: {})
                    CaptureHints(shortcut: KeyChord.bothCommand.display, keysAvailable: state == "keys")
                }
            }
        }
    }

    @Test(arguments: ["allowed", "needed"])
    func permissions(_ state: String) async throws {
        let size = CGSize(width: 560, height: 360)
        try await Preview.renderMatrix("capture-permissions-\(state)", size: size) {
            Self.backdrop(size) {
                CapturePermissionsCard(screenRecording: state == "allowed", accessibility: false, computerUse: state == "allowed")
            }
        }
    }

    @Test(arguments: ["note", "empty"])
    func review(_ state: String) async throws {
        let model = try Self.review(note: state == "empty" ? "" : "Only on the narrow window. Wide is fine.")
        let size = CGSize(width: 640, height: 760)
        try await Preview.renderMatrix("capture-review-\(state)", size: size) {
            Self.backdrop(size) { CaptureReviewCard(model: model) }
        }
    }

    @Test func destination() async throws {
        let model = try Self.review()
        let size = CGSize(width: 560, height: 420)
        try await Preview.renderMatrix("capture-destination", size: size) {
            Self.backdrop(size) {
                CaptureDestinationMenu(model: model) {}
                    .shPopover()
            }
        }
    }

    @Test func settings() async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        workspace.vm.settings.screenCaptureEnabled = true
        workspace.vm.settingsSection = .experiments
        workspace.vm.experimentsPage = .screenCapture
        try await Preview.render("capture-settings", size: CGSize(width: 1280, height: 700)) {
            SettingsView(vm: workspace.vm)
        }
    }

    /// The thread's card (CaptureThread): the text a capture sends, read back by `nativeUserBubbles`, with its contact sheet.
    @Test func threadCard() async throws {
        let result = try Self.result()
        let text = result.text(note: "Only on the narrow window. Wide is fine.")
        let message = NativeThreadMessage(entryID: "u1", role: "user", blocks: [NativeThreadBlock(kind: .text, text: text)])
        let capture = try #require(nativeUserBubbles(message).first?.capture)
        let images = NativeThreadImages()
        let id = NativeThreadImages.localID(UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, 0)
        images.hold(local: id, result.sheet.data)
        let rep = NSBitmapImageRep(data: result.sheet.data)
        let ref = NativeImageRef(id: id, mimeType: result.sheet.mimeType, width: rep?.pixelsWide, height: rep?.pixelsHigh,
                                 byteCount: result.sheet.data.count)
        let size = CGSize(width: 880, height: 520)
        try await Preview.renderMatrix("capture-thread-card", size: size, ready: { images.heldBytes >= 0 }) {
            VStack(alignment: .leading, spacing: 18) {
                Text("The card now has a fixed width of 360 and the button fills it. Can you check a narrow window too?").font(.sh(.body))
                UserTurn(bubbles: [UserTurn.Bubble(text: capture.note, images: 1, caption: "3:14 PM", pending: false,
                                                   imageRefs: [ref], capture: capture)], hover: MessageHover(hovering: true))
            }
            .environment(\.threadImages, images)
            .frame(width: 820, alignment: .leading)
            .padding(30)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.sh.bgWindow)
        }
    }
}
