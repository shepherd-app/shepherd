import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Shepherd's root instructions for pi on this host (Settings ▸ Instructions): `AGENTS.md` and
/// `APPEND_SYSTEM.md` in `directory`, where the instructions extension reads them when a pi
/// session starts, and `history.json` beside them (the newest `limit` saves of each file, with
/// their text, so any of them can be put back).
///
/// The server serves remote clients from it and the Mac's own Settings page through it; a lock
/// makes each read or write whole. The files are small, so they are read and written in place.
public final class InstructionsStore: @unchecked Sendable {
    public static let limit = 30

    private struct HistoryFile: Codable {
        var version = 1
        /// Newest first.
        var revisions: [InstructionRevision] = []
    }

    public let directory: URL
    private let lock = NSLock()
    private var loggedHistoryDamage = false
    private let observerLock = NSLock()
    private var observer: (@Sendable (InstructionFile) -> Void)?

    /// Told, from whichever thread saved, after a file's text changed (Fleet's sync reads it then).
    public var onChange: (@Sendable (InstructionFile) -> Void)? {
        get { observerLock.withLock { observer } }
        set { observerLock.withLock { observer = newValue } }
    }

    public init(directory: URL) {
        self.directory = directory
    }

    public enum StoreError: Error, Equatable, CustomStringConvertible {
        case noSuchRevision
        case damagedHistory(String)
        /// A file is there but isn't UTF-8 text this host can read: it is never replaced.
        case unreadableFile(String)
        case writeFailed(String)

        public var description: String {
            switch self {
            case .noSuchRevision: "That version is no longer in the history."
            case .damagedHistory(let problem), .unreadableFile(let problem): problem
            case .writeFailed(let reason): "Couldn't save the instructions: \(reason)"
            }
        }
    }

    /// One file's text as it is now (empty while it has none, or can't be read).
    public func content(_ file: InstructionFile) -> String {
        lock.withLock { (try? read(file)) ?? "" }
    }

    /// One file's text, or a throw when it can't be read: what may be edited and saved back.
    func readableContent(_ file: InstructionFile) throws -> String {
        try lock.withLock { try read(file) }
    }

    /// Every file's text, or a throw when one can't be read: what may be copied elsewhere.
    func contents() throws -> [InstructionFile: String] {
        try lock.withLock {
            var texts: [InstructionFile: String] = [:]
            for file in InstructionFile.allCases { texts[file] = try read(file) }
            return texts
        }
    }

    /// Fleet defers sync while a file can't be read, so it is neither sent as empty nor overwritten.
    var filesAreReadable: Bool { (try? contents()) != nil }

    /// Fleet defers sync until saves can be recorded again.
    var historyIsReadable: Bool {
        lock.withLock {
            do { _ = try loadHistory(); return true }
            catch { return false }
        }
    }

    /// The current files stay readable even if their history needs repair.
    public func snapshot() -> InstructionsSnapshot {
        lock.withLock {
            do { return unlockedSnapshot(history: try loadHistory().revisions) }
            catch { return unlockedSnapshot(history: [], historyProblem: String(describing: error)) }
        }
    }

    /// Replaces one file. Saving what it already holds changes nothing and adds no history.
    /// `origin` names where the save came from ("iPhone", a host), nil for this host's own
    /// Settings; `sync` records it as a copy of another host's file.
    @discardableResult
    public func save(_ file: InstructionFile, content: String, origin: String? = nil, sync: Bool = false,
                     now: Date = Date()) throws -> InstructionsSnapshot {
        let snapshot = try lock.withLock { () -> (InstructionsSnapshot, Bool) in
            var history = try loadHistory()
            let old = try read(file)
            guard old != content else { return (unlockedSnapshot(history: history.revisions), false) }
            let summary = sync ? "Synced from \(origin ?? "another host")" : InstructionsText.summary(from: old, to: content)
            try write(file, content: content, summary: summary, origin: origin, now: now, history: &history)
            return (unlockedSnapshot(history: history.revisions), true)
        }
        if snapshot.1 { onChange?(file) }
        return snapshot.0
    }

    /// Puts a saved version back, as a new save ("Restored the Sep 19 version").
    @discardableResult
    public func restore(revisionID: UUID, origin: String? = nil, now: Date = Date()) throws -> InstructionsSnapshot {
        let result = try lock.withLock { () -> (InstructionsSnapshot, InstructionFile?) in
            var history = try loadHistory()
            guard let revision = history.revisions.first(where: { $0.id == revisionID }) else {
                throw StoreError.noSuchRevision
            }
            guard try read(revision.file) != revision.content else { return (unlockedSnapshot(history: history.revisions), nil) }
            let day = Date(timeIntervalSince1970: revision.savedAt).formatted(.dateTime.month(.abbreviated).day())
            try write(revision.file, content: revision.content, summary: "Restored the \(day) version", origin: origin,
                      now: now, history: &history)
            return (unlockedSnapshot(history: history.revisions), revision.file)
        }
        if let file = result.1 { onChange?(file) }
        return result.0
    }

    // MARK: Locked

    private func unlockedSnapshot(history: [InstructionRevision], historyProblem: String? = nil) -> InstructionsSnapshot {
        var texts: [InstructionFile: String] = [:]
        var problem = historyProblem
        for file in InstructionFile.allCases {
            do { texts[file] = try read(file) }
            catch { problem = problem ?? String(describing: error) }
        }
        // Clients already show `historyProblem`, so an unreadable file is reported there too.
        return InstructionsSnapshot(
            agents: texts[.agents] ?? "",
            appendSystem: texts[.appendSystem] ?? "",
            directory: (directory.path as NSString).abbreviatingWithTildeInPath,
            history: history.map(\.entry),
            historyProblem: problem
        )
    }

    private func url(_ file: InstructionFile) -> URL {
        directory.appendingPathComponent(file.fileName)
    }

    var historyURL: URL { directory.appendingPathComponent("history.json") }

    /// A missing file is empty text; any other failure to read one is not.
    private func read(_ file: InstructionFile) throws(StoreError) -> String {
        do {
            return try String(contentsOf: url(file), encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return ""
        } catch {
            throw .unreadableFile("Couldn't read \(url(file).path). \(error.localizedDescription) "
                + "To save or restore it, save this file as UTF-8 text or repair it.")
        }
    }

    private func loadHistory() throws(StoreError) -> HistoryFile {
        let history: HistoryFile
        switch PersistedFile<HistoryFile>.load(from: historyURL) {
        case .loaded(let value): history = value
        case .missing: history = HistoryFile()
        case .damaged(_, let cause):
            let detail: String
            switch cause {
            case DecodingError.dataCorrupted(let context),
                 DecodingError.typeMismatch(_, let context),
                 DecodingError.valueNotFound(_, let context),
                 DecodingError.keyNotFound(_, let context):
                detail = context.debugDescription
            default:
                detail = cause.localizedDescription
            }
            let problem = "Couldn't read instruction history at \(historyURL.path). \(detail) "
                + "To save or restore instructions, restore this file from a backup or repair it."
            if !loggedHistoryDamage {
                ShepherdLog.error(problem)
                loggedHistoryDamage = true
            }
            throw .damagedHistory(problem)
        }
        loggedHistoryDamage = false
        return history
    }

    /// History must load before changing the Markdown. Only the newest `limit` saves of each file are kept.
    private func write(_ file: InstructionFile, content: String, summary: String, origin: String?, now: Date,
                       history: inout HistoryFile) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url(file), options: .atomic)
            history.revisions.insert(InstructionRevision(file: file, savedAt: now.timeIntervalSince1970, summary: summary,
                                                         origin: origin, content: content), at: 0)
            var kept: [InstructionFile: Int] = [:]
            history.revisions = history.revisions.filter { revision in
                kept[revision.file, default: 0] += 1
                return kept[revision.file, default: 0] <= Self.limit
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(history).write(to: historyURL, options: .atomic)
        } catch {
            throw StoreError.writeFailed(error.localizedDescription)
        }
    }
}
