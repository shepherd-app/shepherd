import AVFoundation
import CoreMedia
import Foundation

/// The microphone a capture records: the one chosen in Settings (saved by its unique ID), or the
/// system default when that one isn't connected, with a note saying so.
struct CaptureMicrophone: Equatable, Sendable, Identifiable {
    var uid: String
    var name: String
    var id: String { uid }

    /// What a capture uses: `uid` nil is the system default.
    struct Choice: Equatable, Sendable {
        var uid: String?
        var name: String
        /// The saved one is missing: Settings says the default is used instead.
        var fellBack: Bool
    }

    static let systemDefault = "System default"

    static func choose(saved: String?, available: [CaptureMicrophone], defaultName: String?) -> Choice {
        let fallback = defaultName.map { "\(systemDefault) (\($0))" } ?? systemDefault
        guard let saved else { return Choice(uid: nil, name: fallback, fellBack: false) }
        if let device = available.first(where: { $0.uid == saved }) { return Choice(uid: device.uid, name: device.name, fellBack: false) }
        return Choice(uid: nil, name: fallback, fellBack: true)
    }

    /// The fallback note: "The microphone you chose isn't connected; using the system default."
    static let fellBackNote = "The microphone you chose isn't connected, so captures use the system default."

    /// This Mac's microphones, and the default's name.
    static func available() -> (devices: [CaptureMicrophone], defaultName: String?) {
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        let devices = session.devices.map { CaptureMicrophone(uid: $0.uniqueID, name: $0.localizedName) }
        return (devices, AVCaptureDevice.default(for: .audio)?.localizedName)
    }

    /// Microphone permission (TCC). Captures record silently without it.
    static var allowed: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var undetermined: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined }
}

/// The input level the capsule and Settings draw, from 0 (silence) to 1 (loud).
enum CaptureAudioLevel {
    /// Below this is silence; 0 dBFS is full.
    static let floor: Double = -50

    static func level(rms: Double) -> Double {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels - floor) / -floor))
    }

    static func rms(_ samples: UnsafeBufferPointer<Float>) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples { sum += Double(sample) * Double(sample) }
        return (sum / Double(samples.count)).squareRoot()
    }

    /// The first channel's level of a PCM buffer (float or 16-bit).
    static func level(_ buffer: AVAudioPCMBuffer) -> Double {
        let frames = Int(buffer.frameLength)
        if let floats = buffer.floatChannelData {
            return level(rms: rms(UnsafeBufferPointer(start: floats[0], count: frames)))
        }
        if let ints = buffer.int16ChannelData {
            let scaled = (0..<frames).map { Float(ints[0][$0]) / Float(Int16.max) }
            return scaled.withUnsafeBufferPointer { level(rms: rms($0)) }
        }
        return 0
    }

    /// How many of `bars` bars a level lights, each a share of the meter.
    static func lit(_ level: Double, bars: Int) -> Int {
        Int((min(1, max(0, level)) * Double(bars)).rounded())
    }
}

enum CaptureAudioBuffer {
    /// A microphone sample buffer as PCM, for the level and the transcriber.
    static func pcm(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sample.formatDescription else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sample.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}

/// Settings' live input level: the chosen microphone, only while the Voice section is on screen.
@MainActor
@Observable
final class CaptureMicMonitor {
    private(set) var level: Double = 0
    @ObservationIgnored private var session: AVCaptureSession?
    @ObservationIgnored private var tap: LevelTap?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let queue = DispatchQueue(label: "shepherd.capture.meter", qos: .utility)

    static let interval: TimeInterval = 1.0 / 12

    /// Listens to `uid` (nil: the system default). Nothing happens without the microphone permission.
    func start(uid: String?) {
        stop()
        guard CaptureMicrophone.allowed,
              let device = uid.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        let tap = LevelTap()
        output.setSampleBufferDelegate(tap, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        self.session = session
        self.tap = tap
        queue.async { session.startRunning() }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let tap = self.tap else { return }
                let level = tap.relay.read().0
                if level != self.level { self.level = level }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let session { queue.async { session.stopRunning() } }
        session = nil
        tap = nil
        level = 0
    }

    private final class LevelTap: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
        let relay = CaptureVoiceRelay()

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let pcm = CaptureAudioBuffer.pcm(sampleBuffer) else { return }
            relay.level(CaptureAudioLevel.level(pcm))
        }
    }
}
