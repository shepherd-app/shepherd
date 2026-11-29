import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import ShepherdProtocol
import ShepherdRemote

/// What finishing a capture made: its folder, its manifest, and the image the thread gets.
struct CaptureResult: Equatable {
    var id: String
    var folder: URL
    var manifest: CaptureManifest
    /// The frame with the ink on it, for the review panel.
    var frame: CGImage
    /// `contact-sheet.png`, prepared for a send (`NativeImagePreparation`).
    var sheet: NativeImage

    static func == (a: CaptureResult, b: CaptureResult) -> Bool { a.id == b.id && a.manifest == b.manifest }

    /// The text the thread gets, with `note` as its last paragraph.
    func text(note: String) -> String {
        manifest.summary(folder: CaptureSummary.abbreviate(folder.path), note: note).text
    }
}

enum CaptureShotError: LocalizedError {
    case noDisplay, notAllowed, failed(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: "That screen went away before the capture finished."
        case .notAllowed: "Shepherd needs Screen Recording to take the capture. Allow it in System Settings, then try again."
        case .failed(let why): "The screenshot didn't work: \(why)"
        }
    }
}

/// The one screenshot P1 takes, the ink drawn onto it, and the capture folder.
enum CaptureShot {
    /// A screen as the screenshot needs it, read from `NSScreen` on the main actor so the async
    /// work after never touches AppKit.
    struct Display: Sendable {
        var id: CGDirectDisplayID
        var pixelWidth: Int
        var pixelHeight: Int

        @MainActor init?(_ screen: NSScreen) {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            id = CGDirectDisplayID(number.uint32Value)
            pixelWidth = Int(screen.frame.width * screen.backingScaleFactor)
            pixelHeight = Int(screen.frame.height * screen.backingScaleFactor)
        }
    }

    /// The display, without the capture's own panels (`hiding`: the overlay and the capsule).
    /// Shepherd's other windows stay in, so a capture can show Shepherd itself.
    static func screenshot(of target: Display, hiding: Set<CGWindowID>) async throws -> CGImage {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureShotError.notAllowed }
        let displayID = target.id
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureShotError.failed(error.localizedDescription)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw CaptureShotError.noDisplay }
        let panels = content.windows.filter { hiding.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: panels)
        let configuration = SCStreamConfiguration()
        configuration.width = target.pixelWidth
        configuration.height = target.pixelHeight
        configuration.showsCursor = false
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } catch {
            throw CaptureShotError.failed(error.localizedDescription)
        }
    }

    /// The app in front and its front window's title (Screen Recording lets Shepherd read titles).
    static func frontmost() -> (app: String?, bundleID: String?, window: String?) {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return (nil, nil, nil)
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let title = windows.first {
            ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0
        }?[kCGWindowName as String] as? String
        return (app.localizedName, app.bundleIdentifier, title?.isEmpty == false ? title : nil)
    }

    // MARK: Drawing the marks

    /// What the marks are drawn with: the ink color, and the pin's fill and number colors.
    struct Ink {
        var color: CGColor
        var pinText: NSColor
        var pinRing: CGColor
        var lineWidth: CGFloat
        var pinDiameter: CGFloat
        var fontSize: CGFloat
    }

    /// `image` with the strokes and numbered pins drawn on it, mapped from the screen's points.
    static func draw(_ marks: CaptureMarks, on image: CGImage, screen: CGSize, ink: Ink) -> CGImage {
        let pixels = CGSize(width: image.width, height: image.height)
        let scale = CaptureMapping.scale(screen: screen, pixels: pixels)
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.draw(image, in: CGRect(origin: .zero, size: pixels))
        // Top-left origin, like the overlay.
        context.translateBy(x: 0, y: pixels.height)
        context.scaleBy(x: 1, y: -1)
        context.setStrokeColor(ink.color)
        context.setLineWidth(ink.lineWidth * scale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in marks.strokes {
            let points = stroke.points.map { CaptureMapping.pixel($0, screen: screen, pixels: pixels) }
            guard let first = points.first else { continue }
            context.beginPath()
            context.move(to: first)
            for point in points.dropFirst() { context.addLine(to: point) }
            context.strokePath()
        }
        for pin in marks.pins {
            let center = CaptureMapping.pixel(pin.point, screen: screen, pixels: pixels)
            drawPin(pin.number, at: center, diameter: ink.pinDiameter * scale, fontSize: ink.fontSize * scale, ink: ink, in: context)
        }
        return context.makeImage() ?? image
    }

    /// A numbered disc: the ink's fill, a light ring, the number centered.
    static func drawPin(_ number: Int, at center: CGPoint, diameter: CGFloat, fontSize: CGFloat, ink: Ink, in context: CGContext) {
        let rect = CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
        context.setFillColor(ink.color)
        context.fillEllipse(in: rect)
        context.setStrokeColor(ink.pinRing)
        context.setLineWidth(max(1, diameter / 12))
        context.strokeEllipse(in: rect)
        drawLabel("\(number)", centeredIn: rect, fontSize: fontSize, color: ink.pinText, in: context)
    }

    /// Text centered in `rect`, in a context whose origin is top-left.
    static func drawLabel(_ text: String, centeredIn rect: CGRect, fontSize: CGFloat, color: NSColor, in context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold), .foregroundColor: color]
        let string = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(string)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.saveGState()
        // CoreText draws with a bottom-left origin: flip back inside the rect.
        context.translateBy(x: rect.midX - bounds.width / 2 - bounds.minX, y: rect.midY + bounds.height / 2 + bounds.minY)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// The contact sheet: in P1 the one frame with its "#1" chip in the corner.
    static func contactSheet(_ frame: CGImage, chip: CaptureSheetChip) -> CGImage {
        let size = CGSize(width: frame.width, height: frame.height)
        guard let context = CGContext(data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return frame }
        context.draw(frame, in: CGRect(origin: .zero, size: size))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let unit = max(1, size.width / 1200)
        let rect = CGRect(x: chip.inset * unit, y: chip.inset * unit, width: chip.width * unit, height: chip.height * unit)
        context.setFillColor(chip.fill)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: chip.radius * unit, cornerHeight: chip.radius * unit, transform: nil))
        context.fillPath()
        drawLabel("#1", centeredIn: rect, fontSize: chip.fontSize * unit, color: chip.text, in: context)
        return context.makeImage() ?? frame
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Writes `<captures>/<id>.capture/` with the frame, the contact sheet, `capture.json` and
    /// `summary.md` (the text without a note), and prepares the sheet for a send.
    static func write(frame: CGImage, sheet: CGImage, manifest: CaptureManifest, into captures: URL) throws -> (URL, NativeImage) {
        let folder = captures.appendingPathComponent("\(manifest.id).capture", isDirectory: true)
        let frames = folder.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        guard let framePNG = png(frame), let sheetPNG = png(sheet) else { throw CaptureShotError.failed("couldn't encode the image") }
        try framePNG.write(to: frames.appendingPathComponent("frame-01.png"))
        try sheetPNG.write(to: folder.appendingPathComponent("contact-sheet.png"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: folder.appendingPathComponent("capture.json"))
        let summary = manifest.summary(folder: CaptureSummary.abbreviate(folder.path), note: "").text
        try Data((summary + "\n").utf8).write(to: folder.appendingPathComponent("summary.md"))
        let prepared = try NativeImagePreparation.prepare(sheetPNG, name: "contact-sheet.png")
        return (folder, prepared)
    }
}

/// The contact sheet's "#1" chip, in points of a 1200-wide frame (scaled to the real one).
struct CaptureSheetChip {
    var fill: CGColor
    var text: NSColor
    var inset: CGFloat
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
    var fontSize: CGFloat
}
