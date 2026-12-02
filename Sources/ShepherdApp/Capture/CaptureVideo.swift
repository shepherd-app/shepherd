import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import ShepherdProtocol
import ShepherdRemote

/// Reading a capture's `recording.mov`: frames at exact moments with the ink drawn on as it stood
/// then, the samples the visual-change rule reads, and the grid sheets. Used by the builder after
/// a capture and by the `capture` command an agent runs.
enum CaptureVideo {
    enum Failure: LocalizedError {
        case noVideo(String)
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .noVideo(let why): why
            case .unreadable(let why): "The recording couldn't be read: \(why)"
            }
        }
    }

    /// The recording, or why there is none (a capture from before video, or one past its Keep time).
    /// It is always the folder's own `recording.mov`, a plain file: the manifest only says whether there was one.
    static func asset(folder: URL, manifest: CaptureManifest) throws -> AVURLAsset {
        guard manifest.video != nil else {
            throw Failure.noVideo("This capture has no video (it was taken before Shepherd recorded video); frames/ has its key frames.")
        }
        guard let url = try? CapturePaths.file(CaptureManifest.videoFile, in: folder) else {
            throw Failure.noVideo("The video was deleted (Settings ▸ Experiments ▸ Screen capture ▸ Keep); frames/ still has the key frames.")
        }
        return AVURLAsset(url: url)
    }

    /// The recording's length in capture time (its offset added).
    static func duration(_ asset: AVURLAsset, manifest: CaptureManifest) async throws -> TimeInterval {
        let length = try await asset.load(.duration).seconds
        return length.isFinite ? length + manifest.videoOffset : manifest.duration
    }

    /// A video time for a capture time, inside the recording.
    static func videoTime(_ at: TimeInterval, manifest: CaptureManifest, length: TimeInterval) -> CMTime {
        let last = max(0, length - manifest.videoOffset - 1.0 / 60)
        return CMTime(seconds: min(max(0, at - manifest.videoOffset), last), preferredTimescale: 600)
    }

    /// Reads frames one at a time, exact, as the screen showed them (no ink): a caller draws,
    /// writes or shrinks each before asking for the next, so a long span never sits in memory whole.
    struct FrameReader {
        let generator: AVAssetImageGenerator
        let manifest: CaptureManifest
        let length: TimeInterval

        init(_ asset: AVURLAsset, manifest: CaptureManifest) async throws {
            length = try await CaptureVideo.duration(asset, manifest: manifest)
            self.manifest = manifest
            generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }

        /// The frame on screen at `time` (capture time).
        func frame(at time: TimeInterval) async throws -> CGImage {
            do {
                return try await generator.image(at: videoTime(time, manifest: manifest, length: length)).image
            } catch {
                throw Failure.unreadable(error.localizedDescription)
            }
        }
    }

    /// Small gray samples every `1/fps` s (at most `maxSamples`), for `CaptureKeyframes.visualChanges`.
    static let sampleSize = (width: 48, height: 30)
    static let sampleFPS: Double = 4
    static let maxSamples = 600

    static func samples(_ asset: AVURLAsset, manifest: CaptureManifest) async throws -> [CaptureKeyframes.Sample] {
        let length = try await duration(asset, manifest: manifest)
        let span = max(0, length - manifest.videoOffset)
        let step = max(1 / sampleFPS, span / Double(maxSamples))
        let times = stride(from: 0, to: span, by: step).map { CMTime(seconds: $0, preferredTimescale: 600) }
        guard !times.isEmpty else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 96, height: 96)
        let tolerance = CMTime(seconds: step / 3, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var samples: [CaptureKeyframes.Sample] = []
        for await result in generator.images(for: times) {
            guard let image = try? result.image, let gray = gray(image) else { continue }
            samples.append(.init(at: result.requestedTime.seconds + manifest.videoOffset, gray: gray, width: sampleSize.width))
        }
        return samples.sorted { $0.at < $1.at }
    }

    static func gray(_ image: CGImage) -> [UInt8]? {
        let (width, height) = sampleSize
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    // MARK: Drawing

    /// `frame` with the ink as it stood at `time`, then cropped to `crop` (screen points) when given.
    static func render(_ frame: CGImage, at time: TimeInterval, manifest: CaptureManifest, ink: CaptureShot.Ink,
                       crop: CGRect?) -> (full: CGImage, shown: CGImage) {
        let marks = manifest.ink(at: time)
        let screen = manifest.target.screen
        let drawn = marks.isEmpty || screen.width <= 0 ? frame : CaptureShot.draw(marks, on: frame, screen: screen, ink: ink)
        guard let crop, screen.width > 0 else { return (drawn, drawn) }
        let rect = CaptureCrop.pixels(crop, screen: screen, pixels: CGSize(width: drawn.width, height: drawn.height))
        return (drawn, drawn.cropping(to: rect) ?? drawn)
    }

    /// `image` no wider or taller than `longest` pixels.
    static func scaled(_ image: CGImage, longest: Int) -> CGImage {
        let scale = Double(longest) / Double(max(image.width, image.height))
        guard scale < 1 else { return image }
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    /// The sheet the agent reads: `images` in a grid, each with its label chip at the top left and
    /// its time chip at the bottom right (CaptureSheet).
    static let sheetWidth: CGFloat = 2000
    static let sheetGap: CGFloat = sheetWidth * CaptureSheetGeometry.gapShare

    static func sheet(_ images: [CGImage], labels: [String], times: [String], chip: CaptureSheetChip, columns: Int? = nil) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let aspects = images.map { CGFloat($0.width) / CGFloat(max(1, $0.height)) }
        let aspect = min(max(aspects.reduce(0, +) / CGFloat(aspects.count), 0.75), 2.4)
        let grid = CaptureSheetLayout.grid(count: images.count, aspect: aspect, width: sheetWidth, gap: sheetGap, columns: columns)
        let width = Int(grid.size.width), height = Int(grid.size.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(chip.background)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Top-left origin, as the grid's rects are.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        let unit = max(1, grid.cell.width / 1200 * 1.6)
        for (index, image) in images.enumerated() {
            let cell = grid.rects[index]
            let fitted = fit(CGSize(width: image.width, height: image.height), in: cell)
            context.saveGState()
            // CGContext draws an image upright in a bottom-left space: flip it back inside its rect.
            context.translateBy(x: fitted.minX, y: fitted.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: fitted.size))
            context.restoreGState()
            context.setStrokeColor(chip.border)
            context.setLineWidth(1)
            context.stroke(fitted.insetBy(dx: 0.5, dy: 0.5))
            if index < labels.count { drawChip(labels[index], corner: .topLeft, in: fitted, unit: unit, chip: chip, context: context) }
            if index < times.count { drawChip(times[index], corner: .bottomRight, in: fitted, unit: unit, chip: chip, context: context) }
        }
        return context.makeImage()
    }

    static func fit(_ size: CGSize, in rect: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return rect }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let fitted = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        return CGRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2, width: fitted.width, height: fitted.height).integral
    }

    enum Corner { case topLeft, bottomRight }

    static func drawChip(_ text: String, corner: Corner, in rect: CGRect, unit: CGFloat, chip: CaptureSheetChip, context: CGContext) {
        let font = NSFont.systemFont(ofSize: chip.fontSize * unit * 0.75, weight: .semibold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let textWidth = CTLineGetBoundsWithOptions(line, .useOpticalBounds).width
        let height = chip.height * unit * 0.75
        let width = max(height, textWidth + height * 0.7)
        let inset = chip.inset * unit * 0.6
        let origin = corner == .topLeft
            ? CGPoint(x: rect.minX + inset, y: rect.minY + inset)
            : CGPoint(x: rect.maxX - inset - width, y: rect.maxY - inset - height)
        let box = CGRect(origin: origin, size: CGSize(width: width, height: height))
        context.setFillColor(chip.fill)
        context.addPath(CGPath(roundedRect: box, cornerWidth: chip.radius * unit, cornerHeight: chip.radius * unit, transform: nil))
        context.fillPath()
        CaptureShot.drawLabel(text, centeredIn: box, fontSize: font.pointSize, color: chip.text, in: context)
    }
}

/// What finishing a capture made from its recording: the key frames, cropped and inked, the
/// contact sheet, `capture.json` and `summary.md`.
enum CaptureBuilder {
    struct Output: @unchecked Sendable {
        var manifest: CaptureManifest
        /// Each key frame as the agent sees it, at most `thumbnailPixels` on its long side.
        var thumbnails: [CGImage]
        var sheet: CGImage
        var sheetPNG: Data
        /// The marked key frames' PNGs as written, by number (the ones sent beside the sheet).
        var framePNGs: [Int: Data]
        var commands: CaptureSummary.Commands?
        /// The video's first frame: what the person sees before pressing play (`poster.jpg`).
        var poster: CGImage
    }

    static let posterFile = "poster.jpg"
    /// The poster's longer side at most this many pixels.
    static let posterPixels = 1600

    static let thumbnailPixels = 720
    /// The longest side a key frame keeps for the contact sheet: its cell's width, no more.
    static func sheetCellPixels(frames: Int) -> Int {
        Int(CaptureVideo.sheetWidth) / CaptureSheetLayout.columns(frames)
    }

    /// The moments that could be key frames: marks finished, flag words said, clicks, the front
    /// window changing after the start, and big visual changes.
    static func candidates(_ manifest: CaptureManifest, visual: [TimeInterval]) -> [CaptureKeyframes.Candidate] {
        var candidates = manifest.strokes.map { CaptureKeyframes.Candidate(at: $0.at, reason: .mark) }
            + manifest.pins.map { CaptureKeyframes.Candidate(at: $0.at, reason: .mark) }
        for event in manifest.events {
            switch event.kind {
            case .click: candidates.append(.init(at: event.at, reason: .click))
            case .front where event.at > CaptureKeyframes.mergeWindow: candidates.append(.init(at: event.at, reason: .window))
            default: break
            }
        }
        candidates += CaptureSpeech.flagTimes(manifest.sentences).map { .init(at: $0, reason: .flag) }
        return candidates + visual.map { .init(at: $0, reason: .visual) }
    }

    /// `executable`: the Shepherd binary the agent runs the `capture` command with, nil for none.
    static func build(folder: URL, manifest base: CaptureManifest, ink: CaptureShot.Ink, chip: CaptureSheetChip,
                      executable: String?) async throws -> Output {
        var manifest = base
        let asset = try CaptureVideo.asset(folder: folder, manifest: manifest)
        let changes = CaptureKeyframes.changes((try? await CaptureVideo.samples(asset, manifest: manifest)) ?? [])
        let picks = CaptureKeyframes.select(candidates(manifest, visual: changes.map(\.at)), duration: manifest.duration)
        let reader = try await CaptureVideo.FrameReader(asset, manifest: manifest)
        // The person's poster: the first frame as it was recorded, no ink, never sent to the agent.
        let poster = CaptureVideo.scaled(try await reader.frame(at: 0), longest: posterPixels)
        if let jpeg = CaptureShot.jpeg(poster) { try CapturePaths.write(jpeg, as: posterFile, in: folder) }
        let framesDir = try CapturePaths.directory("frames", in: folder)
        let events = manifest.timeline
        var frames: [CaptureManifest.Frame] = []
        var cells: [CGImage] = []
        var thumbnails: [CGImage] = []
        var pngs: [Int: Data] = [:]
        // One frame at a time: extracted, inked, cropped, written; only small copies are kept.
        for (index, pick) in picks.enumerated() {
            let number = index + 1
            let name = String(format: "frame-%02d.png", number)
            let raw = try await reader.frame(at: pick.at)
            if index == 0 {
                manifest.target.pixelWidth = raw.width
                manifest.target.pixelHeight = raw.height
            }
            // What changed on screen since the frame before stays in its crop.
            let screen = manifest.target.screen
            let previous = index > 0 ? picks[index - 1].at : -1
            let changed = changes.filter { $0.at <= pick.at && $0.at > previous }.map {
                CGRect(x: $0.bounds.minX * screen.width, y: $0.bounds.minY * screen.height,
                       width: $0.bounds.width * screen.width, height: $0.bounds.height * screen.height)
            }
            let crop = manifest.target.mode == "screen"
                ? CaptureCrop.rect(at: pick.at, events: events, strokes: manifest.strokes, screen: screen, changed: changed) : nil
            let (full, image) = CaptureVideo.render(raw, at: pick.at, manifest: manifest, ink: ink, crop: crop)
            guard let png = CaptureShot.png(image) else { throw CaptureShotError.failed("couldn't encode a frame") }
            try CapturePaths.write(png, as: name, in: framesDir)
            // Only the marked frames are sent beside the sheet: keep only their bytes.
            if pick.reasons.contains(.mark) { pngs[number] = png }
            var fullFile: String?
            if crop != nil, let fullPNG = CaptureShot.png(full) {
                try CapturePaths.write(fullPNG, as: name, in: CapturePaths.directory("frames-full", in: folder))
                fullFile = "frames-full/" + name
            }
            frames.append(.init(number: number, at: pick.at, file: "frames/" + name, reasons: pick.reasons,
                                crop: crop.map(CaptureRect.init), full: fullFile))
            cells.append(CaptureVideo.scaled(image, longest: sheetCellPixels(frames: picks.count)))
            thumbnails.append(CaptureVideo.scaled(image, longest: thumbnailPixels))
        }
        manifest.frames = frames
        guard let sheet = CaptureVideo.sheet(cells, labels: frames.map { "#\($0.number)" },
                                             times: frames.map { CaptureSummary.clock($0.at) }, chip: chip),
              let sheetPNG = CaptureShot.png(sheet) else { throw CaptureShotError.failed("couldn't draw the contact sheet") }
        try CapturePaths.write(sheetPNG, as: "contact-sheet.png", in: folder)
        try CaptureStore.write(manifest, to: folder)
        let commands = executable.map { Self.commands(executable: $0, folder: folder.path, manifest: manifest) }
        let summary = manifest.summary(folder: CaptureSummary.abbreviate(folder.path), note: "", commands: commands).text
        try CapturePaths.write(Data((summary + "\n").utf8), as: CaptureStore.summaryFile, in: folder)
        return Output(manifest: manifest, thumbnails: thumbnails,
                      sheet: sheet, sheetPNG: sheetPNG, framePNGs: pngs, commands: commands, poster: poster)
    }

    /// The example span and moment the command lines name: around the first frame with marks,
    /// else the first with a click, else the middle one.
    static func commands(executable: String, folder: String, manifest: CaptureManifest) -> CaptureSummary.Commands {
        let frames = manifest.frames
        let focus = frames.first { $0.reasons.contains(.mark) } ?? frames.first { $0.reasons.contains(.click) }
            ?? (frames.isEmpty ? nil : frames[frames.count / 2])
        let at = focus?.at ?? manifest.duration / 2
        return CaptureSummary.Commands(executable: executable, folder: folder, from: max(0, at - 2), to: min(manifest.duration, at + 2),
                                       at: at, mark: focus?.number ?? 1)
    }
}
