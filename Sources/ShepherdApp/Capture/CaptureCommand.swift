import AVFoundation
import CoreGraphics
import Foundation
import ShepherdProtocol
import ShepherdRemote

/// `Shepherd capture …`, for the launcher shim: an agent looks at any part of a recording, frame by
/// frame, with no UI, no Dock icon and no host (docs/plans/screen-capture.md › What the agent
/// receives). A capture's message names this command with the running app's absolute path.
public enum ShepherdCaptureCommand {
    public static let argument = "capture"

    public static var requested: Bool {
        let arguments = CommandLine.arguments
        return arguments.count > 1 && arguments[1] == argument
    }

    @MainActor
    public static func main() -> Never {
        let arguments = Array(CommandLine.arguments.dropFirst(2))
        let ink = CaptureController.ink(), chip = CaptureController.sheetChip()
        let root = ShepherdPaths.capturesDirectory()
        let box = OutcomeBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.outcome = await CaptureCommand.run(arguments, root: root, ink: ink, chip: chip)
            done.signal()
        }
        done.wait()
        let outcome = box.outcome ?? .init(code: 1, out: "", err: "capture: nothing ran\n")
        FileHandle.standardOutput.write(Data(outcome.out.utf8))
        FileHandle.standardError.write(Data(outcome.err.utf8))
        exit(outcome.code)
    }

    private final class OutcomeBox: @unchecked Sendable {
        var outcome: CaptureCommand.Outcome?
    }
}

enum CaptureCommand {
    enum Moment: Equatable, Sendable {
        case time(TimeInterval)
        case phrase(String)
        /// Key frame #N, as the message numbers them.
        case mark(Int)
    }

    enum Request: Equatable, Sendable {
        case frames(capture: String, from: TimeInterval, to: TimeInterval, fps: Double, full: Bool)
        case zoom(capture: String, at: Moment, span: TimeInterval, frames: Int, full: Bool)
        case timeline(capture: String)
        case inspect(capture: String, json: Bool)
        case help
    }

    struct UsageError: Error, Equatable {
        var message: String
    }

    struct Outcome: Equatable, Sendable {
        var code: Int32
        var out: String
        var err: String
    }

    static let defaultFPS: Double = 4
    static let maxFPS: Double = 30
    static let maxFrames = 120
    static let defaultSpan: TimeInterval = 2
    static let defaultZoomFrames = 12
    static let maxZoomFrames = 36
    static let zoomFolder = "zoom"

    static let usage = """
        Usage: Shepherd capture <command> <capture> [options]
        <capture> is a capture folder (…/captures/<id>.capture) or "latest".
          frames <capture> --from M:SS --to M:SS [--fps N] [--full]
              Every frame in a span as PNGs, ink drawn on (default 4 fps, at most 120 frames).
          zoom <capture> (--at M:SS | --at "phrase" | --mark N) [--span S] [--frames N] [--full]
              One grid sheet of N frames (default 12) over S seconds (default 2) around a moment,
              a time, the first sentence said or timeline event matching a phrase, or key frame #N.
          timeline <capture>
              Every click, scroll, window change, shortcut, mark and sentence said, with times.
          inspect <capture> [--json]
              The summary the thread got, or capture.json.
        Frames are cropped like the key frames; --full keeps the whole screen.
        """

    // MARK: Parsing

    /// "1:05", "0:05.5", "65", "1:02:03".
    static func time(_ text: String) -> TimeInterval? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), let seconds = Double(parts.last!), seconds >= 0, seconds.isFinite else { return nil }
        if parts.count > 1, seconds >= 60 { return nil }
        var total = seconds
        for (index, part) in parts.dropLast().reversed().enumerated() {
            guard let value = Int(part), value >= 0 else { return nil }
            total += Double(value) * (index == 0 ? 60 : 3600)
        }
        return total
    }

    static func parse(_ arguments: [String]) throws -> Request {
        guard let command = arguments.first else { throw UsageError(message: "Name a command: frames, zoom, timeline or inspect.") }
        if ["help", "--help", "-h"].contains(command) { return .help }
        var rest = Array(arguments.dropFirst())
        guard let capture = rest.first, !capture.hasPrefix("--") else {
            throw UsageError(message: "Name the capture: its folder, or latest.")
        }
        rest.removeFirst()
        var options: [String: String] = [:]
        var flags: Set<String> = []
        let valueless: Set<String> = ["--full", "--json"]
        var index = 0
        while index < rest.count {
            let word = rest[index]
            guard word.hasPrefix("--") else { throw UsageError(message: "Unexpected “\(word)”.") }
            if valueless.contains(word) {
                flags.insert(word)
                index += 1
                continue
            }
            guard index + 1 < rest.count else { throw UsageError(message: "\(word) needs a value.") }
            options[word] = rest[index + 1]
            index += 2
        }
        func allow(_ names: Set<String>) throws {
            if let extra = Set(options.keys).union(flags).subtracting(names).sorted().first {
                throw UsageError(message: "\(command) doesn't take \(extra).")
            }
        }
        func moment(_ name: String) throws -> TimeInterval? {
            guard let text = options[name] else { return nil }
            guard let value = time(text) else { throw UsageError(message: "\(name) takes a time like 0:05 or 1:02.5, not “\(text)”.") }
            return value
        }
        func number(_ name: String, in range: ClosedRange<Double>) throws -> Double? {
            guard let text = options[name] else { return nil }
            guard let value = Double(text), range.contains(value) else {
                throw UsageError(message: "\(name) takes a number from \(Self.trim(range.lowerBound)) to \(Self.trim(range.upperBound)).")
            }
            return value
        }
        switch command {
        case "frames":
            try allow(["--from", "--to", "--fps", "--full"])
            guard let from = try moment("--from"), let to = try moment("--to") else {
                throw UsageError(message: "frames needs --from and --to, like --from 0:05 --to 0:09.")
            }
            guard to >= from else { throw UsageError(message: "--to comes before --from.") }
            let fps = try number("--fps", in: 0.1...maxFPS) ?? defaultFPS
            return .frames(capture: capture, from: from, to: to, fps: fps, full: flags.contains("--full"))
        case "zoom":
            try allow(["--at", "--mark", "--span", "--frames", "--full"])
            let at: Moment
            if let mark = options["--mark"] {
                guard options["--at"] == nil else { throw UsageError(message: "Give --at or --mark, not both.") }
                guard let n = Int(mark.trimmingCharacters(in: CharacterSet(charactersIn: "#"))), n > 0 else {
                    throw UsageError(message: "--mark takes a key frame's number, like 3 for #3.")
                }
                at = .mark(n)
            } else if let text = options["--at"] {
                at = time(text).map(Moment.time) ?? .phrase(text)
            } else {
                throw UsageError(message: "zoom needs --at M:SS, --at \"a phrase\" or --mark N.")
            }
            let span = try number("--span", in: 0.1...60) ?? defaultSpan
            let frames = Int(try number("--frames", in: 2...Double(maxZoomFrames)) ?? Double(defaultZoomFrames))
            return .zoom(capture: capture, at: at, span: span, frames: frames, full: flags.contains("--full"))
        case "timeline":
            try allow([])
            return .timeline(capture: capture)
        case "inspect":
            try allow(["--json"])
            return .inspect(capture: capture, json: flags.contains("--json"))
        default:
            throw UsageError(message: "Unknown command “\(command)”: use frames, zoom, timeline or inspect.")
        }
    }

    private static func trim(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    // MARK: Planning

    /// A frame every `1/fps` s from `from` through `to` (within `duration`), at most `limit`; and
    /// whether it stopped early.
    static func frameTimes(from: TimeInterval, to: TimeInterval, fps: Double, duration: TimeInterval,
                           limit: Int = maxFrames) -> (times: [TimeInterval], capped: Bool) {
        let end = min(to, duration), step = 1 / fps
        guard end >= from else { return ([], false) }
        let count = Int(((end - from) / step + 1e-9).rounded(.down)) + 1
        let times = (0..<min(count, limit)).map { from + Double($0) * step }
        return (times, count > limit)
    }

    /// `count` frames evenly over `span` s centered on `at`, kept inside the recording.
    static func zoomTimes(at: TimeInterval, span: TimeInterval, count: Int, duration: TimeInterval) -> [TimeInterval] {
        var from = at - span / 2, to = at + span / 2
        if from < 0 { to = min(duration, to - from); from = 0 }
        if to > duration { from = max(0, from - (to - duration)); to = duration }
        guard count > 1, to > from else { return [from] }
        let step = (to - from) / Double(count - 1)
        return (0..<count).map { from + Double($0) * step }
    }

    /// The first moment a phrase names: a sentence of the transcript, else a timeline event, else a key frame's line.
    static func find(_ phrase: String, in manifest: CaptureManifest) -> TimeInterval? {
        let needle = phrase.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return nil }
        // What was said first: "the total wraps" finds the moment it was said.
        if let sentence = manifest.sentences.first(where: { $0.text.localizedCaseInsensitiveContains(needle) }) { return sentence.start }
        if let event = manifest.timeline.first(where: { $0.searchText.localizedCaseInsensitiveContains(needle) }) { return event.at }
        return manifest.frameLines().first { $0.text.localizedCaseInsensitiveContains(needle) }?.at
    }

    /// "0m05.25s": a moment as a file name.
    static func fileLabel(_ at: TimeInterval) -> String {
        let hundredths = max(0, Int((at * 100).rounded()))
        return "\(hundredths / 6000)m" + String(format: "%02d.%02ds", (hundredths / 100) % 60, hundredths % 100)
    }

    /// What happened within half a step of `at`: " · clicked “Apply” (0:05.31); scrolled down (0:05.40)".
    static func near(_ at: TimeInterval, step: TimeInterval, events: [CaptureEvent]) -> String {
        let half = step / 2
        let hits = events.filter { $0.at >= at - half && $0.at < at + half }
        guard !hits.isEmpty else { return "" }
        return "  · " + hits.map { "\($0.describe()) (\(CaptureSummary.preciseClock($0.at)))" }.joined(separator: "; ")
    }

    // MARK: Output

    static func framesText(paths: [(at: TimeInterval, path: String)], fps: Double, events: [CaptureEvent],
                           capped: Bool, cropped: Bool) -> String {
        guard let first = paths.first, let last = paths.last else { return "No frames in that span: it is past the end of the recording.\n" }
        let step = 1 / fps
        var lines = ["\(paths.count) frame\(paths.count == 1 ? "" : "s") from \(CaptureSummary.preciseClock(first.at)) to "
                     + "\(CaptureSummary.preciseClock(last.at)) at \(trim(fps)) fps, ink drawn on"
                     + (cropped ? ", cropped like the key frames (--full for the whole screen):" : ":")]
        for item in paths {
            lines.append(CaptureSummary.preciseClock(item.at) + "  " + item.path + near(item.at, step: step, events: events))
        }
        if capped {
            lines.append("Capped at \(maxFrames) frames (the last is \(CaptureSummary.preciseClock(last.at))). "
                         + "Narrow --from/--to or lower --fps to see the rest.")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func zoomText(sheet: String, times: [TimeInterval], around: TimeInterval, events: [CaptureEvent], cropped: Bool) -> String {
        guard let first = times.first, let last = times.last else { return "" }
        let step = times.count > 1 ? (last - first) / Double(times.count - 1) : 1
        let columns = CaptureSheetGeometry.columns(times.count)
        var lines = ["Sheet: \(sheet)",
                     "\(times.count) frames around \(CaptureSummary.preciseClock(around)), from \(CaptureSummary.preciseClock(first)) to "
                        + "\(CaptureSummary.preciseClock(last)), \(columns) to a row, numbered left to right"
                        + (cropped ? ", cropped like the key frames (--full for the whole screen):" : ":")]
        for (index, at) in times.enumerated() {
            lines.append(String(format: "%2d  ", index + 1) + CaptureSummary.preciseClock(at) + near(at, step: step, events: events))
        }
        lines.append("Read the sheet; for one cell at full size run frames with --from and --to at its time.")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Running

    /// The capture folder `name` names, canonical: the newest finished capture in `root` for
    /// "latest", else a real `<id>.capture` folder with its `capture.json`, directly inside `root`
    /// or any folder named like it (an agent's shell may lack `SHEPHERD_SUPPORT_DIR`: native
    /// subagents never have it). Every check is `CapturePaths.folder`'s.
    static func resolve(_ name: String, root: URL) throws -> URL {
        if name == "latest" {
            guard let newest = CaptureStore.folders(in: root, finished: true).first else { throw UsageError(message: "There are no captures yet.") }
            return newest
        }
        let expanded = URL(fileURLWithPath: (name as NSString).expandingTildeInPath)
        do {
            return try CapturePaths.folder(expanded, root: root, parent: .anyCapturesFolder)
        } catch let refused as CapturePaths.Refused {
            throw UsageError(message: "“\(name)” \(refused.why): give a capture folder in \(CaptureSummary.abbreviate(root.path)), or latest.")
        }
    }

    static func run(_ arguments: [String], root: URL, ink: CaptureShot.Ink, chip: CaptureSheetChip) async -> Outcome {
        let request: Request
        do {
            request = try parse(arguments)
        } catch let error as UsageError {
            return Outcome(code: 2, out: "", err: "capture: \(error.message)\n\n\(usage)\n")
        } catch {
            return Outcome(code: 2, out: "", err: "capture: \(error)\n")
        }
        do {
            switch request {
            case .help:
                return Outcome(code: 0, out: usage + "\n", err: "")
            case .timeline(let name):
                let folder = try resolve(name, root: root)
                let manifest = try CaptureStore.read(folder)
                let header = "Capture \(manifest.id), \(CaptureSummary.clock(manifest.duration)) long, times from its start:"
                let lines = CaptureTimelineText.detailed(manifest.timeline, frames: manifest.frames, sentences: manifest.sentences)
                return Outcome(code: 0, out: ([header] + (lines.isEmpty ? ["Nothing happened but the screen."] : lines)).joined(separator: "\n") + "\n",
                               err: "")
            case .inspect(let name, let json):
                let folder = try resolve(name, root: root)
                if json {
                    return Outcome(code: 0, out: try String(contentsOf: CapturePaths.file(CaptureStore.manifestFile, in: folder), encoding: .utf8), err: "")
                }
                if let file = try? CapturePaths.file(CaptureStore.summaryFile, in: folder),
                   let summary = try? String(contentsOf: file, encoding: .utf8) {
                    return Outcome(code: 0, out: summary, err: "")
                }
                let manifest = try CaptureStore.read(folder)
                return Outcome(code: 0, out: manifest.summary(folder: CaptureSummary.abbreviate(folder.path), note: "").text + "\n", err: "")
            case .frames(let name, let from, let to, let fps, let full):
                let folder = try resolve(name, root: root)
                let manifest = try CaptureStore.read(folder)
                let asset = try CaptureVideo.asset(folder: folder, manifest: manifest)
                let duration = try await CaptureVideo.duration(asset, manifest: manifest)
                let plan = frameTimes(from: from, to: to, fps: fps, duration: duration)
                let written = try await write(plan.times, folder: folder, manifest: manifest, asset: asset, ink: ink, full: full)
                return Outcome(code: 0, out: framesText(paths: written.paths, fps: fps, events: manifest.timeline, capped: plan.capped,
                                                        cropped: written.cropped), err: "")
            case .zoom(let name, let moment, let span, let count, let full):
                let folder = try resolve(name, root: root)
                let manifest = try CaptureStore.read(folder)
                let at: TimeInterval
                switch moment {
                case .time(let time): at = time
                case .mark(let number):
                    guard let frame = manifest.frames.first(where: { $0.number == number }) else {
                        throw UsageError(message: "There is no key frame #\(number); this capture has \(manifest.frames.count).")
                    }
                    at = frame.at
                case .phrase(let phrase):
                    guard let found = find(phrase, in: manifest) else {
                        throw UsageError(message: "Nothing in the timeline matches “\(phrase)”. Run timeline to see it, or give --at M:SS.")
                    }
                    at = found
                }
                let asset = try CaptureVideo.asset(folder: folder, manifest: manifest)
                let duration = try await CaptureVideo.duration(asset, manifest: manifest)
                let times = zoomTimes(at: min(at, duration), span: span, count: count, duration: duration)
                let dir = try CapturePaths.directory(zoomFolder, in: folder)
                // Only the sheet's cells are kept, each shrunk to its cell as it is read.
                let cell = Int(CaptureVideo.sheetWidth) / CaptureSheetGeometry.columns(times.count)
                var cells: [CGImage] = []
                let cropped = try await forEachFrame(times, manifest: manifest, asset: asset, ink: ink, full: full) { _, image in
                    cells.append(CapturePoster.scaled(image, longest: cell))
                }
                guard let sheet = CaptureVideo.sheet(cells, labels: times.indices.map { "\($0 + 1)" },
                                                     times: times.map(CaptureSummary.preciseClock), chip: chip),
                      let png = CaptureShot.png(sheet) else { throw CaptureVideo.Failure.unreadable("couldn't draw the sheet") }
                let file = try CapturePaths.write(png, as: "sheet-\(fileLabel(at))-\(count)x\(fileLabel(span)).png", in: dir)
                return Outcome(code: 0, out: zoomText(sheet: file.path, times: times, around: at, events: manifest.timeline, cropped: cropped),
                               err: "")
            }
        } catch let error as UsageError {
            return Outcome(code: 2, out: "", err: "capture: \(error.message)\n")
        } catch {
            return Outcome(code: 1, out: "", err: "capture: \((error as? LocalizedError)?.errorDescription ?? "\(error)")\n")
        }
    }

    /// The frames at `times` with their ink, each cropped like the key frame nearest it unless
    /// `full`, handed to `body` one at a time and let go before the next is read. Returns whether any was cropped.
    static func forEachFrame(_ times: [TimeInterval], manifest: CaptureManifest, asset: AVURLAsset, ink: CaptureShot.Ink, full: Bool,
                             _ body: (TimeInterval, CGImage) throws -> Void) async throws -> Bool {
        let reader = try await CaptureVideo.FrameReader(asset, manifest: manifest)
        var cropped = false
        for at in times {
            let frame = try await reader.frame(at: at)
            let crop = full ? nil : manifest.frames.min { abs($0.at - at) < abs($1.at - at) }?.crop?.cg
            if crop != nil { cropped = true }
            try body(at, CaptureVideo.render(frame, at: at, manifest: manifest, ink: ink, crop: crop).shown)
        }
        return cropped
    }

    /// Each frame written to `zoom/` as soon as it is drawn.
    static func write(_ times: [TimeInterval], folder: URL, manifest: CaptureManifest, asset: AVURLAsset, ink: CaptureShot.Ink,
                      full: Bool) async throws -> (paths: [(at: TimeInterval, path: String)], cropped: Bool) {
        let dir = try CapturePaths.directory(zoomFolder, in: folder)
        var paths: [(at: TimeInterval, path: String)] = []
        let cropped = try await forEachFrame(times, manifest: manifest, asset: asset, ink: ink, full: full) { at, image in
            guard let png = CaptureShot.png(image) else { return }
            let file = try CapturePaths.write(png, as: "frame-\(fileLabel(at))\(full ? "-full" : "").png", in: dir)
            paths.append((at, file.path))
        }
        return (paths, cropped)
    }
}
