import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// Report attribution end to end across a move: the sender verifies what its origins
/// prove, the receiver installs the transcript and only then re-proves and keeps.
/// Source-only seeding, an independent destination, and no post-move injection.
/// The install-only boundary stays in `PiMoveAttributionTests`; this covers transfer.
struct PiMoveReportTransferTests {
    private static let sessionID = "move-report-transfer"

    private static func prompt() -> String { "[Shepherd: news of dispatched work.]\n\nFixed the fold.\n" }

    private static func batch(prompt: String) -> NativeWorkReportBatch {
        let head = "[Shepherd: news of dispatched work.]\n\n"
        let report = NativeWorkReport(work: 14, title: "Fix folding", status: .finished, body: "Fixed the fold.\n",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        return NativeWorkReportBatch(prompt: prompt, reports: [(head.utf8.count, report)])
    }

    /// A source session: the reported prompt, then an identical human paste of it.
    private static func sourceFile(in dir: URL, prompt: String) throws -> URL {
        func entry(id: String, parent: Any, text: String, at ms: Double) -> [String: Any] {
            ["type": "message", "id": id, "parentId": parent,
             "message": ["role": "user", "content": text, "timestamp": ms]]
        }
        let lines = [
            entry(id: "m1", parent: NSNull(), text: prompt, at: 1001),
            entry(id: "m2", parent: "m1", text: prompt, at: 1002),
        ]
        let header = #"{"type":"session","version":3,"id":"\#(Self.sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/origin"}"#
        var text = header + "\n"
        for line in lines {
            text += String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), as: UTF8.self) + "\n"
        }
        let source = dir.appendingPathComponent("source.jsonl")
        try Data(text.utf8).write(to: source)
        return source
    }

    private static func seedSourceOrigins(in dir: URL, prompt: String) throws -> URL {
        let origins = dir.appendingPathComponent("source-origins", isDirectory: true)
        let store = ThreadOriginStore(directory: origins)
        var saved = ThreadOriginStore.Record()
        saved.workReportBatch = batch(prompt: prompt)
        store.save(sessionID: Self.sessionID, records: [("user:1001", saved)],
                   generation: store.loadSession(sessionID: Self.sessionID).generation)
        store.flush()
        return origins
    }

    /// The real send → install → reopen, with independent scratch homes: the sender's
    /// read, the receiver's install, the receiver's re-proof, and the reopened text.
    private static func sendInstallReopen(prompt: String) throws -> (attested: [FleetReportAttestation], reopened: String?) {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try sourceFile(in: dir, prompt: prompt)
        let sourceOrigins = try seedSourceOrigins(in: dir, prompt: prompt)

        let attested = FleetMoveReportAttribution.source(transcript: source, origins: sourceOrigins, sessionID: Self.sessionID) ?? []

        let cwd = dir.appendingPathComponent("work", isDirectory: true)
        let root = dir.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        guard PiSessionFile.install(source, sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root, note: "Moved to Mac mini") else {
            Issue.record("the transcript itself moves"); return (attested, nil)
        }
        let dest = try #require(PiSessionFile.file(sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root))
        let installed = try Data(contentsOf: dest)

        let freshOrigins = dir.appendingPathComponent("fresh-origins", isDirectory: true)
        try FileManager.default.createDirectory(at: freshOrigins, withIntermediateDirectories: true)
        let store = ThreadOriginStore(directory: freshOrigins)
        FleetMoveReportAttribution.restore(transcript: installed, sessionID: Self.sessionID,
                                           attestations: attested, origins: store)
        store.flush()
        return (attested, PiSessionFile.transcript(file: dest, sessionID: Self.sessionID, origins: freshOrigins))
    }

    @Test func movedReportSurvivesSendInstallReopen() throws {
        let (attested, reopened) = try Self.sendInstallReopen(prompt: Self.prompt())
        #expect(attested.map(\.entryID) == ["user:1001"], "the sender attests only the reported entry")
        let text = try #require(reopened)
        #expect(text.contains("reports: W14 Fix folding"), "the moved turn keeps its report")
    }

    @Test func identicalHumanPasteStaysThePersons() throws {
        let (_, reopened) = try Self.sendInstallReopen(prompt: Self.prompt())
        let text = try #require(reopened)
        #expect(text.components(separatedBy: "reports:").count == 2, "exactly one entry is a report")
        #expect(text.contains("user: [Shepherd: news of dispatched work.]"), "the identical paste stays the person's")
    }

    @Test func unprovenAttestationsAreIgnored() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prompt = Self.prompt()
        let source = try Self.sourceFile(in: dir, prompt: prompt)
        let installed = try Data(contentsOf: source)
        let good = try #require(FleetMoveReportAttribution.source(
            transcript: source, origins: Self.seedSourceOrigins(in: dir, prompt: prompt), sessionID: Self.sessionID)?.first)

        var tamperedPrompt = prompt
        tamperedPrompt += "edited"
        let forged = FleetReportAttestation(entryID: "user:1001", batch: Self.batch(prompt: tamperedPrompt))
        let unknown = FleetReportAttestation(entryID: "user:9999", batch: good.batch)
        let oversized = FleetReportAttestation(entryID: String(repeating: "x", count: 129), batch: good.batch)

        let freshOrigins = dir.appendingPathComponent("fresh-origins", isDirectory: true)
        try FileManager.default.createDirectory(at: freshOrigins, withIntermediateDirectories: true)
        let store = ThreadOriginStore(directory: freshOrigins)
        FleetMoveReportAttribution.restore(transcript: installed, sessionID: Self.sessionID,
                                           attestations: [forged, unknown, oversized], origins: store)
        store.flush()

        #expect(PiSessionFile.transcript(file: source, sessionID: Self.sessionID, origins: freshOrigins)?
            .contains("reports:") != true, "nothing unverified is attributed")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: freshOrigins.path))?.isEmpty == true,
                "nothing verified means nothing written")
    }

    @Test func olderPeerHandoffCarriesNothing() throws {
        let handoff = FleetMoveHandoff(agentID: AgentID(rawValue: "a"), sessionID: "s", name: "t", nameIsFinal: true, movedAt: 1)
        let oldShape = try JSONEncoder().encode(handoff)
        #expect(!String(decoding: oldShape, as: UTF8.self).contains("reportAttribution"), "an older Mac's shape has no key")
        let decoded = try JSONDecoder().decode(FleetMoveHandoff.self, from: oldShape)
        #expect(decoded.reportAttribution == nil, "an older peer's handoff restores nothing")
        #expect(decoded.isValid, "the move itself still validates")

        let batch = Self.batch(prompt: Self.prompt())
        let carrying = FleetMoveHandoff(agentID: AgentID(rawValue: "a"), sessionID: "s", name: "t", nameIsFinal: true, movedAt: 1,
                                        reportAttribution: [FleetReportAttestation(entryID: "user:1001", batch: batch)])
        let roundTripped = try JSONDecoder().decode(FleetMoveHandoff.self, from: JSONEncoder().encode(carrying))
        #expect(roundTripped.reportAttribution == carrying.reportAttribution, "newer peers keep the metadata")
    }

    @Test func rejectedInstallWritesNeitherSessionNorAttribution() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cwd = dir.appendingPathComponent("work", isDirectory: true)
        let root = dir.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("source.jsonl")
        try Data(#"{"type":"session","version":3,"id":"someone-else","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/origin"}"#.utf8)
            .write(to: source)

        #expect(!PiSessionFile.install(source, sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root, note: nil),
                "the refused move keeps nothing")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty ?? true,
                "no session is installed")
        let freshOrigins = dir.appendingPathComponent("fresh-origins", isDirectory: true)
        FleetMoveReportAttribution.restore(transcript: Data(), sessionID: Self.sessionID, attestations: nil,
                                           origins: ThreadOriginStore(directory: freshOrigins))
        #expect(!FileManager.default.fileExists(atPath: freshOrigins.path), "a refused move writes no attribution")
    }
}
