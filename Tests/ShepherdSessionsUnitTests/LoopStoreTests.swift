import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// A Goal loop's files under `<support>/loops/<id>/`: what a damaged file does, what the journal
/// keeps, and that a deleted loop leaves nothing behind. The unit under test is the folder.
@Suite("Loop store")
struct LoopStoreTests {
    static let loop = AutomationID(rawValue: "checkout-latency")

    static func store(_ dir: URL, now: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> LoopStore {
        LoopStore(directory: dir.appendingPathComponent("loops", isDirectory: true), now: { now },
                  calendar: { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }())
    }

    static func cycle(_ number: Int, phase: LoopCycle.Phase = .done) -> LoopCycle {
        LoopCycle(number: number, startedAt: Double(number), phase: phase)
    }

    /// Every file under `root`, with its bytes.
    static func tree(_ root: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            files[name] = FileManager.default.contents(atPath: root.appendingPathComponent(name).path) ?? Data()
        }
        return files
    }

    /// An id is whatever a client or a saved state says. One that can't name a folder of its own has no files: nothing is read,
    /// written or removed for it. The support folder sits two folders down the temporary one, so even `../..` stays in it.
    @Test(arguments: ["", ".", "..", "../..", "../decoy", "a/b", "/decoy", "x\0y", ".hidden", "digests.json",
                      "x\u{600}/..", "x\u{600}/../other", "/\u{301}", ".\u{301}", "dige\u{17F}ts.json"])
    func anIdThatIsNotAFolderNameTouchesNoFile(_ raw: String) throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let support = dir.appendingPathComponent("outer/decoy/support", isDirectory: true)
        for path in ["keep", "../keep", "decoy/keep", "inbox/old.txt", "loops/digests.json", "loops/other/cycles.json",
                     "loops/a/b/keep", "cycles.json", "journal.jsonl"] {
            let url = support.appendingPathComponent(path).standardizedFileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("keep \(path)".utf8).write(to: url)
        }
        // Old enough that reading the inbox would clear it out.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                              ofItemAtPath: support.appendingPathComponent("inbox/old.txt").path)
        let before = try Self.tree(dir)
        let store = Self.store(support)
        let id = AutomationID(rawValue: raw)

        #expect((try? store.cycles(id))?.isEmpty != false)
        #expect(throws: LoopStore.Damaged.self) { try store.saveCycle(id, Self.cycle(1)) }
        store.append(id, LoopJournalEntry(at: 1, kind: .note, text: "note"))
        store.appendReading(id, LoopReading(at: 1, value: 1))
        #expect(throws: (any Error).self) { try store.addSignal(id, name: "s", text: "t") }
        #expect(store.inbox(id).isEmpty)
        #expect(store.journal(id, limit: 10).entries.isEmpty)
        #expect(store.problem(id) != nil)
        store.remove(id)
        store.flush()

        #expect(try Self.tree(dir) == before)
    }

    @Test func aPlainNameThatIsNotAUUIDHasItsOwnFolder() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        let id = AutomationID(rawValue: "Checkout latency v1.2")
        try store.saveCycle(id, Self.cycle(1))
        store.flush()
        #expect(try Self.store(dir).cycles(id).map(\.number) == [1])
        store.remove(id)
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(id.rawValue).path))
    }

    @Test func cyclesPersistAndKeepTheNewestFifty() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        for number in 1...55 { try store.saveCycle(Self.loop, Self.cycle(number)) }
        var seventh = try #require(try store.cycles(Self.loop).last)
        seventh.phase = .reflecting
        try store.saveCycle(Self.loop, seventh)
        store.flush()

        let reread = Self.store(dir)
        let cycles = try reread.cycles(Self.loop)
        #expect(cycles.map(\.number) == Array(6...55))
        #expect(cycles.last?.phase == .reflecting, "saving a cycle again replaces it")
    }

    /// While the store's own write of `cycles.json` is on its way, a save doesn't read the file: the read raced the write (it could
    /// find the file missing, then there, and call it damaged). The writer still checks the file before it replaces it, so damage that
    /// appears meanwhile is caught there, reported, and never written over.
    @Test func aSaveDoesntReadTheFileWhileItsOwnWriteIsOnItsWay() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        let held = DispatchSemaphore(value: 0)
        store.writes.async { held.wait() }
        try store.saveCycle(Self.loop, Self.cycle(1))
        let file = store.directory.appendingPathComponent("\(Self.loop.rawValue)/cycles.json")
        let damaged = Data(#"{"version":1,"cycles":[{"id":"#.utf8)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try damaged.write(to: file)

        try store.saveCycle(Self.loop, Self.cycle(2))
        #expect(try store.cycles(Self.loop).map(\.number) == [1, 2], "memory leads while the write is queued")
        held.signal()
        store.flush()
        #expect(try Data(contentsOf: file) == damaged, "the writer found the damage and left the file as it is")
        #expect(throws: LoopStore.Damaged.self) { _ = try store.cycles(Self.loop) }
    }

    /// A `cycles.json` that can't be read is never written over: the loop says why, refuses
    /// every cycle change, and recovers on its own once the file reads again.
    @Test func aDamagedCyclesFileIsNeverRewrittenAndTheLoopReportsIt() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        try store.saveCycle(Self.loop, Self.cycle(1))
        store.flush()
        let file = store.directory.appendingPathComponent("\(Self.loop.rawValue)/cycles.json")
        let damaged = Data(#"{"version":1,"cycles":[{"id":"#.utf8)
        try damaged.write(to: file)

        #expect(throws: LoopStore.Damaged.self) { try store.saveCycle(Self.loop, Self.cycle(2)) }
        #expect(throws: LoopStore.Damaged.self) { _ = try store.cycles(Self.loop) }
        let problem = try #require(store.problem(Self.loop))
        #expect(problem.contains("Invalid loop cycles JSON: \(file.path)") && problem.contains("left the file as it is"))
        store.flush()
        #expect(try Data(contentsOf: file) == damaged, "the damaged file is untouched")

        // A fresh host reads it as damaged too, and doesn't write over it.
        let restarted = Self.store(dir)
        #expect(throws: LoopStore.Damaged.self) { try restarted.saveCycle(Self.loop, Self.cycle(3)) }
        restarted.flush()
        #expect(try Data(contentsOf: file) == damaged)

        // Fixed by hand: the store picks it up again.
        try FileManager.default.removeItem(at: file)
        try store.saveCycle(Self.loop, Self.cycle(4))
        #expect(store.problem(Self.loop) == nil)
        #expect(try store.cycles(Self.loop).map(\.number) == [1, 4], "moved aside, the last good cycles come back")
    }

    /// The queued writer re-reads before it replaces: a file that went bad after a change was
    /// accepted is left alone, and the next change is refused.
    @Test func aFileThatGoesBadBeforeTheWriteLandsIsLeftAlone() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        try store.saveCycle(Self.loop, Self.cycle(1))
        store.flush()
        let file = store.directory.appendingPathComponent("\(Self.loop.rawValue)/cycles.json")
        let gate = DispatchSemaphore(value: 0)
        store.writes.async { gate.wait() }
        try store.saveCycle(Self.loop, Self.cycle(2))
        try Data("not json".utf8).write(to: file)
        gate.signal()
        store.flush()
        #expect(try Data(contentsOf: file) == Data("not json".utf8))
        #expect(throws: LoopStore.Damaged.self) { try store.saveCycle(Self.loop, Self.cycle(3)) }
    }

    /// Past its limit the journal keeps the newest entries and every lesson (and pinned entry),
    /// on disk too.
    @Test func journalRetentionKeepsEveryLesson() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        var lessons: [UUID] = []
        var pinned: UUID?
        for index in 0..<(LoopStore.journalLimit + LoopStore.journalSlack + 1) {
            let kind: LoopJournalEntry.Kind = index % 50 == 0 ? .lesson : .reading
            let entry = LoopJournalEntry(at: Double(index), kind: kind, text: "entry \(index)", pinned: index == 3)
            if kind == .lesson { lessons.append(entry.id) }
            if index == 3 { pinned = entry.id }
            store.append(Self.loop, entry)
        }
        store.flush()

        for journal in [Self.everyEntry(store), Self.everyEntry(Self.store(dir))] {
            let ids = Set(journal.map(\.id))
            #expect(lessons.allSatisfy(ids.contains), "every lesson is kept")
            #expect(ids.contains(try #require(pinned)), "a pinned entry is kept")
            #expect(journal.filter { $0.kind != .lesson && !$0.pinned }.count == LoopStore.journalLimit - lessons.count - 1)
            #expect(journal.first?.text == "entry \(LoopStore.journalLimit + LoopStore.journalSlack)", "newest first")
        }
    }

    /// The whole journal, newest first, a page at a time as a client reads it.
    static func everyEntry(_ store: LoopStore) -> [LoopJournalEntry] {
        var entries: [LoopJournalEntry] = []
        var page = store.journal(loop, limit: 200)
        entries += page.entries
        while page.hasMore, let last = page.entries.last {
            page = store.journal(loop, before: last.at, beforeID: last.id, limit: 200)
            entries += page.entries
        }
        return entries
    }

    /// Entries written in the same instant (a cycle's suggestions, its pick and journal note) sit
    /// across a page boundary: paging from the last entry shown, by its id, skips none and repeats
    /// none. Paging by the time alone dropped every entry sharing the boundary's time.
    @Test func pagingFromTheLastEntryKeepsEntriesWrittenInTheSameInstant() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        var written: [UUID] = []
        for index in 0..<7 {
            // 0 and 1 at t=1; 2…5 at t=2 (the boundary of a 3-entry page); 6 at t=3.
            let at: Double = index < 2 ? 1 : index < 6 ? 2 : 3
            let entry = LoopJournalEntry(at: at, kind: .suggestion, text: "suggestion \(index)")
            written.append(entry.id)
            store.append(Self.loop, entry)
        }
        var pages: [[UUID]] = []
        var page = store.journal(Self.loop, limit: 3)
        pages.append(page.entries.map(\.id))
        while page.hasMore, let last = page.entries.last {
            page = store.journal(Self.loop, before: last.at, beforeID: last.id, limit: 3)
            pages.append(page.entries.map(\.id))
        }
        #expect(pages.flatMap { $0 } == Array(written.reversed()), "every entry once, newest first")
        #expect(pages.count == 3)
        // A cursor whose entry was deleted still pages, by its time.
        #expect(store.journal(Self.loop, before: 2, beforeID: UUID(), limit: 10).entries.map(\.id) == [written[1], written[0]])
    }

    @Test func notesCanBePinnedAndDeleted() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        let note = LoopJournalEntry(at: 1, kind: .note, text: "Don't touch the payment SDK until Q1")
        let lesson = LoopJournalEntry(at: 2, kind: .lesson, text: "Caching paid off")
        store.append(Self.loop, note)
        store.append(Self.loop, lesson)
        #expect(try store.setPinned(Self.loop, entryID: note.id, pinned: true))
        #expect(try store.deleteEntry(Self.loop, entryID: lesson.id))
        #expect(try !store.deleteEntry(Self.loop, entryID: UUID()))
        store.flush()
        let page = Self.store(dir).journal(Self.loop, limit: 10)
        #expect(page.entries.map(\.id) == [note.id] && page.entries.first?.pinned == true && !page.hasMore)
        #expect(Self.store(dir).journal(Self.loop, limit: 10, kind: .lesson).entries.isEmpty)
    }

    /// A journal line that can't be read is skipped and reported; the file only grows after it,
    /// so nothing that would drop the line (pin, delete) is allowed.
    @Test func anUnreadableJournalLineIsSkippedReportedAndKept() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        let first = LoopJournalEntry(at: 1, kind: .note, text: "first")
        store.append(Self.loop, first)
        store.flush()
        let file = store.directory.appendingPathComponent("\(Self.loop.rawValue)/journal.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"torn\":".utf8))
        try handle.close()

        let restarted = Self.store(dir)
        let page = restarted.journal(Self.loop, limit: 10)
        #expect(page.entries.map(\.id) == [first.id])
        #expect(page.problem?.contains("1 line of the loop's journal") == true)
        #expect(throws: LoopStore.Damaged.self) { _ = try restarted.setPinned(Self.loop, entryID: first.id, pinned: true) }
        let second = LoopJournalEntry(at: 2, kind: .note, text: "second")
        restarted.append(Self.loop, second)
        restarted.flush()
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("{\"torn\":\n"), "the bad line stays, on a line of its own")
        #expect(Self.store(dir).journal(Self.loop, limit: 10).entries.map(\.id) == [second.id, first.id])
    }

    @Test func oldReadingsThinToOneADay() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: Double = 24 * 3600
        let old = now.timeIntervalSince1970 - 40 * day
        let readings = [LoopReading(at: old, value: 1), LoopReading(at: old + 3600, value: 2), LoopReading(at: old + day, value: 3),
                        LoopReading(at: now.timeIntervalSince1970 - 3600, value: 4), LoopReading(at: now.timeIntervalSince1970 - 1800, value: 5)]
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(LoopStore.thinned(readings, now: now, calendar: utc).map(\.value) == [2, 3, 4, 5])

        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir, now: now)
        for reading in readings { store.appendReading(Self.loop, reading) }
        store.flush()
        #expect(Self.store(dir, now: now).readings(Self.loop).map(\.value) == [1, 2, 3, 4, 5], "thinned at most once a day")
        #expect(store.readings(Self.loop, since: now.timeIntervalSince1970 - 3600).map(\.value) == [4, 5])
    }

    @Test func theInboxKeepsTheNewestSignalsWithinItsBounds() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir, now: Date())
        for index in 0..<12 { try store.addSignal(Self.loop, name: "Signal \(index)", text: "text \(index)") }
        let big = try store.addSignal(Self.loop, name: "huge", text: String(repeating: "x", count: 100 * 1024))
        #expect(try Data(contentsOf: big).count == LoopStore.inboxBytes, "a signal is cut to the inbox's size")
        let stale = try store.addSignal(Self.loop, name: "stale", text: "old")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-15 * 24 * 3600)], ofItemAtPath: stale.path)

        let signals = store.inbox(Self.loop)
        #expect(signals.count <= LoopStore.inboxLimit)
        #expect(signals.reduce(0) { $0 + $1.text.utf8.count } <= LoopStore.inboxBytes)
        #expect(!FileManager.default.fileExists(atPath: stale.path), "a signal past two weeks is removed")
    }

    @Test func digestsKeepTwoWeeks() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        for day in 1...16 { store.saveDigest(LoopDigest(day: String(format: "2026-12-%02d", day), builtAt: Double(day))) }
        store.flush()
        let reread = Self.store(dir)
        #expect(reread.digest()?.day == "2026-12-16")
        #expect(reread.digest(day: "2026-12-02") == nil && reread.digest(day: "2026-12-03") != nil)
    }

    @Test func removingALoopRemovesItsFolder() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Self.store(dir)
        try store.saveCycle(Self.loop, Self.cycle(1))
        store.append(Self.loop, LoopJournalEntry(at: 1, kind: .note, text: "n"))
        try store.addSignal(Self.loop, name: "s", text: "t")
        store.remove(Self.loop)
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(Self.loop.rawValue).path))
        #expect(try store.cycles(Self.loop).isEmpty)
    }
}
