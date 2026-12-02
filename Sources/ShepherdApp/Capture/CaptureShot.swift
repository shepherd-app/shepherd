import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import ShepherdProtocol
import ShepherdRemote

/// What finishing a capture made: its folder, its manifest, the key frames for the review, and
/// the images the thread gets.
struct CaptureResult: Equatable {
    var id: String
    var folder: URL
    var manifest: CaptureManifest
    /// Each key frame as the agent sees it (inked, cropped), small, for the review's grid.
    var thumbnails: [CGImage]
    /// The contact sheet, for the draft's chip.
    var sheetImage: CGImage
    /// The contact sheet then up to three key frames with marks, prepared for a send
    /// (`NativeImagePreparation`), together within `NativeImage.maxBytesPerSend`.
    var images: [NativeImage]
    /// How the agent runs the `capture` command on this Mac; nil when it can't (no executable).
    var commands: CaptureSummary.Commands?
    /// The video's first frame: what the person sees of it before it plays.
    var poster: CGImage

    static func == (a: CaptureResult, b: CaptureResult) -> Bool { a.id == b.id && a.manifest == b.manifest }

    /// The text the thread gets, with `note` as its last paragraph.
    func text(note: String) -> String {
        manifest.summary(folder: CaptureSummary.abbreviate(folder.path), note: note, commands: commands).text
    }

    /// The capture's images that fit in a message already holding `existingCount` images of
    /// `existingBytes`: the sheet first, then each frame that still fits both the count and
    /// `NativeImage.maxBytesPerSend`. Nil when not even the sheet fits.
    static func fitting(_ images: [NativeImage], existingCount: Int, existingBytes: Int) -> [NativeImage]? {
        guard let sheet = images.first else { return nil }
        var count = existingCount, bytes = existingBytes
        func fits(_ image: NativeImage) -> Bool {
            count < NativeImage.maxPerSend && bytes + image.data.count <= NativeImage.maxBytesPerSend
        }
        guard fits(sheet) else { return nil }
        var chosen: [NativeImage] = []
        for image in images where fits(image) {
            chosen.append(image)
            count += 1
            bytes += image.data.count
        }
        return chosen
    }

    /// The key frames sent beside the sheet: those with marks, at most three.
    static let markedFramesSent = 3

    /// The sheet and up to `markedFramesSent` marked frames, each prepared, the whole within one send.
    static func images(sheet: Data, frames: [(number: Int, png: Data)]) throws -> [NativeImage] {
        var images = [try NativeImagePreparation.prepare(sheet, name: "contact-sheet.png")]
        var used = images[0].data.count
        let picked = frames.prefix(markedFramesSent)
        for (offset, frame) in picked.enumerated() {
            let left = picked.count - offset
            let budget = min(NativeImage.maxBytes, (NativeImage.maxBytesPerSend - used) / max(1, left))
            guard budget > 64 * 1024,
                  let image = try? NativeImagePreparation.prepare(frame.png, name: String(format: "frame-%02d.png", frame.number), maxBytes: budget)
            else { continue }
            images.append(image)
            used += image.data.count
        }
        return images
    }
}

enum CaptureShotError: LocalizedError {
    case noDisplay, notAllowed, failed(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: "That screen went away before the capture finished."
        case .notAllowed: "Shepherd needs Screen Recording to take the capture. Allow it in System Settings, then try again."
        case .failed(let why): "The recording didn't work: \(why)"
        }
    }
}

/// The screen a capture records, the app in front, and the ink drawn onto a frame.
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
    struct Ink: @unchecked Sendable {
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

    static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

}

/// The contact sheet's chips ("#3", "0:10") in points of a 1200-wide cell (scaled to the real
/// one), and the sheet's background and frame borders.
struct CaptureSheetChip: @unchecked Sendable {
    var fill: CGColor
    var background: CGColor
    var border: CGColor
    var text: NSColor
    var inset: CGFloat
    var height: CGFloat
    var radius: CGFloat
    var fontSize: CGFloat
}
