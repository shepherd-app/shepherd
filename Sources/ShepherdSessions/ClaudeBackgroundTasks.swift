import Foundation
import ShepherdProtocol

/// Claude Code's background work as the thread lists it. Claude Code tells the live set, a task's start and its end in
/// separate events, and a command's text and output file only with the call that launched it; this puts them together.
struct ClaudeBackgroundTasks {
    /// The work, oldest first, while any of it runs: what finished stays beside it, and the last one to end clears the list.
    private(set) var rows = [RPCBackgroundTask]()
    /// The command each open call runs (call id to its first line).
    private var commands = [String: String]()
    /// What is known of a task before the live set lists it.
    private var early = [String: Early]()

    private struct Early {
        var detail: String?
        var outputFile: String?
        var startedAt: Double?
        var ended: NativeBackgroundTask.State?
    }

    mutating func called(_ call: String, command: String?) {
        guard let line = command?.split(whereSeparator: \.isNewline).first else { return }
        commands[call] = String(line.prefix(NativeBackgroundTask.detailLimit))
    }

    /// A call's result: one that went to the background names its task and the file it prints to.
    mutating func answered(_ call: String, text: String) {
        let command = commands.removeValue(forKey: call)
        guard let launch = BackgroundLaunch.parse(text) else { return }
        note(launch.id) {
            $0.detail = $0.detail ?? command
            $0.outputFile = launch.outputFile
        }
    }

    mutating func started(_ id: String, call: String?, now: Double) {
        let command = call.flatMap { commands[$0] }
        note(id) {
            $0.detail = $0.detail ?? command
            $0.startedAt = $0.startedAt ?? now
            $0.ended = nil
        }
    }

    /// The whole live set, in Claude Code's order.
    mutating func changed(_ live: [(id: String, title: String)], now: Double) {
        guard !live.isEmpty else {
            rows.removeAll()
            early.removeAll()
            return
        }
        let ids = Set(live.map(\.id))
        for index in rows.indices where rows[index].task.state == .running && !ids.contains(rows[index].task.id) {
            end(index, as: early[rows[index].task.id]?.ended ?? .done, now: now)
        }
        for (id, title) in live where !rows.contains(where: { $0.task.id == id }) {
            let known = early[id]
            rows.append(RPCBackgroundTask(task: NativeBackgroundTask(id: id, title: title, detail: known?.detail, startedAt: known?.startedAt ?? now),
                                          outputFile: known?.outputFile))
            if let ended = known?.ended { end(rows.count - 1, as: ended, now: now) }
        }
    }

    mutating func ended(_ id: String, status: String?, now: Double) {
        let state: NativeBackgroundTask.State = switch status {
        case "failed": .failed
        case "stopped": .stopped
        default: .done
        }
        if let index = rows.firstIndex(where: { $0.task.id == id }) {
            // The live set may have dropped it first, as done.
            if rows[index].task.state == .running { end(index, as: state, now: now) } else { rows[index].task.state = state }
        }
        note(id) { $0.ended = state }
    }

    mutating func removeAll() { self = ClaudeBackgroundTasks() }

    private mutating func end(_ index: Int, as state: NativeBackgroundTask.State, now: Double) {
        rows[index].task.state = state
        rows[index].task.endedAt = now
    }

    /// Records what an event said, on the task's row too when it has one.
    private mutating func note(_ id: String, _ change: (inout Early) -> Void) {
        var known = early[id] ?? Early()
        change(&known)
        early[id] = known
        guard let index = rows.firstIndex(where: { $0.task.id == id }) else { return }
        rows[index].task.detail = rows[index].task.detail ?? known.detail
        if let file = known.outputFile, rows[index].outputFile == nil {
            rows[index] = RPCBackgroundTask(task: rows[index].task, outputFile: file)
        }
    }
}

/// The end of a background task's output file, for the thread.
enum BackgroundOutputFile {
    static let tailBytes = 16 * 1024
    static let tailLines = 200

    /// nil when there is no plain file to read. A link is refused: the file is the harness's own.
    static func tail(_ path: String, taskID: String) -> NativeBackgroundOutput? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let start = max(0, Int(info.st_size) - tailBytes)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil else { return nil }
        var data = (try? handle.read(upToCount: tailBytes)) ?? Data()
        // A cut-off first line is left out, unless it is all there is.
        if start > 0, let newline = data.firstIndex(of: 10), newline + 1 < data.endIndex { data = data[(newline + 1)...] }
        let text = RPCThreadState.stripANSI(String(decoding: data, as: UTF8.self)).replacingOccurrences(of: "\r\n", with: "\n")
        // A progress line rewrites itself: what it says last is what a terminal shows.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.split(separator: "\r").last.map(String.init) ?? "" }
        let kept = lines.suffix(tailLines)
        return NativeBackgroundOutput(taskID: taskID, text: kept.joined(separator: "\n").trimmingCharacters(in: .newlines),
                                      clipped: start > 0 || kept.count < lines.count)
    }
}
