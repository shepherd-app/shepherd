import Foundation
import Testing
import ShepherdTestKit
@testable import ShepherdSessions

/// The usage cache over one session file: what pi wrote is parsed once, appends cost only their own
/// bytes, and a rewrite is noticed. Counts bytes read, never timings.
@Suite("Project usage cache")
struct ProjectUsageCacheTests {
    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func call(_ id: String, input: Int, at ms: Double) throws -> String {
        try line(["type": "message", "id": id, "timestamp": "2027-01-15T08:00:00.000Z",
                  "message": ["role": "assistant", "provider": "anthropic", "model": "claude-sonnet", "timestamp": ms,
                              "content": [], "usage": ["input": input, "output": 10, "cacheRead": 0, "cacheWrite": 0,
                                                        "cost": ["total": 0]]]])
    }

    private func helperStarted(_ id: String) throws -> String {
        try line(["type": "custom", "customType": "shepherd-child", "id": "c-\(id)",
                  "data": ["id": id, "name": "scout", "role": "scout"]])
    }

    private func file(_ lines: [String]) throws -> URL {
        let dir = try makeScratchDirectory("usagecache")
        let url = dir.appendingPathComponent("s.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func anUnchangedFileIsNotReadAgainAndAnAppendCostsOnlyItsBytes() throws {
        let first = try call("a", input: 100, at: 1_000_000)
        let filler = Array(repeating: "filler line of an ordinary session entry, not spend", count: 200)
        let url = try file([first] + filler + [try call("b", input: 200, at: 2_000_000)])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let cache = ProjectUsageCache()

        let parsed = try #require(cache.parsedFile(at: url))
        #expect(parsed.records.map(\.tokens.input) == [100, 200])
        let size = try Data(contentsOf: url).count
        #expect(cache.bytesRead == size)

        _ = try #require(cache.parsedFile(at: url))
        #expect(cache.bytesRead == size, "an unchanged file was read again")

        let appended = try call("c", input: 300, at: 3_000_000)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(appended)\n\(try helperStarted("native-new"))\n".utf8))
        try handle.close()
        let grown = try #require(cache.parsedFile(at: url))
        #expect(grown.records.map(\.tokens.input) == [100, 200, 300])
        #expect(grown.helpers.map(\.id) == ["native-new"])
        #expect(cache.bytesRead - size < 4096, "an append of a few hundred bytes re-read the file")
        #expect(cache.bytesRead > size)
    }

    @Test func aPartialLineWaitsForItsNewlineAndARewriteIsParsedWhole() throws {
        let url = try file([try call("a", input: 100, at: 1_000_000)])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let cache = ProjectUsageCache()
        _ = try #require(cache.parsedFile(at: url))

        // pi mid-write: half a call, no newline yet.
        let next = try call("b", input: 400, at: 4_000_000)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(String(next.prefix(next.count / 2)).utf8))
        try handle.close()
        #expect(cache.parsedFile(at: url)?.records.map(\.tokens.input) == [100])

        let handle2 = try FileHandle(forWritingTo: url)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data((String(next.suffix(next.count - next.count / 2)) + "\n").utf8))
        try handle2.close()
        #expect(cache.parsedFile(at: url)?.records.map(\.tokens.input) == [100, 400])

        // Rewritten outright (a moved thread's file rewritten): the old spend is gone.
        try ((try call("z", input: 900, at: 9_000_000)) + "\n").write(to: url, atomically: true, encoding: .utf8)
        #expect(cache.parsedFile(at: url)?.records.map(\.tokens.input) == [900])
    }

    @Test func aMissingFileIsNilAndForgotten() throws {
        let url = try file([try call("a", input: 100, at: 1_000_000)])
        let cache = ProjectUsageCache()
        _ = try #require(cache.parsedFile(at: url))
        try FileManager.default.removeItem(at: url)
        #expect(cache.parsedFile(at: url) == nil)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }
}
