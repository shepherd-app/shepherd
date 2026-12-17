import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// The owner-local team store: revisions, atomic entry appends, bounded pages, per-team recall and private files.
@Suite("Orchestrator store")
struct OrchestratorStoreTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("orchestrator-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func entries(_ count: Int, kind: OrchestratorEntry.Kind = .lead, assignment: AssignmentID? = nil, prefix: String = "note") -> [OrchestratorEntry] {
        (0..<count).map { OrchestratorEntry(kind: kind, text: "\(prefix) \($0)", assignmentID: assignment, date: Date(timeIntervalSince1970: Double($0))) }
    }

    @Test func theFirstSaveInsertsRevisionOneAndLaterSavesAdvanceByOne() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let summary = OrchestratorSummary(name: "Notifications", working: 2)
        #expect(try store.load(summary.id) == nil)
        try store.save(summary: summary, expectedRevision: 0, state: Data("one".utf8), entries: [])
        #expect(try store.list().map(\.revision) == [1])
        #expect(try store.load(summary.id) == Data("one".utf8))
        var next = summary; next.name = "Renamed"; next.stopped = true
        try store.save(summary: next, expectedRevision: 1, state: Data("two".utf8), entries: [])
        let listed = try store.list()
        #expect(listed.map(\.revision) == [2] && listed[0].name == "Renamed" && listed[0].stopped && listed[0].working == 2)
        #expect(try store.load(summary.id) == Data("two".utf8))
    }

    @Test func aStaleRevisionWritesNothingNotEvenItsEntries() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let summary = OrchestratorSummary(name: "Team")
        try store.save(summary: summary, expectedRevision: 0, state: Data("a".utf8), entries: entries(1))
        for expected in [0, 2] {
            #expect(throws: OrchestratorStoreError.revisionConflict(current: 1)) {
                try store.save(summary: summary, expectedRevision: expected, state: Data("b".utf8), entries: entries(3, prefix: "lost"))
            }
        }
        #expect(try store.load(summary.id) == Data("a".utf8))
        #expect(try store.history(summary.id, assignmentID: nil, before: nil, limit: 50).entries.count == 1)
        #expect(throws: OrchestratorStoreError.revisionConflict(current: 0)) {
            try store.save(summary: .init(name: "Other"), expectedRevision: 3, state: Data(), entries: [])
        }
    }

    @Test func aDuplicateEntryRollsBackTheWholeSave() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let summary = OrchestratorSummary(name: "Team")
        let first = entries(1)
        try store.save(summary: summary, expectedRevision: 0, state: Data("a".utf8), entries: first)
        #expect(throws: OrchestratorStoreError.duplicateEntry) {
            try store.save(summary: summary, expectedRevision: 1, state: Data("b".utf8), entries: entries(1, prefix: "new") + first)
        }
        #expect(try store.list().map(\.revision) == [1] && store.load(summary.id) == Data("a".utf8))
        #expect(try store.history(summary.id, assignmentID: nil, before: nil, limit: 10).entries == first, "the new entry was not kept")
        try store.save(summary: summary, expectedRevision: 1, state: Data("b".utf8), entries: entries(1, prefix: "retry"))
        #expect(try store.list().map(\.revision) == [2])
    }

    @Test func historyPagesOldestFirstFromTheNewestEndAndCursorsBack() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let summary = OrchestratorSummary(name: "Team")
        let all = entries(7)
        try store.save(summary: summary, expectedRevision: 0, state: Data(), entries: all)
        let newest = try store.history(summary.id, assignmentID: nil, before: nil, limit: 3)
        #expect(newest.entries == Array(all[4...]) && newest.before == all[4].id)
        let middle = try store.history(summary.id, assignmentID: nil, before: newest.before, limit: 3)
        #expect(middle.entries == Array(all[1..<4]) && middle.before == all[1].id)
        let oldest = try store.history(summary.id, assignmentID: nil, before: middle.before, limit: 3)
        #expect(oldest.entries == [all[0]] && oldest.before == nil)
        let exact = try store.history(summary.id, assignmentID: nil, before: nil, limit: 7)
        #expect(exact.entries == all && exact.before == nil, "a page that reaches the start has no cursor")
        #expect(try store.history(summary.id, assignmentID: nil, before: nil, limit: 0).entries.count == 1, "the limit is at least one")
        #expect(throws: OrchestratorStoreError.unknownCursor) {
            try store.history(summary.id, assignmentID: nil, before: UUID(), limit: 3)
        }
    }

    @Test func theMainThreadHidesInstructionsAndEngineerMessagesButKeepsLinkedProgress() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let summary = OrchestratorSummary(name: "Team")
        let assignment = AssignmentID(), other = AssignmentID()
        let log = [
            OrchestratorEntry(kind: .person, text: "why was it rejected?"),
            OrchestratorEntry(kind: .instruction, text: "check November", assignmentID: assignment),
            OrchestratorEntry(kind: .engineer, text: "looking", assignmentID: assignment),
            OrchestratorEntry(kind: .progress, text: "replay found", assignmentID: assignment),
            OrchestratorEntry(kind: .evidence, text: "test log", assignmentID: assignment, attemptID: AttemptID()),
            OrchestratorEntry(kind: .engineer, text: "elsewhere", assignmentID: other),
            OrchestratorEntry(kind: .lead, text: "answer"),
        ]
        try store.save(summary: summary, expectedRevision: 0, state: Data(), entries: log)
        let main = try store.history(summary.id, assignmentID: nil, before: nil, limit: 50).entries
        #expect(main.map(\.text) == ["why was it rejected?", "replay found", "test log", "answer"])
        let inspector = try store.history(summary.id, assignmentID: assignment, before: nil, limit: 50).entries
        #expect(inspector == Array(log[1...4]))
        #expect(try store.history(OrchestratorID(), assignmentID: nil, before: nil, limit: 50).entries.isEmpty)
    }

    @Test func aPageStaysUnderTheByteBudgetAndTheCursorResumes() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let summary = OrchestratorSummary(name: "Team")
        let big = (0..<4).map { OrchestratorEntry(kind: .lead, text: String(repeating: "x", count: 600_000) + "\($0)", date: Date(timeIntervalSince1970: Double($0))) }
        try store.save(summary: summary, expectedRevision: 0, state: Data(), entries: big)
        var seen: [UUID] = [], cursor: UUID?
        repeat {
            let page = try store.history(summary.id, assignmentID: nil, before: cursor, limit: 200)
            #expect(page.entries.count == 1, "600 KB entries: one fits in a 1 MiB page, two do not")
            seen = page.entries.map(\.id) + seen
            cursor = page.before
        } while cursor != nil
        #expect(seen == big.map(\.id), "paging by cursor reaches every entry, in order, with no gap")
        #expect(throws: OrchestratorStoreError.tooLarge) {
            try store.save(summary: summary, expectedRevision: 1, state: Data(),
                           entries: [OrchestratorEntry(kind: .lead, text: String(repeating: "y", count: OrchestratorStore.maxEntryBytes + 1))])
        }
    }

    @Test func recallSearchesOnlyThisTeamAndTreatsWildcardsAsText() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try OrchestratorStore(directory: root.appendingPathComponent("orchestrators"))
        let mine = OrchestratorSummary(name: "Mine"), theirs = OrchestratorSummary(name: "Theirs")
        let assignment = AssignmentID()
        let log = [
            OrchestratorEntry(kind: .evidence, text: "November test: eleven-second replay", assignmentID: assignment),
            OrchestratorEntry(kind: .instruction, text: "Verify the REPLAY fix", assignmentID: assignment),
            OrchestratorEntry(kind: .person, text: "100% sure? replay_ok"),
            OrchestratorEntry(kind: .lead, text: "unrelated"),
        ]
        try store.save(summary: mine, expectedRevision: 0, state: Data(), entries: log)
        try store.save(summary: theirs, expectedRevision: 0, state: Data(), entries: [OrchestratorEntry(kind: .lead, text: "their replay secret")])
        #expect(try store.recall(mine.id, query: "replay", limit: 10).map(\.text) == ["100% sure? replay_ok", "Verify the REPLAY fix", "November test: eleven-second replay"])
        #expect(try store.recall(mine.id, query: "eleven  REPLAY", limit: 10).map(\.text) == ["November test: eleven-second replay"], "every term must match")
        #expect(try store.recall(mine.id, query: "replay", limit: 1).count == 1)
        #expect(try store.recall(mine.id, query: "100%", limit: 10).count == 1)
        #expect(try store.recall(mine.id, query: "%", limit: 10).count == 1, "% is not a wildcard")
        #expect(try store.recall(mine.id, query: "_", limit: 10).count == 1, "_ is not a wildcard")
        #expect(try store.recall(mine.id, query: "secret", limit: 10).isEmpty)
        #expect(try store.recall(mine.id, query: "   ", limit: 10).isEmpty)
        #expect(try store.recall(theirs.id, query: "November", limit: 10).isEmpty)
    }

    @Test func everythingSurvivesReopeningAndUnusualText() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("orchestrators")
        let summary = OrchestratorSummary(name: "Team")
        let odd = OrchestratorEntry(kind: .failure, text: "a\0b ünï 🐑", assignmentID: AssignmentID(), attemptID: AttemptID(), date: Date(timeIntervalSince1970: 12.5))
        let empty = OrchestratorEntry(kind: .file, text: "")
        try OrchestratorStore(directory: directory).save(summary: summary, expectedRevision: 0, state: Data(), entries: [odd, empty])
        let reopened = try OrchestratorStore(directory: directory)
        #expect(try reopened.load(summary.id) == Data(), "an empty state is a saved team, not a missing one")
        #expect(try reopened.history(summary.id, assignmentID: nil, before: nil, limit: 10).entries == [odd, empty])
        try reopened.save(summary: summary, expectedRevision: 1, state: Data("x".utf8), entries: [])
        #expect(try reopened.list().map(\.revision) == [2])
    }

    @Test func theDatabaseIsPrivateAndALinkedDirectoryOrFileIsRefused() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("orchestrators")
        _ = try OrchestratorStore(directory: directory)
        var info = stat()
        #expect(lstat(directory.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(lstat(directory.appendingPathComponent(OrchestratorStore.fileName).path, &info) == 0 && info.st_mode & 0o777 == 0o600)

        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: elsewhere)
        #expect(throws: OrchestratorStoreError.unavailable) { try OrchestratorStore(directory: linked) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty, "nothing was created through the link")

        let planted = root.appendingPathComponent("planted")
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)
        let target = elsewhere.appendingPathComponent("db")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: planted.appendingPathComponent(OrchestratorStore.fileName), withDestinationURL: target)
        #expect(throws: OrchestratorStoreError.unavailable) { try OrchestratorStore(directory: planted) }

        let shared = root.appendingPathComponent("shared")
        _ = try OrchestratorStore(directory: shared)
        let file = shared.appendingPathComponent(OrchestratorStore.fileName)
        #expect(chmod(file.path, 0o644) == 0)
        #expect(throws: OrchestratorStoreError.unavailable) { try OrchestratorStore(directory: shared) }
        #expect(chmod(file.path, 0o600) == 0)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("hardlink"))
        #expect(throws: OrchestratorStoreError.unavailable) { try OrchestratorStore(directory: shared) }
    }
}
