import Foundation
import SQLite3
import ShepherdCore

/// Host-only index. One private database beside the workspace, another inside
/// Fleet's directory. A call stores two endpoints; a worker stores only its UUID.
/// Open per operation, never hold a transaction across a queue hop.
final class DispatchHistory {
    static let file = "dispatch-history.sqlite"
    static let unavailable = OrchestratorRefusal("Dispatch history is unavailable. Restore it before retrying.")
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func pathExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    convenience init(in directory: URL, create: Bool) throws {
        guard let parent = realpath(directory.path, nil) else { throw Self.unavailable }
        defer { free(parent) }
        try self.init(atPath: String(cString: parent) + "/" + Self.file, create: create)
    }

    private init(atPath path: String, create: Bool) throws {
        let fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else { throw Self.unavailable }
        var info = stat()
        let regular = fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
        close(fd)
        guard regular,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            throw Self.unavailable
        }
        sqlite3_busy_timeout(db, 2_000)
        try sql("PRAGMA synchronous=FULL; PRAGMA cache_size=-256;")
        if create {
            try sql("CREATE TABLE IF NOT EXISTS receipts (id TEXT PRIMARY KEY, first INTEGER NOT NULL, end INTEGER NOT NULL) WITHOUT ROWID")
        }
    }

    private func closeHandle() {
        guard let handle = db else { return }
        db = nil
        sqlite3_close(handle)
    }

    /// Publishes the initial receiver index atomically after committing its first rows so
    /// an interrupted bootstrap never leaves a 0-byte or schema-less database at the final path.
    /// If an empty or unindexed database already exists, appends to it directly.
    static func archiveWorkersBootstrap(in directory: URL, ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        guard let parent = realpath(directory.path, nil) else { throw Self.unavailable }
        defer { free(parent) }
        let parentPath = String(cString: parent)
        let finalPath = parentPath + "/" + Self.file
        var info = stat()
        if lstat(finalPath, &info) == 0 {
            let existing = try DispatchHistory(atPath: finalPath, create: false)
            try existing.archive(ids.lazy.map { ($0.uuidString, 0..<0) })
            existing.closeHandle()
            return
        }
        guard errno == ENOENT else { throw Self.unavailable }
        let tempPath = parentPath + "/.\(Self.file).\(UUID().uuidString).tmp"
        let fd = open(tempPath, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.unavailable }
        close(fd)
        var unlinked = false
        defer { if !unlinked { _ = unlink(tempPath) } }
        let staged = try DispatchHistory(atPath: tempPath, create: true)
        do {
            try staged.archive(ids.lazy.map { ($0.uuidString, 0..<0) })
        } catch {
            staged.closeHandle()
            throw error
        }
        staged.closeHandle()
        guard link(tempPath, finalPath) == 0 else { throw Self.unavailable }
        _ = unlink(tempPath)
        unlinked = true
        let dirFD = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            close(dirFD)
        }
    }

    deinit { closeHandle() }

    private func sql(_ text: String) throws {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { throw Self.unavailable }
    }

    private func statement(_ text: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, text, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Self.unavailable }
        return stmt
    }

    /// A crash after committing the first retirement may have left no witness file.
    func workerWitness() throws -> UUID? {
        let stmt = try statement("SELECT id FROM receipts LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        let result = sqlite3_step(stmt)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
              let id = UUID(uuidString: String(cString: value)) else { throw Self.unavailable }
        return id
    }

    func lookup(_ key: String) throws -> Range<Int>? {
        let stmt = try statement("SELECT first, end FROM receipts WHERE id=?")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, key, -1, Self.transient) == SQLITE_OK else { throw Self.unavailable }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            let first = Int(sqlite3_column_int64(stmt, 0)), end = Int(sqlite3_column_int64(stmt, 1))
            guard first <= end else { throw Self.unavailable }
            return first..<end
        default: throw Self.unavailable
        }
    }

    /// A workspace write can lose a race after this transaction succeeds. Retrying
    /// the same archive is harmless; replacing an existing identity is not.
    func archive(_ rows: some Sequence<(String, Range<Int>)>) throws {
        let stmt = try statement("INSERT INTO receipts VALUES (?, ?, ?) ON CONFLICT(id) DO NOTHING")
        defer { sqlite3_finalize(stmt) }
        try sql("BEGIN IMMEDIATE")
        do {
            for (key, batch) in rows {
                guard sqlite3_reset(stmt) == SQLITE_OK,
                      sqlite3_bind_text(stmt, 1, key, -1, Self.transient) == SQLITE_OK,
                      sqlite3_bind_int64(stmt, 2, Int64(batch.lowerBound)) == SQLITE_OK,
                      sqlite3_bind_int64(stmt, 3, Int64(batch.upperBound)) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_DONE else { throw Self.unavailable }
                if sqlite3_changes(db) == 0, try lookup(key) != batch { throw Self.unavailable }
            }
            try sql("COMMIT")
        } catch {
            try? sql("ROLLBACK")
            throw error
        }
    }

    /// Prepared off the server queue from already committed state. Never archive
    /// a speculative new call: its numbers are committed atomically with the work.
    struct LeadLookup: Sendable {
        static let inlineLimit = 64
        let before: [String: Range<Int>]?
        let witness: String?
        let nextWitness: String?
        let prior: Range<Int>?

        init(_ lead: OrchestratorLead, owner: AgentID, call: String, directory: URL) throws {
            guard !call.isEmpty, call.utf8.count <= 1024 else { throw OrchestratorRefusal("Invalid dispatch receipt.") }
            before = lead.dispatchReceipts
            witness = lead.dispatchWitness
            func scoped(_ key: String) -> String {
                FleetHash(of: Data((owner.rawValue + key).utf8)).hex
            }
            let history = try DispatchHistory(in: directory, create: witness == nil)
            var highWater = 0
            if let witness {
                guard let batch = try history.lookup(scoped(witness)), OrchestratorLead.validBatch(batch) else {
                    throw DispatchHistory.unavailable
                }
                highWater = batch.upperBound
            }
            let inline = lead.dispatchReceipts ?? [:]
            if inline.count >= Self.inlineLimit {
                try history.archive(inline.lazy.map { (scoped($0.key), $0.value) })
                // Older builds reinserted archived replays into this tail. Never
                // let those keys lower the durable rollback fence.
                let newest = inline.max { $0.value.upperBound < $1.value.upperBound }
                nextWitness = (newest?.value.upperBound ?? 0) > highWater ? newest?.key : witness
            } else {
                nextWitness = witness
            }
            let key = OrchestratorLead.receiptKey(call)
            if let batch = try history.lookup(scoped(key)) {
                guard OrchestratorLead.validBatch(batch) else { throw DispatchHistory.unavailable }
                prior = batch
            } else {
                prior = nil
            }
        }

        func apply(to lead: inout OrchestratorLead) throws -> Range<Int>? {
            guard lead.dispatchReceipts == before, lead.dispatchWitness == witness else {
                throw OrchestratorRefusal("Dispatch history changed. Retry this call.")
            }
            if (before?.count ?? 0) >= Self.inlineLimit { lead.dispatchReceipts = [:] }
            lead.dispatchWitness = nextWitness
            // Pass the answer only to this call, never back into the persisted tail.
            return prior
        }
    }
}
