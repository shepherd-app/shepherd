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

    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var locations: [String: [URL]] = [:]
    private var helperOwners: [String: String] = [:]
    private var bytesReadStorage = 0

    /// Bytes read from session files so far: what an unchanged file avoids, and what an append costs.
    var bytesRead: Int { lock.withLock { bytesReadStorage } }

    /// What `url` holds now, parsed as `format`; nil when it cannot be read (and forgotten, location included).
    func parsedFile(at url: URL, format: ProjectUsageReader.Format = .pi) -> ProjectUsageReader.ParsedFile? {
        lock.withLock {
            guard let size = fileSize(url), let modified = modificationDate(url) else {
                forget(url)
                return nil
            }
            if let entry = entries[url], entry.format != format { entries[url] = nil }
            if let entry = entries[url], entry.size == size, entry.modified == modified {
                return .init(records: entry.records, helpers: entry.helpers)
            }
            if let entry = entries[url], size > entry.offset,
               let appended = appending(url, to: entry, size: size, modified: modified) {
                entries[url] = appended
                return .init(records: appended.records, helpers: appended.helpers)
            }
            guard let data = try? Data(contentsOf: url) else {
                forget(url)
                return nil
            }
            bytesReadStorage += data.count
            let records = ProjectUsageReader.records(data, format: format)
            let offset = data.lastIndex { $0 == 0x0A }.map { $0 + 1 } ?? 0
            let entry = Entry(size: data.count, modified: modified, offset: offset,
                              tailHash: Self.hash(Data(data.suffix(offset).suffix(Self.tailBytes))),
                              records: records, recordKeys: Set(records.map(\.key)),
                              helpers: format == .pi ? ProjectUsageReader.helpers(data) : [], format: format)
            entries[url] = entry
            return .init(records: entry.records, helpers: entry.helpers)
        }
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

    // MARK: Appends

    /// `entry` after the bytes past its offset, if the file grew by appending: the bytes just before the
    /// offset must still hash the same, and only complete lines are parsed (pi may be mid-write).
    private func appending(_ url: URL, to entry: Entry, size: Int, modified: Date) -> Entry? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let tailStart = entry.offset - min(entry.offset, Self.tailBytes)
        guard let tail = read(handle, from: tailStart, count: entry.offset - tailStart),
              Self.hash(tail) == entry.tailHash,
              let rest = readToEnd(handle, from: entry.offset) else { return nil }
        bytesReadStorage += tail.count + rest.count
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
        bytesReadStorage += slice.count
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
        entries[url] = nil
        locations = locations.filter { !$0.value.contains(url) }
    }

    private static func hash(_ data: Data) -> Int {
        var hasher = Hasher()
        hasher.combine(data)
        return hasher.finalize()
    }
}
