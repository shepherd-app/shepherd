import CoreML
import CoreText
import Foundation
import Testing
import Vision

/// Whether Vision can read text on this Mac, for the UI tests that read the screen with it (OCR).
///
/// GitHub's hosted macOS 27 VMs have no working accurate recognizer (`perform` throws), and the fast one misreads UI
/// text, so a test that reads the screen there fails whatever the app drew. Once per process the probe reads a known
/// string with the recognizers the tests use; a test that reads the screen carries `.needsTextRecognition` (or calls
/// `require()` before its last checks, which read it) and is skipped with `skipReason` when the probe fails. The probe decides, not the environment, so a Mac that can read (a
/// dev Mac, a self-hosted runner) runs them. `SHEPHERD_REQUIRE_OCR=1` turns a failed probe into a failure instead of a
/// skip, for a Mac that ought to read. `scripts/ci_flaky.py` lists the tests skipped with `skipReason` in CI's job summary.
public enum TextRecognition {
    /// The skip comment. `scripts/ci_flaky.py` (`OCR_SKIP`) matches its start.
    public static let skipReason = "Vision text recognition unavailable on this Mac (hosted CI); runs on dev Macs"

    /// Why the probe failed, or nil when Vision read the probe text.
    public static let failure: String? = {
        // The previews use the accurate recognizer as it comes; the thread tests pin it to revision 2 on the CPU.
        let recognizers: [(String, (VNRecognizeTextRequest) throws -> Void)] = [
            ("accurate", { _ in }), ("accurate on the CPU", { try $0.useCPUForTests() }),
        ]
        var problems: [String] = []
        for (name, configure) in recognizers {
            do {
                let read = try read(probeImage(), configure: configure)
                if !read.contains(probeText) { problems.append("\(name) read \(read) for '\(probeText)'") }
            } catch {
                problems.append("\(name) threw \(error)")
            }
        }
        guard !problems.isEmpty else { return nil }
        let failure = problems.joined(separator: "; ")
        FileHandle.standardError.write(Data("Text recognition probe failed: \(failure)\n".utf8))
        return failure
    }()

    /// Whether a test that reads the screen should run: true when the probe read its text, false to skip. A failed probe
    /// throws instead under `SHEPHERD_REQUIRE_OCR=1`, which fails the test.
    public static func usable() throws -> Bool {
        guard let failure else { return true }
        if ProcessInfo.processInfo.environment["SHEPHERD_REQUIRE_OCR"] == "1" { throw Unavailable(failure: failure) }
        return false
    }

    /// For a test whose last checks read the screen: what comes before runs anywhere, and here the test is cancelled with
    /// `skipReason` where the probe failed. Only for a test without arguments: Swift Testing reports a cancelled test
    /// case as passed, so a parameterized test carries the trait instead.
    public static func require(sourceLocation: SourceLocation = #_sourceLocation) throws {
        if try !usable() { try Test.cancel(Comment(rawValue: skipReason), sourceLocation: sourceLocation) }
    }

    struct Unavailable: Error, CustomStringConvertible {
        let failure: String
        var description: String { "SHEPHERD_REQUIRE_OCR=1, but Vision could not read the probe text: \(failure)" }
    }

    static let probeText = "Jump to latest 2048"

    /// Black system-size text on white, drawn with Core Text: no window or main thread needed.
    static func probeImage() throws -> CGImage {
        let size = CGSize(width: 480, height: 72)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Unavailable(failure: "no bitmap context") }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let font = CTFontCreateUIFontForLanguage(.system, 26, nil) ?? CTFontCreateWithName("Helvetica" as CFString, 26, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: probeText, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        context.textPosition = CGPoint(x: 16, y: 24)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { throw Unavailable(failure: "no probe image") }
        return image
    }

    static func read(_ image: CGImage, configure: (VNRecognizeTextRequest) throws -> Void) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try configure(request)
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }
}

extension Trait where Self == ConditionTrait {
    /// For a test that reads the screen with Vision: see `TextRecognition`. Skipped with `skipReason` where the probe fails.
    public static var needsTextRecognition: Self {
        .enabled(Comment(rawValue: TextRecognition.skipReason)) { try TextRecognition.usable() }
    }
}

extension VNRecognizeTextRequest {
    /// macOS 27's Vision GPU backend can fail to register its compute graph under test.
    public func useCPUForTests() throws {
        revision = VNRecognizeTextRequestRevision2
        for (stage, devices) in try supportedComputeStageDevices {
            if let cpu = devices.first(where: { if case .cpu = $0 { true } else { false } }) {
                setComputeDevice(cpu, for: stage)
            }
        }
    }
}
