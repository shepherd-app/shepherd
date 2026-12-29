import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// Report attribution across a real Fleet move between two scratch Macs: the sender
/// verifies what its origins prove, the receiver installs the transcript and only keeps
/// attribution once the thread is here. No live Macs: both ends are `FleetMoveTests`
/// fixtures with isolated pi homes.
@Suite("Fleet move report attribution", .mainActorExclusive)
@MainActor
struct FleetMoveReportTests {
    private static func prompt() -> String { "[Shepherd: news of dispatched work.]\n\nFixed the fold.\n" }

    private static func batch(prompt: String) -> NativeWorkReportBatch {
        let head = "[Shepherd: news of dispatched work.]\n\n"
        let report = NativeWorkReport(work: 14, title: "Fix folding", status: .finished, body: "Fixed the fold.\n",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        return NativeWorkReportBatch(prompt: prompt, reports: [(head.utf8.count, report)])
    }

    /// A session file on `mac` for `sessionID` holding the reported prompt and then an
    /// identical human paste of it.
    private static func conversation(sessionID: String, prompt: String, cwd: String, on mac: FleetDispatchTests.Mac) throws -> URL {
        let root = mac.server.pi.sessionsRoot
        PiSessionFile.seedIfMissing(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
        let file = try #require(PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root))
        let header = #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"\#(cwd)"}"#
        func entry(id: String, parent: Any, text: String, at ms: Double) throws -> String {
            let line: [String: Any] = ["type": "message", "id": id, "parentId": parent,
                                       "message": ["role": "user", "content": text, "timestamp": ms]]
            return String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), as: UTF8.self)
        }
        let text = try header + "\n" + entry(id: "m1", parent: NSNull(), text: prompt, at: 1001) + "\n"
            + entry(id: "m2", parent: "m1", text: prompt, at: 1002) + "\n"
        try Data(text.utf8).write(to: file)
        return file
    }

    private static func stubHosting() -> ThreadHosting {
        ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
    }

    /// A full move carries the report to the other Mac: the destination sees it on first
    /// load, while the identical human paste stays the person's.
    @Test func movedReportAppearsOnFirstLoadWithPasteUnattributed() async throws {
        let (a, b, _) = try await FleetMoveTests.pair()
        defer { a.stop(); b.stop() }
        let (agent, worktree) = try await FleetMoveTests.thread(on: a, messages: 0)
        let prompt = Self.prompt()
        try Self.conversation(sessionID: agent.id.rawValue, prompt: prompt, cwd: worktree.path, on: a)

        let origins = a.server.originStore
        var saved = ThreadOriginStore.Record()
        saved.workReportBatch = Self.batch(prompt: prompt)
        origins.save(sessionID: agent.id.rawValue, records: [("user:1001", saved)],
                     generation: origins.loadSession(sessionID: agent.id.rawValue).generation)
        origins.flush()

        let record = try await FleetMoveTests.move(agent.id, from: a, to: b.name)
        try await FleetMoveTests.finish(record.id, from: a)

        let held = try #require(FleetMoveTests.copy(of: agent.id, on: b))
        let cwd = try #require(held.worktreePath)
        let dest = try #require(PiSessionFile.file(sessionID: agent.id.rawValue, cwd: cwd, sessionsRoot: b.server.pi.sessionsRoot))
        let preview = try #require(PiSessionPreview.snapshot(file: dest, sessionID: agent.id.rawValue,
                                                              origins: b.server.originStore.directory))
        let users = preview.messages.filter { $0.role == "user" }
        #expect(users.count == 2, "both turns arrived")
        #expect(users[0].workReports.map(\.work) == [14], "the reported turn keeps its report on first load")
        #expect(users[1].workReports.isEmpty, "the identical paste stays the person's")
    }

    /// An adoption refused after the transcript installed leaves destination attribution
    /// unchanged: the bytes are kept, nothing is attributed, no thread starts.
    @Test func refusedAdoptionAfterInstallWritesNoAttribution() async throws {
        let (a, b, _) = try await FleetMoveTests.pair()
        defer { a.stop(); b.stop() }
        let agentID = AgentID()
        let sessionID = agentID.rawValue
        let prompt = Self.prompt()
        let dir = try makeScratchDirectory("refuse-attribution")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.jsonl")
        let header = #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/origin"}"#
        let entry: [String: Any] = ["type": "message", "id": "m1", "parentId": NSNull(),
                                    "message": ["role": "user", "content": prompt, "timestamp": 1001]]
        try Data((header + "\n" + String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
                                                         as: UTF8.self) + "\n").utf8).write(to: source)
        let sourceOrigins = dir.appendingPathComponent("source-origins", isDirectory: true)
        let seed = ThreadOriginStore(directory: sourceOrigins)
        var saved = ThreadOriginStore.Record()
        saved.workReportBatch = Self.batch(prompt: prompt)
        seed.save(sessionID: sessionID, records: [("user:1001", saved)],
                  generation: seed.loadSession(sessionID: sessionID).generation)
        seed.flush()
        let attestations = try #require(FleetMoveReportAttribution.source(transcript: source, origins: sourceOrigins,
                                                                           sessionID: sessionID))

        let branch = "perf/refuse-attribution"
        let path = try GitWorktree.add(repo: b.folder.path, branch: branch, from: "HEAD")
        var request = RemoteCreateAgentRequest(spaceID: b.space.id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil,
                                               worktreeBranch: branch)
        request.agentID = agentID
        request.name = "Refused"
        request.worktreePath = path
        let moved = RemoteCreateAgentRequest.Moved(transcript: source,
                                                   from: MovedFrom(hostID: UUID(), hostName: "MacBook Pro", at: 1,
                                                                   moveID: UUID(), branch: branch),
                                                   nameIsFinal: true, note: "Moved to Mac mini",
                                                   reportAttribution: attestations)

        let task = Task { try await b.server.adoptMovedThread(request, moved, hosting: Self.stubHosting()) }
        var installed: URL?
        for _ in 0..<400 {
            if let file = PiSessionFile.file(sessionID: sessionID, cwd: path, sessionsRoot: b.server.pi.sessionsRoot) {
                installed = file
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let file = try #require(installed, "the transcript installs before the refusal")
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("the cancelled adoption should have thrown")
        } catch is CancellationError {
        } catch {
            Issue.record("expected cancellation, got \(error)")
        }

        #expect(FleetMoveTests.copy(of: agentID, on: b) == nil, "no thread was adopted")
        #expect(b.server.originStore.loadSession(sessionID: sessionID).entries.isEmpty,
                "a refused adoption writes no attribution")
        #expect(PiSessionFile.transcript(file: file, sessionID: sessionID, origins: b.server.originStore.directory)?
            .contains("reports:") != true, "the kept bytes stay unattributed")
    }
}
