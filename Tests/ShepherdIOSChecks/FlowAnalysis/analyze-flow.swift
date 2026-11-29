// Finds layout shift, blinks and dropped frames in a screen recording of a UI flow, frame by frame.
//
//   analyze-flow <recording.mov> <events.json> --start <unix seconds> [--sheets <dir>] [--json <file>]
//
// <events.json> is what the UI flows (Tests/ShepherdIOSChecks/UIFlows) log: per step its wall-clock start and the frames, in the
// app window's points, of the elements that should stay still, before and after the step. --start is the wall-clock time the
// recording began. Frames are read with AVFoundation (no installs). For each step the analyzer:
//   * finds the motion window (first and last frame that differ from their predecessor) and the gaps between its frames,
//   * finds each watched element again in every frame of the step (template match of its settled pixels around where it
//     settled), and reports the frames where it sits somewhere else (a shift, in points) or is gone and back (a blink),
//   * flags frames that are blank, or that are further from both the step's first and last frame than those are from each other.
// Exit status is 1 when any step has a finding, 0 when none.
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: Events

struct Rect: Codable { var x, y, w, h: Double }
struct Watch: Codable { var name: String; var before: Rect?; var after: Rect?; var tapped: Bool? }
struct Step: Codable { var flow, name: String; var start, end, settle: Double; var firstLaunch: Bool?; var scrolls: Bool?; var touched: Bool?; var watches: [Watch] }
struct Log: Codable { var device, pose, scheme: String; var window: Rect?; var steps: [Step] }

// MARK: Arguments

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
guard args.count >= 2, let recordingStart = option("--start").flatMap(Double.init) else {
    FileHandle.standardError.write(Data("usage: analyze-flow <recording.mov> <events.json> --start <unix> [--sheets <dir>] [--json <file>]\n".utf8))
    exit(64)
}
let videoURL = URL(fileURLWithPath: args[0])
let log = try JSONDecoder().decode(Log.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
let sheetsDir = option("--sheets")
guard let window = log.window else { print("no window in events"); exit(65) }

// MARK: Tunables (in luma levels, points, seconds)

/// A step's motion starts this long before its logged start (the log's clock and the recording's differ by a few tens of ms).
let leadIn = 0.5
/// A pixel differs between frames beyond video noise.
let pixelChange = 10
/// Changed 2pt cells that make a frame "different" from its predecessor.
let changedCells = 3
/// Template match: mean absolute luma difference that counts as the same pixels.
let matchTolerance = 7.0
/// How far (points) an element is looked for from where it settled.
let searchRadius = 28
/// Template region: the top-left of an element's frame, at most this size (points).
let templateWidth = 160.0, templateHeight = 40.0
/// A mover found this far (points) behind or beyond its path is a real step backwards, not a template matching a pixel off.
let moverTolerance = 3.0
/// A displaced element that stays displaced this long (seconds) with the same offset is a layout that was wrong, not an arrival.
let stuckSpan = 0.12
/// An element gone for less than this is a single frame of a cross-fade or a text swap, not a blink.
let minBlink = 0.03
/// A shift smaller than this (points) is rendering noise (a menu opening nudges the composer's text by a point).
let shiftThreshold = 1.5
/// A gap in the motion longer than this is a visible hitch (two 60 Hz frames), and a finding.
let hitchGap = 0.033
/// Changes further apart than this are separate events.
let burstGap = 0.25
/// A gap this many times longer than the motion's usual frame interval, inside a step's motion, is a dropped frame.
let dropFactor = 1.6

// MARK: Frames

struct Frame {
    var pts: Double
    /// Luma, one sample per point.
    var points: [UInt8]
    /// Full-resolution luma of the templates' search areas, by (step, watch).
    var crops: [String: [UInt8]] = [:]
}

struct CropSpec {
    var key: String
    var from: Double, to: Double
    /// Template and search area, in pixels of the app-space image.
    var template: (x: Int, y: Int, w: Int, h: Int)
    var area: (x: Int, y: Int, w: Int, h: Int)
    /// How far, in pixels, the element is looked for from where it settled.
    var rx: Int, ry: Int
}

let asset = AVURLAsset(url: videoURL)
let track = try await asset.loadTracks(withMediaType: .video).first!
let natural = try await track.load(.naturalSize)
let windowW = window.w, windowH = window.h
let scale = max(natural.width, natural.height) / max(windowW, windowH)
let appW = Int((windowW * scale).rounded()), appH = Int((windowH * scale).rounded())
let bufferPortrait = natural.height > natural.width
let appPortrait = windowH > windowW
let needsTurn = bufferPortrait != appPortrait
print("recording \(Int(natural.width))x\(Int(natural.height)) px, window \(Int(windowW))x\(Int(windowH)) pt, \(String(format: "%.2f", scale)) px/pt, turn \(needsTurn)")

/// App-space luma of a BGRA buffer. `turn`: 0 none, 1 buffer is the app turned clockwise, 2 anticlockwise.
func appLuma(_ buffer: CVPixelBuffer, turn: Int) -> [UInt8] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let bw = CVPixelBufferGetWidth(buffer), bh = CVPixelBufferGetHeight(buffer)
    var out = [UInt8](repeating: 0, count: appW * appH)
    @inline(__always) func luma(_ x: Int, _ y: Int) -> UInt8 {
        let p = base + y * stride + x * 4
        return UInt8((Int(p[0]) * 29 + Int(p[1]) * 150 + Int(p[2]) * 77) >> 8)
    }
    out.withUnsafeMutableBufferPointer { o in
        for y in 0..<appH {
            for x in 0..<appW {
                let bx: Int, by: Int
                switch turn {
                case 1: bx = appH - 1 - y; by = x
                case 2: bx = y; by = appW - 1 - x
                default: bx = x; by = y
                }
                if bx < bw && by < bh { o[y * appW + x] = luma(bx, by) }
            }
        }
    }
    return out
}

func readFrames(turn: Int, specs: [CropSpec], keep: (Double) -> Bool) throws -> [Frame] {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    reader.startReading()
    var frames: [Frame] = []
    let cell = Int(scale.rounded())
    let pw = appW / cell, ph = appH / cell
    while let sample = output.copyNextSampleBuffer() {
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        guard keep(pts), let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
        let full = appLuma(buffer, turn: turn)
        var points = [UInt8](repeating: 0, count: pw * ph)
        full.withUnsafeBufferPointer { f in
            for y in 0..<ph {
                for x in 0..<pw {
                    var sum = 0
                    for dy in 0..<cell { for dx in 0..<cell { sum += Int(f[(y * cell + dy) * appW + x * cell + dx]) } }
                    points[y * pw + x] = UInt8(sum / (cell * cell))
                }
            }
        }
        var frame = Frame(pts: pts, points: points)
        for spec in specs where pts >= spec.from - 0.05 && pts <= spec.to + 0.05 {
            let a = spec.area
            var crop = [UInt8](repeating: 0, count: a.w * a.h)
            for row in 0..<a.h {
                let source = (a.y + row) * appW + a.x
                crop.replaceSubrange(row * a.w..<(row + 1) * a.w, with: full[source..<source + a.w])
            }
            frame.crops[spec.key] = crop
        }
        frames.append(frame)
    }
    return frames
}

// MARK: Step windows

struct Window { var step: Step; var index: Int; var from: Double; var to: Double }
var windows: [Window] = []
for (i, step) in log.steps.enumerated() {
    // From just before the step's action to the end of its settle wait. A launch's action takes seconds: its start is when it began.
    let from = step.start - recordingStart - leadIn
    let to = step.end - recordingStart + 0.3
    windows.append(Window(step: step, index: i, from: from, to: to))
}

func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { max(lo, min(hi, v)) }

var specs: [CropSpec] = []
for window in windows {
    for watch in window.step.watches {
        guard let rect = watch.after ?? watch.before else { continue }
        let tw = min(rect.w, templateWidth), th = min(rect.h, templateHeight)
        let tx = clamp(Int((rect.x * scale).rounded()), 0, appW - 1), ty = clamp(Int((rect.y * scale).rounded()), 0, appH - 1)
        let tpw = clamp(Int((tw * scale).rounded()), 1, appW - tx), tph = clamp(Int((th * scale).rounded()), 1, appH - ty)
        // Where it was before, too: a mover is looked for all the way back.
        let travelX = watch.before.map { abs($0.x - rect.x) } ?? 0, travelY = watch.before.map { abs($0.y - rect.y) } ?? 0
        let rx = Int((min(travelX, 420) + Double(searchRadius)) * scale), ry = Int((min(travelY, 420) + Double(searchRadius)) * scale)
        let ax = clamp(tx - rx, 0, appW - 1), ay = clamp(ty - ry, 0, appH - 1)
        let aw = min(tpw + 2 * rx + (tx - rx - ax), appW - ax), ah = min(tph + 2 * ry + (ty - ry - ay), appH - ay)
        specs.append(CropSpec(key: "\(window.index)/\(watch.name)", from: window.from, to: window.to, template: (tx, ty, tpw, tph),
                              area: (ax, ay, aw, ah), rx: rx, ry: ry))
    }
}

let wanted: (Double) -> Bool = { pts in windows.contains { pts >= $0.from - 0.05 && pts <= $0.to + 0.05 } }
// Which way the buffer is turned: the one whose settled element crops hold more detail (text and edges, not flat fill).
func chooseTurn() throws -> Int {
    guard needsTurn else { return 0 }
    let probe = CMSampleBufferGetImageBuffer(try readLast())!
    var best = (turn: 1, score: -1.0)
    for turn in 1...2 {
        let luma = appLuma(probe, turn: turn)
        var score = 0.0
        for spec in specs {
            let t = spec.template
            var sum = 0.0, sumSquares = 0.0
            var n = 0.0
            for y in stride(from: t.y, to: t.y + t.h, by: 2) {
                for x in stride(from: t.x, to: t.x + t.w, by: 2) {
                    let v = Double(luma[y * appW + x])
                    sum += v; sumSquares += v * v; n += 1
                }
            }
            if n > 0 { score += (sumSquares / n - (sum / n) * (sum / n)).squareRoot() }
        }
        if score > best.score { best = (turn, score) }
    }
    return best.turn
}

/// The recording's last frame, kept alive through its sample buffer.
func readLast() throws -> CMSampleBuffer {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    reader.startReading()
    var last: CMSampleBuffer?
    while let sample = output.copyNextSampleBuffer() { last = sample }
    return last!
}

let turn = try chooseTurn()
let frames = try readFrames(turn: turn, specs: specs, keep: wanted)
print("\(frames.count) frames kept, turn \(turn)")

// MARK: Analysis

let pw = appW / Int(scale.rounded()), ph = appH / Int(scale.rounded())

/// Cells (2pt) that differ between two frames, and their mean absolute difference over the whole frame.
func difference(_ a: [UInt8], _ b: [UInt8]) -> (cells: Int, mean: Double) {
    var cells = 0, total = 0
    var y = 0
    while y < ph {
        var x = 0
        while x < pw {
            let d = abs(Int(a[y * pw + x]) - Int(b[y * pw + x]))
            total += d
            if d > pixelChange { cells += 1 }
            x += 2
        }
        y += 2
    }
    return (cells, Double(total) / Double((pw / 2) * (ph / 2)))
}

/// Share of the frame (2pt cells) within 4 levels of its most common luma.
func flatShare(_ a: [UInt8]) -> Double {
    var histogram = [Int](repeating: 0, count: 256)
    var y = 0, n = 0
    while y < ph {
        var x = 0
        while x < pw { histogram[Int(a[y * pw + x])] += 1; n += 1; x += 2 }
        y += 2
    }
    var best = 0
    for level in 0..<256 {
        let share = (max(0, level - 4)...min(255, level + 4)).reduce(0) { $0 + histogram[$1] }
        best = max(best, share)
    }
    return Double(best) / Double(n)
}

enum Seen { case matched, shifted(dx: Double, dy: Double), absent }

/// Where the template's pixels are in this crop: at the settled position, somewhere within the search area, or nowhere.
func locate(_ crop: [UInt8], spec: CropSpec, template: [UInt8]) -> Seen {
    let t = spec.template, a = spec.area
    let ox = t.x - a.x, oy = t.y - a.y
    // A template with little pattern of its own (a dark circle on a dark window) is matched by any flat patch: the home screen's and the
    // launch screen's, before the app has drawn (the send button "arriving" 28 pt away at +60 ms, and every flat launch frame counted
    // as blank after it). A match must beat a flat patch, whose error is the template's own spread.
    let templateMean = template.reduce(0) { $0 + Int($1) } / template.count
    let tolerance = min(matchTolerance, 0.6 * Double(template.reduce(0) { $0 + abs(Int($1) - templateMean) }) / Double(template.count))
    // Brightness is taken out of both patches (a button's press highlight lights its whole face): what is compared is the pattern.
    func sad(_ dx: Int, _ dy: Int, step: Int, limit: Double) -> Double {
        let sx = ox + dx, sy = oy + dy
        if sx < 0 || sy < 0 || sx + t.w > a.w || sy + t.h > a.h { return .infinity }
        var candidate = 0, reference = 0, n = 0
        var y = 0
        while y < t.h {
            var x = 0
            while x < t.w {
                candidate += Int(crop[(sy + y) * a.w + sx + x])
                reference += Int(template[y * t.w + x])
                n += 1
                x += step
            }
            y += step
        }
        let shift = (candidate - reference) / n
        var total = 0
        let budget = Int(limit * Double(n))
        y = 0
        while y < t.h {
            var x = 0
            while x < t.w {
                total += abs(Int(crop[(sy + y) * a.w + sx + x]) - Int(template[y * t.w + x]) - shift)
                x += step
            }
            if total > budget { return .infinity }
            y += step
        }
        return Double(total) / Double(n)
    }
    if sad(0, 0, step: 2, limit: tolerance) <= tolerance { return .matched }
    // Coarse over the whole area, on a sparse lattice, then fine around the best.
    let coarse = Int(scale.rounded()) * (spec.rx > Int(scale) * 60 ? 2 : 1)
    let sample = coarse
    var best = (d: Double.infinity, dx: 0, dy: 0)
    var dy = -spec.ry
    while dy <= spec.ry {
        var dx = -spec.rx
        while dx <= spec.rx {
            let d = sad(dx, dy, step: sample, limit: min(best.d, 60))
            if d < best.d { best = (d, dx, dy) }
            dx += coarse
        }
        dy += coarse
    }
    guard best.d < .infinity else { return .absent }
    var fine = (d: Double.infinity, dx: best.dx, dy: best.dy)
    for ddy in -coarse...coarse {
        for ddx in -coarse...coarse {
            let d = sad(best.dx + ddx, best.dy + ddy, step: 2, limit: min(fine.d, 60))
            if d < fine.d { fine = (d, best.dx + ddx, best.dy + ddy) }
        }
    }
    guard fine.d <= tolerance else { return .absent }
    if fine.dx == 0 && fine.dy == 0 { return .matched }
    return .shifted(dx: Double(fine.dx) / scale, dy: Double(fine.dy) / scale)
}

var findings = 0
var report: [[String: Any]] = []
let fmt: (Double) -> String = { String(format: "%.0f", $0 * 1000) }
let pt: (Double) -> String = { String(format: "%.1f", $0) }

for window in windows {
    let findingsBefore = findings
    let inside = frames.filter { $0.pts >= window.from && $0.pts <= window.to }
    var lines: [String] = []
    var flagged: [Double] = []
    var entry: [String: Any] = ["flow": window.step.flow, "step": window.step.name]
    guard inside.count >= 2 else {
        print("\(window.step.flow)/\(window.step.name): no frames in the step's window (\(pt(window.from))..\(pt(window.to)) s): the recording does not cover it")
        findings += 1
        continue
    }
    // Motion: frames that differ from their predecessor.
    var changed: [Int] = []
    for i in 1..<inside.count where difference(inside[i].points, inside[i - 1].points).cells >= changedCells { changed.append(i) }
    let first = inside.first!, last = inside.last!
    _ = first
    guard let onset = changed.first else {
        print("\(window.step.flow)/\(window.step.name): nothing moved on screen")
        entry["moved"] = false
        report.append(entry)
        continue
    }
    // Changes more than `burstGap` apart are separate events (an idle screen still gets a frame a second): a step's motion is its
    // first burst, a launch's is everything.
    var burst = [onset]
    for index in changed.dropFirst() {
        if inside[index].pts - inside[burst.last!].pts > burstGap { if window.step.name == "launch" { burst.append(index); continue } else { break } }
        burst.append(index)
    }
    let end = burst.last!
    let t0 = inside[onset].pts
    if option("--diffs") == "\(window.step.flow)/\(window.step.name)" {
        for i in 1..<inside.count where inside[i].pts - inside[i - 1].pts > 0.2 {
            var minX = pw, minY = ph, maxX = 0, maxY = 0, n = 0
            for y in stride(from: 0, to: ph, by: 2) { for x in stride(from: 0, to: pw, by: 2) where abs(Int(inside[i].points[y * pw + x]) - Int(inside[i - 1].points[y * pw + x])) > pixelChange { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y); n += 1 } }
            print("  diff at +\(fmt(inside[i].pts - t0)) ms (gap \(fmt(inside[i].pts - inside[i - 1].pts))): \(n) cells in x \(minX)...\(maxX) y \(minY)...\(maxY)")
        }
    }
    let motion = inside[onset...end]
    let duration = inside[end].pts - t0
    // Dropped frames: gaps between the frames that changed, inside a burst. (Frames that did not change are not recorded.)
    var drops = 0
    var worstGap = 0.0
    var gapList: [(pts: Double, gap: Double)] = []
    // The display runs at 60 or 120 Hz: the motion's own median interval is the frame time.
    let sorted = zip(burst.dropFirst(), burst).map { inside[$0].pts - inside[$1].pts }.filter { $0 <= burstGap }.sorted()
    let frameInterval = max(1.0 / 125, sorted.isEmpty ? 1.0 / 60 : sorted[sorted.count / 2])
    for (index, previous) in zip(burst.dropFirst(), burst) {
        let gap = inside[index].pts - inside[previous].pts
        if gap > frameInterval * dropFactor && gap <= burstGap {
            drops += Int((gap / frameInterval).rounded()) - 1
            worstGap = max(worstGap, gap)
            gapList.append((inside[index].pts, gap))
        }
    }
    let intervals = zip(motion.dropFirst(), motion).map { $0.pts - $1.pts }
    let fps = duration > 0 ? Double(motion.count - 1) / duration : 0
    lines.append("motion \(fmt(t0 - window.from))ms after window start, \(fmt(duration)) ms long, \(motion.count) frames (\(String(format: "%.0f", fps)) fps); gaps >\(fmt(frameInterval * dropFactor)) ms: \(drops) dropped, worst \(fmt(worstGap)) ms")
    entry["motionMs"] = duration * 1000
    entry["frames"] = motion.count
    entry["droppedFrames"] = drops
    entry["worstGapMs"] = worstGap * 1000
    _ = intervals
    // --range <flow/step>:<from ms>:<to ms>:<count>: a sheet of that stretch, times from the first motion.
    if let range = option("--range")?.split(separator: ":").map(String.init), range.count == 4, range[0] == "\(window.step.flow)/\(window.step.name)",
       let from = Double(range[1]), let to = Double(range[2]), let count = Int(range[3]), let dir = sheetsDir {
        let pool = inside.filter { $0.pts >= t0 + from / 1000 && $0.pts <= t0 + to / 1000 }
        let chosen = pool.count <= count ? pool : (0..<count).map { pool[$0 * (pool.count - 1) / (count - 1)] }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        print("  range frames at +" + chosen.map { fmt($0.pts - t0) }.joined(separator: ", ") + " ms")
        writeSheet(frames: chosen, marks: chosen.map { _ in false }, origin: t0, path: "\(dir)/range.jpg", columns: 3, cellW: 330)
    }

    // Frames far from both ends: a flash. Blank frames: a background where content was.
    let before = inside[max(0, onset - 1)], after = last
    let spread = difference(before.points, after.points).mean
    var excursions: [(Double, Double)] = []
    var blanks: [Double] = []
    let endShare = flatShare(after.points)
    for frame in motion {
        let toBefore = difference(frame.points, before.points).mean, toAfter = difference(frame.points, after.points).mean
        if window.step.name != "launch" && window.step.scrolls != true && toBefore > spread * 1.3 + 1.5 && toAfter > spread * 1.3 + 1.5 { excursions.append((frame.pts, max(toBefore, toAfter))) }
        if flatShare(frame.points) > 0.985 && endShare < 0.9 { blanks.append(frame.pts) }
    }
    if !excursions.isEmpty {
        lines.append("FLASH: \(excursions.count) frames differ from both the first and the last frame more than those differ from each other (\(String(format: "%.1f", spread))): at +\(excursions.prefix(6).map { fmt($0.0 - t0) }.joined(separator: ", ")) ms")
        flagged += excursions.map(\.0)
        entry["flashFrames"] = excursions.count
    }
    // Watched elements.
    var elementReports: [[String: Any]] = []
    var firstContent = Double.infinity
    let flatFrames = Set(inside.filter { flatShare($0.points) > 0.985 }.map(\.pts))
    for watch in window.step.watches {
        guard let rect = watch.after ?? watch.before, let spec = specs.first(where: { $0.key == "\(window.index)/\(watch.name)" }) else { continue }
        // The template is the settled frame's pixels.
        guard let settledCrop = last.crops[spec.key] else { continue }
        let t = spec.template, a = spec.area
        var template = [UInt8](repeating: 0, count: t.w * t.h)
        for row in 0..<t.h {
            let source = (t.y - a.y + row) * a.w + (t.x - a.x)
            template.replaceSubrange(row * t.w..<(row + 1) * t.w, with: settledCrop[source..<source + t.w])
        }
        let mean = template.reduce(0) { $0 + Int($1) } / template.count
        let spreadOfTemplate = template.reduce(0) { $0 + abs(Int($1) - mean) } / template.count
        guard spreadOfTemplate >= 4 else { continue } // a flat patch can't be tracked
        // Whether it was meant to stay: it settled where it was.
        let stayed = watch.before.map { abs($0.x - rect.x) <= 1.5 && abs($0.y - rect.y) <= 1.5 } ?? true
        let travel = watch.before.map { ((($0.x - rect.x) * ($0.x - rect.x)) + (($0.y - rect.y) * ($0.y - rect.y))).squareRoot() } ?? 0
        var seen: [(pts: Double, state: Seen)] = []
        for frame in inside where frame.pts >= t0 - 0.05 {
            guard let crop = frame.crops[spec.key] else { continue }
            seen.append((frame.pts, locate(crop, spec: spec, template: template)))
        }
        let head = "  \(watch.name) (\(stayed ? "still" : "moves \(pt(travel)) pt")) settled at \(pt(rect.x)),\(pt(rect.y)) \(pt(rect.w))x\(pt(rect.h))"
        // Distance from where it settled, per frame; nil where it was not found.
        let distance: [(pts: Double, d: Double?, dx: Double, dy: Double)] = seen.map {
            switch $0.state {
            case .matched: return ($0.pts, 0, 0, 0)
            case .shifted(let dx, let dy): return ($0.pts, (dx * dx + dy * dy).squareRoot(), dx, dy)
            case .absent: return ($0.pts, nil, 0, 0)
            }
        }
        let lastOff = distance.last { $0.d == nil || $0.d! >= shiftThreshold }
        let settledBy = lastOff.map { $0.pts - t0 } ?? 0
        if let trace = option("--trace"), trace == "\(window.step.flow)/\(window.step.name)/\(watch.name)" {
            for item in distance { print("  trace +\(fmt(item.pts - t0)) ms: " + (item.d.map { "\(pt($0)) pt (dx \(pt(item.dx)), dy \(pt(item.dy)))" } ?? "not found")) }
        }
        // --strip <flow/step/watch>: the element's search area in the first frames of the step, as a sheet.
        if let strip = option("--strip"), strip == "\(window.step.flow)/\(window.step.name)/\(watch.name)", let dir = sheetsDir {
            let wanted = min(16, inside.count)
            let sampled = (0..<wanted).map { inside[onset + $0 * max(1, (end - onset)) / max(1, wanted - 1)] }
            let cropFrames: [(UInt8Crop, Double)] = sampled.compactMap { frame in frame.crops[spec.key].map { (UInt8Crop(pixels: $0, width: a.w, height: a.h), frame.pts) } }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            writeCropSheet(cropFrames.map(\.0), path: "\(dir)/strip.jpg")
            print("  strip frames at +" + cropFrames.map { fmt($0.1 - t0) }.joined(separator: ", ") + " ms")
        }
        var notes: [String] = []
        var issues = 0
        var one: [String: Any] = ["name": watch.name, "stayed": stayed, "settledMs": settledBy * 1000]
        let firstFound = distance.first { $0.d != nil }
        if stayed {
            // Anything found away from its place is a shift; gone after having been drawn is a blink.
            var run: (from: Double, to: Double, max: Double, dx: Double, dy: Double, sizes: [Double])?
            var shifts: [(from: Double, to: Double, max: Double, dx: Double, dy: Double, sizes: [Double])] = []
            var gone: (from: Double, to: Double)?
            var blinks: [(from: Double, to: Double)] = []
            var drawn = false
            for item in distance {
                if let d = item.d {
                    if d < shiftThreshold {
                        drawn = true
                        if let r = run { shifts.append(r); run = nil }
                    } else if var r = run {
                        r.to = item.pts
                        r.sizes.append(d)
                        if d > r.max { r.max = d; r.dx = item.dx; r.dy = item.dy }
                        run = r
                    } else { run = (item.pts, item.pts, d, item.dx, item.dy, [d]) }
                    if let g = gone { blinks.append(g); gone = nil }
                } else {
                    if let r = run { shifts.append(r); run = nil }
                    if drawn { if var g = gone { g.to = item.pts; gone = g } else { gone = (item.pts, item.pts) } }
                }
            }
            if let r = run { shifts.append(r) }
            // An element arriving in its place with the screen's own animation (a pushed thread, a sliding card) closes the distance
            // frame by frame; a layout that was wrong and then corrected stays off by the same amount until it jumps.
            func arrives(_ sizes: [Double], span: Double) -> Bool {
                var distinct: [Double] = []
                for size in sizes where !distinct.contains(where: { abs($0 - size) < 1.0 }) { distinct.append(size) }
                let closing = zip(sizes.dropFirst(), sizes).allSatisfy { $0 <= $1 + 1.5 }
                return closing && (distinct.count >= 3 || span < stuckSpan)
            }
            let jumps = shifts.filter { !arrives($0.sizes, span: $0.to - $0.from + frameInterval) }
            for r in shifts {
                let span = r.to - r.from + frameInterval
                let comes = arrives(r.sizes, span: span)
                notes.append("\(comes ? "arrives in place over" : "SHIFT, off by that amount for") \(fmt(span)) ms: \(pt(r.max)) pt (dx \(pt(r.dx)), dy \(pt(r.dy))) from +\(fmt(r.from - t0)) ms")
                if !comes { flagged.append(r.from) }
            }
            for g in blinks where watch.tapped != true && g.to - g.from + frameInterval >= minBlink {
                notes.append("BLINK gone for \(fmt(g.to - g.from + frameInterval)) ms at +\(fmt(g.from - t0)) ms")
                flagged.append(g.from)
            }
            issues = jumps.count + (watch.tapped == true ? 0 : blinks.filter { $0.to - $0.from + frameInterval >= minBlink }.count)
            one["shifts"] = jumps.count
            one["blinks"] = blinks.count
            if let m = jumps.map(\.max).max() { one["maxShiftPt"] = m }
        } else {
            // A mover: its distance to its place should only shrink, and it should stay in view.
            var reversals = 0, lost = 0, overshoot = 0.0
            var previous: Double?
            var started = false
            for item in distance {
                guard let d = item.d else { if started { lost += 1 }; continue }
                if d > travel + moverTolerance { overshoot = max(overshoot, d - travel) }
                if let p = previous, d > p + moverTolerance { reversals += 1 }
                previous = d
                started = true
            }
            let inMotion = distance.filter { $0.d == nil || $0.d! >= shiftThreshold }
            notes.append("travels \(pt(travel)) pt, in view in \(distance.count - inMotion.filter { $0.d == nil }.count) of \(distance.count) frames, there by +\(fmt(settledBy)) ms")
            if reversals > 0 { notes.append("BACKWARDS \(reversals) frames move away from the final place"); issues += 1 }
            if overshoot > moverTolerance { notes.append("OVERSHOOT \(pt(overshoot)) pt past where it started"); issues += 1 }
            if lost > 0 && !(window.step.name == "launch") { notes.append("LOST not found in \(lost) frames mid-motion") }
            one["reversals"] = reversals
            one["overshootPt"] = overshoot
            one["lostFrames"] = lost
            if issues > 0 { flagged.append(t0) }
        }
        if let f = firstFound { if f.pts > t0 { one["firstSeenMs"] = (f.pts - t0) * 1000 } }
        // Content is drawn from the first frame that has the element and is not one flat colour: the system fades a launch in over a
        // few frames, and a faint composer on a dark window is within the flat test's 4 levels until it is half in, where the template
        // (a dark circle) matches the bare background and would start the launch's "drawn" clock a few frames early.
        if let f = distance.first(where: { $0.d != nil && !flatFrames.contains($0.pts) }) { firstContent = min(firstContent, f.pts) }
        elementReports.append(one)
        if notes.isEmpty { lines.append("\(head): ok, in place by +\(fmt(settledBy)) ms") } else { lines.append("\(head): " + notes.joined(separator: "; ")) }
        findings += issues
    }
    // Blank frames: a launch is blank until its first element is drawn; after that, and in every other step, a flat frame is a flash.
    let shownBlanks = window.step.name == "launch" ? blanks.filter { $0 > firstContent } : blanks
    if !shownBlanks.isEmpty {
        lines.append("BLANK: \(shownBlanks.count) frames are one flat colour (at +\(shownBlanks.prefix(6).map { fmt($0 - t0) }.joined(separator: ", ")) ms)")
        flagged += shownBlanks
        entry["blankFrames"] = shownBlanks.count
    }
    // A hitch: the motion stalls longer than two 60 Hz frames. A launch's own stalls (before anything is drawn) are not the thread's.
    let hitches = gapList.filter { $0.gap > hitchGap && (window.step.name != "launch" || $0.pts > firstContent) }
    // Under XCUITest the app's main thread also answers the test's accessibility queries right after each tap, which stalls the
    // frames: those stalls are shown ("stalls") and not counted. The steps the app runs itself (untouched) are the real cadence.
    let counted = window.step.touched != false ? false : true
    if let worst = hitches.map(\.gap).max() {
        lines.append("\(counted ? "HITCH" : "stalls (XCUITest attached, not counted)"): \(hitches.count) longer than \(fmt(hitchGap)) ms in the motion, worst \(fmt(worst)) ms at +\(fmt(hitches[0].pts - t0)) ms")
        if counted { flagged += hitches.map(\.pts) }
        entry["hitches"] = hitches.count
        entry["worstStallMs"] = worst * 1000
    }
    entry["elements"] = elementReports
    findings += (excursions.isEmpty ? 0 : 1) + (shownBlanks.isEmpty ? 0 : 1) + (hitches.isEmpty || !counted ? 0 : 1)
    // A first launch is shown, not counted.
    if window.step.firstLaunch == true { lines.append("(first launch ever on this device: shown, not counted)"); findings = findingsBefore }
    print("\(window.step.flow)/\(window.step.name) [\(log.device) \(log.pose) \(log.scheme)]")
    for line in lines { print("  \(line)") }
    report.append(entry)

    // A contact sheet of the step: the frames from the first motion to the settled one, flagged frames marked.
    if let dir = sheetsDir {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var pick: [Int] = []
        let candidates = Array(onset...end)
        let wantCount = 12
        if candidates.count <= wantCount { pick = candidates } else {
            for k in 0..<wantCount { pick.append(candidates[k * (candidates.count - 1) / (wantCount - 1)]) }
        }
        let path = "\(dir)/\(window.step.flow)-\(window.step.name)-\(log.device)-\(log.pose)-\(log.scheme).jpg"
        writeSheet(frames: pick.map { inside[$0] }, marks: pick.map { i in flagged.contains { abs($0 - inside[i].pts) < 0.0001 } }, origin: t0, path: path)
    }
}

struct UInt8Crop { var pixels: [UInt8]; var width: Int; var height: Int }

func writeCropSheet(_ crops: [UInt8Crop], path: String) {
    guard let first = crops.first else { return }
    let columns = 4, rows = (crops.count + columns - 1) / columns
    let cellW = first.width + 4, cellH = first.height + 4
    let width = columns * cellW, height = rows * cellH
    var sheet = [UInt8](repeating: 128, count: width * height)
    for (index, crop) in crops.enumerated() {
        let cx = (index % columns) * cellW, cy = (index / columns) * cellH
        for y in 0..<crop.height { for x in 0..<crop.width { sheet[(cy + y) * width + cx + x] = crop.pixels[y * crop.width + x] } }
    }
    let space = CGColorSpaceCreateDeviceGray()
    guard let provider = CGDataProvider(data: Data(sheet) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: space,
                              bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
    CGImageDestinationFinalize(destination)
}

func writeSheet(frames: [Frame], marks: [Bool], origin: Double, path: String, columns: Int = 4, cellW: Int = 250) {
    let rows = (frames.count + columns - 1) / columns
    let cellH = Int(Double(cellW) * Double(ph) / Double(pw))
    let width = columns * cellW, height = rows * cellH
    var sheet = [UInt8](repeating: 40, count: width * height)
    for (index, frame) in frames.enumerated() {
        let cx = (index % columns) * cellW, cy = (index / columns) * cellH
        for y in 0..<cellH - 1 {
            for x in 0..<cellW - 1 {
                sheet[(cy + y) * width + cx + x] = frame.points[(y * ph / cellH) * pw + x * pw / cellW]
            }
        }
        if marks[index] { for x in 0..<cellW - 1 { sheet[cy * width + cx + x] = 255; sheet[(cy + 1) * width + cx + x] = 0 } }
    }
    let space = CGColorSpaceCreateDeviceGray()
    guard let provider = CGDataProvider(data: Data(sheet) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: space,
                              bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
    CGImageDestinationFinalize(destination)
}

if let path = option("--json") {
    let data = try JSONSerialization.data(withJSONObject: ["device": log.device, "pose": log.pose, "scheme": log.scheme, "steps": report, "findings": findings], options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: path))
}
print(findings == 0 ? "OK: no shift, blink, blank or dropped frames" : "FINDINGS: \(findings)")
exit(findings == 0 ? 0 : 1)
