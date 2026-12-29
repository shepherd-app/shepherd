import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit

/// Copy Transcript of a saved conversation that threads reported into: the files the Mac reads and the pages a phone asks for.
@Suite("Saved transcripts")
struct SavedTranscriptTests {
    /// Where a session's record of the delivery is: in its recent origins, or, once those rotated, only in its receipt.
    enum Record: CaseIterable { case recent, receipt }

    @MainActor @Test(arguments: ["pi", "harness"], Record.allCases)
    func reportsAreTheThreadsAndAnIdenticalPasteIsThePersons(engine: String, record: Record) async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origins = dir.appendingPathComponent("thread-origins")
        // Its own trailing blank line: the proof is over the exact text, not the trimmed one.
        let head = "[Shepherd: news of your dispatched work.]\n\n", prompt = head + "Fixed the fold.\n"
        let report = NativeWorkReport(work: 14, title: "Fix folding", status: .finished, body: "Fixed the fold.\n",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let batch = NativeWorkReportBatch(prompt: prompt, reports: [(head.utf8.count, report)])
        do {
            let store = ThreadOriginStore(directory: origins)
            switch record {
            case .recent:
                var saved = ThreadOriginStore.Record()
                saved.workReportBatch = batch
                store.save(sessionID: "s", records: [("user:1001", saved)], generation: store.loadSession(sessionID: "s").generation)
            case .receipt:
                store.recordReport(batch, sessionID: "s", entryID: "user:1001", operationID: UUID())
            }
            store.flush()
        }
        let messages: [[String: Any]] = [
            ["role": "user", "content": "go", "timestamp": 1_000], ["role": "user", "content": [["type": "text", "text": prompt]], "timestamp": 1_001],
            ["role": "assistant", "content": [["type": "text", "text": "Thanks."]], "timestamp": 1_002],
            ["role": "user", "content": prompt, "timestamp": 1_003],
        ]
        let lines: [[String: Any]] = engine == "pi"
            ? [["type": "session", "version": 3, "id": "s"]] + messages.enumerated().map { index, message in
                ["type": "message", "id": "e\(index)", "parentId": index == 0 ? NSNull() : "e\(index - 1)" as Any, "message": message]
            }
            : messages
        let file = dir.appendingPathComponent("conversation.jsonl")
        try lines.map { try JSONSerialization.data(withJSONObject: $0) + Data("\n".utf8) }.reduce(Data(), +).write(to: file)

        let pasted = "user: " + prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = ["user: go", "reports: W14 Fix folding\nFixed the fold.\n", "assistant: Thanks.", pasted].joined(separator: "\n\n")
        func text(_ session: String) -> String? {
            engine == "pi" ? PiSessionFile.transcript(file: file, sessionID: session, origins: origins)
                : KestrelSessionFile.transcriptText(file: file, sessionID: session, origins: origins)
        }
        #expect(text("s") == expected)
        #expect(text("other") == ["user: go", pasted, "assistant: Thanks.", pasted].joined(separator: "\n\n"), "another session's record says nothing")

        // The phone's copy, over the wire.
        let store = ThreadOriginStore(directory: origins)
        var copied = ""
        #expect(try await ThreadTranscript.copy(fetch: { request in
            guard case .transcriptSnapshot(_, let cursor) = request else { throw CancellationError() }
            let page = engine == "pi" ? PiSessionFile.transcriptSnapshot(file: file, sessionID: "s", beforeEntryID: cursor, origins: store)
                : KestrelSessionFile.transcriptSnapshot(transcript: file, sessionID: "s", beforeEntryID: cursor, origins: store)
            return try JSONDecoder().decode(NativeThreadResult.self, from: JSONEncoder().encode(page))
        }, to: { copied = $0 }))
        #expect(copied == expected)
    }

    /// A steered delivery stays in its turn after its origin rotated out; a receipt from before that was kept opens one, as then.
    @Test(arguments: [true, false])
    func aReceiptKeepsThatTheDeliveryWasSteered(steered: Bool) throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = NativeWorkReport(work: 1, title: "Docs", status: .finished, body: "done", threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let store = ThreadOriginStore(directory: dir)
        store.recordReport(NativeWorkReportBatch(prompt: "done", reports: [(0, report)]), sessionID: "s", entryID: "user:2", operationID: UUID(), steered: steered)
        store.flush()
        let page = PiSessionPreview.page([RPCMessage(role: "user", content: [.text("go")], timestamp: 1),
                                          RPCMessage(role: "user", content: [.text("done")], timestamp: 2)],
                                         model: nil, thinking: nil, sessionID: "s", moreBefore: false, originStore: store)
        #expect(page.messages.last?.workReports == [report])
        #expect(page.messages.last?.origin == (steered ? .steered : nil))
    }
}
