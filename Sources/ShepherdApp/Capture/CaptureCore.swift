import Foundation
import CoreGraphics
import ShepherdCore
import ShepherdRemote

// Screen capture's pure parts (docs/plans/screen-capture.md): the both-⌘ gesture, telling a pin
// from a stroke, mapping marks onto the screenshot, the manifest, and which thread a capture
// offers first. No AppKit, no clocks of their own: callers pass the time.

// MARK: Both ⌘ keys

/// Fires once when both ⌘ keys go down together with no other modifier held, from the
/// device-dependent modifier bits (`CGEventFlags` / `NSEvent.ModifierFlags` raw values: left ⌘
/// `NX_DEVICELCMDKEYMASK` 0x08, right ⌘ `NX_DEVICERCMDKEYMASK` 0x10; measured 0x100118 with both).
/// It re-arms only once both are up again, and ignores a fire within `debounce` of the last one,
/// so a double press doesn't start and finish a capture at once.
struct BothCommandDetector: Equatable {
    static let leftCommand: UInt64 = 0x08
    static let rightCommand: UInt64 = 0x10
    /// ⇧, ⌃ and ⌥ (device-independent): any of them held means it is some other chord.
    static let otherModifiers: UInt64 = (1 << 17) | (1 << 18) | (1 << 19)
    static let debounce: TimeInterval = 0.4

    private var armed = true
    private var lastFire: TimeInterval?

    /// The flags now; true when this change is the gesture.
    mutating func update(flags: UInt64, at time: TimeInterval) -> Bool {
        let left = flags & Self.leftCommand != 0, right = flags & Self.rightCommand != 0
        if !left && !right {
            armed = true
            return false
        }
        guard armed, left, right else { return false }
        guard flags & Self.otherModifiers == 0 else {
            // A chord with both ⌘ held and another modifier: not this, and not again until released.
            armed = false
            return false
        }
        armed = false
        if let lastFire, time - lastFire < Self.debounce { return false }
        lastFire = time
        return true
    }
}

// MARK: Pins and strokes

/// What a ⇧-press over the overlay became: a pin when the pointer moved under `tapDistance` and
/// came up within `tapDuration`, else an ink stroke.
enum CaptureGesture: Equatable {
    case pin(CGPoint)
    case stroke([CGPoint])

    static let tapDistance: CGFloat = 12
    static let tapDuration: TimeInterval = 1

    /// Whether the press so far has moved far enough to be a stroke, whatever its length.
    static func movedFar(_ points: [CGPoint]) -> Bool {
        guard let first = points.first else { return false }
        return points.contains { hypot($0.x - first.x, $0.y - first.y) >= tapDistance }
    }

    static func classify(_ points: [CGPoint], duration: TimeInterval) -> CaptureGesture? {
        guard let first = points.first else { return nil }
        if !movedFar(points), duration < tapDuration { return .pin(first) }
        return points.count > 1 ? .stroke(points) : nil
    }
}

// MARK: Mapping marks onto the frame

/// Marks are kept in the screen's own points, top-left origin (the overlay's coordinates). The
/// screenshot is that screen in pixels; these place a mark on it.
enum CaptureMapping {
    /// A point in the overlay (top-left origin, points) as a pixel in an image of `pixels` taken of a screen `screen` points large.
    static func pixel(_ point: CGPoint, screen: CGSize, pixels: CGSize) -> CGPoint {
        guard screen.width > 0, screen.height > 0 else { return .zero }
        return CGPoint(x: point.x * pixels.width / screen.width, y: point.y * pixels.height / screen.height)
    }

    /// A point in AppKit's global screen space (bottom-left origin, the main screen's) as a point
    /// in the overlay of the screen whose frame is `screenFrame`.
    static func local(_ global: CGPoint, screenFrame: CGRect) -> CGPoint {
        CGPoint(x: global.x - screenFrame.minX, y: screenFrame.maxY - global.y)
    }

    /// How many pixels a point is: the image's width over the screen's.
    static func scale(screen: CGSize, pixels: CGSize) -> CGFloat {
        screen.width > 0 ? pixels.width / screen.width : 1
    }
}

// MARK: The marks

/// What the user drew while recording, in order: strokes and pins, each with when (seconds from
/// the start) and the window it was drawn in. Undo takes the last off.
struct CaptureMarks: Equatable {
    struct Stroke: Equatable, Codable, Sendable {
        var points: [CGPoint]
        /// When it was finished.
        var at: TimeInterval
        /// When it was begun; nil in a capture from before video (taken as `at`).
        var start: TimeInterval?
        /// The window under it when it was finished, in the screen's points (for the crop).
        var window: CaptureRect?

        var began: TimeInterval { min(start ?? at, at) }
        var bounds: CGRect {
            guard let first = points.first else { return .null }
            return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        }
    }
    struct Pin: Equatable, Codable, Sendable {
        var number: Int
        var point: CGPoint
        var at: TimeInterval
        var window: CaptureRect?
    }
    enum Mark: Equatable {
        case stroke(Stroke)
        case pin(Pin)
    }

    private(set) var marks: [Mark] = []

    init() {}

    /// The marks in a manifest, in time order (for drawing them onto a frame).
    init(strokes: [Stroke], pins: [Pin]) {
        let all = strokes.map { (at: $0.at, mark: Mark.stroke($0)) } + pins.map { (at: $0.at, mark: Mark.pin($0)) }
        marks = all.sorted { $0.at < $1.at }.map(\.mark)
    }

    var strokes: [Stroke] { marks.compactMap { if case .stroke(let s) = $0 { s } else { nil } } }
    var pins: [Pin] { marks.compactMap { if case .pin(let p) = $0 { p } else { nil } } }
    var isEmpty: Bool { marks.isEmpty }

    mutating func add(_ gesture: CaptureGesture, at time: TimeInterval, start: TimeInterval? = nil, window: CaptureRect? = nil) {
        switch gesture {
        case .pin(let point): marks.append(.pin(Pin(number: pins.count + 1, point: point, at: time, window: window)))
        case .stroke(let points): marks.append(.stroke(Stroke(points: points, at: time, start: start, window: window)))
        }
    }

    mutating func undo() { if !marks.isEmpty { marks.removeLast() } }

    /// The ink as it stood at `time`: finished strokes whole, the one being drawn up to where the
    /// pen was (its points spread evenly over its time), and the pins already dropped.
    static func visible(at time: TimeInterval, strokes: [Stroke], pins: [Pin]) -> CaptureMarks {
        let shown: [Stroke] = strokes.compactMap { stroke in
            if stroke.at <= time { return stroke }
            let began = stroke.began
            guard time >= began, stroke.at > began, stroke.points.count > 1 else { return nil }
            let fraction = (time - began) / (stroke.at - began)
            let count = max(2, Int((Double(stroke.points.count) * fraction).rounded(.up)))
            var partial = stroke
            partial.points = Array(stroke.points.prefix(count))
            return partial
        }
        return CaptureMarks(strokes: shown, pins: pins.filter { $0.at <= time })
    }

    /// The capsule's count: "1 mark, 1 pin"; nil when there is nothing.
    var summary: String? { Self.summary(strokes: strokes.count, pins: pins.count) }

    static func summary(strokes s: Int, pins p: Int) -> String? {
        var parts: [String] = []
        if s > 0 { parts.append(s == 1 ? "1 mark" : "\(s) marks") }
        if p > 0 { parts.append(p == 1 ? "1 pin" : "\(p) pins") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// A rectangle in the captured screen's points, top-left origin, as `capture.json` keeps it.
struct CaptureRect: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

// MARK: The manifest

/// `capture.json`: what was captured, what happened, what was drawn, and the key frames. Every
/// field decodes with a default, so an older or newer folder still reads.
struct CaptureManifest: Codable, Equatable, Sendable {
    struct Target: Codable, Equatable, Sendable {
        var mode = "screen"
        var app: String?
        var bundleID: String?
        var window: String?
        var display: String?
        /// The screen in points and the frame in pixels.
        var screenWidth: Double = 0
        var screenHeight: Double = 0
        var pixelWidth: Int = 0
        var pixelHeight: Int = 0

        init(mode: String = "screen", app: String? = nil, bundleID: String? = nil, window: String? = nil, display: String? = nil,
             screenWidth: Double = 0, screenHeight: Double = 0, pixelWidth: Int = 0, pixelHeight: Int = 0) {
            self.mode = mode; self.app = app; self.bundleID = bundleID; self.window = window; self.display = display
            self.screenWidth = screenWidth; self.screenHeight = screenHeight; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "screen"
            app = try c.decodeIfPresent(String.self, forKey: .app)
            bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
            window = try c.decodeIfPresent(String.self, forKey: .window)
            display = try c.decodeIfPresent(String.self, forKey: .display)
            screenWidth = try c.decodeIfPresent(Double.self, forKey: .screenWidth) ?? 0
            screenHeight = try c.decodeIfPresent(Double.self, forKey: .screenHeight) ?? 0
            pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 0
            pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 0
        }

        var screen: CGSize { CGSize(width: screenWidth, height: screenHeight) }
    }

    struct Frame: Codable, Equatable, Sendable {
        var number: Int
        var at: TimeInterval
        var file: String
        /// Why it was taken (`CaptureKeyframes.Reason` raw values).
        var reasons: [CaptureKeyframes.Reason] = []
        /// What it was cropped to, in the screen's points; nil when it is the whole screen.
        var crop: CaptureRect?
        /// The uncropped frame, when it was cropped.
        var full: String?

        init(number: Int, at: TimeInterval, file: String, reasons: [CaptureKeyframes.Reason] = [], crop: CaptureRect? = nil, full: String? = nil) {
            self.number = number; self.at = at; self.file = file; self.reasons = reasons; self.crop = crop; self.full = full
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            number = try c.decodeIfPresent(Int.self, forKey: .number) ?? 0
            at = try c.decodeIfPresent(TimeInterval.self, forKey: .at) ?? 0
            file = try c.decodeIfPresent(String.self, forKey: .file) ?? ""
            reasons = (try? c.decodeIfPresent([CaptureKeyframes.Reason].self, forKey: .reasons)) ?? []
            crop = try c.decodeIfPresent(CaptureRect.self, forKey: .crop)
            full = try c.decodeIfPresent(String.self, forKey: .full)
        }
    }

    static let videoFile = "recording.mov"

    var version = 2
    var id: String
    var createdAt: Date
    var duration: TimeInterval = 0
    var target = Target()
    var frames: [Frame] = []
    /// Ink strokes, in the screen's points (top-left origin).
    var strokes: [CaptureMarks.Stroke] = []
    var pins: [CaptureMarks.Pin] = []
    /// The recording's file in the folder; nil in a capture from before video.
    var video: String?
    /// Capture time of the video's first frame: video time = capture time − this.
    var videoOffset: TimeInterval = 0
    var fps: Double = 0
    /// Clicks, scrolls, front-window changes and shortcuts, in time order. Marks are in `strokes` and `pins`.
    var events: [CaptureEvent] = []
    /// What was said, word by word; nil when the microphone was off.
    var transcript: CaptureTranscript?

    init(id: String, createdAt: Date, duration: TimeInterval, target: Target, frames: [Frame],
         strokes: [CaptureMarks.Stroke], pins: [CaptureMarks.Pin], video: String? = nil, videoOffset: TimeInterval = 0,
         fps: Double = 0, events: [CaptureEvent] = [], transcript: CaptureTranscript? = nil) {
        self.id = id; self.createdAt = createdAt; self.duration = duration; self.target = target
        self.frames = frames; self.strokes = strokes; self.pins = pins
        self.video = video; self.videoOffset = videoOffset; self.fps = fps; self.events = events; self.transcript = transcript
    }

    /// The words as sentences.
    var sentences: [CaptureSentence] { CaptureSpeech.sentences(transcript?.words ?? []) }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        duration = try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        target = try c.decodeIfPresent(Target.self, forKey: .target) ?? Target()
        frames = try c.decodeIfPresent([Frame].self, forKey: .frames) ?? []
        strokes = try c.decodeIfPresent([CaptureMarks.Stroke].self, forKey: .strokes) ?? []
        pins = try c.decodeIfPresent([CaptureMarks.Pin].self, forKey: .pins) ?? []
        video = try c.decodeIfPresent(String.self, forKey: .video)
        videoOffset = try c.decodeIfPresent(TimeInterval.self, forKey: .videoOffset) ?? 0
        fps = try c.decodeIfPresent(Double.self, forKey: .fps) ?? 0
        events = (try? c.decodeIfPresent([CaptureEvent].self, forKey: .events)) ?? []
        transcript = try? c.decodeIfPresent(CaptureTranscript.self, forKey: .transcript)
    }

    /// Every event with the marks in it, in time order: what the timeline, the viewer and the command show.
    var timeline: [CaptureEvent] {
        let strokeEvents = strokes.enumerated().map { index, stroke in
            CaptureEvent(at: stroke.at, kind: .stroke, x: stroke.bounds.midX, y: stroke.bounds.midY, mark: index + 1, window: stroke.window)
        }
        let pinEvents = pins.map { CaptureEvent(at: $0.at, kind: .pin, x: $0.point.x, y: $0.point.y, mark: $0.number, window: $0.window) }
        return (events + strokeEvents + pinEvents).enumerated()
            .sorted { $0.element.at == $1.element.at ? $0.offset < $1.offset : $0.element.at < $1.element.at }
            .map(\.element)
    }

    /// The marks drawn on a frame at `time`.
    func ink(at time: TimeInterval) -> CaptureMarks { CaptureMarks.visible(at: time, strokes: strokes, pins: pins) }

    /// The summary the thread gets: a line per key frame with the marks and clicks new on it, the
    /// timeline, and the command lines when `commands` is given.
    func summary(folder: String, note: String, commands: CaptureSummary.Commands? = nil) -> CaptureSummary {
        let events = timeline
        let said = CaptureSpeech.assign(sentences, to: frames)
        var previous = -Double.infinity
        var strokeNumber = 1
        let frames = frames.map { frame -> CaptureSummary.Frame in
            defer { previous = frame.at }
            let isLast = frame.number == self.frames.last?.number
            func new(_ at: TimeInterval) -> Bool { at > previous && (at <= frame.at || isLast) }
            let newStrokes = strokes.filter { new($0.at) }.count
            let first = strokeNumber
            strokeNumber += newStrokes
            var tags: [String] = []
            for event in events where new(event.at) {
                switch event.kind {
                case .click: tags.append(event.describe())
                case .front where frame.reasons.contains(.window): tags.append("switched to " + event.frontName)
                default: break
                }
            }
            return CaptureSummary.Frame(number: frame.number, at: frame.at, strokes: newStrokes, firstStroke: first,
                                        pins: pins.filter { new($0.at) }.map(\.number), tags: Array(tags.suffix(2)),
                                        flagged: frame.reasons.contains(.flag), said: (said[frame.number] ?? []).map(\.text))
        }
        let lines = CaptureTimelineText.compact(events)
        return CaptureSummary(duration: duration, app: target.app, window: target.window, folder: folder, frames: frames, note: note,
                              cropped: croppedDescription, timeline: lines.lines, moreEvents: lines.more, commands: commands)
    }

    /// A line per key frame for the review and the viewer: what happened on it, in words.
    func frameLines() -> [CaptureFrameLine] {
        let summary = summary(folder: "", note: "")
        return zip(frames, summary.frames).map { frame, line in
            CaptureFrameLine(number: frame.number, at: frame.at, text: CaptureFrameLine.text(line, reasons: frame.reasons),
                             marked: line.strokes > 0 || !line.pins.isEmpty)
        }
    }

    /// What happened, for the person: "Clicked “Apply”, drew 1 mark and 1 pin, said “…sticks out of the card.”".
    var happened: String {
        var parts: [String] = []
        let clicks = events.filter { $0.kind == .click }
        if let labeled = clicks.first(where: { $0.text?.isEmpty == false }) {
            parts.append(clicks.count == 1 ? "clicked “\(labeled.text!)”" : "clicked “\(labeled.text!)” and \(clicks.count - 1) more")
        } else if !clicks.isEmpty {
            parts.append(clicks.count == 1 ? "clicked once" : "clicked \(clicks.count) times")
        }
        if let marks = CaptureMarks.summary(strokes: strokes.count, pins: pins.count) {
            parts.append("drew " + marks.replacingOccurrences(of: ", ", with: " and "))
        }
        if let quote = Self.lastWords(sentences) { parts.append("said “\(quote)”") }
        guard let first = parts.first else { return transcript?.note ?? "Nothing clicked, drawn or said." }
        parts[0] = first.prefix(1).uppercased() + first.dropFirst()
        return parts.joined(separator: ", ")
    }

    /// The last sentence, at most `quoteLength` characters from its end: "…sticks out of the card."
    static let quoteLength = 48

    static func lastWords(_ sentences: [CaptureSentence]) -> String? {
        guard let last = sentences.last(where: { !CaptureSpeech.isFlag($0.text) }) ?? sentences.last else { return nil }
        guard last.text.count > quoteLength else { return last.text }
        return "…" + last.text.suffix(quoteLength).drop { $0 != " " }.dropFirst()
    }

    /// "where you clicked and drew in Browser" when any frame was cropped.
    var croppedDescription: String? {
        guard frames.contains(where: { $0.crop != nil }) else { return nil }
        var apps: [String] = []
        for event in timeline where [.click, .stroke, .pin].contains(event.kind) {
            if let app = event.app, !apps.contains(app) { apps.append(app) }
        }
        let place = apps.isEmpty ? (target.app.map { " in \($0)" } ?? "") : " in " + apps.prefix(3).joined(separator: ", ")
        return "where you clicked and drew" + place
    }
}

/// A key frame as the review and the viewer list it: "#3 0:10  Drew ✎① and pin 1."
struct CaptureFrameLine: Equatable, Identifiable, Sendable {
    var number: Int
    var at: TimeInterval
    var text: String
    /// It shows a mark first: its tick on the viewer's timeline is ink-colored.
    var marked: Bool

    var id: Int { number }
    /// Its id beside the viewer's other rows.
    var rowID: String { "frame-\(number)" }
    var label: String { "#\(number) " + CaptureSummary.clock(at) }

    /// Its tags as sentences, then its marks; else why it was taken.
    static func text(_ frame: CaptureSummary.Frame, reasons: [CaptureKeyframes.Reason]) -> String {
        var sentences = frame.tags.map { $0.prefix(1).uppercased() + $0.dropFirst() + "." }
        let marks = CaptureSummary.marks(frame)
        if !marks.isEmpty { sentences.append("Drew " + marks + ".") }
        if sentences.isEmpty {
            sentences.append(reasons.contains(.end) ? "The end." : reasons.contains(.start) ? "The start."
                             : reasons.contains(.window) ? "Another window came forward." : "The screen changed.")
        }
        return sentences.joined(separator: " ")
    }
}

// MARK: Which thread a capture offers first

/// Settings ▸ Experiments ▸ Screen capture ▸ Send to. The raw value is stored.
enum CaptureSendTo: String, CaseIterable {
    /// The thread focused in Shepherd.
    case current
    /// The thread the last capture went to (within `CaptureRouting.lastSentWindow`), else the focused one.
    case lastSent

    var title: String {
        switch self {
        case .current: "The thread I'm in"
        case .lastSent: "The thread I last sent a capture to"
        }
    }
}

enum CaptureRouting {
    /// How long "the thread I last sent a capture to" stays the suggestion.
    static let lastSentWindow: TimeInterval = 30 * 60

    /// The suggested thread, first match wins: the last capture's thread when the setting asks for
    /// it and it is recent and still here, then the focused thread, then the most recent one.
    static func suggestion(rule: CaptureSendTo, focused: AgentID?, lastSent: (id: AgentID, at: Date)?,
                           recent: [AgentID], now: Date) -> AgentID? {
        let exists = Set(recent).union([focused].compactMap { $0 })
        if rule == .lastSent, let lastSent, now.timeIntervalSince(lastSent.at) <= lastSentWindow, exists.contains(lastSent.id) {
            return lastSent.id
        }
        return focused ?? recent.first
    }
}
