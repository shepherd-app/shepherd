import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// The clock every capture time is read from: the host clock ScreenCaptureKit stamps its frames
/// with, so an event's time and a frame's time compare directly.
enum CaptureClock {
    static func now() -> TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
}

/// Records one display to `recording.mov` while a capture runs: a ScreenCaptureKit stream without
/// the capture's own panels (the overlay and the capsule), written as HEVC by `AVAssetWriter`. The
/// ink is never in the video; frames get it drawn on from the strokes.
final class CaptureRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let fps: Int32 = 30
    /// The video's longer side at most this many pixels (a 5K screen is halved; a laptop's stays native).
    static let longestSide = 3840

    /// The size a display records at: its pixels, the longer side capped, both even (HEVC wants that).
    static func videoSize(pixelWidth: Int, pixelHeight: Int) -> (width: Int, height: Int) {
        let scale = min(1, Double(longestSide) / Double(max(1, max(pixelWidth, pixelHeight))))
        func even(_ value: Double) -> Int { max(2, Int(value) / 2 * 2) }
        return (even(Double(pixelWidth) * scale), even(Double(pixelHeight) * scale))
    }

    /// About 0.06 bits per pixel per frame: sharp text, small files for a mostly still screen.
    static func bitrate(width: Int, height: Int) -> Int {
        min(16_000_000, max(3_000_000, Int(Double(width * height) * Double(fps) * 0.06)))
    }

    let url: URL
    /// Everything below is touched only on `queue`.
    private let queue = DispatchQueue(label: "shepherd.capture.recorder", qos: .userInitiated)
    private var stream: SCStream?
    private var movie: CaptureMovieWriter?
    private var onAudio: (@Sendable (AVAudioPCMBuffer, TimeInterval) -> Void)?
    private var failure: Error?
    private var onStop: (@Sendable (Error) -> Void)?

    private init(url: URL) {
        self.url = url
    }

    /// Starts recording `target` without the windows in `hiding`.
    /// The microphone a recording takes: its unique ID (nil for the system default), and who gets
    /// its audio as PCM with its host-clock time (the level meter and the transcriber), on the
    /// recorder's queue.
    struct Microphone: Sendable {
        var uid: String?
        var onAudio: @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void
    }

    /// AAC, mono, 48 kHz: speech, small.
    static let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 96_000,
    ]

    static func start(_ target: CaptureShot.Display, hiding: Set<CGWindowID>, to url: URL,
                      microphone: Microphone? = nil,
                      onStop: @escaping @Sendable (Error) -> Void = { _ in }) async throws -> CaptureRecorder {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureShotError.notAllowed }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureShotError.failed(error.localizedDescription)
        }
        guard let display = content.displays.first(where: { $0.displayID == target.id }) else { throw CaptureShotError.noDisplay }
        // Shepherd's own windows are left out unless they were on screen before the capture began and
        // aren't its panels: a panel that opens later (or isn't listed yet) never lands in the video.
        let filter: SCContentFilter
        if let me = content.applications.first(where: { $0.processID == getpid() }) {
            let keep = content.windows.filter { $0.owningApplication?.processID == getpid() && !hiding.contains($0.windowID) && $0.windowLayer == 0 }
            filter = SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: keep)
        } else {
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { hiding.contains($0.windowID) })
        }
        let size = videoSize(pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = true
        configuration.queueDepth = 6
        // The microphone joins the same stream, on the same host clock as the frames.
        if let microphone {
            configuration.captureMicrophone = true
            configuration.microphoneCaptureDeviceID = microphone.uid
        }

        try? FileManager.default.removeItem(at: url)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        } catch {
            throw CaptureShotError.failed(error.localizedDescription)
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate(width: size.width, height: size.height),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw CaptureShotError.failed("the video writer refused its input") }
        writer.add(input)
        var audio: AVAssetWriterInput?
        if microphone != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audio = input
            }
        }

        let recorder = CaptureRecorder(url: url)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: recorder)
        recorder.queue.sync {
            recorder.movie = CaptureMovieWriter(writer: writer, input: input, audio: audio)
            recorder.onAudio = microphone?.onAudio
            recorder.stream = stream
            recorder.onStop = onStop
        }
        do {
            try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
            if microphone != nil { try stream.addStreamOutput(recorder, type: .microphone, sampleHandlerQueue: recorder.queue) }
            try await stream.startCapture()
        } catch {
            throw CaptureShotError.failed(error.localizedDescription)
        }
        return recorder
    }

    /// Stops at `end` (host clock) and finishes the file. Returns when the video's first frame
    /// was, on the host clock. A still screen sends no frames, so the last one is written again at
    /// the end (`CaptureMovieWriter.finish`) and the video lasts as long as the capture.
    func stop(at end: TimeInterval) async throws -> TimeInterval {
        let stream = queue.sync { self.stream }
        try? await stream?.stopCapture()
        // After the stream stopped, the queue has delivered its last frame: the writer is ours alone.
        let (movie, failure): (CaptureMovieWriter?, Error?) = queue.sync {
            defer { self.stream = nil; self.movie = nil }
            return (self.movie, self.failure)
        }
        // A stream that stopped early (a display unplugged) still keeps what it recorded.
        if let failure, movie?.first == nil { throw CaptureShotError.failed(failure.localizedDescription) }
        guard let movie else { throw CaptureShotError.failed("the recording had already stopped") }
        let first = try await movie.finish(at: CMTime(seconds: end, preferredTimescale: 600), frame: CMTime(value: 1, timescale: Self.fps))
        return first.seconds
    }

    /// Cancel: stops and drops the file.
    func discard() async {
        let stream = queue.sync { self.stream }
        try? await stream?.stopCapture()
        let movie = queue.sync { () -> CaptureMovieWriter? in
            defer { self.stream = nil; self.movie = nil }
            return self.movie
        }
        movie?.cancel()
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, let movie else { return }
        if type == .microphone {
            movie.appendAudio(sampleBuffer)
            if let onAudio, let pcm = CaptureAudioBuffer.pcm(sampleBuffer) { onAudio(pcm, sampleBuffer.presentationTimeStamp.seconds) }
            return
        }
        guard type == .screen, Self.isComplete(sampleBuffer) else { return }
        if let error = movie.append(sampleBuffer) { failure = failure ?? error }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            self.failure = self.failure ?? error
            self.onStop?(error)
        }
    }

    /// Only frames with new content: an idle tick carries no picture.
    static func isComplete(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }
}

/// The movie a recording writes: starts at the first frame, appends each complete one, and keeps
/// the last so a still tail can be written again at the end. Not thread-safe: one caller at a
/// time (the recorder's queue, then `finish` once the stream stopped).
final class CaptureMovieWriter: @unchecked Sendable {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    /// The microphone's track, when there is one.
    let audio: AVAssetWriterInput?
    private(set) var first: CMTime?
    private(set) var last: CMTime?
    private var lastSample: CMSampleBuffer?

    init(writer: AVAssetWriter, input: AVAssetWriterInput, audio: AVAssetWriterInput? = nil) {
        self.writer = writer
        self.input = input
        self.audio = audio
    }

    /// Microphone audio from the first frame on: what came before the video started is dropped.
    func appendAudio(_ sample: CMSampleBuffer) {
        guard let audio, let first, writer.status == .writing, CMTimeCompare(sample.presentationTimeStamp, first) >= 0,
              audio.isReadyForMoreMediaData else { return }
        audio.append(sample)
    }

    /// Writes `sample`; the session starts at the first. Returns the writer's error if it couldn't start.
    func append(_ sample: CMSampleBuffer) -> Error? {
        let time = sample.presentationTimeStamp
        if first == nil {
            guard writer.startWriting() else { return writer.error ?? CaptureShotError.failed("the video writer didn't start") }
            writer.startSession(atSourceTime: time)
            first = time
        }
        guard writer.status == .writing, input.isReadyForMoreMediaData, last.map({ time > $0 }) ?? true else { return nil }
        if input.append(sample) {
            last = time
            lastSample = sample
        }
        return nil
    }

    /// When the last frame is written again so the video reaches `end`: one frame before it, if
    /// that is after the last frame written; nil when the screen was still changing at the end.
    static func tailTime(last: CMTime, end: CMTime, frame: CMTime) -> CMTime? {
        let tail = CMTimeSubtract(end, frame)
        return CMTimeCompare(tail, last) > 0 ? tail : nil
    }

    /// `sample` with its time moved to `time`, lasting `duration`.
    static func retimed(_ sample: CMSampleBuffer, at time: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                                           sampleTimingArray: &timing, sampleBufferOut: &copy)
        return status == noErr ? copy : nil
    }

    /// How many 5 ms waits the tail gets for the input to take it.
    static let readyAttempts = 200

    /// The tail written, the session ended at `end`, the file finished. Returns the first frame's time.
    func finish(at end: CMTime, frame: CMTime) async throws -> CMTime {
        guard let first, let last, let lastSample, writer.status == .writing else {
            throw CaptureShotError.failed(writer.error?.localizedDescription ?? "no frames arrived")
        }
        if let tail = Self.tailTime(last: last, end: end, frame: frame), let copy = Self.retimed(lastSample, at: tail, duration: frame) {
            var attempts = 0
            while !input.isReadyForMoreMediaData, attempts < Self.readyAttempts {
                attempts += 1
                try? await Task.sleep(for: .milliseconds(5))
            }
            if input.isReadyForMoreMediaData, input.append(copy) { self.last = tail }
        }
        input.markAsFinished()
        audio?.markAsFinished()
        writer.endSession(atSourceTime: CMTimeMaximum(end, self.last ?? last))
        await writer.finishWriting()
        if writer.status != .completed { throw CaptureShotError.failed(writer.error?.localizedDescription ?? "the video didn't finish") }
        return first
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
    }
}
