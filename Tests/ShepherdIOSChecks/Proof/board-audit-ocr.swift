// Text lines (text and box in pixels, top-left origin) that Vision reads in each image, as JSON on stdout.
//
//   swiftc -O board-audit-ocr.swift -o board-audit-ocr && board-audit-ocr a.png b.png > lines.json
//
// The board audit reads the board and its render the same way, so a string's offset between the two is the layout
// difference, not a difference in how ink is measured.
import Foundation
import Vision
import ImageIO

var result: [String: [[String: Any]]] = [:]
for path in CommandLine.arguments.dropFirst() {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { result[path] = []; continue }
    let width = Double(image.width), height = Double(image.height)
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.006
    try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    var lines: [[String: Any]] = []
    for case let o as VNRecognizedTextObservation in request.results ?? [] {
        guard let top = o.topCandidates(1).first else { continue }
        let b = o.boundingBox
        lines.append(["t": top.string, "x": b.minX * width, "y": (1 - b.maxY) * height,
                      "w": b.width * width, "h": b.height * height, "c": Double(top.confidence)])
    }
    result[path] = lines
}
let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
FileHandle.standardOutput.write(data)
