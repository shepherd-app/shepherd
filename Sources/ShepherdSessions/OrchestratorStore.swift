import Foundation
import SQLite3
import ShepherdCore

enum OrchestratorStoreError: Error, Equatable {
    /// The stored revision is not the one the caller decided against. Nothing was written.
    case revisionConflict(current: Int)
    /// The directory or database is not an owner-private regular file/directory.
    case unavailable
    /// The database was written by a newer version.
    case unsupportedVersion
    /// A value exceeds what one record may hold. Nothing was written.
    case tooLarge
    /// An entry with this ID already exists in the team. Nothing was written.
    case duplicateEntry
    /// The paging cursor does not name an entry of this team.
    case unknownCursor
    /// A stored row could not be read back. Details are withheld; they may contain private content.
    case corrupt
    case storage
}

/// Owner-local durable store for Orchestrator teams: one row of opaque hot state per team plus an
/// append-only entry log. A synchronous primitive; the caller's serial database queue is the only
/// thing that may call it. Every write is one transaction, so a revision never advances without its
/// entries and entries never appear without their revision.
final class OrchestratorStore {
    static let fileName = "orchestrators.sqlite"
    static let schemaVersion: Int32 = 1
    static let maxStateBytes = 8 * 1024 * 1024
    static let maxEntryBytes = 1024 * 1024
    static let maxPage = 200
    static let maxPageBytes = 1024 * 1024
    static let maxRecall = 50
    static let maxTerms = 8
    static let maxTermLength = 200
    static let maxTeams = 10_000

    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `directory` is the protected `orchestrators/` namespace. It is created when absent; a symlink,
    /// another user's directory or a shared/linked database file is refused rather than followed or repaired.
    init(directory: URL) throws {
        let fm = FileManager.default
        let path = directory.path
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw OrchestratorStoreError.unavailable }
            try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw OrchestratorStoreError.unavailable }
            guard lstat(path, &info) == 0 else { throw OrchestratorStoreError.unavailable }
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid() else { throw OrchestratorStoreError.unavailable }
        if info.st_mode & 0o077 != 0 { guard chmod(path, 0o700) == 0 else { throw OrchestratorStoreError.unavailable } }
        // Foundation may shorten /private/var back to /var; SQLite NOFOLLOW needs the canonical parent.
        guard let resolved = realpath(path, nil) else { throw OrchestratorStoreError.unavailable }
        defer { free(resolved) }
        let file = String(cString: resolved) + "/" + Self.fileName
        let fd = open(file, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OrchestratorStoreError.unavailable }
        var fileInfo = stat()
        let regular = fstat(fd, &fileInfo) == 0 && (fileInfo.st_mode & S_IFMT) == S_IFREG
        close(fd)
        guard regular, fileInfo.st_uid == geteuid(), fileInfo.st_nlink == 1, fileInfo.st_mode & 0o077 == 0 else {
            throw OrchestratorStoreError.unavailable
        }
        guard sqlite3_open_v2(file, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil
            throw OrchestratorStoreError.unavailable
        }
        sqlite3_busy_timeout(db, 500)
        do {
            try exec("PRAGMA synchronous=FULL; PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON; PRAGMA temp_store=MEMORY; PRAGMA cache_size=-512;")
            let version = try singleInt("PRAGMA user_version") ?? 0
            guard version <= Int(Self.schemaVersion) else { throw OrchestratorStoreError.unsupportedVersion }
            try exec("""
                CREATE TABLE IF NOT EXISTS teams (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, revision INTEGER NOT NULL,
                    working INTEGER NOT NULL, stopped INTEGER NOT NULL, updatedAt REAL NOT NULL,
                    state BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS entries (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    team TEXT NOT NULL, id TEXT NOT NULL, kind TEXT NOT NULL, text TEXT NOT NULL,
                    assignment TEXT, attempt TEXT, date REAL NOT NULL,
                    UNIQUE(team,id));
                CREATE INDEX IF NOT EXISTS entries_team ON entries(team,sequence);
                CREATE INDEX IF NOT EXISTS entries_kind ON entries(team,kind,sequence);
                CREATE INDEX IF NOT EXISTS entries_assignment ON entries(team,assignment,sequence) WHERE assignment IS NOT NULL;
                PRAGMA user_version=\(Self.schemaVersion);
                """)
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
    }
    deinit { sqlite3_close(db) }

    // MARK: Teams

    /// Newest first. Summaries are small and bounded; the state blobs are not read.
    func list() throws -> [OrchestratorSummary] {
        var output: [OrchestratorSummary] = []
        try query("SELECT id,name,revision,working,stopped,updatedAt FROM teams ORDER BY updatedAt DESC,id LIMIT \(Self.maxTeams)", []) { stmt in
            output.append(OrchestratorSummary(
                id: .init(rawValue: text(stmt, 0)), name: text(stmt, 1), revision: Int(sqlite3_column_int64(stmt, 2)),
                working: Int(sqlite3_column_int64(stmt, 3)), stopped: sqlite3_column_int64(stmt, 4) != 0,
                updatedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 5))))
        }
        return output
    }

    /// The caller's opaque hot state for one team, or nil when the team was never saved.
    func load(_ id: OrchestratorID) throws -> Data? {
        var state: Data?
        try query("SELECT state FROM teams WHERE id=?", [.text(id.rawValue)]) { stmt in state = blob(stmt, 0) }
        return state
    }

    /// Commits `state`, the summary and `entries` together, if the stored revision is `expectedRevision`
    /// (0 means the team does not exist). The stored revision becomes `expectedRevision + 1`; the
    /// summary's own revision field is not trusted.
    func save(summary: OrchestratorSummary, expectedRevision: Int, state: Data, entries: [OrchestratorEntry]) throws {
        guard expectedRevision >= 0, state.count <= Self.maxStateBytes,
              entries.allSatisfy({ $0.text.utf8.count <= Self.maxEntryBytes }) else { throw OrchestratorStoreError.tooLarge }
        let id = summary.id.rawValue
        try exec("BEGIN IMMEDIATE")
        do {
            var current = 0
            try query("SELECT revision FROM teams WHERE id=?", [.text(id)]) { current = Int(sqlite3_column_int64($0, 0)) }
            guard current == expectedRevision else { throw OrchestratorStoreError.revisionConflict(current: current) }
            if expectedRevision == 0 {
                guard (try singleInt("SELECT COUNT(*) FROM teams") ?? 0) < Self.maxTeams else { throw OrchestratorStoreError.tooLarge }
            }
            try run("""
                INSERT INTO teams(id,name,revision,working,stopped,updatedAt,state) VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name,revision=excluded.revision,working=excluded.working,
                    stopped=excluded.stopped,updatedAt=excluded.updatedAt,state=excluded.state
                """, [.text(id), .text(summary.name), .int(Int64(expectedRevision + 1)), .int(Int64(summary.working)),
                      .int(summary.stopped ? 1 : 0), .double(summary.updatedAt.timeIntervalSinceReferenceDate), .blob(state)])
            for entry in entries {
                try run("INSERT INTO entries(team,id,kind,text,assignment,attempt,date) VALUES(?,?,?,?,?,?,?)",
                        [.text(id), .text(entry.id.uuidString), .text(entry.kind.rawValue), .text(entry.text),
                         entry.assignmentID.map { .text($0.rawValue) } ?? .null,
                         entry.attemptID.map { .text($0.rawValue) } ?? .null,
                         .double(entry.date.timeIntervalSinceReferenceDate)])
            }
            try exec("COMMIT")
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    // MARK: Entries

    /// One bounded page, oldest first. With no `before` it is the newest page; `before` is the first entry of the
    /// page after it, as returned. The returned cursor is nil when nothing older remains.
    /// With no assignment: the main conversation, everything except instructions and engineer messages
    /// (progress and evidence stay). With an assignment: everything linked to it.
    func history(_ id: OrchestratorID, assignmentID: AssignmentID?, before: UUID?, limit: Int, conversationOnly: Bool = false, reviewAttempt: AttemptID? = nil) throws -> (entries: [OrchestratorEntry], before: UUID?) {
        let limit = min(max(limit, 1), Self.maxPage)
        var values: [Value] = [.text(id.rawValue)]
        var filter = ""
        if let assignmentID {
            filter += " AND assignment=?"; values.append(.text(assignmentID.rawValue))
            if let reviewAttempt {
                filter += " AND attempt=? AND kind IN ('engineer','evidence','failure')"
                values.append(.text(reviewAttempt.rawValue))
            }
        } else {
            filter += " AND kind NOT IN ('instruction','engineer')"
            if conversationOnly { filter += " AND kind NOT IN ('file','usage')" }
        }
        if let before {
            var sequence: Int64?
            try query("SELECT sequence FROM entries WHERE team=? AND id=?", [.text(id.rawValue), .text(before.uuidString)]) { sequence = sqlite3_column_int64($0, 0) }
            guard let sequence else { throw OrchestratorStoreError.unknownCursor }
            filter += " AND sequence<?"; values.append(.int(sequence))
        }
        var newestFirst: [OrchestratorEntry] = []
        var bytes = 0, more = false
        try query("SELECT id,kind,text,assignment,attempt,date FROM entries WHERE team=?\(filter) ORDER BY sequence DESC LIMIT \(limit + 1)", values) { stmt in
            if more { return }
            if newestFirst.count >= limit { more = true; return }
            let size = Int(sqlite3_column_bytes(stmt, 2))
            // The page stays small even when entries are large; the first one always fits.
            if !newestFirst.isEmpty, bytes + size > Self.maxPageBytes { more = true; return }
            bytes += size
            newestFirst.append(try entry(stmt))
        }
        let page = Array(newestFirst.reversed())
        return (page, more ? page.first?.id : nil)
    }

    /// A small projection for the inspector, independent of transcript pagination.
    func activity(_ id: OrchestratorID) throws -> [OrchestratorEntry] {
        var recent: [OrchestratorEntry] = []
        for kind in ["file", "usage"] {
            try query("SELECT id,kind,text,assignment,attempt,date FROM entries WHERE team=? AND kind=? ORDER BY sequence DESC LIMIT 50",
                      [.text(id.rawValue), .text(kind)]) { stmt in
                recent.append(try entry(stmt))
            }
        }
        return recent
    }

    /// Entries of this team only whose text contains every term of `query` (case-insensitive), newest first.
    func recall(_ id: OrchestratorID, query text: String, limit: Int) throws -> [OrchestratorEntry] {
        let terms = text.split(whereSeparator: \.isWhitespace).prefix(Self.maxTerms).map { String($0.prefix(Self.maxTermLength)) }
        guard !terms.isEmpty else { return [] }
        let limit = min(max(limit, 1), Self.maxRecall)
        var values: [Value] = [.text(id.rawValue)]
        var filter = ""
        for term in terms {
            let escaped = term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
            filter += " AND text LIKE ? ESCAPE '\\'"; values.append(.text("%" + escaped + "%"))
        }
        var output: [OrchestratorEntry] = [], bytes = 0
        try query("SELECT id,kind,text,assignment,attempt,date FROM entries WHERE team=?\(filter) ORDER BY sequence DESC LIMIT \(limit)", values) { stmt in
            let size = Int(sqlite3_column_bytes(stmt, 2))
            if !output.isEmpty, bytes + size > Self.maxPageBytes { return }
            bytes += size
            output.append(try entry(stmt))
        }
        return output
    }

    // MARK: SQLite

    private enum Value { case text(String), blob(Data), int(Int64), double(Double), null }

    private func entry(_ stmt: OpaquePointer) throws -> OrchestratorEntry {
        guard let id = UUID(uuidString: text(stmt, 0)), let kind = OrchestratorEntry.Kind(rawValue: text(stmt, 1)) else {
            throw OrchestratorStoreError.corrupt
        }
        func optional(_ column: Int32) -> String? { sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : text(stmt, column) }
        return OrchestratorEntry(id: id, kind: kind, text: text(stmt, 2),
                                 assignmentID: optional(3).map { .init(rawValue: $0) },
                                 attemptID: optional(4).map { .init(rawValue: $0) },
                                 date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 5)))
    }
    private func text(_ stmt: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(stmt, column) else { return "" }
        let count = Int(sqlite3_column_bytes(stmt, column))
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }
    private func blob(_ stmt: OpaquePointer, _ column: Int32) -> Data {
        guard let pointer = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw OrchestratorStoreError.storage }
    }
    private func singleInt(_ sql: String) throws -> Int? {
        var value: Int?
        try query(sql, []) { value = Int(sqlite3_column_int64($0, 0)) }
        return value
    }
    private func run(_ sql: String, _ values: [Value]) throws {
        try prepared(sql, values) { stmt in
            let status = sqlite3_step(stmt)
            guard status == SQLITE_DONE else {
                let code = sqlite3_extended_errcode(db)
                // SQLITE_CONSTRAINT_UNIQUE / _PRIMARYKEY are not imported into Swift.
                throw code == SQLITE_CONSTRAINT | (8 << 8) || code == SQLITE_CONSTRAINT | (6 << 8)
                    ? OrchestratorStoreError.duplicateEntry : OrchestratorStoreError.storage
            }
        }
    }
    /// Calls `row` for each result row. A row closure returning early still lets the statement finish.
    private func query(_ sql: String, _ values: [Value], row: (OpaquePointer) throws -> Void) throws {
        try prepared(sql, values) { stmt in
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { return }
                guard status == SQLITE_ROW else { throw OrchestratorStoreError.storage }
                try row(stmt)
            }
        }
    }
    private func prepared(_ sql: String, _ values: [Value], body: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw OrchestratorStoreError.storage }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let status: Int32
            switch value {
            case .text(let string):
                // Explicit length: an embedded NUL must not silently shorten stored text.
                var copy = string
                status = copy.withUTF8 { $0.isEmpty ? sqlite3_bind_text(stmt, position, "", 0, Self.transient)
                    : sqlite3_bind_text(stmt, position, UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), Int32($0.count), Self.transient) }
            case .blob(let data):
                status = data.isEmpty ? sqlite3_bind_zeroblob(stmt, position, 0) : data.withUnsafeBytes {
                    sqlite3_bind_blob(stmt, position, $0.baseAddress, Int32($0.count), Self.transient)
                }
            case .int(let number): status = sqlite3_bind_int64(stmt, position, number)
            case .double(let number): status = sqlite3_bind_double(stmt, position, number)
            case .null: status = sqlite3_bind_null(stmt, position)
            }
            guard status == SQLITE_OK else { throw OrchestratorStoreError.storage }
        }
        try body(stmt)
    }
}
