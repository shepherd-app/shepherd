import Foundation
import CoreGraphics
import ShepherdRemote

// Which moments of a recording become key frames, what each is cropped to, and how the contact
// sheet lays them out. Pure: the builder feeds them times and rectangles. The rules are adapted
// from Scrawl (https://github.com/kitlangton/scrawl, MIT): candidates at marks, clicks, window
// changes and big visual changes, merged when close, capped, the marked ones winning.

enum CaptureKeyframes {
    /// Why a moment is a candidate, best first when the cap bites.
    enum Reason: String, Codable, Sendable, Comparable {
        case start, mark, flag, click, window, visual, end

        /// Lower wins: marks, then flag words, then clicks, then window changes, then visual changes (the start and
        /// the end are always kept; they rank first only so a list of reasons sorts the same every time).
        var rank: Int {
            switch self {
            case .start: 0
            case .end: 1
            case .mark: 2
            case .flag: 3
            case .click: 4
            case .window: 5
            case .visual: 6
            }
        }

        static func < (a: Reason, b: Reason) -> Bool { a.rank < b.rank }
    }

    struct Candidate: Equatable {
        var at: TimeInterval
        var reason: Reason
    }

    struct Pick: Equatable {
        var at: TimeInterval
        var reasons: [Reason]
    }

    /// Candidates closer than this merge into one frame.
    static let mergeWindow: TimeInterval = 0.7
    static let maxFrames = 12

    /// The key frames: the first and last moments always, every candidate merged with those less
    /// than `mergeWindow` after the first of its group, at most `limit`. Over the limit, frames
    /// with marks win, then clicks, then window changes, then visual changes; earlier wins a tie.
    /// A group's frame is its latest moment (the ink finished, the click landed), except that the
    /// last group is the last moment.
    static func select(_ candidates: [Candidate], duration: TimeInterval, limit: Int = maxFrames) -> [Pick] {
        let end = max(0, duration)
        let all = [Candidate(at: 0, reason: .start), Candidate(at: end, reason: .end)]
            + candidates.map { Candidate(at: min(max(0, $0.at), end), reason: $0.reason) }
        let sorted = all.enumerated().sorted { $0.element.at == $1.element.at ? $0.offset < $1.offset : $0.element.at < $1.element.at }
            .map(\.element)
        var groups: [[Candidate]] = []
        for candidate in sorted {
            if let first = groups.last?.first, candidate.at - first.at < mergeWindow {
                groups[groups.count - 1].append(candidate)
            } else {
                groups.append([candidate])
            }
        }
        var picks = groups.map { group -> Pick in
            let reasons = Array(Set(group.map(\.reason))).sorted()
            let at = reasons.contains(.end) ? end : group.map(\.at).max() ?? 0
            return Pick(at: at, reasons: reasons)
        }
        guard picks.count > max(2, limit) else { return picks }
        let first = picks.removeFirst(), last = picks.removeLast()
        let kept = picks.enumerated()
            .sorted { a, b in
                let ra = a.element.reasons.min()?.rank ?? 9
                let rb = b.element.reasons.min()?.rank ?? 9
                return ra == rb ? a.offset < b.offset : ra < rb
            }
            .prefix(max(0, limit - 2))
            .sorted { $0.offset < $1.offset }
            .map(\.element)
        return [first] + kept + [last]
    }

    // MARK: Visual change

    /// A sampled frame, downscaled to gray bytes of the same size for every sample, rows top first.
    struct Sample: Equatable {
        var at: TimeInterval
        var gray: [UInt8]
        var width = 48
    }

    /// A big change: when, and where on the screen (a share of its width and height, top-left origin).
    struct Change: Equatable {
        var at: TimeInterval
        var bounds: CGRect
    }

    /// A pixel this much brighter or darker counts as changed.
    static let pixelThreshold = 24
    /// This share of changed pixels is a big change: a button jumping is about 4% of a 48×30 sample;
    /// the pointer moving is under 0.1%.
    static let changeThreshold = 0.03

    static func changedShare(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var changed = 0
        for index in a.indices where abs(Int(a[index]) - Int(b[index])) > pixelThreshold { changed += 1 }
        return Double(changed) / Double(a.count)
    }

    /// The box around the changed pixels, as shares of the sample (nil when none changed).
    static func changedBounds(_ a: [UInt8], _ b: [UInt8], width: Int) -> CGRect? {
        guard a.count == b.count, width > 0, !a.isEmpty else { return nil }
        let height = a.count / width
        var box = CGRect.null
        for index in a.indices where abs(Int(a[index]) - Int(b[index])) > pixelThreshold {
            box = box.union(CGRect(x: index % width, y: index / width, width: 1, height: 1))
        }
        guard !box.isNull, height > 0 else { return nil }
        return CGRect(x: box.minX / CGFloat(width), y: box.minY / CGFloat(height),
                      width: box.width / CGFloat(width), height: box.height / CGFloat(height))
    }

    /// The moments the screen changed a lot since the last such moment (or the start), at the
    /// sample that shows the new state, with where it changed.
    static func changes(_ samples: [Sample]) -> [Change] {
        guard var reference = samples.first else { return [] }
        var changes: [Change] = []
        for sample in samples.dropFirst() where changedShare(reference.gray, sample.gray) >= changeThreshold {
            let bounds = changedBounds(reference.gray, sample.gray, width: sample.width) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            changes.append(Change(at: sample.at, bounds: bounds))
            reference = sample
        }
        return changes
    }

    static func visualChanges(_ samples: [Sample]) -> [TimeInterval] { changes(samples).map(\.at) }
}

// MARK: Crop

enum CaptureCrop {
    /// Room around the windows, in points.
    static let padding: CGFloat = 24
    /// Clicks and marks this close to a frame decide its crop.
    static let around: TimeInterval = 4
    /// A crop that keeps this much of the screen is no crop.
    static let pointlessShare: CGFloat = 0.85

    /// In Screen mode, the union of the windows clicked or drawn in near `time`, of the ink itself,
    /// and of what changed on screen to make this frame (`changed`, screen points), padded and kept
    /// on the screen; the latest such window before it when nothing is near; nil (the whole screen)
    /// when nothing was clicked or drawn, or the crop would keep almost everything.
    static func rect(at time: TimeInterval, events: [CaptureEvent], strokes: [CaptureMarks.Stroke], screen: CGSize,
                     changed: [CGRect] = []) -> CGRect? {
        guard screen.width > 0, screen.height > 0 else { return nil }
        let acts = events.filter { [.click, .stroke, .pin].contains($0.kind) && $0.window != nil }
        let near = acts.filter { abs($0.at - time) <= around }
        let chosen = near.isEmpty ? Array(acts.filter { $0.at <= time }.suffix(1)) : near
        var union = chosen.reduce(CGRect.null) { $0.union($1.window!.cg) }
        guard !union.isNull else { return nil }
        for stroke in strokes where stroke.at <= time + around && stroke.at >= time - around { union = union.union(stroke.bounds) }
        for area in changed { union = union.union(area) }
        guard union.width > 0, union.height > 0 else { return nil }
        let screenRect = CGRect(origin: .zero, size: screen)
        let padded = union.insetBy(dx: -padding, dy: -padding).intersection(screenRect).integral
        guard !padded.isNull, padded.width * padded.height < screenRect.width * screenRect.height * pointlessShare else { return nil }
        return padded
    }

    /// `rect` in points as pixels of an image `pixels` large of a screen `screen` points large.
    static func pixels(_ rect: CGRect, screen: CGSize, pixels: CGSize) -> CGRect {
        guard screen.width > 0, screen.height > 0 else { return CGRect(origin: .zero, size: pixels) }
        let sx = pixels.width / screen.width, sy = pixels.height / screen.height
        return CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy).integral
            .intersection(CGRect(origin: .zero, size: pixels))
    }
}

// MARK: Sheet layout

enum CaptureSheetLayout {
    struct Grid: Equatable {
        var columns: Int
        var rows: Int
        var cell: CGSize
        var size: CGSize
        var rects: [CGRect]
    }

    /// Columns for `count` frames (`CaptureSheetGeometry`, which the clients cut posters with).
    static func columns(_ count: Int) -> Int { CaptureSheetGeometry.columns(count) }

    /// `count` cells of `aspect` (width over height) in a sheet `width` wide, `gap` between and around them.
    static func grid(count: Int, aspect: CGFloat, width: CGFloat, gap: CGFloat, columns fixed: Int? = nil) -> Grid {
        let columns = max(1, fixed ?? columns(count))
        let rows = max(1, Int((Double(max(count, 1)) / Double(columns)).rounded(.up)))
        let cellWidth = ((width - gap * CGFloat(columns + 1)) / CGFloat(columns)).rounded(.down)
        let cellHeight = (cellWidth / max(aspect, 0.1)).rounded(.down)
        let size = CGSize(width: width, height: gap + CGFloat(rows) * (cellHeight + gap))
        let rects = (0..<count).map { index in
            CGRect(x: gap + CGFloat(index % columns) * (cellWidth + gap), y: gap + CGFloat(index / columns) * (cellHeight + gap),
                   width: cellWidth, height: cellHeight)
        }
        return Grid(columns: columns, rows: rows, cell: CGSize(width: cellWidth, height: cellHeight), size: size, rects: rects)
    }
}

// MARK: Keeping

/// Settings ▸ Experiments ▸ Screen capture ▸ Keep ▸ Video. The raw value is stored.
enum CaptureKeep: String, CaseIterable, Sendable {
    case day, week, month, forever

    var title: String {
        switch self {
        case .day: "1 day"
        case .week: "7 days"
        case .month: "30 days"
        case .forever: "Never delete"
        }
    }

    /// How long the video stays; nil for ever.
    var videoAge: TimeInterval? {
        switch self {
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        case .forever: nil
        }
    }
}

enum CaptureRetention {
    /// Frames, the contact sheet and the manifest stay this long (and at least as long as the video).
    static let folderAge: TimeInterval = 30 * 86_400
    /// Clean-up runs this often while the app runs.
    static let interval: TimeInterval = 86_400

    enum Decision: Equatable { case keep, deleteVideo, deleteFolder }

    /// What to do with a capture `age` old: Never delete keeps everything; otherwise the folder goes
    /// after the longer of 30 days and the video's time, and the video alone after its time.
    static func decide(age: TimeInterval, hasVideo: Bool, keep: CaptureKeep) -> Decision {
        guard let videoAge = keep.videoAge else { return .keep }
        if age >= max(folderAge, videoAge) { return .deleteFolder }
        if hasVideo, age >= videoAge { return .deleteVideo }
        return .keep
    }
}
