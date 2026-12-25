import Foundation
import ShepherdCore
import ShepherdRemote

/// A Goal loop's own files, under `<support>/loops/<automation id>/`:
///
/// - `cycles.json`: its newest `cycleLimit` cycles.
/// - `journal.jsonl`: append-only; the newest `journalLimit` entries plus every lesson and pinned entry.
/// - `readings.jsonl`: append-only metric readings; after `readingDetail` they keep one a day.
/// - `inbox/`: signal files for the next Suggest; the newest `inboxLimit`, `inboxBytes` in all, for `inboxLifetime`.
///
/// and the host's `<support>/loops/digests.json` (the last `digestDays` days).
///
/// Damage follows `AutomationRunLog`: only a missing file means nothing saved. A `cycles.json` that
/// can't be read is never rewritten: the loop reports it (`problem`) and every cycle change is refused
/// until a re-read is clean. A journal or readings line that can't be read is skipped and reported,
/// and the file is only ever appended to while one is there (no pin, delete or compaction rewrites it).
/// Digests are rebuilt from the journal, so a damaged digests file is simply replaced.
///
/// An automation's id is whatever a client or a saved state says, so one that can't name a folder (`isFolderID`) has no files:
/// nothing is read, written or removed for it.
///
/// Confined to the server queue; full-file writes go to disk off it, in order (`writes`).
final class LoopStore: @unchecked Sendable {
    static let cycleLimit = 50
    static let journalLimit = 500
    /// Entries past `journalLimit` before the journal is compacted, so it isn't rewritten on every append.
    static let journalSlack = 100
    static let readingDetail: TimeInterval = 30 * 24 * 3600
    static let inboxLimit = 10
    static let inboxBytes = 64 * 1024
    static let inboxLifetime: TimeInterval = 14 * 24 * 3600
    static let digestDays = 14

    /// A change refused because a file can't be read; the description says which and how to fix it.
    struct Damaged: Error, CustomStringConvertible, Equatable {
        let description: String
    }

    /// A signal file in a loop's inbox.
    struct Signal: Equatable {
        var name: String
        var text: String
        var at: Date
    }

    private struct CyclesFile: Codable {
        var version = 1
        var cycles: [LoopCycle]

        init(cycles: [LoopCycle]) { self.cycles = cycles }

        /// Every file this store wrote has `cycles`, so an object without it is some other file.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.contains(.version) ? c.decode(Int.self, forKey: .version) : 1
            cycles = try c.decode([LoopCycle].self, forKey: .cycles)
        }
    }

    private struct DigestsFile: Codable {
        var version = 1
        var digests: [LoopDigest]
    }

    /// One loop as read from disk.
    private struct Loop {
        var cycles: [LoopCycle] = []
        var cyclesDamage: AutomationFileDamage?
        /// `cycles` came from the disk once; after that memory leads it.
        var cyclesRead = false
        var journal: [LoopJournalEntry] = []
        var journalSkipped = 0
        var readings: [LoopReading] = []
        var readingsSkipped = 0
        /// The local day readings were last thinned, so it happens at most once a day.
        var readingsThinned: String?
    }

    /// `<support>/loops`.
    let directory: URL
    let writes = DispatchQueue(label: "shepherd.loops", qos: .utility)
    private let now: () -> Date
    private let calendar: Calendar
    private var loops: [AutomationID: Loop] = [:]
    /// The digests file as last read or written; nil until read.
    private var digests: [LoopDigest]?
    /// Damage the queued writer found in `cycles.json` before it would have replaced it (guarded by `lock`).
    private var writerDamage: [AutomationID: AutomationFileDamage] = [:]
    /// Writes of each loop's `cycles.json` queued and not yet done (guarded by `lock`). While one is, the file is the writer's: a
    /// read then races its replacement (it can find the file missing, then there), and memory is ahead of it anyway.
    private var cyclesWrites: [AutomationID: Int] = [:]
    private let lock = NSLock()
    /// After a change to a loop (and the cycle that changed, when one did), on the server queue.
    var changed: (AutomationID, UUID?) -> Void = { _, _ in }

    init(directory: URL, now: @escaping () -> Date = Date.init, calendar: Calendar = .current) {
        self.directory = directory
        self.now = now
        self.calendar = calendar
    }

    /// Startup rereads under workspace ownership: forget what was read before.
    func reload() {
        loops = [:]
        digests = nil
        lock.withLock { writerDamage = [:] }
    }

    /// Waits for queued writes (tests, shutdown).
    func flush() {
        writes.sync {}
    }

    /// Whether `id` can name a loop's own folder: a plain name, and not the digests file's.
    static func isFolderID(_ id: AutomationID) -> Bool {
        SkillsStore.isName(id.rawValue) && id.rawValue.folding(options: .caseInsensitive, locale: nil) != digestsName
    }

    /// Whether two ids name one folder: the disk ignores case.
    static func sharesFolder(_ a: AutomationID, _ b: AutomationID) -> Bool {
        a.rawValue.compare(b.rawValue, options: .caseInsensitive) == .orderedSame
    }

    private static let digestsName = "digests.json"
    private static let unnamed = "The loop's id can't name a folder, so Shepherd keeps no files for it."

    private func folder(_ id: AutomationID) -> URL? {
        Self.isFolderID(id) ? directory.appendingPathComponent(id.rawValue, isDirectory: true) : nil
    }

    private func file(_ id: AutomationID, _ name: String) -> URL? {
        folder(id)?.appendingPathComponent(name)
    }

    // MARK: Problems

    /// Why part of this loop's files can't be read, in words to show a person; nil when all read.
    func problem(_ id: AutomationID) -> String? {
        guard Self.isFolderID(id) else { return Self.unnamed }
        var loop = load(id)
        _ = refreshCycles(id, &loop)
        loops[id] = loop
        var parts: [String] = []
        if let damage = loop.cyclesDamage {
            parts.append("\(damage). Shepherd left the file as it is, so the loop starts no cycle and records none until it reads cleanly. "
                + "Fix the JSON, restore a backup, or move the file aside to start with no cycles; Shepherd checks again on its own.")
        }
        for (count, name) in [(loop.journalSkipped, "journal"), (loop.readingsSkipped, "readings")] where count > 0 {
            parts.append("\(count) line\(count == 1 ? "" : "s") of the loop's \(name) (\(file(id, "\(name).jsonl")?.path ?? name)) couldn't be read and "
                + "\(count == 1 ? "was" : "were") skipped; Shepherd leaves the file as it is and only adds to it.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: Cycles

    /// Its cycles, oldest first. Throws while `cycles.json` can't be read.
    func cycles(_ id: AutomationID) throws(Damaged) -> [LoopCycle] {
        var loop = load(id)
        let ok = refreshCycles(id, &loop)
        loops[id] = loop
        guard ok else { throw Damaged(description: problem(id) ?? "The loop's cycles can't be read.") }
        return loop.cycles
    }

    func cycle(_ id: AutomationID, cycleID: UUID) throws(Damaged) -> LoopCycle? {
        try cycles(id).first { $0.id == cycleID }
    }

    /// Adds or replaces `cycle` (by id), keeping the newest `cycleLimit`. Re-reads the file first:
    /// a file that went bad while the host ran is refused, never written over.
    func saveCycle(_ id: AutomationID, _ cycle: LoopCycle) throws(Damaged) {
        guard Self.isFolderID(id) else { throw Damaged(description: Self.unnamed) }
        var loop = load(id)
        guard refreshCycles(id, &loop, reading: true) else {
            loops[id] = loop
            throw Damaged(description: problem(id) ?? "The loop's cycles can't be read.")
        }
        if let index = loop.cycles.firstIndex(where: { $0.id == cycle.id }) {
            loop.cycles[index] = cycle
        } else {
            loop.cycles.append(cycle)
        }
        loop.cycles.sort { ($0.number, $0.startedAt) < ($1.number, $1.startedAt) }
        if loop.cycles.count > Self.cycleLimit { loop.cycles.removeFirst(loop.cycles.count - Self.cycleLimit) }
        loops[id] = loop
        writeCycles(id, loop.cycles)
        changed(id, cycle.id)
    }

    /// Whether `cycles.json` reads. While damaged (or when `reading`) it reads the file again, and
    /// recovers once it is clean. Damage the writer found is taken over first.
    private func refreshCycles(_ id: AutomationID, _ loop: inout Loop, reading: Bool = false) -> Bool {
        if let seen = lock.withLock({ writerDamage.removeValue(forKey: id) }) { loop.cyclesDamage = seen }
        // A save checks the file for damage, except while this store's own write of it is on its way: the writer checks it then,
        // before it replaces it (`writerDamage`).
        guard loop.cyclesDamage != nil || (reading && lock.withLock({ cyclesWrites[id, default: 0] == 0 })) else { return true }
        guard let url = file(id, "cycles.json") else { return true }
        switch PersistedFile<CyclesFile>.load(from: url) {
        case .loaded(let file):
            // Healthy, memory is ahead of the disk (a write may not have landed): the read only checks for damage.
            guard loop.cyclesDamage != nil || !loop.cyclesRead else { return true }
            if loop.cyclesDamage != nil { ShepherdLog.info("Loop cycles recovered: \(url.path)") }
            loop.cycles = file.cycles
            loop.cyclesDamage = nil
        case .missing:
            // Moved aside: start with what was last read cleanly (nothing, if it was bad from the start).
            if loop.cyclesDamage != nil {
                loop.cyclesDamage = nil
                writeCycles(id, loop.cycles)
            }
        case .damaged(let original, let error):
            let damage = AutomationFileDamage("loop cycles", at: url, original: original, error: error)
            if loop.cyclesDamage != damage { ShepherdLog.error("Loop cycles unreadable and left untouched: \(damage)") }
            loop.cyclesDamage = damage
            return false
        }
        return true
    }

    private func writeCycles(_ id: AutomationID, _ cycles: [LoopCycle]) {
        guard let folder = folder(id) else { return }
        let url = folder.appendingPathComponent("cycles.json")
        lock.withLock { cyclesWrites[id, default: 0] += 1 }
        writes.async { [self] in
            defer { lock.withLock { cyclesWrites[id, default: 1] -= 1; if cyclesWrites[id] == 0 { cyclesWrites[id] = nil } } }
            // The file can go bad after the change was accepted; the store learns of it instead of overwriting it.
            if case .damaged(let original, let error) = PersistedFile<CyclesFile>.load(from: url) {
                ShepherdLog.warning("loop cycles not saved: the file is unreadable and was not rewritten")
                let damage = AutomationFileDamage("loop cycles", at: url, original: original, error: error)
                lock.withLock { writerDamage[id] = damage }
                return
            }
            Self.write(CyclesFile(cycles: cycles), to: url, in: folder)
        }
    }

    // MARK: Journal

    /// A page of the journal, newest first, of `kind` when one is named: the entries after the
    /// cursor, the last one a page already gave (`beforeID`), so entries written in the same
    /// instant are never skipped. A cursor whose entry is gone (deleted, or retention dropped it),
    /// or a time without an id (an older client), pages by the time: entries before `before`.
    func journal(_ id: AutomationID, before: Double? = nil, beforeID: UUID? = nil, limit: Int,
                 kind: LoopJournalEntry.Kind? = nil) -> LoopJournalPage {
        let loop = load(id)
        let newestFirst = Array(loop.journal.reversed())
        let older: [LoopJournalEntry] = if let beforeID, let index = newestFirst.firstIndex(where: { $0.id == beforeID }) {
            Array(newestFirst[(index + 1)...])
        } else {
            newestFirst.filter { entry in before.map { entry.at < $0 } ?? true }
        }
        let matching = older.filter { entry in kind.map { entry.kind == $0 } ?? true }
        let limit = max(1, min(limit, 200))
        return LoopJournalPage(entries: Array(matching.prefix(limit)), hasMore: matching.count > limit,
                               problem: loop.journalSkipped > 0 ? problem(id) : nil)
    }

    /// Adds an entry. Past `journalLimit` (and its slack) the journal keeps the newest entries plus
    /// every lesson and pinned entry, unless a line can't be read: then it only grows.
    func append(_ id: AutomationID, _ entry: LoopJournalEntry) {
        guard let folder = folder(id) else { return }
        let url = folder.appendingPathComponent("journal.jsonl")
        var loop = load(id)
        loop.journal.append(entry)
        if loop.journal.count > Self.journalLimit + Self.journalSlack, loop.journalSkipped == 0 {
            loop.journal = Self.retained(loop.journal)
            loops[id] = loop
            rewriteLines(loop.journal, to: url, in: folder)
        } else {
            loops[id] = loop
            appendLine(entry, to: url, in: folder)
        }
        changed(id, nil)
    }

    /// The newest `journalLimit` entries, plus every lesson and pinned entry, in order.
    static func retained(_ journal: [LoopJournalEntry]) -> [LoopJournalEntry] {
        let kept = journal.filter { $0.kind == .lesson || $0.pinned }
        let room = max(0, journalLimit - kept.count)
        let newest = Set(journal.filter { $0.kind != .lesson && !$0.pinned }.suffix(room).map(\.id))
        return journal.filter { $0.kind == .lesson || $0.pinned || newest.contains($0.id) }
    }

    /// Pins or unpins an entry; false when there is no such entry.
    func setPinned(_ id: AutomationID, entryID: UUID, pinned: Bool) throws(Damaged) -> Bool {
        try rewriteJournal(id) { journal in
            guard let index = journal.firstIndex(where: { $0.id == entryID }) else { return false }
            guard journal[index].pinned != pinned else { return true }
            journal[index].pinned = pinned
            return true
        }
    }

    /// Removes an entry; false when there is no such entry.
    func deleteEntry(_ id: AutomationID, entryID: UUID) throws(Damaged) -> Bool {
        try rewriteJournal(id) { journal in
            guard let index = journal.firstIndex(where: { $0.id == entryID }) else { return false }
            journal.remove(at: index)
            return true
        }
    }

    private func rewriteJournal(_ id: AutomationID, _ change: (inout [LoopJournalEntry]) -> Bool) throws(Damaged) -> Bool {
        var loop = load(id)
        // A rewrite would drop the lines that can't be read.
        guard loop.journalSkipped == 0 else { throw Damaged(description: problem(id) ?? "The loop's journal can't be read.") }
        let before = loop.journal
        guard change(&loop.journal) else { return false }
        guard loop.journal != before, let folder = folder(id) else { return true }
        loops[id] = loop
        rewriteLines(loop.journal, to: folder.appendingPathComponent("journal.jsonl"), in: folder)
        changed(id, nil)
        return true
    }

    // MARK: Readings

    /// Readings at or after `since` (all kept when nil), oldest first.
    func readings(_ id: AutomationID, since: Double? = nil) -> [LoopReading] {
        let readings = load(id).readings
        guard let since else { return readings }
        return readings.filter { $0.at >= since }
    }

    /// Adds a reading. Once a day, readings older than `readingDetail` are thinned to one a day
    /// (the last of each), unless a line can't be read: then the file only grows.
    func appendReading(_ id: AutomationID, _ reading: LoopReading) {
        guard let folder = folder(id) else { return }
        let url = folder.appendingPathComponent("readings.jsonl")
        var loop = load(id)
        loop.readings.append(reading)
        let today = Self.day(now(), calendar: calendar)
        if loop.readingsThinned != today, loop.readingsSkipped == 0 {
            loop.readingsThinned = today
            let thinned = Self.thinned(loop.readings, now: now(), calendar: calendar)
            if thinned.count != loop.readings.count {
                loop.readings = thinned
                loops[id] = loop
                rewriteLines(thinned, to: url, in: folder)
                changed(id, nil)
                return
            }
        }
        loops[id] = loop
        appendLine(reading, to: url, in: folder)
        changed(id, nil)
    }

    /// Readings older than `readingDetail` kept one a day (the day's last), newer ones all.
    static func thinned(_ readings: [LoopReading], now: Date, calendar: Calendar) -> [LoopReading] {
        let cutoff = now.timeIntervalSince1970 - readingDetail
        var lastOfDay: [String: Int] = [:]
        for (index, reading) in readings.enumerated() where reading.at < cutoff {
            lastOfDay[day(Date(timeIntervalSince1970: reading.at), calendar: calendar)] = index
        }
        let keep = Set(lastOfDay.values)
        return readings.enumerated().filter { $0.element.at >= cutoff || keep.contains($0.offset) }.map(\.element)
    }

    // MARK: Inbox

    /// Saves a signal for the next Suggest, cut to `inboxBytes`. Returns its file.
    @discardableResult
    func addSignal(_ id: AutomationID, name: String, text: String) throws -> URL {
        guard let inbox = folder(id)?.appendingPathComponent("inbox", isDirectory: true) else { throw Damaged(description: Self.unnamed) }
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let slug = String(name.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" })
            .split(separator: "-").joined(separator: "-").prefix(40)
        let url = inbox.appendingPathComponent("\(Int(now().timeIntervalSince1970 * 1000))-\(slug.isEmpty ? "signal" : String(slug)).txt")
        var cut = Substring(text)
        while cut.utf8.count > Self.inboxBytes { cut = cut.dropLast(max(1, (cut.utf8.count - Self.inboxBytes) / 4)) }
        try Data(cut.utf8).write(to: url, options: .atomic)
        changed(id, nil)
        return url
    }

    /// The newest signals (at most `inboxLimit`, `inboxBytes` in all), newest first. Removes
    /// files older than `inboxLifetime`.
    func inbox(_ id: AutomationID) -> [Signal] {
        guard let inbox = folder(id)?.appendingPathComponent("inbox", isDirectory: true) else { return [] }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return [] }
        var files: [(url: URL, at: Date)] = []
        for name in names where !name.hasPrefix(".") {
            let url = inbox.appendingPathComponent(name)
            guard let at = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { continue }
            if now().timeIntervalSince(at) > Self.inboxLifetime {
                try? fm.removeItem(at: url)
            } else {
                files.append((url, at))
            }
        }
        var signals: [Signal] = []
        var bytes = 0
        for file in files.sorted(by: { ($0.at, $0.url.lastPathComponent) > ($1.at, $1.url.lastPathComponent) }).prefix(Self.inboxLimit) {
            guard let data = try? Data(contentsOf: file.url), bytes + data.count <= Self.inboxBytes else { continue }
            bytes += data.count
            signals.append(Signal(name: file.url.lastPathComponent, text: String(decoding: data, as: UTF8.self), at: file.at))
        }
        return signals
    }

    // MARK: Digests

    /// The digest for `day` ("2026-12-07"), the latest when nil.
    func digest(day: String? = nil) -> LoopDigest? {
        let digests = loadDigests()
        guard let day else { return digests.max { $0.day < $1.day } }
        return digests.first { $0.day == day }
    }

    /// Saves a day's digest, replacing one for the same day, keeping the last `digestDays` days.
    func saveDigest(_ digest: LoopDigest) {
        var digests = loadDigests().filter { $0.day != digest.day }
        digests.append(digest)
        digests.sort { $0.day < $1.day }
        if digests.count > Self.digestDays { digests.removeFirst(digests.count - Self.digestDays) }
        self.digests = digests
        let url = directory.appendingPathComponent(Self.digestsName), folder = directory
        writes.async { Self.write(DigestsFile(digests: digests), to: url, in: folder) }
    }

    private func loadDigests() -> [LoopDigest] {
        if let digests { return digests }
        // Rebuilt from the journal when damaged, so damage reads as none.
        var read: [LoopDigest] = []
        if case .loaded(let file) = PersistedFile<DigestsFile>.load(from: directory.appendingPathComponent(Self.digestsName)) { read = file.digests }
        digests = read
        return read
    }

    // MARK: Removal

    /// Forgets a deleted loop and removes its folder, after the writes queued before it.
    func remove(_ id: AutomationID) {
        loops[id] = nil
        lock.withLock { writerDamage[id] = nil }
        guard let folder = folder(id) else { return }
        writes.async {
            do { try FileManager.default.removeItem(at: folder) } catch CocoaError.fileNoSuchFile {} catch {
                ShepherdLog.warning("loop files not removed: \(folder.path): \(error)")
            }
        }
    }

    // MARK: Files

    private func load(_ id: AutomationID) -> Loop {
        if let loop = loops[id] { return loop }
        var loop = Loop()
        _ = refreshCycles(id, &loop, reading: true)
        loop.cyclesRead = true
        if let folder = folder(id) {
            (loop.journal, loop.journalSkipped) = Self.lines(LoopJournalEntry.self, at: folder.appendingPathComponent("journal.jsonl"))
            (loop.readings, loop.readingsSkipped) = Self.lines(LoopReading.self, at: folder.appendingPathComponent("readings.jsonl"))
        }
        loops[id] = loop
        return loop
    }

    /// The lines that decode, and how many didn't (an empty line counts as none).
    private static func lines<Value: Decodable>(_ type: Value.Type, at url: URL) -> ([Value], Int) {
        guard let data = try? Data(contentsOf: url) else { return ([], 0) }
        var values: [Value] = []
        var skipped = 0
        let decoder = JSONDecoder()
        for line in data.split(separator: 0x0A) where !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) {
            if let value = try? decoder.decode(Value.self, from: Data(line)) { values.append(value) } else { skipped += 1 }
        }
        if skipped > 0 { ShepherdLog.warning("\(skipped) unreadable line(s) skipped in \(url.path)") }
        return (values, skipped)
    }

    private func appendLine<Value: Encodable>(_ value: Value, to url: URL, in folder: URL) {
        guard var line = try? Self.encoder.encode(value) else { return }
        line.append(0x0A)
        writes.async {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: url.path) {
                    try line.write(to: url, options: .atomic)
                    return
                }
                let handle = try FileHandle(forUpdating: url)
                defer { try? handle.close() }
                // A file that doesn't end in a newline gets one, so a torn last line stays its own line.
                let end = try handle.seekToEnd()
                if end > 0 {
                    try handle.seek(toOffset: end - 1)
                    if try handle.read(upToCount: 1) != Data([0x0A]) { try handle.write(contentsOf: Data([0x0A])) }
                }
                try handle.write(contentsOf: line)
            } catch {
                ShepherdLog.warning("loop file not saved: \(url.path): \(error)")
            }
        }
    }

    private func rewriteLines<Value: Encodable>(_ values: [Value], to url: URL, in folder: URL) {
        var data = Data()
        for value in values {
            guard let line = try? Self.encoder.encode(value) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        writes.async {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                ShepherdLog.warning("loop file not saved: \(url.path): \(error)")
            }
        }
    }

    private static func write<Value: Encodable>(_ value: Value, to url: URL, in folder: URL) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            ShepherdLog.warning("loop file not saved: \(url.path): \(error)")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static func day(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
