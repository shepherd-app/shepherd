import AppKit
import Vision

func image() -> CGImage {
    let size = NSSize(width: 600, height: 200)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    ("Jump to latest" as NSString).draw(at: NSPoint(x: 40, y: 80), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black])
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}

let cg = image()
for (name, revision, cpu) in [("default", 0, false), ("rev2", VNRecognizeTextRequestRevision2, false), ("rev2+cpu", VNRecognizeTextRequestRevision2, true),
                              ("rev3", VNRecognizeTextRequestRevision3, false), ("rev3+cpu", VNRecognizeTextRequestRevision3, true)] {
    let request = VNRecognizeTextRequest()
    request.usesLanguageCorrection = false
    if revision != 0 { request.revision = revision }
    do {
        if cpu {
            let devices = try request.supportedComputeStageDevices
            print(name, "devices:", devices.map { "\($0.key.rawValue)=\($0.value.map { "\($0)" })" })
            for (stage, list) in devices {
                if let c = list.first(where: { if case .cpu = $0 { true } else { false } }) { request.setComputeDevice(c, for: stage) }
            }
        }
        try VNImageRequestHandler(cgImage: cg).perform([request])
        print(name, "OK:", (request.results ?? []).compactMap { $0.topCandidates(1).first?.string })
    } catch {
        let ns = error as NSError
        print(name, "ERROR:", String(reflecting: error), ns.domain, ns.code, ns.userInfo)
    }
}

for (name, revision, level) in [("rev1-fast", VNRecognizeTextRequestRevision1, VNRequestTextRecognitionLevel.fast), ("rev1-acc", VNRecognizeTextRequestRevision1, .accurate),
                                ("rev2-fast", VNRecognizeTextRequestRevision2, .fast), ("rev3-fast", VNRecognizeTextRequestRevision3, .fast)] {
    let request = VNRecognizeTextRequest()
    request.revision = revision
    request.recognitionLevel = level
    do {
        try VNImageRequestHandler(cgImage: cg).perform([request])
        print(name, "OK:", (request.results ?? []).compactMap { $0.topCandidates(1).first?.string })
    } catch { print(name, "ERROR:", String(reflecting: error)) }
}

let semaphore = DispatchSemaphore(value: 0)
Task {
    for level in [RecognizeTextRequest.RecognitionLevel.accurate, .fast] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        do {
            let observations = try await request.perform(on: cg)
            print("swift-api \(level)", "OK:", observations.compactMap { $0.topCandidates(1).first?.string })
        } catch { print("swift-api \(level)", "ERROR:", String(reflecting: error)) }
    }
    semaphore.signal()
}
semaphore.wait()

do {
    let request = VNRecognizeTextRequest()
    request.revision = VNRecognizeTextRequestRevision2
    for (stage, list) in try request.supportedComputeStageDevices {
        if let c = list.first(where: { if case .cpu = $0 { true } else { false } }) { request.setComputeDevice(c, for: stage) }
    }
    request.recognitionLevel = .fast
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ["en-US"]
    try VNImageRequestHandler(cgImage: cg).perform([request])
    print("rev2+cpu+fast", "OK:", (request.results ?? []).compactMap { $0.topCandidates(1).first?.string })
} catch { print("rev2+cpu+fast", "ERROR:", String(reflecting: error)) }
