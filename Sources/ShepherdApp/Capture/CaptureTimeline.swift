import Foundation
import CoreGraphics
import ShepherdRemote

// What happened while a capture recorded (docs/plans/screen-capture.md › What gets kept): clicks,
// coarse scrolls, the front window, keyboard shortcuts and the marks, with times from the start.
// Plain typed characters are never logged: only chords with ⌘ or ⌃, so a password never lands here.

/// One thing that happened, in `capture.json`'s `events`.
struct CaptureEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case click, scroll, front, key, stroke, pin
    }

    /// Seconds from the start of the capture.
    var at: TimeInterval
    var kind: Kind
    /// Where, in the screen's points (top-left origin): a click's point, a mark's middle.
    var x: Double?
    var y: Double?
    /// A click's button when it isn't the left one: "right", "middle".
    var button: String?
    /// A click's element ("Apply"), a scroll's direction, a front window's title, a shortcut ("⌘S").
    var text: String?
    /// The app it happened in.
    var app: String?
    /// A stroke's or a pin's number.
    var mark: Int?
    /// The window it happened in (the front window for `.front`), in the screen's points.
    var window: CaptureRect?
    /// Its id in the recording's log (`CaptureEventLog.record`), so a late label finds it.
    var id: Int?

    init(at: TimeInterval, kind: Kind, x: Double? = nil, y: Double? = nil, button: String? = nil, text: String? = nil,
         app: String? = nil, mark: Int? = nil, window: CaptureRect? = nil) {
        self.at = at; self.kind = kind; self.x = x; self.y = y; self.button = button; self.text = text
        self.app = app; self.mark = mark; self.window = window
    }

    /// `Safari “Checkout”`, the app alone, or the title alone.
    var frontName: String {
        let title = text.flatMap { $0.isEmpty ? nil : "“\($0)”" }
        return [app, title].compactMap { $0 }.joined(separator: " ").nonEmpty ?? "another window"
    }

    /// What it was, in words: `clicked “Apply”`, `scrolled down`, `pressed ⌘S`, `drew ✎①`.
    /// `detailed` adds where (points) and in which app, for the `timeline` command.
    func describe(detailed: Bool = false) -> String {
        var words: String
        switch kind {
        case .click:
            words = (button.map { "\($0)-clicked" } ?? "clicked") + (text.flatMap { $0.isEmpty ? nil : " “\($0)”" } ?? "")
            if detailed {
                if let x, let y { words += " at (\(Int(x.rounded())), \(Int(y.rounded())))" }
                if let app { words += " in \(app)" }
            }
        case .scroll:
            words = "scrolled " + (text ?? "")
            if detailed, let app { words += " in \(app)" }
        case .front:
            words = frontName + " in front"
        case .key:
            words = "pressed " + (text ?? "a shortcut")
        case .stroke:
            words = "drew ✎" + CaptureSummary.circled(mark ?? 1)
        case .pin:
            words = "dropped pin \(mark ?? 1)"
        }
        return words.trimmingCharacters(in: .whitespaces)
    }

    /// Words a phrase search matches: what `describe` says plus the app and title.
    var searchText: String { [describe(detailed: true), app, text].compactMap { $0 }.joined(separator: " ") }
}

/// The timeline as text: compact for the message, detailed for the `timeline` command.
enum CaptureTimelineText {
    /// Lines a message carries at most; the rest are counted.
    static let messageLines = 30

    /// "0:07 clicked “Apply”", one per event, with runs of the same scroll folded into one line.
    static func compact(_ events: [CaptureEvent], limit: Int = messageLines) -> (lines: [String], more: Int) {
        var lines: [String] = []
        var last: (kind: CaptureEvent.Kind, text: String?)?
        for event in events {
            if event.kind == .scroll, let last, last.kind == .scroll, last.text == event.text { continue }
            last = (event.kind, event.text)
            lines.append(CaptureSummary.clock(event.at) + " " + event.describe())
        }
        guard lines.count > limit else { return (lines, 0) }
        return (Array(lines.prefix(limit)), lines.count - limit)
    }

    /// Every event with its exact time, where and in which app, what was said, and the key frames among them.
    static func detailed(_ events: [CaptureEvent], frames: [CaptureManifest.Frame], sentences: [CaptureSentence] = []) -> [String] {
        let rows = events.map { (at: $0.at, order: 1, text: $0.describe(detailed: true)) }
            + frames.map { (at: $0.at, order: 0, text: "key frame #\($0.number) (\($0.file))") }
            + sentences.map { (at: $0.start, order: 2, text: (CaptureSpeech.isFlag($0.text) ? "⚑ " : "") + "said “\($0.text)”") }
        return rows.sorted { $0.at == $1.at ? $0.order < $1.order : $0.at < $1.at }
            .map { CaptureSummary.preciseClock($0.at) + "  " + $0.text }
    }
}

/// Scrolls are many tiny events: this keeps one per direction until the wheel rests or turns.
struct CaptureScrollCoalescer: Equatable {
    /// A pause this long starts a new scroll in the same direction.
    static let rest: TimeInterval = 1.5
    private var last: (direction: String, at: TimeInterval)?

    static func == (a: Self, b: Self) -> Bool { a.last?.direction == b.last?.direction && a.last?.at == b.last?.at }

    /// "down", "up", "left", "right" from the wheel's deltas (positive y is content moving down: scrolling up).
    static func direction(dx: Double, dy: Double) -> String? {
        guard dx != 0 || dy != 0 else { return nil }
        if abs(dy) >= abs(dx) { return dy > 0 ? "up" : "down" }
        return dx > 0 ? "left" : "right"
    }

    /// The direction to log for this wheel event, or nil when it continues the last scroll.
    mutating func add(dx: Double, dy: Double, at time: TimeInterval) -> String? {
        guard let direction = Self.direction(dx: dx, dy: dy) else { return nil }
        defer { last = (direction, time) }
        if let last, last.direction == direction, time - last.at < Self.rest { return nil }
        return direction
    }
}

/// A key press as a shortcut's name ("⌘S", "⌃⇧Tab"), or nil when it may be typing: only chords
/// holding ⌘ or ⌃ are named, since ⌥ and ⇧ alone type characters (a password's among them).
enum CaptureKeyName {
    static func name(keyCode: Int, command: Bool, shift: Bool, option: Bool, control: Bool) -> String? {
        guard command || control, let key = key(keyCode) else { return nil }
        var name = ""
        if control { name += "⌃" }
        if option { name += "⌥" }
        if shift { name += "⇧" }
        if command { name += "⌘" }
        return name + key
    }

    static func key(_ code: Int) -> String? {
        switch code {
        case 36: "Return"
        case 48: "Tab"
        case 49: "Space"
        case 51: "Delete"
        case 53: "Esc"
        case 117: "Forward Delete"
        case 123: "←"
        case 124: "→"
        case 125: "↓"
        case 126: "↑"
        case 122: "F1"
        case 120: "F2"
        case 99: "F3"
        case 118: "F4"
        case 96: "F5"
        case 97: "F6"
        case 98: "F7"
        case 100: "F8"
        case 101: "F9"
        case 109: "F10"
        case 103: "F11"
        case 111: "F12"
        default: letters[code].map { $0.uppercased() }
        }
    }

    /// The ANSI layout's codes, the inverse of `CarbonKeyCode`'s table.
    private static let letters: [Int: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q", 13: "w",
        14: "e", 15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p", 37: "l", 38: "j",
        39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "n", 46: "m", 47: ".", 50: "`",
    ]
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
