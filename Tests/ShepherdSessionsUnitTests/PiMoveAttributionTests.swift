import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// Report attribution across a move: what the transcript carries versus what the
/// support folder keeps.
///
/// The move path transfers only the session file. Fleet reads and copies just the
/// transcript (`FleetDispatchMove.prepareMove`/`copyTranscript`), the receiver installs
/// just it (`adoptMovedThread` into `PiSessionFile.install`), and a local move stages
/// just it (`ThreadSessionMove.prepare`). Origin sidecars (`thread-origins/`, including
/// `work-reports/` receipts) live beside the support folder and are copied on fork and
/// side chat (`WorkReportArchive.copy`), but nothing copies them on a move. So a moved
/// turn's text survives while its report attribution does not, until W481 wires an
/// origin transfer. These tests pin that boundary: seed the source only, reopen an
/// independent destination with no post-move injection.
struct PiMoveAttributionTests {
    private static let sessionID = "move-attribution-session"

    private static func sourceFile(in dir: URL, prompt: String) throws -> URL {
        let source = dir.appendingPathComponent("source.jsonl")
        let header = #"{"type":"session","version":3,"id":"\#(Self.sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/origin"}"#
        let entry: [String: Any] = ["type": "message", "id": "m", "parentId": NSNull(),
                                    "message": ["role": "user", "content": prompt, "timestamp": 1001]]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self)
        try Data((header + "\n" + body + "\n").utf8).write(to: source)
        return source
    }

    private static func reportBatch(prompt: String) -> NativeWorkReportBatch {
        let head = "[Shepherd: news of dispatched work.]\n\n"
        let report = NativeWorkReport(work: 14, title: "Fix folding", status: .finished, body: "Fixed the fold.\n",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        return NativeWorkReportBatch(prompt: prompt, reports: [(head.utf8.count, report)])
    }

    private static func seedOrigins(in dir: URL, prompt: String) throws -> URL {
        let origins = dir.appendingPathComponent("thread-origins", isDirectory: true)
        let store = ThreadOriginStore(directory: origins)
        var saved = ThreadOriginStore.Record()
        saved.workReportBatch = reportBatch(prompt: prompt)
        store.save(sessionID: Self.sessionID, records: [("user:1001", saved)],
                   generation: store.loadSession(sessionID: Self.sessionID).generation)
        store.flush()
        return origins
    }

    /// The prompt the source's origins attribute renders as a report. Control for the
    /// move test: the text is attributable where its sidecar lives.
    @Test func reportPromptRendersAsReportAtTheSeededSource() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prompt = "[Shepherd: news of dispatched work.]\n\nFixed the fold.\n"
        let source = try Self.sourceFile(in: dir, prompt: prompt)
        let origins = try Self.seedOrigins(in: dir, prompt: prompt)

        #expect(PiSessionFile.transcript(file: source, sessionID: Self.sessionID, origins: origins)?
            .contains("reports: W14 Fix folding") == true, "source attribution renders")
    }

    /// A move carries the history but not the origin sidecars: the installed turn still
    /// says what was said, yet a destination opened with fresh origins (no post-move
    /// injection) shows no report and holds no receipt. The missing origin transfer is
    /// the gap preserved for W481, not a passing of attribution.
    @Test func moveCarriesHistoryButNotOriginSidecars() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prompt = "[Shepherd: news of dispatched work.]\n\nFixed the fold.\n"
        let source = try Self.sourceFile(in: dir, prompt: prompt)
        _ = try Self.seedOrigins(in: dir, prompt: prompt)

        let cwd = dir.appendingPathComponent("work", isDirectory: true)
        let root = dir.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        #expect(PiSessionFile.install(source, sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root, note: "Moved to Mac mini"),
                "the transcript itself moves")
        let dest = try #require(PiSessionFile.file(sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root))

        let freshOrigins = dir.appendingPathComponent("fresh-origins", isDirectory: true)
        try FileManager.default.createDirectory(at: freshOrigins, withIntermediateDirectories: true)
        let reopened = PiSessionFile.transcript(file: dest, sessionID: Self.sessionID, origins: freshOrigins)
        #expect(reopened?.contains("Fixed the fold.") == true, "the moved turn still says what was said")
        #expect(reopened?.contains("reports:") != true, "no sidecar moved, so no report is attributed")
        #expect(!FileManager.default.fileExists(atPath: freshOrigins.appendingPathComponent("work-reports").path),
                "the move installs no receipt beside the destination")
    }
}
