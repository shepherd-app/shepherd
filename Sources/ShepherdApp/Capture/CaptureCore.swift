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
/// the start). Undo takes the last off.
struct CaptureMarks: Equatable {
    struct Stroke: Equatable, Codable {
        var points: [CGPoint]
        var at: TimeInterval
    }
    struct Pin: Equatable, Codable {
        var number: Int
        var point: CGPoint
        var at: TimeInterval
    }
    enum Mark: Equatable {
        case stroke(Stroke)
        case pin(Pin)
    }

    private(set) var marks: [Mark] = []

    var strokes: [Stroke] { marks.compactMap { if case .stroke(let s) = $0 { s } else { nil } } }
    var pins: [Pin] { marks.compactMap { if case .pin(let p) = $0 { p } else { nil } } }
    var isEmpty: Bool { marks.isEmpty }

    mutating func add(_ gesture: CaptureGesture, at time: TimeInterval) {
        switch gesture {
        case .pin(let point): marks.append(.pin(Pin(number: pins.count + 1, point: point, at: time)))
        case .stroke(let points): marks.append(.stroke(Stroke(points: points, at: time)))
        }
    }

    mutating func undo() { if !marks.isEmpty { marks.removeLast() } }

    /// The capsule's count: "1 mark, 1 pin"; nil when there is nothing.
    var summary: String? { Self.summary(strokes: strokes.count, pins: pins.count) }

    static func summary(strokes s: Int, pins p: Int) -> String? {
        var parts: [String] = []
        if s > 0 { parts.append(s == 1 ? "1 mark" : "\(s) marks") }
        if p > 0 { parts.append(p == 1 ? "1 pin" : "\(p) pins") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

// MARK: The manifest

/// `capture.json`: what was captured and what was drawn, for later phases and for the agent.
/// Every field decodes with a default, so an older or newer folder still reads.
struct CaptureManifest: Codable, Equatable {
    struct Target: Codable, Equatable {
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
    }

    struct Frame: Codable, Equatable {
        var number: Int
        var at: TimeInterval
        var file: String
    }

    var version = 1
    var id: String
    var createdAt: Date
    var duration: TimeInterval = 0
    var target = Target()
    var frames: [Frame] = []
    /// Ink strokes, in the screen's points (top-left origin).
    var strokes: [CaptureMarks.Stroke] = []
    var pins: [CaptureMarks.Pin] = []

    init(id: String, createdAt: Date, duration: TimeInterval, target: Target, frames: [Frame],
         strokes: [CaptureMarks.Stroke], pins: [CaptureMarks.Pin]) {
        self.id = id; self.createdAt = createdAt; self.duration = duration; self.target = target
        self.frames = frames; self.strokes = strokes; self.pins = pins
    }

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
    }

    /// The summary for the one frame P1 takes: its strokes and pins, at the moment it was taken.
    func summary(folder: String, note: String) -> CaptureSummary {
        let frames = frames.map { frame in
            CaptureSummary.Frame(number: frame.number, at: frame.at, strokes: strokes.count, pins: pins.map(\.number))
        }
        return CaptureSummary(duration: duration, app: target.app, window: target.window, folder: folder, frames: frames, note: note)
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
