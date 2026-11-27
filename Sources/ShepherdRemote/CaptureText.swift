import Foundation

// A screen capture as a thread reads it (docs/plans/screen-capture.md › What the agent receives):
// the text block a capture adds to a message, written on the Mac that recorded it, and the card
// every client draws for a user message that starts with it. The block is plain text, so a capture
// is an ordinary prompt with images: no new message, tool or prompt line.

/// The text a capture sends with its images. P1 sends one frame and no transcript.
public struct CaptureSummary: Equatable, Sendable {
    /// One frame the agent gets, numbered from 1.
    public struct Frame: Equatable, Sendable {
        public var number: Int
        /// Seconds from the start of the capture.
        public var at: TimeInterval
        /// Ink strokes drawn on it.
        public var strokes: Int
        /// The numbers of the pins dropped on it.
        public var pins: [Int]

        public init(number: Int, at: TimeInterval, strokes: Int = 0, pins: [Int] = []) {
            self.number = number
            self.at = at
            self.strokes = strokes
            self.pins = pins
        }
    }

    /// How long the capture ran, in seconds.
    public var duration: TimeInterval
    /// The app that was in front ("Safari"), if any.
    public var app: String?
    /// Its front window's title, if it has one.
    public var window: String?
    /// The capture's folder as the agent can read it (home abbreviated to `~`).
    public var folder: String
    public var frames: [Frame]
    /// The user's note, the message's last paragraph.
    public var note: String

    public init(duration: TimeInterval, app: String?, window: String?, folder: String, frames: [Frame], note: String) {
        self.duration = duration
        self.app = app
        self.window = window
        self.folder = folder
        self.frames = frames
        self.note = note
    }

    /// What starts every capture's text; a user message that starts with it is drawn as a capture.
    public static let marker = "[capture "
    static let instruction = "Look at the contact sheet before changing anything: the marks and words only make sense on the images."

    /// "0:14", "12:03".
    public static func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    /// `~/…` for a path in the home folder, so the line stays short but usable.
    public static func abbreviate(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// The frame line's marks: one ✎ with a circled number per stroke, then each pin.
    static func marks(_ frame: Frame) -> String {
        let strokes = (0..<frame.strokes).map { "✎" + circled($0 + 1) }
        let pins = frame.pins.map { "pin \($0)" }
        return (strokes + pins).joined(separator: " ")
    }

    static func circled(_ number: Int) -> String {
        guard (1...20).contains(number), let scalar = Unicode.Scalar(0x2460 + number - 1) else { return "(\(number))" }
        return String(Character(scalar))
    }

    /// The whole block: the header, the instruction, a line per frame, then the note after a blank line.
    public var text: String {
        var source = app ?? "Screen"
        if let window, !window.isEmpty { source += " “\(window)”" }
        var lines = ["\(Self.marker)\(Self.clock(duration)) · \(source) · \(folder)]", Self.instruction]
        for frame in frames {
            let marks = Self.marks(frame)
            lines.append("- #\(frame.number) (\(Self.clock(frame.at)))" + (marks.isEmpty ? "" : " " + marks))
        }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return lines.joined(separator: "\n") + (note.isEmpty ? "" : "\n\n" + note)
    }
}

/// A user message that carries a capture, as its card draws it: the contact sheet (the message's
/// first image), "Capture 0:14 · 1 frame · 2 marks", and the note under it.
public struct NativeCaptureCard: Equatable, Sendable {
    /// "0:14".
    public var duration: String
    public var frames: Int
    /// Strokes and pins together.
    public var marks: Int
    /// What the user wrote after the block: the note, and anything typed after it.
    public var note: String

    public init(duration: String, frames: Int, marks: Int, note: String) {
        self.duration = duration
        self.frames = frames
        self.marks = marks
        self.note = note
    }

    /// "1 frame · 2 marks" (the Mac's card); "1 frame" with no marks.
    public var meta: String {
        let frameWord = frames == 1 ? "1 frame" : "\(frames) frames"
        guard marks > 0 else { return frameWord }
        return frameWord + " · " + (marks == 1 ? "1 mark" : "\(marks) marks")
    }

    /// "1 frame" (the phone's card, MobileCapture).
    public var shortMeta: String { frames == 1 ? "1 frame" : "\(frames) frames" }

    /// The card for `text`, or nil when it isn't a capture's: it must start with the block's
    /// header line, `[capture <time> · … ]`.
    public static func parse(_ text: String) -> NativeCaptureCard? {
        guard text.hasPrefix(CaptureSummary.marker) else { return nil }
        let block: Substring, note: Substring
        if let gap = text.range(of: "\n\n") {
            block = text[..<gap.lowerBound]
            note = text[gap.upperBound...]
        } else {
            block = text[...]
            note = ""
        }
        let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
        guard let header = lines.first, header.hasSuffix("]") else { return nil }
        let afterMarker = header.dropFirst(CaptureSummary.marker.count)
        let duration = afterMarker.prefix { $0 != " " && $0 != "]" }
        guard !duration.isEmpty, duration.allSatisfy({ $0.isNumber || $0 == ":" }) else { return nil }
        var frames = 0, marks = 0
        for line in lines.dropFirst() where line.hasPrefix("- #") {
            frames += 1
            marks += line.count { $0 == "✎" }
            marks += line.components(separatedBy: " pin ").count - 1
        }
        return NativeCaptureCard(duration: String(duration), frames: frames, marks: marks,
                                 note: note.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
