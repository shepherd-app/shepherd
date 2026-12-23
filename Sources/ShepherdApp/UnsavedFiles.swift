import AppKit
import Foundation
import os
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

/// The Files tab's unsaved edits, kept in the support folder so a quit, an update, a log out or a
/// crash loses none: written after a pause in typing and at quit, removed once nothing is unsaved.
/// What an earlier run left waits here until its thread's tree is made again, which takes it back.
@MainActor
final class UnsavedFiles {
    struct Entry: Codable, Equatable, Sendable {
        var agent: AgentID
        /// The tree's root: the edits go back only to a tree of the same folder.
        var root: String
        var path: String
        /// The file as the edits started from it, so a later change on disk reads as a conflict.
        var saved: String
        var text: String

        var size: Int { saved.utf8.count + text.utf8.count }
    }

    static var defaultFile: URL { ShepherdPaths.supportDirectory().appendingPathComponent("unsaved-files.json") }
    /// Text kept across all files; an edit that would pass it is left out.
    static let sizeCap = 16 * 1024 * 1024
    private static let pause: Duration = .seconds(1)

    /// The unsaved edits of the trees that exist now.
    var live: () -> [Entry] = { [] }

    private let file: URL
    /// Left by an earlier run, not yet taken back by a tree.
    private var waiting: [Entry]
    private var written: [Entry]
    private var pending: Task<Void, Never>?
    private let queue = DispatchQueue(label: "shepherd.unsaved-files", qos: .utility)
    /// The last store failed, so the same entries are still to be written.
    private let failed = OSAllocatedUnfairLock(initialState: false)

    init(file: URL) {
        self.file = file
        let entries = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        waiting = entries
        written = entries
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    /// Hands over what waits for `agent`'s tree of `root`; the tree holds it from here. Edits whose own
    /// folder is gone (a worktree that moved) follow to the same file under `root`, the thread's folder
    /// now; with no such file there they keep waiting.
    func take(agent: AgentID, root: String) -> [Entry] {
        var taken = waiting.filter { $0.agent == agent && $0.root == root }
        waiting.removeAll { $0.agent == agent && $0.root == root }
        var left: [Entry] = []
        for entry in waiting {
            guard entry.agent == agent, !ShepherdViewModel.folderExists(entry.root),
                  let path = SessionServer.relocated(entry.path, from: entry.root, to: root),
                  FileManager.default.fileExists(atPath: path),
                  !taken.contains(where: { $0.path == path }) else { left.append(entry); continue }
            taken.append(Entry(agent: agent, root: root, path: path, saved: entry.saved, text: entry.text))
        }
        waiting = left
        return taken
    }

    /// Keeps the edits of a tree being replaced because its folder is gone, for the next `take`.
    func hold(_ entries: [Entry]) { waiting += entries }

    /// Drops what waits for a thread that is gone.
    func prune(agents: Set<AgentID>) {
        guard waiting.contains(where: { !agents.contains($0.agent) }) else { return }
        waiting.removeAll { !agents.contains($0.agent) }
        changed()
    }

    /// The edits moved: writes once they pause.
    func changed() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.pause)
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    /// Writes now and returns once it is on disk.
    func flush() {
        pending?.cancel()
        queue.sync {} // a store still under way says whether it failed
        write()
        queue.sync {}
    }

    private func write() {
        var size = 0
        let entries = (waiting + live())
            .sorted { ($0.agent.rawValue, $0.path) < ($1.agent.rawValue, $1.path) }
            .filter {
                guard size + $0.size <= Self.sizeCap else { return false }
                size += $0.size
                return true
            }
        guard entries != written || failed.withLock({ $0 }) else { return }
        written = entries
        let file = file
        queue.async { [failed] in
            let stored = Self.store(entries, in: file)
            failed.withLock { $0 = !stored }
        }
    }

    private nonisolated static func store(_ entries: [Entry], in file: URL) -> Bool {
        do {
            try replace(file, with: entries.isEmpty ? nil : JSONEncoder().encode(entries))
            return true
        } catch {
            ShepherdLog.error("couldn't keep unsaved files: \(error)")
            return false
        }
    }

    /// Readable by this user only, and replaced whole: a crash mid-write keeps the last one. nil removes the file.
    nonisolated static func replace(_ file: URL, with data: Data?) throws {
        guard let data else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
