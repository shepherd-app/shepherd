import Foundation

// A screen capture as a thread reads it (docs/plans/screen-capture.md › What the agent receives):
// the text block a capture adds to a message, written on the Mac that recorded it, and the card
// every client draws for a user message that starts with it. The block is plain text, so a capture
// is an ordinary prompt with images: no new message, tool or prompt line.

/// The text a capture sends with its images: the header, one line per key frame, a compact
/// timeline, and how to step through the whole recording with the `capture` command.
public struct CaptureSummary: Equatable, Sendable {
    /// One key frame the agent gets, numbered from 1.
    public struct Frame: Equatable, Sendable {
        public var number: Int
        /// Seconds from the start of the capture.
        public var at: TimeInterval
        /// Ink strokes that first show on it.
        public var strokes: Int
        /// The number of the first of them (strokes are numbered across the capture: ✎①, ✎②…).
        public var firstStroke: Int
        /// The numbers of the pins that first show on it.
        public var pins: [Int]
        /// What happened just before it, as bracketed tags: `clicked “Apply”`, `switched to Terminal`.
        public var tags: [String]

        public init(number: Int, at: TimeInterval, strokes: Int = 0, firstStroke: Int = 1, pins: [Int] = [], tags: [String] = []) {
            self.number = number
            self.at = at
            self.strokes = strokes
            self.firstStroke = firstStroke
            self.pins = pins
            self.tags = tags
        }
    }

    /// The `capture` command the agent runs to look at any part of the recording.
    public struct Commands: Equatable, Sendable {
        /// The Shepherd executable, absolute (`Bundle.main.executablePath`).
        public var executable: String
        /// The capture's folder, absolute.
        public var folder: String
        /// The example span and moment the lines use: around the frame that matters most.
        public var from: TimeInterval
        public var to: TimeInterval
        public var at: TimeInterval
        /// The key frame `--mark` names in the example.
        public var mark: Int

        public init(executable: String, folder: String, from: TimeInterval, to: TimeInterval, at: TimeInterval, mark: Int) {
            self.executable = executable
            self.folder = folder
            self.from = from
            self.to = to
            self.at = at
            self.mark = mark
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
    /// What the frames were cropped to ("where you clicked and drew in Browser"), nil when uncropped.
    public var cropped: String?
    /// The timeline's lines, "0:07 clicked “Apply”", already formatted and capped.
    public var timeline: [String]
    /// Events the timeline left out for length.
    public var moreEvents: Int
    /// How to look closer; nil when the recording is not on this Mac.
    public var commands: Commands?

    public init(duration: TimeInterval, app: String?, window: String?, folder: String, frames: [Frame], note: String,
                cropped: String? = nil, timeline: [String] = [], moreEvents: Int = 0, commands: Commands? = nil) {
        self.duration = duration
        self.app = app
        self.window = window
        self.folder = folder
        self.frames = frames
        self.note = note
        self.cropped = cropped
        self.timeline = timeline
        self.moreEvents = moreEvents
        self.commands = commands
    }

    /// What starts every capture's text; a user message that starts with it is drawn as a capture.
    public static let marker = "[capture "
    static let instruction = "Look at the contact sheet first: the marks and clicks only make sense on the images."

    /// "0:14", "12:03".
    public static func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    /// "0:14.25": a moment inside a second, for frames a few tenths apart.
    public static func preciseClock(_ seconds: TimeInterval) -> String {
        let hundredths = max(0, Int((seconds * 100).rounded()))
        return "\(hundredths / 6000):" + String(format: "%02d.%02d", (hundredths / 100) % 60, hundredths % 100)
    }

    /// `~/…` for a path in the home folder, so the line stays short but usable.
    public static func abbreviate(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// A word the shell passes through as it is: single quotes, with any single quote spelled out.
    public static func shellQuoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The frame line's marks: one ✎ with a circled number per stroke, then each pin.
    public static func marks(_ frame: Frame) -> String {
        let strokes = (0..<frame.strokes).map { "✎" + circled(frame.firstStroke + $0) }
        let pins = frame.pins.map { "pin \($0)" }
        return (strokes + pins).joined(separator: " ")
    }

    public static func circled(_ number: Int) -> String {
        guard (1...20).contains(number), let scalar = Unicode.Scalar(0x2460 + number - 1) else { return "(\(number))" }
        return String(Character(scalar))
    }

    /// The command lines, each runnable as printed; what isn't a command is a `#` comment or prose.
    static func commandLines(_ commands: Commands) -> [String] {
        let run = shellQuoted(commands.executable) + " capture"
        let folder = shellQuoted(commands.folder)
        return [
            "Key frames are only a first look. The whole recording is on disk; step through any part of it frame by frame, "
                + "above all where something moves or changes between key frames:",
            "\(run) frames \(folder) --from \(clock(commands.from)) --to \(clock(commands.to)) --fps 8",
            "\(run) zoom \(folder) --at \(clock(commands.at)) --span 2 --frames 12",
            "# zoom also takes --at \"a phrase from the timeline\", or --mark \(commands.mark) for key frame #\(commands.mark)",
            "\(run) timeline \(folder)",
            "Each prints the images' paths with their times and what happened then; read the images it names.",
        ]
    }

    /// The whole block: the header, the instruction, a line per key frame, the timeline, how to look
    /// closer, then the note after a blank line. The block itself has no blank line, so a card finds the note.
    public var text: String {
        var source = app ?? "Screen"
        if let window, !window.isEmpty { source += " “\(window)”" }
        var lines = ["\(Self.marker)\(Self.clock(duration)) · \(source) · \(folder)]", Self.instruction]
        if let cropped { lines.append("Cropped to: \(cropped) (full frames in frames-full/)") }
        for frame in frames {
            var line = "- #\(frame.number) (\(Self.clock(frame.at)))"
            for tag in frame.tags { line += " [\(tag)]" }
            let marks = Self.marks(frame)
            if !marks.isEmpty { line += " " + marks }
            lines.append(line)
        }
        if !timeline.isEmpty {
            lines.append("Timeline:")
            lines += timeline
            if moreEvents > 0 { lines.append("… \(moreEvents) more (run timeline for all)") }
        }
        if let commands { lines += Self.commandLines(commands) }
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
    /// The capture's folder as the header names it (`~/…` or absolute), so the Mac that recorded it
    /// can open the viewer; nil when the header names none.
    public var folder: String?

    public init(duration: String, frames: Int, marks: Int, note: String, folder: String? = nil) {
        self.duration = duration
        self.frames = frames
        self.marks = marks
        self.note = note
        self.folder = folder
    }

    /// The folder with `~` expanded against `home`.
    public func folderPath(home: String = NSHomeDirectory()) -> String? {
        guard let folder else { return nil }
        if folder == "~" { return home }
        return folder.hasPrefix("~/") ? home + folder.dropFirst() : folder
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
        // The folder is the header's last part: a window title may itself hold " · ".
        let parts = header.dropLast().components(separatedBy: " · ")
        let folder = parts.count >= 3 ? parts.last.flatMap { $0.isEmpty ? nil : $0 } : nil
        return NativeCaptureCard(duration: String(duration), frames: frames, marks: marks,
                                 note: note.trimmingCharacters(in: .whitespacesAndNewlines), folder: folder)
    }
}
