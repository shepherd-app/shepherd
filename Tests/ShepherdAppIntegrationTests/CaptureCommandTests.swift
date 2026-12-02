import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// The `capture` command an agent runs, and the builder that makes a capture's key frames, on a
/// small movie this test writes with `AVAssetWriter` into a scratch captures folder.
@Suite("Screen capture command", .mainActorExclusive)
@MainActor
struct CaptureCommandTests {
    /// A 2 s, 10 fps, 160×100 movie of a screen as many points large: each frame a gray a little
    /// brighter than the last, so a frame's time can be read back from its pixels.
    static let fps: Int32 = 10
    static let frameCount = 20
    static let size = (width: 160, height: 100)

    static func writeMovie(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frameCount {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let gray = UInt8(20 + index * 10)
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(gray), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData { await Task.yield() }
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: fps))
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    /// A captures folder holding one capture of that movie: a click at 0:00.5, a stroke ending at 0:01.2.
    static func makeCapture() async throws -> (root: URL, folder: URL, manifest: CaptureManifest) {
        let root = try makeScratchDirectory("captures")
        let folder = root.appendingPathComponent("a1b2c3.capture", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await writeMovie(to: folder.appendingPathComponent(CaptureManifest.videoFile))
        let window = CaptureRect(x: 10, y: 5, width: 40, height: 30)
        let manifest = CaptureManifest(
            id: "a1b2c3", createdAt: Date(), duration: 2, target: .init(app: "Browser", window: "Checkout", screenWidth: 160, screenHeight: 100),
            frames: [], strokes: [.init(points: [CGPoint(x: 15, y: 10), CGPoint(x: 40, y: 30)], at: 1.2, start: 1, window: window)], pins: [],
            video: CaptureManifest.videoFile, videoOffset: 0, fps: Double(fps),
            events: [.init(at: 0.5, kind: .click, x: 20, y: 15, text: "Apply", app: "Browser", window: window)])
        try CaptureStore.write(manifest, to: folder)
        return (root, folder, manifest)
    }

    /// The gray level in a frame's middle.
    static func gray(_ url: URL) throws -> Int {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return CaptureVideo.gray(image).map { Int($0[$0.count / 2]) } ?? -1
    }

    @Test func framesWritesEveryFrameInTheSpanAtItsTime() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let outcome = await CaptureCommand.run(["frames", folder.path, "--from", "0:00.5", "--to", "0:01.5", "--fps", "4", "--full"],
                                               root: root, ink: CaptureController.ink(), chip: CaptureController.sheetChip())
        #expect(outcome.code == 0, "\(outcome.err)")
        let lines = outcome.out.split(separator: "\n").map(String.init)
        #expect(lines.first == "5 frames from 0:00.50 to 0:01.50 at 4 fps, ink drawn on:")
        let rows = lines.dropFirst()
        #expect(rows.map { $0.prefix(7) } == ["0:00.50", "0:00.75", "0:01.00", "0:01.25", "0:01.50"])
        #expect(rows.first?.hasSuffix("· clicked “Apply” (0:00.50)") == true)
        #expect(rows.contains { $0.hasPrefix("0:01.25") && $0.contains("drew ✎① (0:01.20)") })
        // Each file is the frame shown at its time: 0:00.50 is the sixth frame (gray 70 written), 0:01.50 the
        // sixteenth (170), each a quarter second (25 levels) brighter than the last. The video's transfer curve
        // lifts the mid grays by up to 11 levels, so the check is order and range, not equality.
        let paths = rows.map { String($0.split(separator: "  ")[1]) }
        let zoom = folder.appendingPathComponent("zoom").resolvingSymlinksInPath()
        #expect(paths.allSatisfy {
            URL(fileURLWithPath: $0).deletingLastPathComponent().resolvingSymlinksInPath() == zoom && FileManager.default.fileExists(atPath: $0)
        })
        let grays = try paths.map { try Self.gray(URL(fileURLWithPath: $0)) }
        #expect(zip(grays, grays.dropFirst()).allSatisfy { $1 - $0 >= 15 }, "\(grays)")
        #expect((66...84).contains(grays[0]) && (166...184).contains(grays[4]), "\(grays)")
    }

    @Test func zoomDrawsASheetAroundAPhrase() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let outcome = await CaptureCommand.run(["zoom", "latest", "--at", "apply", "--span", "1", "--frames", "6"],
                                               root: root, ink: CaptureController.ink(), chip: CaptureController.sheetChip())
        #expect(outcome.code == 0, "\(outcome.err)")
        let lines = outcome.out.split(separator: "\n").map(String.init)
        let sheet = try #require(lines.first?.replacingOccurrences(of: "Sheet: ", with: ""))
        #expect(URL(fileURLWithPath: sheet).deletingLastPathComponent().resolvingSymlinksInPath()
                == folder.appendingPathComponent("zoom").resolvingSymlinksInPath())
        #expect(FileManager.default.fileExists(atPath: sheet))
        #expect(lines[1].hasPrefix("6 frames around 0:00.50, from 0:00.00 to 0:01.00, 3 to a row"))
        #expect(lines.filter { $0.hasPrefix(" ") }.count == 6)
    }

    @Test func onlyCapturesInTheFolderAreRead() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let ink = CaptureController.ink(), chip = CaptureController.sheetChip()
        for name in ["/etc", root.appendingPathComponent("../elsewhere.capture").path, folder.appendingPathComponent("zoom").path] {
            let outcome = await CaptureCommand.run(["timeline", name], root: root, ink: ink, chip: chip)
            #expect(outcome.code == 2 && outcome.out.isEmpty, "\(name)")
        }
        let timeline = await CaptureCommand.run(["timeline", "latest"], root: root, ink: ink, chip: chip)
        #expect(timeline.out == """
            Capture a1b2c3, 0:02 long, times from its start:
            0:00.50  clicked “Apply” at (20, 15) in Browser
            0:01.20  drew ✎①

            """)
    }

    /// An agent's shell can lack the app's SHEPHERD_SUPPORT_DIR (a native subagent's always does),
    /// so the command reads a capture by its absolute path in another support folder's captures too.
    @Test func aCaptureInAnotherSupportFoldersCapturesIsRead() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let other = try makeScratchDirectory("support").appendingPathComponent(root.lastPathComponent, isDirectory: true)
        let moved = other.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: moved)
        // The command's own support folder is another one, with a captures folder of the same name.
        let ownRoot = try makeScratchDirectory("own").appendingPathComponent(root.lastPathComponent, isDirectory: true)
        let ink = CaptureController.ink(), chip = CaptureController.sheetChip()
        let outcome = await CaptureCommand.run(["timeline", moved.path], root: ownRoot, ink: ink, chip: chip)
        #expect(outcome.code == 0 && outcome.out.contains("clicked “Apply”"), "\(outcome.err)")
    }

    @Test func aDeletedVideoSaysWhereTheFramesAre() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        try FileManager.default.removeItem(at: folder.appendingPathComponent(CaptureManifest.videoFile))
        let outcome = await CaptureCommand.run(["frames", "latest", "--from", "0", "--to", "1"], root: root,
                                               ink: CaptureController.ink(), chip: CaptureController.sheetChip())
        #expect(outcome.code == 1 && outcome.err.contains("The video was deleted"))
    }

    /// The builder on the same movie: key frames at the start, the click, the stroke and the end,
    /// cropped to the clicked window with the uncropped ones kept, the sheet, and the summary.
    @Test func theBuilderMakesKeyFramesFromTheRecording() async throws {
        let (_, folder, manifest) = try await Self.makeCapture()
        let output = try await CaptureBuilder.build(folder: folder, manifest: manifest, ink: CaptureController.ink(),
                                                    chip: CaptureController.sheetChip(), executable: "/Apps/Shepherd.app/Contents/MacOS/Shepherd")
        let frames = output.manifest.frames
        #expect(try #require(frames.first).at < CaptureKeyframes.mergeWindow && frames.last?.at == 2)
        // The stroke ends at 0:01.2 among visual changes: its group's frame is the group's last moment.
        #expect(frames.contains { $0.reasons.contains(.mark) && $0.at >= 1.2 && $0.at < 1.2 + CaptureKeyframes.mergeWindow })
        #expect(frames.contains { $0.reasons.contains(.click) })
        #expect(frames.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path) })
        let cropped = try #require(frames.first { $0.crop != nil })
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(try #require(cropped.full)).path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("contact-sheet.png").path))
        // The person's poster: the video's first frame, written beside the agent's sheet and never among its images.
        let poster = try CapturePaths.file(CaptureBuilder.posterFile, in: folder)
        #expect(CGImageSourceCreateWithURL(poster as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }?.width == Self.size.width)
        let summary = try String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        #expect(summary.hasPrefix("[capture 0:02 · Browser “Checkout” · "))
        #expect(summary.contains("'/Apps/Shepherd.app/Contents/MacOS/Shepherd' capture zoom"))
        #expect(NativeCaptureCard.parse(summary)?.frames == frames.count)
        let images = try CaptureResult.images(sheet: output.sheetPNG,
                                              frames: frames.filter { $0.reasons.contains(.mark) }.map { ($0.number, output.framePNGs[$0.number]!) })
        #expect(images.count == 2)
        #expect(NativeImage.fitOneSend(images))
    }

    // MARK: Review fixes

    static let day: TimeInterval = 86_400

    /// #1: clean-up never follows a symlinked capture folder out of the captures folder, and only
    /// ever deletes a capture's own `recording.mov`, whatever its manifest names.
    @Test func cleanUpStaysInsideTheCapturesFolder() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let outside = try makeScratchDirectory("outside")
        let precious = outside.appendingPathComponent("precious.mov")
        try Data("keep".utf8).write(to: precious)
        // A symlinked "capture" pointing outside, and a manifest naming a video outside.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("evil.capture"), withDestinationURL: outside)
        var manifest = try CaptureStore.read(folder)
        manifest.video = "../../" + outside.lastPathComponent + "/precious.mov"
        try CaptureStore.write(manifest, to: folder)
        let later = manifest.createdAt.addingTimeInterval(8 * Self.day)
        let gone = CaptureCleaner.run(root: root, keep: .week, now: later)
        #expect(gone.videos == 1 && gone.folders == 0)
        #expect(FileManager.default.fileExists(atPath: precious.path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(CaptureManifest.videoFile).path))
        // Past 30 days the real folder goes; the symlink's target never does.
        _ = CaptureCleaner.run(root: root, keep: .week, now: manifest.createdAt.addingTimeInterval(31 * Self.day))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: precious.path))
    }

    /// #8: clean-up leaves the capture being reviewed or viewed alone.
    @Test func cleanUpSkipsBusyCaptures() async throws {
        let (root, folder, manifest) = try await Self.makeCapture()
        let later = manifest.createdAt.addingTimeInterval(40 * Self.day)
        #expect(CaptureCleaner.run(root: root, keep: .week, now: later, excluding: [folder.path]) == (0, 0))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(CaptureManifest.videoFile).path))
        #expect(CaptureCleaner.run(root: root, keep: .week, now: later).folders == 1)
    }

    /// #2 and #6: `latest` is the newest finished capture; a symlinked capture folder, `zoom/`, or
    /// `recording.mov` is refused; an output file that is a symlink is replaced, never followed.
    @Test func theCommandNeverFollowsASymlink() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let ink = CaptureController.ink(), chip = CaptureController.sheetChip()
        // A newer capture that never finished (no capture.json): not latest.
        try await Task.yield()
        let unfinished = root.appendingPathComponent("ffffff.capture", isDirectory: true)
        try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: true)
        let latest = try CaptureCommand.resolve("latest", root: root)
        #expect(latest == CapturePaths.canonical(folder))
        // A symlink to a real capture, inside the captures folder: refused.
        let link = root.appendingPathComponent("link.capture")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        #expect(throws: CaptureCommand.UsageError.self) { try CaptureCommand.resolve(link.path, root: root) }
        // An output file that is a symlink to something outside: replaced by the frame, the target untouched.
        let outside = try makeScratchDirectory("outside").appendingPathComponent("victim.txt")
        try Data("keep".utf8).write(to: outside)
        let zoom = try CapturePaths.directory("zoom", in: folder)
        try FileManager.default.createSymbolicLink(at: zoom.appendingPathComponent("frame-0m00.00s-full.png"), withDestinationURL: outside)
        let written = await CaptureCommand.run(["frames", folder.path, "--from", "0", "--to", "0", "--full"], root: root, ink: ink, chip: chip)
        #expect(written.code == 0, "\(written.err)")
        #expect(try String(contentsOf: outside, encoding: .utf8) == "keep")
        #expect(CapturePaths.kind(zoom.appendingPathComponent("frame-0m00.00s-full.png")) == .file)
        // zoom/ itself a symlink: refused.
        try FileManager.default.removeItem(at: zoom)
        try FileManager.default.createSymbolicLink(at: zoom, withDestinationURL: outside.deletingLastPathComponent())
        let refused = await CaptureCommand.run(["frames", folder.path, "--from", "0", "--to", "0"], root: root, ink: ink, chip: chip)
        #expect(refused.code != 0 && refused.err.contains("zoom/"))
        // recording.mov a symlink: treated as no video.
        let movie = folder.appendingPathComponent(CaptureManifest.videoFile)
        try FileManager.default.moveItem(at: movie, to: outside.deletingLastPathComponent().appendingPathComponent("moved.mov"))
        try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: outside.deletingLastPathComponent().appendingPathComponent("moved.mov"))
        try FileManager.default.removeItem(at: zoom)
        let linked = await CaptureCommand.run(["frames", "latest", "--from", "0", "--to", "0"], root: root, ink: ink, chip: chip)
        #expect(linked.code == 1 && linked.err.contains("The video was deleted"))
    }

    /// #2: the user's rule for another support folder still refuses a symlinked folder there.
    @Test func anotherCapturesFolderStillRefusesASymlink() async throws {
        let (root, folder, _) = try await Self.makeCapture()
        let other = try makeScratchDirectory("support").appendingPathComponent(root.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let link = other.appendingPathComponent("a1b2c3.capture")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let outcome = await CaptureCommand.run(["timeline", link.path], root: try makeScratchDirectory("own"),
                                               ink: CaptureController.ink(), chip: CaptureController.sheetChip())
        #expect(outcome.code == 2 && outcome.err.contains("symlink"))
    }

    /// #4: frames are read, drawn and handed on one at a time, in order.
    @Test nonisolated func framesAreHandedOnOneAtATime() async throws {
        let (_, folder, manifest) = try await Self.makeCapture()
        let asset = try CaptureVideo.asset(folder: folder, manifest: manifest)
        let ink = await MainActor.run { CaptureController.ink() }
        let width = await MainActor.run { Self.size.width }
        var seen: [TimeInterval] = []
        _ = try await CaptureCommand.forEachFrame([0, 0.5, 1], manifest: manifest, asset: asset, ink: ink, full: true) { at, image in
            seen.append(at)
            #expect(image.width == width)
        }
        #expect(seen == [0, 0.5, 1])
        #expect(await MainActor.run { CaptureBuilder.sheetCellPixels(frames: 12) } == 500)
    }

    /// #3: a screen that stops changing still records to the end: the last frame is written again.
    @Test func aStillScreenRecordsToTheEnd() async throws {
        let url = try makeScratchDirectory("movie").appendingPathComponent(CaptureManifest.videoFile)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Self.size.width, AVVideoHeightKey: Self.size.height,
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        let movie = CaptureMovieWriter(writer: writer, input: input)
        // Three frames in the first 0.2 s (host-clock-like times from 100 s), then nothing for 5 s.
        for index in 0..<3 {
            let sample = try Self.sample(gray: UInt8(40 + index * 60), at: CMTime(seconds: 100 + Double(index) / 10, preferredTimescale: 600))
            // The writer starts on the first frame; after that, wait for it to take the next.
            while index > 0, !input.isReadyForMoreMediaData { await Task.yield() }
            #expect(movie.append(sample) == nil)
        }
        let first = try await movie.finish(at: CMTime(seconds: 105.2, preferredTimescale: 600), frame: CMTime(value: 1, timescale: 30))
        #expect(abs(first.seconds - 100) < 0.001)
        let asset = AVURLAsset(url: url)
        let length = try await asset.load(.duration).seconds
        #expect(abs(length - 5.2) < 0.05, "\(length)")
        // Near the end the picture is still the last frame (gray 160).
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let late = try await generator.image(at: CMTime(seconds: 5.1, preferredTimescale: 600)).image
        let gray = try #require(CaptureVideo.gray(late))[CaptureVideo.sampleSize.width * 15 + 24]
        #expect(gray > 150, "\(gray)")
    }

    static func sample(gray: UInt8, at time: CMTime) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), Int32(gray), CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: try #require(format),
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        return try #require(sample)
    }
}
