import Foundation
import os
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

    // MARK: The same answer as reading a file whole, a line at a time

    /// How session files were searched before: every line cut out, then looked through.
    private func linesOneByOne(_ data: Data, containing needle: Data) -> [[String: Any]] {
        data.split(separator: 0x0A).filter { $0.range(of: needle) != nil }
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
    }

    /// Every kind of line a session file, transcript or runtime log can hold, whole and broken.
    private func variedLines() throws -> [Data] {
        let spent: [String: Any] = ["input": 7, "output": 3, "cacheRead": 2, "cacheWrite": 1, "cost": ["total": 0.5]]
        let whole = try call("w", input: 11, at: 5_000_000)
        let muse: [String: Any] = ["record_type": "event", "payload_type": "runtime.session", "id": "r1", "recorded_at": 9e12, "stream": ["id": "m"],
                                   "payload": ["event": ["kind": "model_completed", "model": "muse-code",
                                                         "usage": ["input_tokens": 90, "output_tokens": 5, "cached_input_tokens": 40]]]]
        var lines = try [
            whole, whole, whole + "\r", "  " + whole + "\t", "\u{FEFF}" + whole, whole + whole, "[" + whole + "]", String(whole.dropLast(9)), String(whole.dropFirst(4)),
            whole.replacingOccurrences(of: #""usage":"#, with: #""usage" : "#), whole.replacingOccurrences(of: "usage", with: "us\\u0061ge"),
            helperStarted("native-a"), helperStarted("native-a"), helperStarted("native-b"), helperStarted("../x"), String(helperStarted("native-c").dropLast(3)),
            line(muse),
            line(["type": "message", "message": ["role": "user", "content": #"what is "usage" and "shepherd-child"?"#]]),
            line(["type": "message", "message": ["role": "user", "usage": spent]]),
            line(["type": "message", "id": "t", "timestamp": "2027-01-15T08:00:00Z", "message": ["role": "toolResult", "usage": spent]]),
            line(["role": "assistant", "provider": "p", "model": "m", "timestamp": 4_000_000, "usage": spent, "content": String(repeating: "long ", count: 60_000)]),
            line(["type": "usage", "id": "u", "kind": "warm", "provider": "p", "model": "p/m", "timestamp": "2027-01-15T08:00:00.500Z", "usage": spent]),
            line(["type": "compaction", "id": "c", "usage": spent]), line(["type": "branch_summary", "id": "b", "usage": spent]),
            line(["type": "message", "message": ["role": "assistant", "usage": ["input": 0]]]),
            line(["usage": 1]), line(["usage": NSNull()]), #""usage""#, #"{"usage""#, "", " ", "{}", "null", "\"usa", "ge\"", String(repeating: "x", count: 5_000),
        ].map { Data($0.utf8) }
        lines.append(Data([0xFF, 0xFE]) + Data(whole.utf8))
        lines.append(Data(whole.utf8.prefix(20)) + Data([0x00, 0xC3]) + Data(whole.utf8.dropFirst(20)))
        lines.append(whole.data(using: .utf16LittleEndian)!)
        return lines
    }

    private struct Shuffler: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }

    private func same(_ a: ProjectUsageReader.ParsedFile?, _ b: ProjectUsageReader.ParsedFile?) -> Bool {
        a?.records == b?.records && a?.helpers.map(\.id) == b?.helpers.map(\.id) && a?.helpers.map(\.name) == b?.helpers.map(\.name)
    }

    @Test func everyKindOfLineIsReadAsBeforeWhereverTheChunksFall() throws {
        let url = try file([])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var random = Shuffler(state: 0x9E37_79B9_7F4A_7C15), counted = 0
        for round in 0..<12 {
            // The first round is every line in order; the others are some of them, shuffled, half without a last newline.
            let lines = round == 0 ? try variedLines() : Array(try variedLines().shuffled(using: &random).prefix(round * 4))
            let data = Data(lines.joined(separator: [0x0A])) + (round.isMultiple(of: 2) ? Data([0x0A]) : Data())
            for needle in [#""usage""#, #""shepherd-child""#] {
                let new = ProjectUsageReader.lines(data, containing: Data(needle.utf8))
                #expect(new as NSArray == linesOneByOne(data, containing: Data(needle.utf8)) as NSArray, "round \(round), \(needle)")
            }
            try data.write(to: url)
            for format in [ProjectUsageReader.Format.pi, .transcript, .muse] {
                let whole = ProjectUsageReader.ParsedFile(records: ProjectUsageReader.records(data, format: format),
                                                          helpers: format == .pi ? ProjectUsageReader.helpers(data) : [])
                counted += whole.records.count + whole.helpers.count
                for chunk in [13, 4096, 1 << 20] {
                    let cache = ProjectUsageCache(chunkBytes: chunk)
                    #expect(same(cache.parsedFile(at: url, format: format), whole), "round \(round), \(format), chunks of \(chunk)")
                    #expect(cache.bytesRead == data.count)
                }
            }
        }
        #expect(counted > 100, "the fixtures hold spend")
    }

    @Test func aFileReadWithAHalfWrittenLastLineCostsOnlyTheRestOfIt() throws {
        let url = try file([try call("a", input: 1, at: 1_000_000), String(repeating: "x", count: 20_000)])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let next = try call("b", input: 2, at: 2_000_000)
        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }
        try append(String(next.prefix(50)))
        let cache = ProjectUsageCache(chunkBytes: 512)
        #expect(cache.parsedFile(at: url)?.records.map(\.tokens.input) == [1])
        let first = cache.bytesRead
        try append(String(next.dropFirst(50)) + "\n")
        #expect(cache.parsedFile(at: url)?.records.map(\.tokens.input) == [1, 2])
        #expect(cache.bytesRead - first < 4096, "the whole file was read again")
        // Cut short, then gone.
        try Data("\(next)\n".utf8).write(to: url)
        #expect(cache.parsedFile(at: url)?.records.map(\.tokens.input) == [2])
        try FileManager.default.removeItem(at: url)
        #expect(cache.parsedFile(at: url) == nil)
    }

    // MARK: Files side by side

    /// Holds each reader until `width` of them are reading, and remembers the most there were and what was read.
    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition(), width: Int
        private var waiting = 0, round = 0
        private(set) var most = 0, read: [URL] = [], gaveUp = false
        init(width: Int) { self.width = width }

        func enter(_ url: URL) {
            condition.withLock {
                read.append(url)
                waiting += 1
                most = max(most, waiting)
                let mine = round
                if waiting >= width {
                    waiting = 0
                    round += 1
                    condition.broadcast()
                }
                while round == mine, !gaveUp {
                    if !condition.wait(until: Date(timeIntervalSinceNow: 30)) { gaveUp = true; condition.broadcast() }
                }
            }
        }
    }

    /// `count` files, the first the longest (so the last to be done), each with a call of its own and one they all hold.
    private func files(_ count: Int) throws -> (folder: URL, files: [URL]) {
        let folder = try makeScratchDirectory("usagefiles")
        let files = try (0..<count).map { index in
            let url = folder.appendingPathComponent("\(index).jsonl")
            let filler = Array(repeating: "filler", count: (count - index) * 200)
            let lines = [try call("shared", input: 5, at: 1_000)] + filler + [try call("own", input: 100 + index, at: 2_000)]
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            return url
        }
        return (folder, files)
    }

    @Test func filesAreReadAFewAtATimeAndAnsweredInTheOrderAsked() throws {
        let (folder, files) = try files(12)
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appendingPathComponent("missing.jsonl")
        let gate = Gate(width: 3)
        let cache = ProjectUsageCache(readers: 3, willRead: { gate.enter($0) })
        let groups = [Array(files[0..<5]), [], [missing], Array(files[5...])]
        let parsed = cache.parsedFiles(groups.map { $0.map { ($0, .pi) } })
        #expect(gate.most == 3 && !gate.gaveUp, "three at a time, never more")
        #expect(Set(gate.read) == Set(files) && gate.read.count == files.count)
        let serial = ProjectUsageCache()
        #expect(parsed.map(\.count) == groups.map(\.count))
        for (group, answers) in zip(groups, parsed) {
            for (url, answer) in zip(group, answers) { #expect(same(answer, serial.parsedFile(at: url)), "\(url.lastPathComponent)") }
        }
        #expect(parsed[2][0] == nil)
        #expect(ProjectUsageCache().parsedFiles([]).isEmpty)
        #expect(ProjectUsageCache.defaultReaders <= 4)
    }

    @Test func aFileTwoReadersWantAtOnceIsReadOnce() throws {
        let (folder, files) = try files(6)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = Gate(width: 1)
        let cache = ProjectUsageCache(readers: 2, willRead: { gate.enter($0) })
        // Each file twice in one read, by two callers at once.
        let asked = [(files + files).map { (url: $0, format: ProjectUsageReader.Format.pi) }]
        let both = DispatchGroup()
        let answers = OSAllocatedUnfairLock<[[ProjectUsageReader.ParsedFile?]]>(initialState: [])
        for _ in 0..<2 {
            DispatchQueue.global().async(group: both) {
                let parsed = cache.parsedFiles(asked)[0]
                answers.withLock { $0.append(parsed) }
            }
        }
        both.wait()
        #expect(gate.read.count == files.count)
        #expect(cache.bytesRead == (try files.reduce(0) { $0 + (try Data(contentsOf: $1)).count }))
        let collected = answers.withLock { $0 }
        for parsed in collected {
            #expect(parsed.map { $0?.records.last?.tokens.input } == (0..<12).map { 100 + $0 % 6 })
        }
        #expect(collected.count == 2)
    }
}
