import AppKit
import ShepherdSpeech
import AVFoundation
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

    /// The same page with the pay button pushed out of its card: what the window looks like narrower.
    static func narrowPage() -> CGImage {
        let base = page()
        let context = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        context.translateBy(x: 0, y: CGFloat(base.height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 0.97, alpha: 1))
        context.fill(CGRect(x: 1500, y: 300, width: 900, height: 760))
        context.setFillColor(CGColor(gray: 0.93, alpha: 1))
        context.fill(CGRect(x: 1500, y: 300, width: 560, height: 900))
        context.setFillColor(CGColor(gray: 0.12, alpha: 1))
        context.fill(CGRect(x: 1540, y: 1080, width: 700, height: 110))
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
        marks.add(.stroke(ring), at: 9, start: 8)
        marks.add(.pin(CGPoint(x: 1122, y: 478)), at: 10)
        return marks
    }

    /// `pages` as a 14 s movie at 5 fps, each page shown for its seconds.
    static func writeMovie(_ pages: [(image: CGImage, until: TimeInterval)], to url: URL) async throws {
        let width = pages[0].image.width, height = pages[0].image.height
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let fps: Int32 = 5
        let end = pages.last!.until
        for index in 0..<Int(end * Double(fps)) {
            let time = Double(index) / Double(fps)
            let page = (pages.first { time < $0.until } ?? pages.last!).image
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = buffer!
            CVPixelBufferLockBaseAddress(pixels, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            context.draw(page, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData { await Task.yield() }
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 600))
        await writer.finishWriting()
    }

    /// A finished capture made the way `CaptureController.finish` makes one: a recording of the page
    /// (narrowed at 0:12), a click on Apply, the marks, built into key frames in `captures`.
    static func result(captures: URL? = nil) async throws -> CaptureResult {
        let root = try captures ?? makeScratchDirectory()
        let id = "7f3a2c1e9b04"
        let folder = root.appendingPathComponent("\(id).capture", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await writeMovie([(page(), 12), (narrowPage(), 14)], to: folder.appendingPathComponent(CaptureManifest.videoFile))
        let marks = marks()
        let card = CaptureRect(x: 750, y: 150, width: 330, height: 380)
        let window = CaptureRect(x: 60, y: 60, width: 1080, height: 630)
        let manifest = CaptureManifest(
            id: id, createdAt: Date(timeIntervalSince1970: 1_773_155_640), duration: 14,
            target: .init(app: "Browser", bundleID: "com.example.browser", window: "Checkout · acme-web", display: "Built-in Display",
                          screenWidth: screen.width, screenHeight: screen.height),
            frames: [], strokes: marks.strokes.map { var s = $0; s.window = card; return s }, pins: marks.pins,
            video: CaptureManifest.videoFile, videoOffset: 0, fps: 5,
            events: [.init(at: 0, kind: .front, text: "Checkout · acme-web", app: "Browser", window: window),
                     .init(at: 4.2, kind: .click, x: 1040, y: 330, text: "Apply", app: "Browser", window: window),
                     .init(at: 6, kind: .scroll, x: 600, y: 400, text: "down", app: "Browser", window: window),
                     .init(at: 11.6, kind: .key, text: "⌘R", app: "Browser")],
            transcript: CaptureTranscript(locale: "en-US", words: Self.spoken()))
        let output = try await CaptureBuilder.build(folder: folder, manifest: manifest, ink: CaptureController.ink(),
                                                    chip: CaptureController.sheetChip(),
                                                    executable: "/Applications/Shepherd.app/Contents/MacOS/Shepherd")
        let marked = output.manifest.frames.filter { $0.reasons.contains(.mark) }.compactMap { frame in
            output.framePNGs[frame.number].map { (number: frame.number, png: $0) }
        }
        return CaptureResult(id: id, folder: folder, manifest: output.manifest, thumbnails: output.thumbnails,
                             sheetImage: output.sheet, images: try CaptureResult.images(sheet: output.sheetPNG, frames: marked),
                             commands: output.commands, poster: output.poster)
    }

    /// What the person said while recording, word by word.
    static func spoken() -> [SpeechWord] {
        let lines: [(String, TimeInterval)] = [("So this is checkout with the window narrow.", 0.6), ("Promo works.", 4.4),
                                               ("But the pay button sticks out of the card, right here.", 8.2), ("Look.", 12.2),
                                               ("It jumps down when I make it narrower.", 12.8)]
        return lines.flatMap { text, start in
            text.split(separator: " ").enumerated().map { index, word in
                SpeechWord(text: String(word), start: start + Double(index) * 0.22, end: start + Double(index) * 0.22 + 0.18)
            }
        }
    }

    static func review(note: String = "Only on the narrow window. Wide is fine.") async throws -> CaptureReviewModel {
        let model = CaptureReviewModel(result: try await result())
        let payments = SpaceID(rawValue: "payments"), docs = SpaceID(rawValue: "docs")
        model.fill(threads: [
            .init(id: AgentID(rawValue: "a"), name: "Fix the checkout layout", detail: "payments, running", spaceID: payments),
            .init(id: AgentID(rawValue: "b"), name: "Refactor price formatting", detail: "payments, 12m", spaceID: payments),
            .init(id: AgentID(rawValue: "c"), name: "Onboarding docs pass", detail: "docs, yesterday", spaceID: docs),
        ], spaces: [.init(id: payments, name: "payments"), .init(id: docs, name: "docs")], projects: [
            .init(id: LogicalProjectRef(home: .local, id: ProjectID()), name: "Sample App", detail: "Project conversation"),
            .init(id: LogicalProjectRef(home: .local, id: ProjectID()), name: "Reading list", detail: "Paused, the capture waits until you resume"),
        ], suggested: AgentID(rawValue: "a"))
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
                                                canUndo: marks != nil, shortcut: KeyChord.bothCommand.display,
                                                level: state == "keys" ? nil : 0.62,
                                                heard: state == "start" ? nil : CaptureVoiceRelay.tail("But the pay button sticks out of the card, right here")),
                                   now: started.addingTimeInterval(state == "start" ? 1 : 14), undo: {}, cancel: {}, finish: {})
                    CaptureHints(shortcut: KeyChord.bothCommand.display, keysAvailable: state == "keys")
                }
            }
        }
    }

    @Test func finishing() async throws {
        let size = CGSize(width: 360, height: 110)
        try await Preview.renderMatrix("capture-finishing", size: size) {
            Self.backdrop(size) { CaptureFinishingNote() }
        }
    }

    @Test(arguments: ["allowed", "needed"])
    func permissions(_ state: String) async throws {
        let size = CGSize(width: 560, height: 440)
        try await Preview.renderMatrix("capture-permissions-\(state)", size: size) {
            Self.backdrop(size) {
                CapturePermissionsCard(screenRecording: state == "allowed", microphone: false, accessibility: false,
                                       computerUse: state == "allowed")
            }
        }
    }

    @Test(arguments: ["note", "empty"])
    func review(_ state: String) async throws {
        let model = try await Self.review(note: state == "empty" ? "" : "Only on the narrow window. Wide is fine.")
        let size = CGSize(width: 640, height: 760)
        try await Preview.renderMatrix("capture-review-\(state)", size: size) {
            Self.backdrop(size) { CaptureReviewCard(model: model) }
        }
    }

    /// On a short screen the frames and note scroll; the buttons stay in view.
    @Test func reviewOnAShortScreen() async throws {
        let model = try await Self.review()
        let size = CGSize(width: 640, height: 560)
        try await Preview.renderMatrix("capture-review-short-screen", size: size) {
            Self.backdrop(size) { CaptureReviewCard(model: model, maxHeight: CapturePanels.reviewMaxHeight(visibleHeight: 560)) }
        }
    }

    /// The capture waiting in the composer (CaptureDraft): one chip above the note.
    @Test func draftChip() async throws {
        let draft = CaptureDraft(try await Self.result())
        let size = CGSize(width: 760, height: 150)
        try await Preview.renderMatrix("capture-draft-chip", size: size) {
            Self.backdrop(size) {
                VStack(alignment: .leading, spacing: SH.Space.m) {
                    CaptureDraftChip(draft: draft) {}
                    Text("Only on the narrow window. Wide is fine.").font(.sh(.body)).foregroundStyle(Color.sh.textPrimary)
                }
                .padding(SH.Space.l)
                .frame(width: 700, alignment: .leading)
                .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.xl))
                .shBorder(Color.sh.lineStrong, radius: SH.Radius.xl)
            }
        }
    }

    @Test func destination() async throws {
        let model = try await Self.review()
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
        // A capture in the (scratch) captures folder, so Keep counts it.
        _ = try await Self.result(captures: ShepherdPaths.capturesDirectory())
        try await Preview.render("capture-settings", size: CGSize(width: 1280, height: 900)) {
            SettingsView(vm: workspace.vm)
        }
    }

    /// The thread's card (CaptureThread) as the person sees it: a video card, read back from the text a
    /// capture sends. "here": recorded on this Mac (the poster is the video's first frame); "elsewhere": the
    /// poster cut from the images the message carries. The images and the block are never drawn.
    @Test(arguments: ["here", "elsewhere"])
    func threadCard(_ place: String) async throws {
        let result = try await Self.result(captures: place == "here" ? ShepherdPaths.capturesDirectory() : nil)
        let text = result.text(note: "Only on the narrow window. Wide is fine.")
        let message = NativeThreadMessage(entryID: "u1", role: "user", blocks: [NativeThreadBlock(kind: .text, text: text)])
        let capture = try #require(nativeUserBubbles(message).first?.capture)
        let images = NativeThreadImages()
        let refs = result.images.enumerated().map { index, image -> NativeImageRef in
            let id = NativeThreadImages.localID(UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, index)
            images.hold(local: id, image.data)
            let rep = NSBitmapImageRep(data: image.data)
            return NativeImageRef(id: id, mimeType: image.mimeType, width: rep?.pixelsWide, height: rep?.pixelsHigh, byteCount: image.data.count)
        }
        let size = CGSize(width: 880, height: 560)
        try await Preview.renderMatrix("capture-thread-card-\(place)", size: size, ready: { images.heldBytes >= 0 }) {
            VStack(alignment: .leading, spacing: 18) {
                Text("The card now has a fixed width of 360 and the button fills it. Can you check a narrow window too?").font(.sh(.body))
                UserTurn(bubbles: [UserTurn.Bubble(text: capture.note, images: refs.count, caption: "3:14 PM", pending: false,
                                                   imageRefs: refs, capture: capture)], hover: MessageHover(hovering: true))
            }
            .environment(\.threadImages, images)
            .frame(width: 820, alignment: .leading)
            .padding(30)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.sh.bgWindow)
        }
    }

    /// The viewer (CaptureViewer): the video, the timeline with its ticks, and what was said and done, the
    /// sentence being spoken highlighted. "video" is paused on its poster (an AVKit layer a cached display
    /// doesn't draw once playing); "no-video" is a capture past its video's Keep time.
    @Test(arguments: ["video", "no-video"])
    func viewer(_ state: String) async throws {
        let result = try await Self.result()
        if state == "no-video" { try FileManager.default.removeItem(at: result.folder.appendingPathComponent(CaptureManifest.videoFile)) }
        let model = try CaptureViewerModel(folder: result.folder)
        if state == "video", let said = model.rows.first(where: { $0.text.contains("sticks out") }) {
            model.playback.seek(said.at)
            if model.playback.playing { model.playback.toggle() }
        }
        let size = CGSize(width: 1400, height: 860)
        try await Preview.renderMatrix("capture-viewer-\(state)", size: size) {
            CaptureViewer(model: model).frame(width: size.width, height: size.height)
        }
    }

    /// The contact sheet and summary the agent gets, written next to the previews to look at.
    @Test func agentSheet() async throws {
        let result = try await Self.result()
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHEPHERD_PREVIEW_DIR"] ?? NSTemporaryDirectory())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(contentsOf: result.folder.appendingPathComponent("contact-sheet.png")).write(to: dir.appendingPathComponent("capture-agent-sheet.png"))
        try Data(result.text(note: "Only on the narrow window. Wide is fine.").utf8).write(to: dir.appendingPathComponent("capture-agent-text.txt"))
        #expect(result.images.count >= 2)
    }
}
