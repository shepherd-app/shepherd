import Foundation

/// The parsed contents of pi session files (`ProjectUsageReader.ParsedFile`s), kept between Project
/// usage reads. A usage read used to read and JSON-parse every file whole — 28 MB for one live Project,
/// on every refresh the pane makes — when pi only ever appends to them. An unchanged file is not read
/// at all; a grown one contributes only the lines past the last complete one, after checking the bytes
/// before that point are still the ones that were parsed (a rewritten file parses whole again).
/// `sessionFiles` locations are kept the same way, so a read does not list every session folder either.
final class ProjectUsageCache: @unchecked Sendable {
    private struct Entry {
        var size: Int
        var modified: Date
        /// Bytes consumed, through the last complete line.
        var offset: Int
        /// Hash of the bytes just before `offset`: an append must still start with them.
        var tailHash: Int
        var records: [ProjectUsageReader.Record]
        var recordKeys: Set<String>
        var helpers: [(id: String, name: String)]
        var format: ProjectUsageReader.Format
    }

    private static let tailBytes = 256
    /// Files read at once, across every caller: enough to divide a first read of gigabytes, while at least half the cores and
    /// the disk stay free for the agents and the app.
    static let defaultReaders = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

    private let readers: Int
    /// A file is read this much at a time, so reading it holds a chunk and its longest line, never the whole file.
    private let chunkBytes: Int
    /// Tests only: called as each file's bytes are about to be read.
    private let willRead: (@Sendable (URL) -> Void)?

    /// Guards everything below, and is signalled when a file is let go. Never held while a session file is read.
    private let lock = NSCondition()
    /// The files being checked or read now: one reader each, `readers` in all.
    private var busy: Set<URL> = []
    private var entries: [URL: Entry] = [:]
    private var locations: [String: [URL]] = [:]
    private var helperOwners: [String: String] = [:]
    private var bytesReadStorage = 0

    init(readers: Int = ProjectUsageCache.defaultReaders, chunkBytes: Int = 1 << 20, willRead: (@Sendable (URL) -> Void)? = nil) {
        self.readers = readers
        self.chunkBytes = chunkBytes
        self.willRead = willRead
    }

    /// Bytes read from session files so far: what an unchanged file avoids, and what an append costs.
    var bytesRead: Int { lock.withLock { bytesReadStorage } }

    /// `parsedFile` for every file of every group, `readers` at a time; the answers are in the order asked, whichever file was
    /// done first, since a call copied into several files counts for the first of them.
    func parsedFiles(_ groups: [[(url: URL, format: ProjectUsageReader.Format)]]) -> [[ProjectUsageReader.ParsedFile?]] {
        let files = groups.flatMap { $0 }
        var parsed = [ProjectUsageReader.ParsedFile?](repeating: nil, count: files.count)
        var next = 0
        let results = NSLock()
        DispatchQueue.concurrentPerform(iterations: min(readers, files.count)) { _ in
            while true {
                let index = results.withLock { defer { next += 1 }; return next }
                guard index < files.count else { return }
                let file = autoreleasepool { parsedFile(at: files[index].url, format: files[index].format) }
                results.withLock { parsed[index] = file }
            }
        }
        var rest = parsed[...]
        return groups.map { group in
            defer { rest = rest.dropFirst(group.count) }
            return Array(rest.prefix(group.count))
        }
    }

    /// What `url` holds now, parsed as `format`; nil when it cannot be read (and forgotten, location included). A second caller
    /// for a file being read waits for it, then finds it unchanged.
    func parsedFile(at url: URL, format: ProjectUsageReader.Format = .pi) -> ProjectUsageReader.ParsedFile? {
        lock.withLock {
            while busy.count >= readers || busy.contains(url) { lock.wait() }
            busy.insert(url)
        }
        defer {
            lock.withLock {
                busy.remove(url)
                lock.broadcast()
            }
        }
        guard let size = fileSize(url), let modified = modificationDate(url) else {
            forget(url)
            return nil
        }
        let kept = lock.withLock { entries[url] }.flatMap { $0.format == format ? $0 : nil }
        if let kept, kept.size == size, kept.modified == modified {
            return .init(records: kept.records, helpers: kept.helpers)
        }
        willRead?(url)
        var read: Entry?
        if let kept, size > kept.offset { read = appending(url, to: kept, size: size, modified: modified) }
        guard let entry = read ?? whole(url, modified: modified, format: format) else {
            forget(url)
            return nil
        }
        lock.withLock { entries[url] = entry }
        return .init(records: entry.records, helpers: entry.helpers)
    }

    /// Every file pi named for each of `ids` whose location is not known yet, listed once; known ones
    /// are answered from the cache. An id pi has written nothing for is not cached, so the next read
    /// looks again — and finds the file once pi writes it.
    func sessionFiles(ids: Set<String>, in root: URL) -> [String: [URL]] {
        lock.withLock {
            guard !ids.allSatisfy({ locations[$0] != nil }) else {
                return Dictionary(uniqueKeysWithValues: ids.map { ($0, locations[$0] ?? []) })
            }
            let manager = FileManager.default
            var found: [String: [URL]] = [:]
            for folder in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".jsonl") {
                    guard let underscore = name.firstIndex(of: "_") else { continue }
                    let id = String(name[name.index(after: underscore)...].dropLast(".jsonl".count))
                    if ids.contains(id) { found[id, default: []].append(folder.appendingPathComponent(name)) }
                }
            }
            for (id, urls) in found { locations[id] = urls }
            return found
        }
    }

    /// Every helper folder in `root` (`children/<id>`) whose `status.json` names the session that started it: that session, and the
    /// helper's own conversation (pi's `session.jsonl`, or another harness's `session.harness-transcript`). A folder's owner never
    /// changes, so each is read once; one not yet written is looked at again next time.
    func helperFiles(in root: URL) -> [(id: String, owner: String, file: URL, format: ProjectUsageReader.Format)] {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        return lock.withLock {
            names.compactMap { name -> (String, String, URL, ProjectUsageReader.Format)? in
                guard ProjectUsageReader.isHelperID(name) else { return nil }
                let folder = root.appendingPathComponent(name, isDirectory: true)
                if helperOwners[name] == nil {
                    guard let data = try? Data(contentsOf: folder.appendingPathComponent("status.json")),
                          let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let owner = status["owner"] as? String, !owner.isEmpty else { return nil }
                    helperOwners[name] = owner
                }
                guard let owner = helperOwners[name] else { return nil }
                let pi = folder.appendingPathComponent("session.jsonl")
                if manager.fileExists(atPath: pi.path) { return (name, owner, pi, .pi) }
                let transcript = folder.appendingPathComponent("session." + KestrelSessionFile.transcriptExtension)
                return manager.fileExists(atPath: transcript.path) ? (name, owner, transcript, .transcript) : nil
            }
        }
    }

    /// Muse Code's runtime logs under `root` (`<muse home>/sessions`): every `session.jsonl` at any depth.
    func museLogs(in root: URL) -> [URL] {
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        return walk.compactMap { $0 as? URL }.filter { $0.lastPathComponent == "session.jsonl" }
    }

    // MARK: Reading

    /// `url` from its first byte, a chunk's complete lines at a time and then a last line without a newline. Read, never mapped:
    /// a mapped file cut short by its writer would crash the host.
    private func whole(_ url: URL, modified: Date, format: ProjectUsageReader.Format) -> Entry? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var entry = Entry(size: 0, modified: modified, offset: 0, tailHash: 0, records: [], recordKeys: [], helpers: [], format: format)
        var pending = Data(), tail = Data(), known = Set<String>()
        func add(_ lines: Data) {
            entry.records += ProjectUsageReader.records(lines, format: format)
            guard format == .pi else { return }
            for helper in ProjectUsageReader.helpers(lines) where known.insert(helper.id).inserted { entry.helpers.append(helper) }
        }
        /// False at the end of the file.
        func readChunk() throws -> Bool {
            guard let chunk = try handle.read(upToCount: chunkBytes), !chunk.isEmpty else { return false }
            entry.size += chunk.count
            guard let newline = chunk.lastIndex(of: 0x0A) else {
                pending.append(chunk)
                return true
            }
            let next = chunk.index(after: newline)
            pending.append(chunk[..<next])
            add(pending)
            entry.offset += pending.count
            tail = Data((tail + pending.suffix(Self.tailBytes)).suffix(Self.tailBytes))
            pending = Data(chunk[next...])
            return true
        }
        do { while try autoreleasepool(invoking: readChunk) {} } catch { return nil }
        add(pending)
        entry.recordKeys = Set(entry.records.map(\.key))
        entry.tailHash = Self.hash(tail)
        count(entry.size)
        return entry
    }

    private func count(_ bytes: Int) { lock.withLock { bytesReadStorage += bytes } }

    /// `entry` after the bytes past its offset, if the file grew by appending: the bytes just before the
    /// offset must still hash the same, and only complete lines are parsed (pi may be mid-write).
    private func appending(_ url: URL, to entry: Entry, size: Int, modified: Date) -> Entry? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let tailStart = entry.offset - min(entry.offset, Self.tailBytes)
        guard let tail = read(handle, from: tailStart, count: entry.offset - tailStart),
              Self.hash(tail) == entry.tailHash,
              let rest = readToEnd(handle, from: entry.offset) else { return nil }
        count(tail.count + rest.count)
        var next = entry
        next.size = size
        next.modified = modified
        guard let newline = rest.lastIndex(where: { $0 == 0x0A }) else { return next }
        let complete = Data(rest[..<rest.index(after: newline)])
        for record in ProjectUsageReader.records(complete, format: entry.format) where !next.recordKeys.contains(record.key) {
            next.recordKeys.insert(record.key)
            next.records.append(record)
        }
        var known = Set(next.helpers.map(\.id))
        for helper in (entry.format == .pi ? ProjectUsageReader.helpers(complete) : []) where !known.contains(helper.id) {
            known.insert(helper.id)
            next.helpers.append(helper)
        }
        next.offset += complete.count
        guard let slice = read(handle, from: next.offset - min(next.offset, Self.tailBytes),
                                 count: min(next.offset, Self.tailBytes)) else { return next }
        count(slice.count)
        next.tailHash = Self.hash(slice)
        return next
    }

    private func read(_ handle: FileHandle, from offset: Int, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        try? handle.seek(toOffset: UInt64(offset))
        return try? handle.read(upToCount: count)
    }

    private func readToEnd(_ handle: FileHandle, from offset: Int) -> Data? {
        try? handle.seek(toOffset: UInt64(offset))
        return try? handle.readToEnd()
    }

    private func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func forget(_ url: URL) {
        lock.withLock {
            entries[url] = nil
            locations = locations.filter { !$0.value.contains(url) }
        }
    }

    private static func hash(_ data: Data) -> Int {
        var hasher = Hasher()
        hasher.combine(data)
        return hasher.finalize()
    }
}
