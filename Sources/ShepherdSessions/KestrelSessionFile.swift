import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Kestrel thread's conversation on disk, from Shepherd's side, as `PiSessionFile` is a pi thread's: in the thread's folder's
/// session directory (`KestrelEngine.sessionDirectory`), `<id>.harness-session` is the model's context in Kestrel's own format, and
/// `<id>.harness-transcript` beside it is every message as Kestrel's `get_messages` gives it, one JSON object a line. Shepherd reads
/// the transcript (previews, Copy Transcript, ⌘K's search) and leaves the session's format to Kestrel: a fork, a move to another
/// folder and a conversation another Mac sent are copied by Kestrel's own `--copy-session`, which takes the transcript along.
/// File work: call these off the main actor and the server queue.
public enum KestrelSessionFile {
    public static let sessionExtension = "harness-session"
    public static let transcriptExtension = "harness-transcript"

    /// Something about a conversation's files that went wrong, said as the person reads it.
    public struct Failure: Error, CustomStringConvertible, Equatable {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    /// The session Kestrel keeps for `sessionID` in `cwd`'s folder, when it has written one.
    public static func file(sessionID: String, cwd: String, home: URL) -> URL? {
        let url = sessionURL(sessionID: sessionID, cwd: cwd, home: home)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func sessionURL(sessionID: String, cwd: String, home: URL) -> URL {
        KestrelEngine(command: [], home: home).sessionFile(sessionID: sessionID, cwd: (cwd as NSString).expandingTildeInPath)
    }

    /// The transcript beside a session file.
    public static func transcript(beside session: URL) -> URL {
        session.deletingPathExtension().appendingPathExtension(transcriptExtension)
    }

    /// The transcript for `sessionID` in `cwd`'s folder, when there is one.
    public static func transcriptFile(sessionID: String, cwd: String, home: URL) -> URL? {
        let url = transcript(beside: sessionURL(sessionID: sessionID, cwd: cwd, home: home))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The instructions file a launch writes for the thread (`KestrelLaunch.command`).
    static func promptURL(sessionID: String, home: URL) -> URL? {
        guard SkillsStore.isName(sessionID) else { return nil }
        return home.appendingPathComponent("prompts", isDirectory: true).appendingPathComponent(sessionID + ".md")
    }

    // MARK: Reading

    /// The messages in transcript `data`, oldest first; a line that isn't one (a partial last line) is skipped.
    static func messages(_ data: Data) -> [RPCMessage] {
        let decoder = JSONDecoder()
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(RPCMessage.self, from: $0) }
    }

    /// How much of the end of a transcript a preview reads first, and at most: the newest page sits in its last megabyte.
    static let previewWindow = 1 << 20
    static let previewMaxWindow = 64 << 20

    /// The newest page of the thread as Kestrel's transcript holds it, for a thread whose Kestrel isn't running, with the model
    /// and thinking level its record keeps (Kestrel's session keeps none Shepherd reads). Nil when there is no transcript.
    static func preview(sessionID: String, cwd: String, home: URL, model: String?, thinking: String?,
                        originStore: ThreadOriginStore?, window: Int = previewWindow, maxWindow: Int = previewMaxWindow) -> NativeThreadSnapshot? {
        preview(transcript: transcriptFile(sessionID: sessionID, cwd: cwd, home: home), sessionID: sessionID,
                model: model, thinking: thinking, originStore: originStore, window: window, maxWindow: maxWindow)
    }

    /// A harness's portable transcript is one RPC message per line, regardless of its native session format.
    static func preview(transcript: URL?, sessionID: String, model: String?, thinking: String?,
                        originStore: ThreadOriginStore?, window: Int = previewWindow, maxWindow: Int = previewMaxWindow) -> NativeThreadSnapshot? {
        guard let url = transcript, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        var window = min(Int(size), window)
        while true {
            let start = Int(size) - window
            try? handle.seek(toOffset: UInt64(start))
            guard var data = try? handle.read(upToCount: window) else { return nil }
            // A window that starts mid-line drops the partial line.
            if start > 0 {
                guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else {
                    if window < maxWindow { window = min(Int(size), window * 4, maxWindow); continue }
                    return nil
                }
                data = data[data.index(after: newline)...]
            }
            let messages = messages(data)
            // A page is at most `pageSize` rows; a tool result's call comes before it.
            if start > 0, messages.count < RPCThreadState.pageSize * 2 + 8, window < maxWindow {
                window = min(Int(size), window * 4, maxWindow)
                continue
            }
            return PiSessionPreview.page(messages, model: model, thinking: thinking, sessionID: sessionID, moreBefore: start > 0,
                                         originStore: originStore)
        }
    }

    /// `preview` for the Mac app's thread store, from the support folder's Kestrel home and thread origins.
    public static func preview(sessionID: String, cwd: String, home: URL = KestrelEngine.appHome) -> NativeThreadSnapshot? {
        preview(sessionID: sessionID, cwd: cwd, home: home, model: nil, thinking: nil, originStore: appOrigins)
    }

    private static let appOrigins = ThreadOriginStore(
        directory: ShepherdPaths.supportDirectory().appendingPathComponent("thread-origins", isDirectory: true)
    )

    /// What was said, oldest first, as "user: …" and "assistant: …" paragraphs, as `PiSessionFile.transcript` says a pi
    /// thread's: never thinking, tool calls or their results. Nil when nothing was said.
    public static func transcriptText(sessionID: String, cwd: String, home: URL, origins: URL?) -> String? {
        transcriptText(file: transcriptFile(sessionID: sessionID, cwd: cwd, home: home), sessionID: sessionID, origins: origins)
    }

    /// `transcriptText` of any harness's transcript file (one RPC message a line).
    package static func transcriptText(file: URL?, sessionID: String, origins: URL?) -> String? {
        guard let url = file, let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return SavedTranscript.text(messages(data), sessionID: sessionID, origins: origins)
    }

    /// How many messages were said in the conversation (a move's card counts them).
    static func messageCount(sessionID: String, cwd: String, home: URL) -> Int {
        guard let url = transcriptFile(sessionID: sessionID, cwd: cwd, home: home), let data = FileManager.default.contents(atPath: url.path) else { return 0 }
        return messages(data).count { $0.role == "user" || $0.role == "assistant" }
    }

    /// The user's and the assistant's text in `messages`.
    static func said(_ messages: [RPCMessage]) -> [(role: String, text: String)] {
        messages.compactMap { message in
            guard message.role == "user" || message.role == "assistant" else { return nil }
            let text = message.texts.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (message.role, text)
        }
    }

    /// A page of the transcript for a client's Copy Transcript (`NativeThreadRequest.transcriptSnapshot`), as
    /// `PiSessionFile.transcriptSnapshot` pages a pi thread's.
    static func transcriptSnapshot(sessionID: String, cwd: String, home: URL, beforeEntryID: String?, origins: ThreadOriginStore?) -> NativeThreadResult {
        transcriptSnapshot(transcript: transcriptFile(sessionID: sessionID, cwd: cwd, home: home), sessionID: sessionID,
                           beforeEntryID: beforeEntryID, origins: origins)
    }

    static func transcriptSnapshot(transcript: URL?, sessionID: String, beforeEntryID: String?, origins: ThreadOriginStore?) -> NativeThreadResult {
        var snapshot = PiSessionPreview.empty(sessionID: sessionID, model: nil, thinking: nil)
        snapshot.supportedActions = []
        guard let url = transcript else {
            return beforeEntryID == nil ? .snapshot(value: snapshot)
                : .failure(code: "stale_cursor", message: "The saved transcript changed. Try copying it again.")
        }
        guard let data = try? Data(contentsOf: url) else {
            return .failure(code: "transcript_unavailable", message: "The saved transcript couldn’t be read. Nothing was copied.")
        }
        snapshot.generation = SHA256.hash(data: data).description
        let history = SavedTranscript.rows(messages(data), sessionID: sessionID, origins: origins)
        let end: Int
        if let beforeEntryID {
            guard let index = Int(beforeEntryID), history.indices.contains(index) else {
                return .failure(code: "stale_cursor", message: "The saved transcript changed. Try copying it again.")
            }
            end = index
        } else {
            end = history.count
        }
        // Each page reads the whole file, so only the byte budget ends one.
        RPCThreadState.fillPage(&snapshot, from: history, end: end, rowLimit: nil)
        guard end == 0 || (!snapshot.messages.isEmpty && RPCThreadState.bytes(snapshot) < NDJSON.maxPayloadBytes - 1024) else {
            return .failure(code: "transcript_unavailable", message: "A transcript message is too large to copy on this device. Nothing was copied.")
        }
        return .snapshot(value: snapshot)
    }

    /// ⌘K's "Found in conversations" for a Kestrel thread: a snippet of the newest thing said in the transcript's last
    /// `PaletteContentSearch.tailBudget` bytes that holds `query`, as `PaletteContentSearch` searches a pi thread's.
    public static func snippet(for query: String, sessionID: String, cwd: String, home: URL,
                               tailBudget: Int = PaletteContentSearch.tailBudget) -> String? {
        snippet(for: query, transcript: transcriptFile(sessionID: sessionID, cwd: cwd, home: home), tailBudget: tailBudget)
    }

    /// `snippet` of any harness's transcript file.
    static func snippet(for query: String, transcript: URL?, tailBudget: Int = PaletteContentSearch.tailBudget) -> String? {
        guard let url = transcript else { return nil }
        return PaletteContentSearch.snippet(for: query, inSessionAt: url, tailBudget: tailBudget,
                                            reading: PaletteContentSearch.bareMessage)
    }

    // MARK: Copying, moving, removing

    /// Kestrel copies the conversation `sessionID` of `cwd` as `newID` (its own when nil) for the folder `newCwd` (the same when
    /// nil), with its transcript, by its own `--copy-session`: a Fork Thread or side chat's branch of all of it, or a thread's move
    /// to another folder. `move` removes the original once the copy is whole. Nil, with nothing written, when there is no
    /// conversation yet; throws with Kestrel's reason when it can't copy.
    @discardableResult
    public static func copy(engine: KestrelEngine, sessionID: String, cwd: String, as newID: String? = nil, to newCwd: String? = nil,
                            move: Bool = false) throws -> URL? {
        guard let source = file(sessionID: sessionID, cwd: cwd, home: engine.home) else { return nil }
        return try copy(engine: engine, file: source, as: newID ?? sessionID, to: newCwd ?? cwd, move: move)
    }

    /// `copy` of the session file `file`.
    static func copy(engine: KestrelEngine, file: URL, as newID: String, to newCwd: String, move: Bool = false) throws -> URL {
        let directory = engine.sessionDirectory(forCwd: newCwd)
        var argv = engine.command + ["--copy-session", file.path, "--to", directory.path, "--id", newID, "--cwd", PiHome.canonical(newCwd)]
        if move { argv.append("--move") }
        let result: BoundedCommand.Result
        do {
            result = try BoundedCommand.run(argv, environment: ProcessInfo.processInfo.environment.merging(engine.environment) { $1 },
                                            timeout: 60, outputLimit: 1 << 20)
        } catch {
            throw Failure("Kestrel couldn't copy the conversation: \(error)")
        }
        guard result.status == 0 else {
            let reason = String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(reason.isEmpty ? "Kestrel couldn't copy the conversation." : "Kestrel couldn't copy the conversation: \(reason)")
        }
        return directory.appendingPathComponent(newID).appendingPathExtension(sessionExtension)
    }

    /// A fork's new conversation: all of `sessionID`'s, under a fresh id in the same folder. Nil when it has none yet.
    public static func fork(engine: KestrelEngine, sessionID: String, cwd: String) throws -> String? {
        let forked = UUID().uuidString.lowercased()
        return try copy(engine: engine, sessionID: sessionID, cwd: cwd, as: forked) == nil ? nil : forked
    }

    /// Removes what a launch of `sessionID` wrote beside its conversation: the instructions it started with (`prompts/<id>.md`).
    static func removeLaunchFiles(sessionID: String, home: URL) {
        guard let url = promptURL(sessionID: sessionID, home: home) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Another Mac

    /// The first line of a conversation packed for another Mac (`pack`): the session's length in bytes, then the session and
    /// its transcript.
    struct PackHeader: Codable, Equatable {
        var kestrel: Int
        var sessionBytes: Int
    }

    /// The conversation as one file, for a move to another Mac (a move carries one transcript): a header line naming the session's
    /// length, then the session file's bytes, then the transcript's. A partial last record of either (Kestrel was stopped in a
    /// write) is left out. Nil when there is no conversation.
    static func pack(sessionID: String, cwd: String, home: URL, into url: URL) throws -> Bool {
        guard let session = file(sessionID: sessionID, cwd: cwd, home: home) else { return false }
        func whole(_ url: URL) -> Data {
            guard let data = FileManager.default.contents(atPath: url.path), let last = data.lastIndex(of: UInt8(ascii: "\n")) else { return Data() }
            return Data(data[...last])
        }
        let records = whole(session)
        let transcript = whole(Self.transcript(beside: session))
        var data = try JSONEncoder().encode(PackHeader(kestrel: 1, sessionBytes: records.count))
        data.append(UInt8(ascii: "\n"))
        data.append(records)
        data.append(transcript)
        try data.write(to: url, options: .atomic)
        return true
    }

    /// Preflight both paths before removing either. unlink cannot descend into a directory.
    static func clearMoveFiles(sessionID: String, cwd: String, home: URL) throws {
        let target = sessionURL(sessionID: sessionID, cwd: cwd, home: home)
        let failure = Failure("Cannot safely clear the previous Kestrel conversation.")
        guard SkillsStore.isName(sessionID), PiHome.isInside(PiHome.canonical(target.deletingLastPathComponent().path),
                                                            PiHome.canonical(home.path)) else { throw failure }
        var files: [URL] = []
        for url in [target, transcript(beside: target)] {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                guard errno == ENOENT else { throw failure }
                continue
            }
            guard PiSessionFile.isOwnFile(url) else { throw failure }
            files.append(url)
        }
        for file in files where unlink(file.path) != 0 { throw failure }
    }

    /// A conversation another Mac packed (`pack`), made the session `sessionID` of `cwd` here by Kestrel's own copy, with its
    /// transcript, and `note` (the divider the thread draws) after its last message. A session of that id already there (an
    /// earlier try's) is replaced.
    static func install(_ packed: URL, engine: KestrelEngine, sessionID: String, cwd: String, note: String?, now: Date = Date()) throws {
        guard SkillsStore.isName(sessionID), let data = FileManager.default.contents(atPath: packed.path), let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONDecoder().decode(PackHeader.self, from: data[..<newline]) else {
            throw Failure("The conversation that arrived isn't a Kestrel conversation.")
        }
        let body = data[data.index(after: newline)...]
        guard header.sessionBytes >= 0, header.sessionBytes <= body.count else { throw Failure("The conversation that arrived is cut short.") }
        let split = body.index(body.startIndex, offsetBy: header.sessionBytes)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-move-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let session = staging.appendingPathComponent(sessionID).appendingPathExtension(sessionExtension)
        try Data(body[..<split]).write(to: session)
        var transcript = Data(body[split...])
        if let note {
            let stamp = (now.timeIntervalSince1970 * 1000).rounded(.down)
            let last = messages(transcript).last?.timestamp ?? 0
            let line: [String: Any] = ["role": "custom", "customType": "shepherd.move", "display": true,
                                       "content": [["type": "text", "text": note]], "timestamp": max(stamp, last + 1)]
            transcript += try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
        }
        try transcript.write(to: Self.transcript(beside: session))
        try clearMoveFiles(sessionID: sessionID, cwd: cwd, home: engine.home)
        try copy(engine: engine, file: session, as: sessionID, to: cwd)
    }
}

extension KestrelEngine {
    /// Where `KestrelEngine.app` keeps its threads, for the Mac app, which reads them as it reads pi's.
    public static var appHome: URL { ShepherdPaths.supportDirectory().appendingPathComponent("kestrel", isDirectory: true) }
}

extension SessionServer {
    /// This host's Kestrel, whose home holds its threads' conversations; nil when it has none.
    var kestrelEngine: KestrelEngine? { (harnesses[.kestrel] as? KestrelHarness)?.engine }
}

extension SessionServer {
    /// A copy of `agent`'s whole conversation under a new session id in `cwd`, in its harness's own files: pi's session file, or
    /// Kestrel's session and transcript (`KestrelSessionFile`). A Muse, Codex, Claude Code or Antigravity thread's goes into
    /// pi's session (`AdapterSession.fork`, `ClaudeHarness.fork`).
    /// For a Fork Thread or a side chat. Nil when it has said nothing yet.
    func forkConversation(of agent: Agent, cwd: String) async throws -> String? {
        guard let fork = try await forkTranscript(of: agent, cwd: cwd) else { return nil }
        let origins = originStore
        try await Task.detached(priority: .userInitiated) {
            origins.flush()
            try origins.reports(agent.effectivePiSessionID).copy(to: origins.reports(fork))
        }.value
        return fork
    }

    private func forkTranscript(of agent: Agent, cwd: String) async throws -> String? {
        let sessionID = agent.effectivePiSessionID
        if agent.engine == .kestrel {
            guard let kestrel = kestrelEngine else {
                throw RemoteCreateAgentError("This thread runs on Kestrel, which this Shepherd doesn't have.")
            }
            return try await Task.detached(priority: .userInitiated) {
                try KestrelSessionFile.fork(engine: kestrel, sessionID: sessionID, cwd: cwd)
            }.value
        }
        let root = pi.sessionsRoot
        if let home = adapterHome(of: agent.engine) {
            let forked = try await Task.detached(priority: .userInitiated) {
                try AdapterSession.fork(sessionID: sessionID, cwd: cwd, sessionsRoot: root, home: home)
            }.value
            // Else pi's session is what the thread has: it moved here, and its harness has not started on it yet.
            if let forked { return forked }
        }
        if agent.engine == .claude, let claude = harnesses[.claude] as? ClaudeHarness {
            // Use the ordinary handoff import on first launch. Never share the parent's
            // native resume ID with a fork or a read-only side chat.
            let forked = try await Task.detached(priority: .userInitiated) {
                try claude.fork(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
            }.value
            // Else pi's session, as for Muse.
            if let forked { return forked }
        }
        return try await Task.detached(priority: .userInitiated) {
            try PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                .map { try PiSessionFile.fork(sessionFile: $0.path, cwd: cwd, sessionsRoot: root) }
        }.value
    }
}

extension SessionServer {
    /// Where an adapter harness keeps its threads' transcripts; nil for pi, Kestrel and a harness this server lacks.
    func adapterHome(of engine: AgentEngine?) -> URL? {
        switch engine ?? .pi {
        case .muse: (harnesses[.muse] as? MuseHarness)?.home
        case .codex: (harnesses[.codex] as? CodexHarness)?.home
        case .antigravity: (harnesses[.antigravity] as? AntigravityHarness)?.home
        default: nil
        }
    }
}

extension Agent {
    /// The model a thread that continues this one's conversation (a fork, a side chat) starts with, as New thread names it: on
    /// the same harness (`AgentEngine.qualified`), with this thread's model, else `fallback`. "kestrel:" alone leaves the model
    /// to the harness's defaults.
    public func modelContinuing(fallback: String?) -> String? {
        guard let engine, engine != .pi else { return model ?? fallback }
        return engine.qualified(model ?? fallback.map { AgentEngine.parse($0).model } ?? "")
    }
}
