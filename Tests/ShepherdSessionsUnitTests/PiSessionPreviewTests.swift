import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import ShepherdProtocol
@testable import ShepherdSessions

/// A restored thread read from pi's session file while its pi starts: the page pi's first
/// snapshot will hold, with the same ids, read from the end of the file.
@Suite("Pi session preview")
struct PiSessionPreviewTests {
    /// Writes a session file: pi's header, then one JSON line per entry.
    private func sessionFile(_ entries: [[String: Any]], extraLines: [String] = []) throws -> (URL, () -> Void) {
        let dir = try makeTempDirectory()
        let url = dir.appendingPathComponent("2026-09-24T00-00-00-000Z_s.jsonl")
        var text = #"{"type":"session","version":3,"id":"s","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/w"}"# + "\n"
        for entry in entries {
            text += String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self) + "\n"
        }
        for line in extraLines { text += line + "\n" }
        try Data(text.utf8).write(to: url)
        return (url, { try? FileManager.default.removeItem(at: dir) })
    }

    /// A linear conversation: entry `i` is a message whose parent is entry `i - 1`.
    private func chain(_ messages: [[String: Any]], first: String? = nil) -> [[String: Any]] {
        var parent: Any = first ?? NSNull()
        return messages.enumerated().map { index, message in
            defer { parent = "e\(index)" }
            return ["type": "message", "id": "e\(index)", "parentId": parent, "timestamp": "2026-09-24T00:00:00.000Z", "message": message]
        }
    }

    private func user(_ text: String, at ms: Double) -> [String: Any] { ["role": "user", "content": text, "timestamp": ms] }
    private func reply(_ text: String, at ms: Double, call: String? = nil) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": text]]
        if let call { content.append(["type": "toolCall", "id": call, "name": "bash", "arguments": ["command": "ls"]]) }
        return ["role": "assistant", "content": content, "provider": "anthropic", "model": "claude-x", "stopReason": call == nil ? "stop" : "toolUse", "timestamp": ms]
    }
    private func result(_ call: String, _ text: String, at ms: Double) -> [String: Any] {
        ["role": "toolResult", "toolCallId": call, "toolName": "bash", "content": [["type": "text", "text": text]], "isError": false, "timestamp": ms]
    }

    /// What pi's thread serves for the same messages, page for page.
    private func served(_ messages: [[String: Any]], like preview: NativeThreadSnapshot) throws -> [NativeThreadMessage] {
        let decoded = try JSONDecoder().decode([RPCMessage].self, from: JSONSerialization.data(withJSONObject: messages))
        let history = RPCThreadState.projectHistory(decoded)
        var page = PiSessionPreview.empty(sessionID: "s", model: preview.model, thinking: preview.thinking)
        RPCThreadState.fillPage(&page, from: history, end: history.count)
        return page.messages
    }

    @Test func aPreviewHoldsPisPageWithItsIDsModelAndThinking() throws {
        let messages = [user("fix it", at: 1000), reply("on it", at: 2000, call: "c1"), result("c1", "a\nb", at: 3000), reply("done", at: 4000)]
        let entries = [["type": "thinking_level_change", "id": "t0", "parentId": NSNull(), "timestamp": "2026-09-24T00:00:00.000Z", "thinkingLevel": "high"]]
            + chain(messages, first: "t0")
        let (url, remove) = try sessionFile(entries)
        defer { remove() }

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        #expect(preview.generation == PiSessionPreview.generation && preview.piSessionID == "s" && !preview.running)
        #expect(preview.model == "anthropic/claude-x" && preview.thinking == "high")
        #expect(preview.messages == (try served(messages, like: preview)))
        #expect(preview.messages.map(\.entryID) == ["user:1000", "assistant:2000", "t:c1", "assistant:4000"])
        #expect(preview.messages[2].argumentsText == #"{"command":"ls"}"# && preview.messages[2].startedAt == 2000)
        #expect(preview.olderCursor == nil && preview.supportedActions.contains("send"))
    }

    /// A resuming thread draws the design references the user sent there as chips, from the
    /// origins its session kept, before pi serves; any other message carrying the fence shows it.
    @Test func aPreviewDrawsOnlyTheUsersOwnReferences() throws {
        let copy = UUID().uuidString
        let fence = try #require(DesignReferenceFence.fenced([DesignReferenceRecord(ref: "shepherd-design-ref://local/d1/A.dc.html@4",
                                                                                   design: "Checkout", payload: copy)]))
        let mine = fence + "Build it.\n\n1 design reference attached.", other = fence + "from another agent"
        let (url, remove) = try sessionFile(chain([user(mine, at: 1000), reply("ok", at: 2000), user(other, at: 3000)]))
        defer { remove() }
        let origins = url.deletingLastPathComponent().appendingPathComponent("thread-origins", isDirectory: true)
        let store = ThreadOriginStore(directory: origins)
        store.save(sessionID: "s", records: [("user:1000", ThreadOriginStore.Record(references: [copy]))],
                   generation: store.loadSession(sessionID: "s").generation)
        store.flush()

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", origins: origins))
        let users = preview.messages.filter { $0.role == "user" }
        #expect(users.first?.blocks.first?.text == "Build it.\n\n1 design reference attached.")
        #expect(users.first?.designReferences?.map(\.payload) == [copy])
        #expect(users.last?.blocks.first?.text == other && users.last?.designReferences == nil)
        let bare = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))
        #expect(bare.messages.first?.blocks.first?.text == mine, "no origins: shown as text")
    }

    @Test func aPreviewRestoresTheFleetResultIDAndTheSendFromDisk() throws {
        let (url, remove) = try sessionFile(chain([user("Result", at: 1000)]))
        defer { remove() }
        let origins = url.deletingLastPathComponent().appendingPathComponent("thread-origins", isDirectory: true)
        let id = UUID(), operation = UUID()
        let store = ThreadOriginStore(directory: origins)
        var record = ThreadOriginStore.Record()
        record.fleetResultID = id
        record.operationID = operation
        store.save(sessionID: "s", records: [("user:1000", record)], generation: store.loadSession(sessionID: "s").generation)
        store.flush()

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", origins: origins))
        let row = try #require(preview.messages.first)
        #expect(row.fleetResultID == id && row.blocks.first?.text == "Result")
        #expect(row.operationID == operation, "a Project's wake-up stays recognizable before its coordinator relaunches")
    }

    /// A long session: only its end is read, and the page is pi's newest page, with older
    /// history behind the cursor.
    @Test func aLongSessionPreviewsItsNewestPageFromTheEnd() throws {
        let bulk = String(repeating: "output line\n", count: 2000)
        var messages: [[String: Any]] = []
        for turn in 0..<40 {
            let t = Double(turn) * 100
            messages += [user("turn \(turn)", at: t + 1), reply("running", at: t + 2, call: "c\(turn)"), result("c\(turn)", bulk, at: t + 3)]
        }
        let (url, remove) = try sessionFile(chain(messages))
        defer { remove() }
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int > PiSessionPreview.initialWindow)

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        let expected = try served(messages, like: preview)
        #expect(!expected.isEmpty && preview.messages == expected)
        #expect(preview.olderCursor == expected.first?.entryID)
    }

    /// The newest line is the leaf: an abandoned branch stays out, as it does in pi.
    @Test func onlyTheCurrentBranchIsShown() throws {
        var entries = chain([user("first", at: 1), reply("one", at: 2), user("abandoned", at: 3)])
        entries.append(["type": "message", "id": "b0", "parentId": "e1", "timestamp": "2026-09-24T00:00:00.000Z", "message": user("instead", at: 4)])
        entries.append(["type": "message", "id": "b1", "parentId": "b0", "timestamp": "2026-09-24T00:00:00.000Z", "message": reply("two", at: 5)])
        let (url, remove) = try sessionFile(entries)
        defer { remove() }

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        #expect(preview.messages.map(\.entryID) == ["user:1", "assistant:2", "user:4", "assistant:5"])
    }

    /// A conversation whose thinking level was set to `levels` in turn, each change followed by
    /// a run of turns (`filler` characters of tool output each), then a full page of short turns,
    /// so no change sits on the page: the level pi resumes with is the newest change.
    private func sessionChangingThinking(_ levels: [String], turnsBetween: Int, filler: Int) -> [[String: Any]] {
        var entries: [[String: Any]] = []
        var parent: Any = NSNull()
        var ms = 0.0
        func add(_ entry: [String: Any]) {
            var entry = entry
            let id = "x\(entries.count)"
            entry["id"] = id
            entry["parentId"] = parent
            entry["timestamp"] = "2026-09-24T00:00:00.000Z"
            entries.append(entry)
            parent = id
        }
        func turns(_ count: Int, filler: Int) {
            for _ in 0..<count {
                ms += 10
                add(["type": "message", "message": user("go", at: ms)])
                add(["type": "message", "message": reply("reading", at: ms + 1, call: "c\(ms)")])
                // Output that quotes a level change is not one.
                let quoted = #"{"type":"thinking_level_change","id":"q","thinkingLevel":"off"}"#
                add(["type": "message", "message": result("c\(ms)", quoted + String(repeating: "x", count: filler), at: ms + 2)])
            }
        }
        for level in levels {
            add(["type": "thinking_level_change", "thinkingLevel": level])
            turns(turnsBetween, filler: filler)
        }
        turns(RPCThreadState.pageSize, filler: 0)
        return entries
    }

    /// pi resumes with the newest thinking level on the path, even when it was set long before
    /// the page, far back in a long file, with output quoting a change after it.
    @Test(arguments: [(3, 0), (40, 30_000)])
    func aThinkingLevelSetBeforeThePageIsTheOnePiResumesWith(turnsBetween: Int, filler: Int) throws {
        let (url, remove) = try sessionFile(sessionChangingThinking(["high", "max"], turnsBetween: turnsBetween, filler: filler))
        defer { remove() }

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        #expect(preview.thinking == "max")
        #expect(preview.messages.count == RPCThreadState.pageSize)
    }

    /// Each page of Copy Transcript reads the whole file, so only the byte budget ends one, never a row count.
    @Test(arguments: [(count: 120, padding: 0, pages: 1), (count: 1_000, padding: 260, pages: 2)], ["pi", "harness"])
    func aTranscriptIsCopiedInOrderInAsFewPagesAsFit(size: (count: Int, padding: Int, pages: Int), engine: String) throws {
        let texts = (0..<size.count).map { "message \($0)" + String(repeating: "x", count: size.padding) }
        let messages = texts.enumerated().map { user($1, at: Double($0)) }
        let (url, remove) = try sessionFile(engine == "pi" ? chain(messages) : messages)
        defer { remove() }

        var pages: [[NativeThreadMessage]] = []
        var cursor: String?
        repeat {
            let result = engine == "pi" ? PiSessionFile.transcriptSnapshot(file: url, sessionID: "s", beforeEntryID: cursor, origins: nil)
                : KestrelSessionFile.transcriptSnapshot(transcript: url, sessionID: "s", beforeEntryID: cursor, origins: nil)
            guard case .snapshot(let page) = result else { Issue.record("no page: \(result)"); return }
            #expect(RPCThreadState.bytes(page) <= RPCThreadState.snapshotLimit)
            pages.insert(page.messages, at: 0)
            cursor = page.olderCursor
        } while cursor != nil && pages.count < size.count

        #expect(pages.count == size.pages)
        #expect(pages.joined().map { $0.blocks.map(\.text).joined() } == texts)
    }

    /// A fleet digest draws no level, so its preview neither searches back for one nor passes on the head's.
    @Test func aPreviewThatFindsNoLevelHasTheSamePageWithoutIt() throws {
        let (url, remove) = try sessionFile(sessionChangingThinking(["high"], turnsBetween: 40, filler: 30_000))
        defer { remove() }

        let full = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 64 * 1024, maxWindow: 64 << 20))
        let digest = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 64 * 1024, maxWindow: 64 << 20,
                                                            findsLevel: false))

        #expect(full.thinking == "high")
        #expect(digest.thinking == nil)
        #expect(digest.messages == full.messages)
        #expect(digest.model == full.model)
    }

    /// After a compaction pi's context is its summary, the entries it kept, and what followed;
    /// the thread shows the compaction where it happened, after the entries it kept.
    @Test func aCompactionKeepsWhatPiKeeps() throws {
        var entries = chain((0..<6).map { user("m\($0)", at: Double($0 + 1)) })
        entries.append(["type": "compaction", "id": "c", "parentId": "e5", "timestamp": "2026-09-24T00:00:01.500Z",
                        "summary": "earlier work", "firstKeptEntryId": "e4", "tokensBefore": 10])
        entries.append(["type": "message", "id": "after", "parentId": "c", "timestamp": "2026-09-24T00:00:02.000Z",
                        "message": user("after", at: 1_790_208_002_000)])
        let (url, remove) = try sessionFile(entries)
        defer { remove() }

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        #expect(preview.messages.map(\.entryID) == ["user:5", "user:6", "compactionSummary:1790208001500", "user:1790208002000"])
        #expect(preview.messages[2].compaction == NativeCompaction(phase: .done, tokensBefore: 10, summary: "earlier work"))
        #expect(preview.olderCursor == nil)
    }

    /// Custom messages follow the thread's rules, a context edit replaces its target's content,
    /// and lines that are not JSON are skipped.
    @Test func customMessagesEditsAndBrokenLinesFollowPisProjection() throws {
        var entries = chain([user("hello", at: 1), reply("draft", at: 2)])
        entries.append(["type": "custom_message", "id": "note", "parentId": "e1", "timestamp": "2026-09-24T00:00:00.100Z",
                        "customType": "note", "content": "shown", "display": true])
        entries.append(["type": "custom_message", "id": "hidden", "parentId": "note", "timestamp": "2026-09-24T00:00:00.200Z",
                        "customType": "memo", "content": "model only", "display": false])
        entries.append(["type": "context_edit", "id": "edit", "parentId": "hidden", "timestamp": "2026-09-24T00:00:00.300Z",
                        "targetId": "e1", "replacement": ["content": "edited"]])
        let (url, remove) = try sessionFile(entries, extraLines: ["{not json", #"{"type":"message","id":"torn"#])
        defer { remove() }

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        #expect(preview.messages.map(\.entryID) == ["user:1", "assistant:2", "custom:1790208000100"])
        #expect(preview.messages[1].blocks.map(\.text) == ["edited"])
        #expect(preview.messages[2].blocks.map(\.text) == ["shown"])
    }

    /// A session nobody has spoken in yet is a known-empty thread; anything that is not pi's is
    /// no preview at all.
    @Test func aSeededSessionIsEmptyAndAnythingElseIsNoPreview() throws {
        let (seeded, remove) = try sessionFile([])
        defer { remove() }
        let empty = try #require(PiSessionPreview.snapshot(file: seeded, sessionID: "s"))
        #expect(empty.messages.isEmpty && empty.olderCursor == nil)

        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = dir.appendingPathComponent("other.jsonl")
        try Data(#"{"type":"message","id":"x"}"#.utf8).write(to: other)
        #expect(PiSessionPreview.snapshot(file: other, sessionID: "s") == nil)
        #expect(PiSessionPreview.snapshot(file: dir.appendingPathComponent("missing.jsonl"), sessionID: "s") == nil)
    }

    /// A file in an older format (entries without ids, "hookMessage" roles) is no preview:
    /// pi rewrites it when it loads it, and the thread waits for pi until then.
    @Test(arguments: [
        #"{"type":"session","id":"s","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/w"}"#,
        #"{"type":"session","version":2,"id":"s","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/w"}"#,
    ])
    func aSessionInAnOlderFormatIsNoPreview(header: String) throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("old.jsonl")
        let message = #"{"type":"message","timestamp":"2026-09-24T00:00:00.000Z","message":{"role":"user","content":"hi","timestamp":1}}"#
        try Data((header + "\n" + message + "\n").utf8).write(to: url)

        #expect(PiSessionPreview.snapshot(file: url, sessionID: "s") == nil)
    }

    /// A newest entry longer than the largest window the reader reads: the thread is unknown,
    /// never shown as a new, empty one.
    @Test func aNewestEntryBeyondTheLargestWindowIsNoPreview() throws {
        let messages = [user("go", at: 1), reply("reading", at: 2, call: "c"), result("c", String(repeating: "x", count: 8192), at: 3)]
        let (url, remove) = try sessionFile(chain(messages))
        defer { remove() }

        #expect(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 1024, maxWindow: 4096) == nil)
        #expect(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 1024, maxWindow: 16384)?.messages.count == 3)
    }

    /// One tool result bigger than the first window: the reader looks further back.
    @Test func aPageThatReachesPastTheWindowIsReadFurtherBack() throws {
        let huge = String(repeating: "x", count: PiSessionPreview.initialWindow * 3 / 2)
        let messages = [user("go", at: 1), reply("reading", at: 2, call: "c"), result("c", huge, at: 3)]
        let (url, remove) = try sessionFile(chain(messages))
        defer { remove() }

        let preview = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s"))

        #expect(preview.messages.map(\.entryID) == (try served(messages, like: preview)).map(\.entryID))
        #expect(preview.messages.contains { $0.entryID == "user:1" })
    }

    @Test func previewCacheMatchesColdReadAfterPermissionRevocationAndSameSizeMtimeRestore() throws {
        let dir = try makeTempDirectory()
        defer {
            _ = chmod(dir.path, 0o755)
            try? FileManager.default.removeItem(at: dir)
        }
        let cwd = "/cache-perm-test"
        let folder = dir.appendingPathComponent(PiSessionFolder.name(forCwd: cwd), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { _ = chmod(folder.path, 0o755) }

        let sid = "perm-s-\(UUID().uuidString)"
        let url = folder.appendingPathComponent("2026-12-01_\(sid).jsonl")
        defer { _ = chmod(url.path, 0o644) }

        // Build two exact-same-size files with different thinking levels ("abcd" vs "wxyz")
        func sessionBytes(level: String) throws -> Data {
            let entries = sessionChangingThinking([level], turnsBetween: 2, filler: 2048)
            var text = #"{"type":"session","version":3,"id":"\#(sid)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"\#(cwd)"}"# + "\n"
            for entry in entries {
                text += String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self) + "\n"
            }
            return Data(text.utf8)
        }

        // 1. In-place same-size edit with restored mtime (same inode, size, and mtime; only ctime advances)
        try sessionBytes(level: "abcd").write(to: url)
        var beforeStat = stat()
        #expect(stat(url.path, &beforeStat) == 0)
        let first = try #require(PiSessionPreview.snapshot(file: url, sessionID: sid, initialWindow: 4096, maxWindow: 64 << 20))
        #expect(first.thinking == "abcd")

        let replacement = try sessionBytes(level: "wxyz")
        #expect(replacement.count == Int(beforeStat.st_size))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: replacement)
        try handle.close()
        // Restore original mtime/atime so inode, size, and mtime all match; only ctime changed.
        var times = [
            timeval(tv_sec: beforeStat.st_atimespec.tv_sec, tv_usec: Int32(beforeStat.st_atimespec.tv_nsec / 1000)),
            timeval(tv_sec: beforeStat.st_mtimespec.tv_sec, tv_usec: Int32(beforeStat.st_mtimespec.tv_nsec / 1000)),
        ]
        #expect(utimes(url.path, &times) == 0)
        var afterStat = stat()
        #expect(stat(url.path, &afterStat) == 0 && afterStat.st_ino == beforeStat.st_ino && afterStat.st_size == beforeStat.st_size)
        let afterSameSize = try #require(PiSessionPreview.snapshot(file: url, sessionID: sid, initialWindow: 4096, maxWindow: 64 << 20))
        #expect(afterSameSize.thinking == "wxyz", "in-place same-size edit with restored mtime must invalidate cache via ctime")

        // 2. Warm file() cache, then chmod 111 and 000 on parent directory
        #expect(PiSessionPreview.file(sessionID: sid, cwd: cwd, sessionsRoot: dir) == url)
        #expect(chmod(folder.path, 0o111) == 0)
        #expect(PiSessionPreview.file(sessionID: sid, cwd: cwd, sessionsRoot: dir) == nil, "chmod 111 parent must match cold contentsOfDirectory nil")
        #expect(chmod(folder.path, 0o000) == 0)
        #expect(PiSessionPreview.file(sessionID: sid, cwd: cwd, sessionsRoot: dir) == nil, "chmod 000 parent must return nil")
        #expect(chmod(folder.path, 0o755) == 0)

        // 3. Warm file() cache, then revoke file read permission (chmod 000)
        #expect(PiSessionPreview.file(sessionID: sid, cwd: cwd, sessionsRoot: dir) == url)
        #expect(chmod(url.path, 0o000) == 0)
        #expect(PiSessionPreview.snapshot(file: url, sessionID: sid, initialWindow: 4096, maxWindow: 64 << 20) == nil)
        #expect(chmod(url.path, 0o644) == 0)
    }

    @Test func previewCacheKeysDistinguishCanonicallyEquivalentNFCAndNFDBytes() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let nfcCwd = "/work/caf\u{00E9}"
        let nfdCwd = "/work/cafe\u{0301}"
        #expect(nfcCwd == nfdCwd && Data(nfcCwd.utf8) != Data(nfdCwd.utf8))
        let nfcFolder = dir.appendingPathComponent(PiSessionFolder.name(forCwd: nfcCwd), isDirectory: true)
        let nfdFolder = dir.appendingPathComponent(PiSessionFolder.name(forCwd: nfdCwd), isDirectory: true)
        try FileManager.default.createDirectory(at: nfcFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nfdFolder, withIntermediateDirectories: true)
        let sid = "nfc-nfd-\(UUID().uuidString)"
        let url = nfcFolder.appendingPathComponent("2026-12-01_\(sid).jsonl")
        let entries = sessionChangingThinking(["low"], turnsBetween: 1, filler: 128)
        var text = #"{"type":"session","version":3,"id":"\#(sid)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"\#(nfcCwd)"}"# + "\n"
        for entry in entries {
            text += String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self) + "\n"
        }
        try Data(text.utf8).write(to: url)
        #expect(PiSessionPreview.file(sessionID: sid, cwd: nfcCwd, sessionsRoot: dir) == url)
        let expectedNFD = (try? FileManager.default.contentsOfDirectory(atPath: nfdFolder.path))?
            .first(where: { $0.hasSuffix("_\(sid).jsonl") })
            .map { nfdFolder.appendingPathComponent($0) }
        #expect(PiSessionPreview.file(sessionID: sid, cwd: nfdCwd, sessionsRoot: dir) == expectedNFD)
    }

    @Test func previewCacheInvalidatesWhenSessionFileChanges() throws {
        let entries = sessionChangingThinking(["low"], turnsBetween: 2, filler: 2048)
        let (url, remove) = try sessionFile(entries)
        defer { remove() }

        let first = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 4096, maxWindow: 64 << 20))
        #expect(first.thinking == "low")
        // Second read hits the stat-validated cache and returns the same result.
        let cached = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 4096, maxWindow: 64 << 20))
        #expect(cached == first)

        // Append a thinking level change and a new message: stat changes so cache must invalidate.
        let updated = sessionChangingThinking(["low", "high"], turnsBetween: 2, filler: 2048)
        var text = #"{"type":"session","version":3,"id":"s","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/w"}"# + "\n"
        for entry in updated {
            text += String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self) + "\n"
        }
        try Data(text.utf8).write(to: url)
        let after = try #require(PiSessionPreview.snapshot(file: url, sessionID: "s", initialWindow: 4096, maxWindow: 64 << 20))
        #expect(after.thinking == "high")
    }
}

/// Regression tests for `PiSessionFile.installMove` and `PiSessionFile.hasMoveHistory` across
/// opaque/encrypted reasoning blocks, prior move dividers, and image payload validation.
@Suite("Pi move history")
struct PiMoveHistoryTests {
    private static let sessionID = "move-history-session"
    private static let validPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    private static let validGIF = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
    private static let validJPEG = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="
    private static let validWebP = "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA="
    private static let validPNGHash = "2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae"

    @Test func unsafeSuffixMatchRefusesWithoutRemovingHistoryOrDirectoryContents() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try #require(PiSessionFile.installMove(nil, sessionID: Self.sessionID, cwd: root.path, sessionsRoot: root, note: nil))
        let original = try Data(contentsOf: first.file)
        let stale = first.file.deletingLastPathComponent().appendingPathComponent("other_\(Self.sessionID).jsonl")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: false)
        let unrelated = stale.appendingPathComponent("keep")
        try Data([7]).write(to: unrelated)
        #expect(PiSessionFile.installMove(nil, sessionID: Self.sessionID, cwd: root.path, sessionsRoot: root, note: "move") == nil)
        #expect(try Data(contentsOf: first.file) == original)
        #expect(try Data(contentsOf: unrelated) == Data([7]))
    }

    private func runMove(_ body: String) throws -> (installResumes: Bool, reopenResumes: Bool, file: URL, remove: () -> Void) {
        let dir = try makeTempDirectory()
        let cwd = dir.appendingPathComponent("work", isDirectory: true)
        let root = dir.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("source.jsonl")
        let header = #"{"type":"session","version":3,"id":"\#(Self.sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/origin"}"#
        let contents = body.isEmpty ? header + "\n" : header + "\n" + body + "\n"
        try Data(contents.utf8).write(to: source)
        let installed = try #require(PiSessionFile.installMove(source, sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root, note: "Moved to Mac mini"))
        let dest = try #require(PiSessionFile.file(sessionID: Self.sessionID, cwd: cwd.path, sessionsRoot: root))
        #expect(installed.file == dest, "install reports where it kept the conversation")
        let reopen = PiSessionFile.hasMoveHistory(dest, sessionID: Self.sessionID)
        return (installed.resumes, reopen, dest, { try? FileManager.default.removeItem(at: dir) })
    }

    private func hasHistoryDirectly(_ body: String) throws -> Bool {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("2026-09-24T00-00-00-000Z_\(Self.sessionID).jsonl")
        let header = #"{"type":"session","version":3,"id":"\#(Self.sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"/w"}"#
        try Data((header + "\n" + body + "\n").utf8).write(to: file)
        return PiSessionFile.hasMoveHistory(file, sessionID: Self.sessionID)
    }

    // MARK: Opaque / encrypted reasoning blocks

    @Test(arguments: [
        ("anthropic redacted",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"[Reasoning redacted]","thinkingSignature":"EmwKAhgBEgyQ3Zb0","redacted":true}]}}"#),
        ("anthropic omitted",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"ErUBCkYIBxgCKkDx"}]}}"#),
        ("openai responses encrypted",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"gAAAAB\"}"}]}}"#),
        ("chat completions encrypted details",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"[{\"type\":\"reasoning.encrypted\",\"id\":\"r1\",\"data\":\"gAAAAB\",\"format\":\"openai-responses-v1\",\"index\":0}]"}]}}"#),
        ("openai responses summary in signature",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"Plan the fix.\"}]}"}]}}"#),
        ("chat completions summary detail",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"[{\"type\":\"reasoning.summary\",\"summary\":\"Read the config.\",\"index\":0}]"}]}}"#),
        ("context edit adds opaque reasoning",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[]}}"# + "\n"
             + #"{"type":"context_edit","id":"e","parentId":"m","targetId":"m","replacement":{"content":[{"type":"thinking","thinking":"","thinkingSignature":"ErUBCkYIBxgCKkDx"}]}}"#),
    ] as [(String, String)])
    func validOpaqueReasoningCountsAsResumeHistory(name: String, body: String) throws {
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(outcome.installResumes, "\(name) on install")
        #expect(outcome.reopenResumes, "\(name) on reopen")
    }

    @Test(arguments: [
        ("missing fields",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking"}]}}"#),
        ("empty signature",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":""}]}}"#),
        ("whitespace signature",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"   "}]}}"#),
        ("redacted without signature",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"[Reasoning redacted]","redacted":true}]}}"#),
        ("redacted with whitespace signature",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"[Reasoning redacted]","thinkingSignature":"  ","redacted":true}]}}"#),
        ("bare redacted placeholder",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"[Reasoning redacted]"}]}}"#),
        ("openai reasoning without encrypted content",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[]}"}]}}"#),
        ("openai reasoning with blank encrypted content",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"  \"}"}]}}"#),
        ("wrong json object type",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"other\",\"encrypted_content\":\"gAAAAB\"}"}]}}"#),
        ("malformed json object",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{bad"}]}}"#),
        ("malformed json array",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"[bad"}]}}"#),
        ("empty json object",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{}"}]}}"#),
        ("empty json array",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"[]"}]}}"#),
        ("encrypted detail with empty data",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"[{\"type\":\"reasoning.encrypted\",\"data\":\"  \"}]"}]}}"#),
        ("non-reasoning detail array",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"[{\"type\":\"other\",\"data\":\"gAAAAB\"}]"}]}}"#),
        ("plaintext reasoning_content field marker",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"reasoning_content"}]}}"#),
        ("plaintext reasoning field marker",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"reasoning"}]}}"#),
        ("plaintext reasoning_text field marker",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"reasoning_text"}]}}"#),
        ("non-string signature",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":123}]}}"#),
        ("user message opaque thinking",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"thinking","thinking":"","thinkingSignature":"ErUBCkYIBxgCKkDx"}]}}"#),
        ("context edit deletes opaque reasoning",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"ErUBCkYIBxgCKkDx"}]}}"# + "\n"
             + #"{"type":"context_edit","id":"e","parentId":"m","targetId":"m","replacement":null}"#),
        ("context edit clears opaque reasoning",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"ErUBCkYIBxgCKkDx"}]}}"# + "\n"
             + #"{"type":"context_edit","id":"e","parentId":"m","targetId":"m","replacement":{"content":[]}}"#),
    ] as [(String, String)])
    func emptyOrMalformedReasoningDoesNotProveResume(name: String, body: String) throws {
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(!outcome.installResumes, "\(name) on install")
        #expect(!outcome.reopenResumes, "\(name) on reopen")
    }

    // MARK: Prior move markers and branch isolation

    @Test(arguments: [
        ("legacy rows before linked prior move marker",
         #"{"type":"message","id":"m","message":{"role":"user","content":"earlier work"}}"# + "\n"
             + #"{"type":"thinking_level_change","id":"level","thinkingLevel":"high"}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":"level","customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("legacy v1 row without id before null-parented move marker",
         #"{"type":"message","message":{"role":"user","content":"earlier work"}}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("tree history before null-parented move marker",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":"earlier work"}}"# + "\n"
             + #"{"type":"message","id":"a","parentId":"m","message":{"role":"assistant","content":"done"}}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("tree history before unparented move marker",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":"earlier work"}}"# + "\n"
             + #"{"type":"message","id":"a","parentId":"m","message":{"role":"assistant","content":"done"}}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","customType":"shepherd.move","content":"Moved"}"#),
        ("null-parented move marker followed by settings change",
         #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":"earlier work"}}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"# + "\n"
             + #"{"type":"thinking_level_change","id":"level","parentId":"mv1","thinkingLevel":"high"}"#),
        ("legacy row then linked move marker then legacy settings change",
         #"{"type":"message","id":"m","message":{"role":"user","content":"earlier work"}}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":"m","customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"# + "\n"
             + #"{"type":"thinking_level_change","id":"level","thinkingLevel":"high"}"#),
    ] as [(String, String)])
    func priorMoveMarkersNeverHideGenuineEarlierHistory(name: String, body: String) throws {
        #expect(try hasHistoryDirectly(body), "\(name) directly on disk")
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(outcome.installResumes, "\(name) on install")
        #expect(outcome.reopenResumes, "\(name) on reopen")
        #expect(PiSessionFile.transcript(file: outcome.file, sessionID: Self.sessionID, origins: nil)?.contains("earlier work") == true, "\(name) transcript")
    }

    @Test(arguments: [
        ("hidden sibling branch before linked move marker",
         #"{"type":"model_change","id":"root","parentId":null}"# + "\n"
             + #"{"type":"message","id":"hidden","parentId":"root","message":{"role":"user","content":"not on this branch"}}"# + "\n"
             + #"{"type":"thinking_level_change","id":"leaf","parentId":"root","thinkingLevel":"high"}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":"leaf","customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("hidden sibling branch before null-parented move marker",
         #"{"type":"model_change","id":"root","parentId":null}"# + "\n"
             + #"{"type":"message","id":"hidden","parentId":"root","message":{"role":"user","content":"not on this branch"}}"# + "\n"
             + #"{"type":"thinking_level_change","id":"leaf","parentId":"root","thinkingLevel":"high"}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("hidden separate root before linked move marker",
         #"{"type":"message","id":"hidden","parentId":null,"message":{"role":"user","content":"another root"}}"# + "\n"
             + #"{"type":"thinking_level_change","id":"leaf","parentId":null,"thinkingLevel":"high"}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":"leaf","customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("hidden separate root before null-parented move marker",
         #"{"type":"message","id":"hidden","parentId":null,"message":{"role":"user","content":"another root"}}"# + "\n"
             + #"{"type":"thinking_level_change","id":"leaf","parentId":null,"thinkingLevel":"high"}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("separate non-move root after earlier history and move marker",
         #"{"type":"message","id":"hidden","parentId":null,"message":{"role":"user","content":"old root"}}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"# + "\n"
             + #"{"type":"thinking_level_change","id":"leaf","parentId":null,"thinkingLevel":"high"}"#),
        ("orphaned branch before separate root and move marker",
         #"{"type":"message","id":"orphan","parentId":"missing","message":{"role":"user","content":"orphaned"}}"# + "\n"
             + #"{"type":"thinking_level_change","id":"leaf","parentId":null,"thinkingLevel":"high"}"# + "\n"
             + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#),
        ("only prior move markers",
         #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved 1"}],"display":true}"# + "\n"
             + #"{"type":"custom_message","id":"mv2","parentId":"mv1","customType":"shepherd.move","content":[{"type":"text","text":"Moved 2"}],"display":true}"#),
    ] as [(String, String)])
    func hiddenAndOrphanedBranchesStayExcludedAcrossMoveMarkers(name: String, body: String) throws {
        #expect(try !hasHistoryDirectly(body), "\(name) directly on disk")
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(!outcome.installResumes, "\(name) on install")
        #expect(!outcome.reopenResumes, "\(name) on reopen")
    }

    // MARK: Image payload & RPCImageRef validation

    @Test(arguments: [
        ("valid png", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(validPNG)"}]}}"#),
        ("valid gif", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"\#(validGIF)"}]}}"#),
        ("valid jpeg", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/jpeg","data":"\#(validJPEG)"}]}}"#),
        ("valid webp", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/webp","data":"\#(validWebP)"}]}}"#),
        ("valid rpc image ref", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"\#(validPNGHash)","byteCount":68,"width":1,"height":1}]}}"#),
    ] as [(String, String)])
    func validImagesAndRefsCountAsResumeHistory(name: String, body: String) throws {
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(outcome.installResumes, "\(name) on install")
        #expect(outcome.reopenResumes, "\(name) on reopen")
    }

    @Test func inlineImageWithMatchingRefPassesAndMismatchedRefFails() throws {
        let pngData = try #require(Data(base64Encoded: Self.validPNG))
        let meta = try #require(ThreadImages.inspect(pngData))
        let matching = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(Self.validPNG)","sha256":"\#(meta.hash)","byteCount":\#(meta.byteCount),"width":\#(meta.width),"height":\#(meta.height)}]}}"#
        let mismatchedHash = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(Self.validPNG)","sha256":"\#(String(repeating: "0", count: 64))","byteCount":\#(meta.byteCount),"width":\#(meta.width),"height":\#(meta.height)}]}}"#
        let forgedDataWithRef = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"YQ==","sha256":"\#(meta.hash)","byteCount":\#(meta.byteCount),"width":\#(meta.width),"height":\#(meta.height)}]}}"#

        let ok = try runMove(matching)
        defer { ok.remove() }
        #expect(ok.installResumes && ok.reopenResumes)

        for bad in [mismatchedHash, forgedDataWithRef] {
            let outcome = try runMove(bad)
            defer { outcome.remove() }
            #expect(!outcome.installResumes && !outcome.reopenResumes)
        }
    }

    @Test(arguments: [
        ("arbitrary base64 claiming png", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"YQ=="}]}}"#),
        ("plain text base64 claiming jpeg", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/jpeg","data":"aGVsbG8gd29ybGQ="}]}}"#),
        ("truncated png signature only", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"iVBORw0KGgo="}]}}"#),
        ("png bytes claiming jpeg", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/jpeg","data":"\#(validPNG)"}]}}"#),
        ("gif bytes claiming png", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(validGIF)"}]}}"#),
        ("svg mime type", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/svg+xml","data":"PHN2Zz48L3N2Zz4="}]}}"#),
        ("ref with short hash", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"abcd","byteCount":68,"width":1,"height":1}]}}"#),
        ("ref with uppercase hash", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"\#(validPNGHash.uppercased())","byteCount":68,"width":1,"height":1}]}}"#),
        ("ref with zero byteCount", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"\#(validPNGHash)","byteCount":0,"width":1,"height":1}]}}"#),
        ("ref with zero dimensions", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"\#(validPNGHash)","byteCount":68,"width":0,"height":1}]}}"#),
        ("ref over max bytes", #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"\#(validPNGHash)","byteCount":\#(NativeImage.maxBytes + 1),"width":1,"height":1}]}}"#),
    ] as [(String, String)])
    func nonImageBytesAndInvalidRefsCannotProveResume(name: String, body: String) throws {
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(!outcome.installResumes, "\(name) on install")
        #expect(!outcome.reopenResumes, "\(name) on reopen")
    }

    @Test func corruptPixelsWithValidHeadersCannotProveResume() throws {
        // Valid metadata and a recomputed-valid checksum, but the compressed bytes lie: only decoding the pixels rejects it.
        let png = try #require(Data(base64Encoded: Self.validPNG))
        #expect(png.count == 68)
        let corrupt = try #require(Self.pngFlippingFirstIDATByte(png))
        let body = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(corrupt.base64EncodedString())"}]}}"#
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(!outcome.installResumes, "corrupt pixels on install")
        #expect(!outcome.reopenResumes, "corrupt pixels on reopen")
    }

    @Test func corruptChecksumCannotProveResume() throws {
        // Same flipped byte, but the stale checksum convicts it before the pixels are even decoded.
        let png = try #require(Data(base64Encoded: Self.validPNG))
        let corrupt = try #require(Self.pngFlippingFirstIDATByte(png, recomputeChecksum: false))
        let body = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(corrupt.base64EncodedString())"}]}}"#
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(!outcome.installResumes, "stale checksum on install")
        #expect(!outcome.reopenResumes, "stale checksum on reopen")
    }

    /// `png` with the first IDAT data byte (offset 41) flipped and the chunk checksum recomputed: headers and CRC pass,
    /// the zlib header doesn't decode.
    private static func pngFlippingFirstIDATByte(_ png: Data, recomputeChecksum: Bool = true) -> Data? {
        guard png.count > 8, png[0..<8].elementsEqual([137, 80, 78, 71, 13, 10, 26, 10] as [UInt8]) else { return nil }
        var out = png
        var at = 8
        while at + 8 <= out.count {
            let length = Int(out[at]) << 24 | Int(out[at + 1]) << 16 | Int(out[at + 2]) << 8 | Int(out[at + 3])
            guard length >= 0, at + 12 + length <= out.count else { return nil }
            if out[(at + 4)..<(at + 8)].elementsEqual("IDAT".utf8) {
                guard length >= 1, at + 8 == 41 else { return nil }
                out[at + 8] ^= 0xFF
                if recomputeChecksum {
                    let checksum = Self.crc32(out[(at + 4)..<(at + 8 + length)])
                    for i in 0..<4 { out[at + 8 + length + i] = UInt8((checksum >> (24 - 8 * i)) & 0xFF) }
                }
                return out
            }
            at += 12 + length
        }
        return nil
    }

    /// IEEE CRC-32, as PNG chunks carry it.
    private static func crc32(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return crc ^ 0xFFFF_FFFF
    }

    @Test func oversizedImagePayloadCannotProveResume() throws {
        // Bounded before anything allocates: even a valid image over the byte bound never decodes.
        let big = try #require(Self.noisePNG(width: 900, height: 900))
        #expect(big.count > NativeImage.maxBytes)
        let body = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"\#(big.base64EncodedString())"}]}}"#
        let outcome = try runMove(body)
        defer { outcome.remove() }
        #expect(!outcome.installResumes, "oversized payload on install")
        #expect(!outcome.reopenResumes, "oversized payload on reopen")
    }

    /// A valid PNG of incompressible pixels, deterministically (fixed-seed noise).
    private static func noisePNG(width: Int, height: Int) -> Data? {
        var state: UInt64 = 0x9E3779B97F4A7C15
        let count = width * height * 4
        var pixels = Data(count: count)
        pixels.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            for i in 0..<count {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                buf[i] = UInt8(truncatingIfNeeded: state)
            }
        }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        let out = NSMutableData()
        guard let data = CFDataCreate(nil, bytes.withUnsafeBytes({ $0.bindMemory(to: UInt8.self).baseAddress }), count),
              let provider = CGDataProvider(data: data),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}
