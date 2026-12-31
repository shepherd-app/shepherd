import Foundation
import ShepherdCore
import ShepherdProtocol

/// Searches agents' pi session transcripts for palette queries, so a thread
/// is findable by remembered conversation text, not just its title.
///
/// Only what was said counts: the text of user and assistant messages. The session header,
/// pi's system prompt and tool definitions, thinking, tool calls and their results, and the
/// JSON around it all are never matched, or every agent would match "new" or "read".
///
/// Fast because it is bounded: only each agent's *current* session file, only
/// the trailing `tailBudget` bytes of it (recent conversation is what people
/// remember), and only for queries of 3+ characters, debounced by the caller.
/// A line is decoded only when its raw text contains the query. Runs off the
/// main actor; results carry a short match snippet for display.
///
/// Shared by the Mac palette and the host's answer to a remote `agentQuery(.search)`.
public enum PaletteContentSearch {
    public static let minQueryLength = 3
    /// Bytes read from the end of each session file. 512KB covers days of
    /// conversation; a full-history index is deliberately out of scope.
    public static let tailBudget = 512 * 1024
    /// Characters of context a snippet keeps before and after the match.
    public static let snippetLead = 30
    public static let snippetTrail = 40

    public struct Match: Sendable {
        public let agentID: AgentID
        public let snippet: String
    }

    /// Case-insensitive substring search across the given agents' sessions, under pi's
    /// `sessionsRoot`, and for the agents `kestrel`, `adapters` and `claude` name, their transcripts in that harness's home. Owns the off-main scan so cancellation reaches it from either caller.
    public static func search(
        query: String,
        agents: [(id: AgentID, piSessionID: String, cwd: String)],
        sessionsRoot: URL,
        kestrel: (home: URL, agents: Set<AgentID>)? = nil,
        adapters: [(home: URL, agents: Set<AgentID>)] = [],
        claude: (harness: ClaudeHarness, agents: Set<AgentID>)? = nil,
        enumerate: @escaping @Sendable (URL) throws -> [String] = { try FileManager.default.contentsOfDirectory(atPath: $0.path) },
        readSnippet: (@Sendable (String, URL) -> String?)? = nil
    ) async -> [Match] {
        await search(
            query: query, agents: agents, sessionsRoot: sessionsRoot,
            kestrel: kestrel, adapters: adapters, claude: claude,
            enumerate: enumerate, readSnippet: readSnippet,
            resolveDirectory: { PiSessionFile.projectDirectory(forCwd: $0, sessionsRoot: $1) }
        )
    }

    static func search(
        query: String,
        agents: [(id: AgentID, piSessionID: String, cwd: String)],
        sessionsRoot: URL,
        kestrel: (home: URL, agents: Set<AgentID>)? = nil,
        adapters: [(home: URL, agents: Set<AgentID>)] = [],
        claude: (harness: ClaudeHarness, agents: Set<AgentID>)? = nil,
        enumerate: @escaping @Sendable (URL) throws -> [String] = { try FileManager.default.contentsOfDirectory(atPath: $0.path) },
        readSnippet: (@Sendable (String, URL) -> String?)? = nil,
        resolveDirectory: @escaping @Sendable (String, URL) -> URL
    ) async -> [Match] {
        guard query.count >= minQueryLength, !Task.isCancelled else { return [] }
        let everyone = agents
        let work = Task.detached(executorPreference: BlockingTaskExecutor.shared, priority: .userInitiated) { () -> [Match] in
            // A Kestrel thread's conversation is its transcript (`KestrelSessionFile`).
            let onKestrel = kestrel?.agents ?? []
            // So is a Muse, Codex, Antigravity or Claude Code thread's, once its harness has one; until then it is pi's session.
            var transcripts: [AgentID: URL] = [:]
            for agent in everyone {
                if let claude, claude.agents.contains(agent.id) {
                    transcripts[agent.id] = claude.harness.transcript(sessionID: agent.piSessionID, cwd: agent.cwd)
                } else if let harness = adapters.first(where: { $0.agents.contains(agent.id) }) {
                    transcripts[agent.id] = AdapterSession.transcript(sessionID: agent.piSessionID, home: harness.home)
                }
            }
            let agents = everyone.filter { !onKestrel.contains($0.id) && transcripts[$0.id] == nil }
            var matches: [Match] = []
            for agent in everyone {
                guard !Task.isCancelled else { return [] }
                if let file = transcripts[agent.id], let snippet = KestrelSessionFile.snippet(for: query, transcript: file) {
                    matches.append(Match(agentID: agent.id, snippet: snippet))
                }
            }
            if let kestrel {
                for agent in everyone where onKestrel.contains(agent.id) {
                    guard !Task.isCancelled else { return [] }
                    if let snippet = KestrelSessionFile.snippet(for: query, sessionID: agent.piSessionID, cwd: agent.cwd, home: kestrel.home) {
                        matches.append(Match(agentID: agent.id, snippet: snippet))
                    }
                }
            }
            var directories: [URL] = []
            directories.reserveCapacity(agents.count)
            var directoryByCwdBytes: [Data: URL] = [:]
            var wanted: [URL: Set<String>] = [:]
            for agent in agents {
                guard !Task.isCancelled else { return [] }
                let cwdBytes = Data(agent.cwd.utf8)
                let directory: URL
                if let cached = directoryByCwdBytes[cwdBytes] {
                    directory = cached
                } else {
                    directory = resolveDirectory(agent.cwd, sessionsRoot)
                    directoryByCwdBytes[cwdBytes] = directory
                }
                directories.append(directory)
                wanted[directory, default: []].insert(agent.piSessionID + ".jsonl")
            }
            var files: [URL: [String: URL]] = [:]
            for directory in directories where files[directory] == nil {
                guard !Task.isCancelled else { return [] }
                let names = (try? enumerate(directory)) ?? []
                let wantedSet = wanted[directory] ?? []
                var found: [String: URL] = [:]
                if !wantedSet.isEmpty {
                    // Index every underscore-delimited suffix in enumeration order, keeping the first
                    // match per suffix so overlapping IDs and duplicate files preserve exact order.
                    for name in names {
                        guard !Task.isCancelled else { return [] }
                        var searchStart = name.startIndex
                        while let underscore = name[searchStart...].firstIndex(of: "_") {
                            let next = name.index(after: underscore)
                            let suffix = String(name[next...])
                            if wantedSet.contains(suffix), found[suffix] == nil {
                                found[suffix] = directory.appendingPathComponent(name)
                            }
                            searchStart = next
                        }
                    }
                }
                files[directory] = found // Missing IDs are remembered only for this search.
            }
            if let readSnippet {
                for (agent, directory) in zip(agents, directories) {
                    guard !Task.isCancelled else { return [] }
                    guard let url = files[directory]?[agent.piSessionID + ".jsonl"],
                          let snippet = readSnippet(query, url) else { continue }
                    matches.append(Match(agentID: agent.id, snippet: snippet))
                }
            } else {
                let resolved: [(Int, AgentID, URL)] = zip(agents, directories).enumerated().compactMap { index, pair in
                    guard let url = files[pair.1]?[pair.0.piSessionID + ".jsonl"] else { return nil }
                    return (index, pair.0.id, url)
                }
                if resolved.count <= 4 {
                    for (_, id, url) in resolved {
                        guard !Task.isCancelled else { return [] }
                        if let snippet = snippet(for: query, inSessionAt: url) {
                            matches.append(Match(agentID: id, snippet: snippet))
                        }
                    }
                } else {
                    let workers = min(8, resolved.count)
                    let chunkSize = (resolved.count + workers - 1) / workers
                    let orderedMatches = await withTaskGroup(of: [(Int, Match)].self) { group in
                        for start in stride(from: 0, to: resolved.count, by: chunkSize) {
                            let slice = Array(resolved[start..<min(start + chunkSize, resolved.count)])
                            group.addTask {
                                var local: [(Int, Match)] = []
                                for (index, id, url) in slice {
                                    guard !Task.isCancelled else { return [] }
                                    if let snippet = snippet(for: query, inSessionAt: url) {
                                        local.append((index, Match(agentID: id, snippet: snippet)))
                                    }
                                }
                                return local
                            }
                        }
                        var combined: [(Int, Match)] = []
                        for await part in group { combined.append(contentsOf: part) }
                        combined.sort { $0.0 < $1.0 }
                        return combined.map(\.1)
                    }
                    guard !Task.isCancelled else { return [] }
                    matches.append(contentsOf: orderedMatches)
                }
            }
            return matches
        }
        let matches = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        return Task.isCancelled ? [] : matches
    }

    /// A snippet of the newest conversation text in the tail of the session file at `url` that
    /// contains `query`, or nil when nothing said there does.
    public static func snippet(
        for query: String, inSessionAt url: URL, tailBudget: Int = tailBudget,
        read: (FileHandle, Int) throws -> Data? = { try $0.read(upToCount: $1) }
    ) -> String? {
        snippet(for: query, inSessionAt: url, tailBudget: tailBudget, reading: sessionEntry, read: read)
    }

    /// What one transcript line says: its role and texts, or nil when it is no message.
    typealias LineReader = (String) -> (role: String?, texts: [String])?

    /// `snippet(for:inSessionAt:)` of any transcript of one JSON object a line.
    static func snippet(
        for query: String, inSessionAt url: URL, tailBudget: Int, reading line: LineReader,
        read: (FileHandle, Int) throws -> Data? = { try $0.read(upToCount: $1) }
    ) -> String? {
        guard tailBudget > 0, !Task.isCancelled,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > UInt64(tailBudget) ? size - UInt64(tailBudget) : 0
        try? handle.seek(toOffset: offset)
        // Stop at the observed end even if pi appends while we read.
        guard !Task.isCancelled,
              var data = try? read(handle, Int(size - offset)), !data.isEmpty else { return nil }
        // A tail that starts mid-line drops the partial line.
        if offset > 0 {
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
            data = data[data.index(after: newline)...]
        }
        return snippet(for: query, inSessionLines: data, reading: line)
    }

    /// A snippet of the newest user or assistant text in `lines` (pi session JSONL) that
    /// contains `query`.
    public static func snippet(for query: String, inSessionLines lines: Data) -> String? {
        snippet(for: query, inSessionLines: lines, reading: sessionEntry)
    }

    static func snippet(for query: String, inSessionLines lines: Data, reading read: LineReader) -> String? {
        guard !query.isEmpty, !Task.isCancelled else { return nil }
        // Fast path for ASCII verbatim queries (no `"`, `\`, control chars, or `/` when `\/`
        // appears in the buffer): scan backwards line-by-line in raw UTF-8. Pure-ASCII lines use
        // zero-allocation ASCII case-insensitive matching; any line containing a non-ASCII byte
        // (>= 0x80) uses `NSString` case-insensitive matching so Unicode foldings such as
        // `STRASSE`→`Straße`, `kelvin`→`Kelvin`, and `file`→`ﬁle` stay exact in newest-first order.
        let isASCIIVerbatim = query.utf8.allSatisfy { $0 < 128 && $0 >= 0x20 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }
        let escapedSlash = isASCIIVerbatim && query.utf8.contains(UInt8(ascii: "/")) && containsEscapedSlash(lines)
        if isASCIIVerbatim && !escapedSlash {
            let needle: [UInt8] = query.utf8.map { ($0 >= 65 && $0 <= 90) ? ($0 &+ 32) : $0 }
            return lines.withUnsafeBytes { rawBuf -> String? in
                let buf = rawBuf.bindMemory(to: UInt8.self)
                var upper = buf.count
                while upper > 0 {
                    guard !Task.isCancelled else { return nil }
                    while upper > 0 && buf[upper - 1] == 10 { upper -= 1 }
                    if upper == 0 { return nil }
                    var lineStart = upper
                    while lineStart > 0 && buf[lineStart - 1] != 10 { lineStart -= 1 }
                    let lineEnd = upper
                    upper = lineStart
                    let length = lineEnd - lineStart
                    guard length > 0 else { continue }
                    if containsNonASCII(buf, start: lineStart, end: lineEnd) {
                        let lineData = Data(bytes: buf.baseAddress!.advanced(by: lineStart), count: length)
                        let nsLine = NSString(data: lineData, encoding: NSUTF8StringEncoding) ?? String(decoding: lineData, as: UTF8.self) as NSString
                        if nsLine.range(of: query, options: .caseInsensitive).location != NSNotFound {
                            if let snippet = snippet(for: query, in: read(nsLine as String)) { return snippet }
                        }
                    } else if asciiCaseInsensitiveLastIndex(needle: needle, in: buf, start: lineStart, end: lineEnd) != nil {
                        let lineData = Data(bytes: buf.baseAddress!.advanced(by: lineStart), count: length)
                        let line = String(decoding: lineData, as: UTF8.self)
                        if let snippet = snippet(for: query, in: read(line)) { return snippet }
                    }
                }
                return nil
            }
        }
        // One scan over the whole tail finds the lines holding the query, newest first; only
        // those are decoded. Every line escapes quotes, backslashes and control characters, and one imported into a
        // harness transcript may also escape `/` as `\/`. A query without any of these appears verbatim in any line
        // whose text holds it; otherwise every line is decoded.
        let text = NSString(data: lines, encoding: NSUTF8StringEncoding) ?? String(decoding: lines, as: UTF8.self) as NSString
        let slashes = query.contains("/") && text.range(of: "\\/", options: .literal).location != NSNotFound
        let verbatim = !slashes && !query.unicodeScalars.contains { $0 == "\"" || $0 == "\\" || $0.value < 0x20 }
        var upper = text.length
        while upper > 0 {
            guard !Task.isCancelled else { return nil }
            var location = upper - 1
            if verbatim {
                let hit = text.range(of: query, options: [.caseInsensitive, .backwards], range: NSRange(location: 0, length: upper))
                guard hit.location != NSNotFound else { return nil }
                location = hit.location
            }
            let before = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: location))
            let lineStart = before.location == NSNotFound ? 0 : before.location + 1
            let after = text.range(of: "\n", range: NSRange(location: location, length: text.length - location))
            let lineEnd = after.location == NSNotFound ? text.length : after.location
            let line = text.substring(with: NSRange(location: lineStart, length: lineEnd - lineStart))
            if let snippet = snippet(for: query, in: read(line)) { return snippet }
            upper = lineStart
        }
        return nil
    }

    private static func containsEscapedSlash(_ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            let buf = rawBuf.bindMemory(to: UInt8.self)
            guard buf.count >= 2 else { return false }
            for i in 0..<(buf.count - 1) where buf[i] == UInt8(ascii: "\\") && buf[i + 1] == UInt8(ascii: "/") {
                return true
            }
            return false
        }
    }

    private static func containsNonASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var i = start
        while i + 8 <= end {
            var word: UInt64 = 0
            withUnsafeMutableBytes(of: &word) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: buf.baseAddress!.advanced(by: i), count: 8))
            }
            if (word & 0x8080_8080_8080_8080) != 0 { return true }
            i += 8
        }
        while i < end {
            if buf[i] >= 0x80 { return true }
            i += 1
        }
        return false
    }

    private static func asciiCaseInsensitiveLastIndex(needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        let m = needle.count
        guard m > 0, end - start >= m else { return nil }
        let first = needle[0]
        let last = needle[m - 1]
        var i = end - m
        while i >= start {
            let c0 = haystack[i]
            let l0 = (c0 >= 65 && c0 <= 90) ? (c0 &+ 32) : c0
            if l0 == first {
                let cm = haystack[i + m - 1]
                let lm = (cm >= 65 && cm <= 90) ? (cm &+ 32) : cm
                if lm == last {
                    var matched = true
                    if m > 2 {
                        for k in 1..<(m - 1) {
                            let ck = haystack[i + k]
                            let lk = (ck >= 65 && ck <= 90) ? (ck &+ 32) : ck
                            if lk != needle[k] { matched = false; break }
                        }
                    }
                    if matched { return i }
                }
            }
            i -= 1
        }
        return nil
    }

    /// A snippet of the match in one line's user or assistant text.
    private static func snippet(for query: String, in message: (role: String?, texts: [String])?) -> String? {
        guard let message else { return nil }
        for text in TranscriptSearch.said(role: message.role, texts: message.texts) {
            if let range = TranscriptSearch.range(of: query, in: text) {
                return snippet(around: range, in: text)
            }
        }
        return nil
    }

    /// A one-line excerpt around the match, cut at word boundaries, with `…` where it was cut.
    public static func snippet(around range: Range<String.Index>, in text: String) -> String {
        var start = text.index(range.lowerBound, offsetBy: -snippetLead, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(range.upperBound, offsetBy: snippetTrail, limitedBy: text.endIndex) ?? text.endIndex
        if start > text.startIndex, !text[text.index(before: start)].isWhitespace, let space = text[start..<range.lowerBound].firstIndex(where: \.isWhitespace) {
            start = text.index(after: space)
        }
        if end < text.endIndex, !text[end].isWhitespace, let space = text[range.upperBound..<end].lastIndex(where: \.isWhitespace) {
            end = space
        }
        let excerpt = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + excerpt + (end < text.endIndex ? "…" : "")
    }

    // MARK: - Reading

    private static let decoder = JSONDecoder()

    /// A line of pi's session: a `message` entry's message.
    private static func sessionEntry(_ line: String) -> (role: String?, texts: [String])? {
        guard let entry = try? decoder.decode(Entry.self, from: Data(line.utf8)), entry.type == "message",
              let message = entry.message else { return nil }
        return (message.role, message.content?.texts ?? [])
    }

    /// A line of a harness transcript (`KestrelSessionFile`): the message itself, its text blocks read as one.
    static func bareMessage(_ line: String) -> (role: String?, texts: [String])? {
        guard let message = try? decoder.decode(Message.self, from: Data(line.utf8)) else { return nil }
        let text = (message.content?.texts ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (message.role, text.isEmpty ? [] : [text])
    }

    /// One session entry: only a message's role and its text.
    private struct Entry: Decodable {
        let type: String?
        let message: Message?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            message = try? c.decodeIfPresent(Message.self, forKey: .message)
        }

        enum CodingKeys: String, CodingKey { case type, message }
    }

    private struct Message: Decodable {
        let role: String?
        let content: Content?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            role = try? c.decodeIfPresent(String.self, forKey: .role)
            content = try? c.decodeIfPresent(Content.self, forKey: .content)
        }

        enum CodingKeys: String, CodingKey { case role, content }
    }

    /// A message's text: a plain string, or its `text` blocks (never thinking, tool calls or
    /// images).
    private struct Content: Decodable {
        let texts: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                texts = [text]
            } else {
                texts = ((try? container.decode([Block].self)) ?? []).compactMap { $0.type == "text" ? $0.text : nil }
            }
        }
    }

    private struct Block: Decodable {
        let type: String?
        let text: String?

        init(from decoder: Decoder) throws {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            type = try? c?.decodeIfPresent(String.self, forKey: .type)
            text = try? c?.decodeIfPresent(String.self, forKey: .text)
        }

        enum CodingKeys: String, CodingKey { case type, text }
    }
}
