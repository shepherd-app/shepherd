import Compression
import CryptoKit
import Foundation
import ImageIO
import ShepherdProtocol
import ShepherdRemote
import UniformTypeIdentifiers

/// Pi's on-disk session files in Shepherd's own pi home, from Shepherd's side. "Your pi" (the
/// user's own) is only ever read, to adopt an agent's conversation once (`adopt`).
///
/// Shepherd launches every agent with `--session-id <agent id>` so the agent
/// resumes the same conversation across respawns. Pi only *writes* a session
/// file once the agent has actually done something, so an agent that is never
/// prompted has no file — and pi greets every relaunch with
/// "Warning: No project session found with id '…'; creating a new session with
/// that id." on the first two rows of the pane, forever.
///
/// Seeding the session header ourselves removes the warning at the source:
/// `SessionManager.list` then finds the id and pi opens it instead of warning.
/// Best-effort by design — if anything here fails the agent still launches,
/// it just prints the warning as before.
public enum PiSessionFile {
    /// Pi's session-file schema version. Kept in step with the `{"type":"session"}`
    /// header pi itself writes; a mismatch only risks the warning coming back,
    /// never a broken session.
    public static let version = 3

    /// The path as pi sees it (`PiSessionFolder.realPath`).
    public static func realPath(_ path: String) -> String {
        PiSessionFolder.realPath(path)
    }

    /// `sessionsRoot/<mangled cwd>/`: pi's name for a project's session folder
    /// (`PiSessionFolder`), which every agent launch names with `--session-dir`.
    public static func projectDirectory(forCwd cwd: String, sessionsRoot: URL) -> URL {
        sessionsRoot.appendingPathComponent(PiSessionFolder.name(forCwd: cwd), isDirectory: true)
    }

    /// `projectDirectory`, when it resolves inside `sessionsRoot`: nil when a link in Shepherd's
    /// home would carry a write somewhere else, such as the user's own pi (principle 4).
    public static func writableProjectDirectory(forCwd cwd: String, sessionsRoot: URL) -> URL? {
        let directory = projectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot)
        guard PiHome.isInside(PiHome.canonical(directory.path), PiHome.canonical(sessionsRoot.path)) else {
            ShepherdLog.info("\(directory.path) resolves outside \(sessionsRoot.path): Shepherd writes no session there")
            return nil
        }
        return directory
    }

    /// Whether `url` is a regular file with one link: one that is Shepherd's alone.
    public static func isOwnFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
    }

    /// pi's rule (`PiSessionFolder.mangled`): the real path, one leading `/` or `\` dropped, then
    /// every `/`, `\` and `:` replaced with `-`.
    public static func mangled(_ cwd: String) -> String {
        PiSessionFolder.mangled(cwd)
    }

    /// True when pi can already resolve `sessionID` in `cwd` (any file whose
    /// name ends in `_<id>.jsonl`, which is how pi names them).
    public static func exists(
        sessionID: String,
        cwd: String,
        sessionsRoot: URL
    ) -> Bool {
        file(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot) != nil
    }

    /// The session file pi resolves for `sessionID` in `cwd`, if there is one.
    public static func file(
        sessionID: String,
        cwd: String,
        sessionsRoot: URL
    ) -> URL? {
        let directory = projectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              let name = names.first(where: { $0.hasSuffix("_\(sessionID).jsonl") }) else { return nil }
        return directory.appendingPathComponent(name)
    }

    /// How much of a session file `hasRuntimeState` reads at a time: the header line and the
    /// start of whatever follows it, unless the header is longer. Long sessions run to tens of
    /// megabytes, and reading one whole on every launch held the app's launch up for seconds.
    public static let runtimeStateProbeBytes = 64 * 1024

    /// True when pi has actually written events into the session (model and
    /// thinking changes land as the first entries). A file we merely seeded
    /// has one header line and no pi state. Launch flags like `--thinking`
    /// must only be passed while this is false: once pi owns the session, the
    /// file is the source of truth and flags would clobber in-session changes.
    public static func hasRuntimeState(
        sessionID: String,
        cwd: String,
        sessionsRoot: URL
    ) -> Bool {
        file(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot).map(hasRuntimeState(at:)) ?? false
    }

    /// `hasRuntimeState` for one file.
    public static func hasRuntimeState(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        // Any byte after the header's newline is pi's (a trailing partial line included). A
        // restored agent's session can run to many megabytes; only its first line matters, and
        // reading goes on past the first chunk only while no newline has been seen.
        var headerEnded = false
        while let chunk = try? handle.read(upToCount: runtimeStateProbeBytes), !chunk.isEmpty {
            if headerEnded { return true }
            if let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                if chunk.index(after: newline) < chunk.endIndex { return true }
                headerEnded = true
            }
        }
        return false
    }

    /// The agent's thread as its session file holds it, to show while pi starts
    /// (`PiSessionPreview`), or a Kestrel thread's as its transcript holds it; nil when neither has a file for the session yet. File work: call it off
    /// the main actor.
    public static func preview(
        sessionID: String,
        cwd: String,
        sessionsRoot: URL
    ) -> NativeThreadSnapshot? {
        // A Kestrel thread's conversation is in Kestrel's own files (`KestrelSessionFile`); a session id names one thread.
        guard let url = file(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot) else { return KestrelSessionFile.preview(sessionID: sessionID, cwd: cwd) }
        return PiSessionPreview.snapshot(file: url, sessionID: sessionID, originStore: previewOrigins)
    }

    private static let previewOrigins = ThreadOriginStore(
        directory: ShepherdPaths.supportDirectory().appendingPathComponent("thread-origins", isDirectory: true)
    )

    /// `preview(sessionID:cwd:)` for a thread's store, read off the main actor, from the cwd pi
    /// is launched in.
    public static func previewLoader(sessionID: String, cwd: String, sessionsRoot: URL) -> NativeThreadStore.Preview {
        {
            await Task.detached(priority: .userInitiated) {
                preview(sessionID: sessionID, cwd: AgentLaunch.resolvedCwd(cwd), sessionsRoot: sessionsRoot)
            }.value
        }
    }

    /// Before an agent's pi launches: whether its session is still fresh (so launch flags
    /// apply), after seeding the header pi needs to find it. File work, kept off the main actor
    /// by its callers.
    public static func prepareForLaunch(
        sessionID: String,
        cwd: String,
        sessionsRoot: URL
    ) -> Bool {
        let fresh = !hasRuntimeState(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot)
        seedIfMissing(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot)
        return fresh
    }

    /// Write the one-line session header pi needs to adopt `sessionID` without
    /// warning. No-op when a session already exists. Returns false when
    /// anything went wrong (the caller carries on regardless).
    @discardableResult
    public static func seedIfMissing(
        sessionID: String,
        cwd: String,
        sessionsRoot: URL
    ) -> Bool {
        guard !exists(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot) else { return true }

        let resolvedCwd = realPath(cwd)
        guard let directory = writableProjectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot) else { return false }
        let now = Date()

        let header: [String: Any] = [
            "type": "session",
            "version": version,
            "id": sessionID,
            "timestamp": isoTimestamp.string(from: now),
            "cwd": resolvedCwd,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]) else {
            return false
        }

        let url = directory.appendingPathComponent("\(fileTimestamp.string(from: now))_\(sessionID).jsonl")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (data + Data("\n".utf8)).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: Relocation

    /// A thread's folder moved from `from` to `to` (Locate Folder…): its conversation moves to the
    /// session folder for `to`, its header's cwd rewritten, since pi refuses a session whose cwd
    /// is gone. Looks in `from`'s session folder first, then every folder (a pi started while the
    /// folder was missing seeded one elsewhere), preferring a file with a conversation. File work:
    /// call it off the main actor. False when nothing could be moved.
    @discardableResult
    public static func relocate(sessionID: String, from: String, to: String, sessionsRoot: URL) -> Bool {
        let fm = FileManager.default
        let suffix = "_\(sessionID).jsonl"
        func files(in directory: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(suffix) }.map { directory.appendingPathComponent($0) }
        }
        let target = projectDirectory(forCwd: to, sessionsRoot: sessionsRoot)
        // ponytail: scans every session folder when the old one has none; fine for hundreds of folders.
        var candidates = files(in: projectDirectory(forCwd: from, sessionsRoot: sessionsRoot))
        if candidates.isEmpty {
            let folders = (try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil)) ?? []
            candidates = folders.filter { $0.standardizedFileURL != target.standardizedFileURL }.flatMap(files(in:))
        }
        guard let source = candidates.first(where: { isOwnFile($0) && hasRuntimeState(at: $0) }) ?? candidates.first(where: isOwnFile),
              let directory = writableProjectDirectory(forCwd: to, sessionsRoot: sessionsRoot),
              var data = fm.contents(atPath: source.path),
              let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              var header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["type"] as? String == "session",
              let headerData = try? JSONSerialization.data(withJSONObject: { header["cwd"] = realPath(to); return header }(), options: [.sortedKeys]) else { return false }
        data = headerData + data[newline...]
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            // A header Shepherd seeded there already would be a second file for the id.
            for stale in files(in: directory) where stale != destination { try? fm.removeItem(at: stale) }
            try data.write(to: destination, options: .atomic)
            if source.standardizedFileURL != destination.standardizedFileURL { try fm.removeItem(at: source) }
            return true
        } catch {
            ShepherdLog.info("couldn't move session \(sessionID) to \(directory.path): \(error)")
            return false
        }
    }

    // MARK: Adoption

    /// What adoption did for one agent.
    public enum Adoption: Equatable {
        /// Shepherd's home already holds the conversation.
        case alreadyHere
        /// Nothing to adopt: the agent starts fresh under its id.
        case nothing
    }

    /// Before any seeding or launch, make sure a session file Shepherd's home already holds is
    /// Shepherd's own single-link file: a link (a symlink, or a hard link left there by an older
    /// Shepherd) is first replaced with a copy of its bytes, so pi never appends through it to
    /// anything outside the home. Shepherd never reads standalone pi's sessions: a conversation
    /// that exists only there is not adopted. A project folder that resolves outside the home
    /// gets nothing.
    public static func adopt(sessionID: String, cwd: String, sessionsRoot: URL) -> Adoption {
        guard writableProjectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot) != nil else { return .nothing }
        var ours = file(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot)
        if let linked = ours, !isOwnFile(linked) {
            ours = detach(linked) ? linked : nil
        }
        if let ours, hasRuntimeState(at: ours) { return .alreadyHere }
        return .nothing
    }

    /// Replaces the link at `url` with a regular file holding the bytes it reached, by temp file
    /// and rename, which leaves the file it pointed to as it was. False, with the link removed,
    /// when those bytes can't be read or written.
    public static func detach(_ url: URL) -> Bool {
        let real = realPath(url.path)
        var info = stat()
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        if lstat(real, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, let data = FileManager.default.contents(atPath: real),
           (try? data.write(to: temporary)) != nil, rename(temporary.path, url.path) == 0, isOwnFile(url) {
            ShepherdLog.info("\(url.path) was a link; Shepherd's pi now keeps its own copy")
            return true
        }
        try? FileManager.default.removeItem(at: temporary)
        unlink(url.path)
        ShepherdLog.info("\(url.path) was a link Shepherd couldn't copy; removed it, so pi never writes through it")
        return false
    }

    public struct ForkFailure: Error, CustomStringConvertible {
        public let message: String
        public init(message: String) { self.message = message }
        public var description: String { message }
    }

    /// Copy a session file (a native child's transcript, or an agent's own session) into `cwd`'s
    /// project directory under a fresh session id so `pi --session-id` resumes it as a
    /// first-class agent. Every whole entry is kept (a line pi is still writing is left out);
    /// only the header's id, cwd, and timestamp change. Returns the new id.
    public static func fork(
        sessionFile: String,
        cwd: String,
        sessionsRoot: URL
    ) throws -> String {
        guard var data = FileManager.default.contents(atPath: sessionFile), !data.isEmpty else {
            throw ForkFailure(message: "The session file is missing or unreadable.")
        }
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              var header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["type"] as? String == "session" else {
            throw ForkFailure(message: "The session file has no session header.")
        }
        if let last = data.lastIndex(of: UInt8(ascii: "\n")) { data = data[...last] }
        let sessionID = UUID().uuidString.lowercased()
        let now = Date()
        header["id"] = sessionID
        header["cwd"] = realPath(cwd)
        header["timestamp"] = isoTimestamp.string(from: now)
        header.removeValue(forKey: "parentSession")
        guard let directory = writableProjectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot) else {
            throw ForkFailure(message: "Shepherd's session folder for \(cwd) leads outside its pi home.")
        }
        let url = directory.appendingPathComponent("\(fileTimestamp.string(from: now))_\(sessionID).jsonl")
        do {
            let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (headerData + data[newline...]).write(to: url, options: .atomic)
        } catch {
            throw ForkFailure(message: "Could not copy the transcript: \(error.localizedDescription)")
        }
        return sessionID
    }

    /// A conversation another Mac sent (a move): `source` becomes the session `sessionID` in `cwd`'s project folder, with the header's cwd
    /// this Mac's and the id it was written with, and a displayed note (`shepherd.move`: pi keeps it in the thread like any message) after
    /// the last entry. Every whole line is kept; a line pi was cut off in is dropped. A session of that id already in the folder (a header
    /// Shepherd seeded, or the one an earlier try wrote) is replaced. File work: call it off the main actor. False when nothing was written.
    @discardableResult
    public static func install(_ source: URL, sessionID: String, cwd: String, sessionsRoot: URL, note: String?, now: Date = Date()) -> Bool {
        let fm = FileManager.default
        guard var data = fm.contents(atPath: source.path), !data.isEmpty,
              let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              var header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["type"] as? String == "session", header["id"] as? String == sessionID,
              let directory = writableProjectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot) else { return false }
        if let last = data.lastIndex(of: UInt8(ascii: "\n")) { data = data[...last] }
        header["cwd"] = realPath(cwd)
        guard let headerData = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]) else { return false }
        var body = Data(data[newline...])
        if let note {
            // The note continues the branch pi is on: its parent is the last entry that has an id.
            var parent: String?
            for line in data[data.index(after: newline)...].split(separator: UInt8(ascii: "\n")).reversed() {
                if let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = entry["id"] as? String { parent = id; break }
            }
            var entry: [String: Any] = [
                "type": "custom_message", "id": String(UUID().uuidString.lowercased().prefix(8)), "timestamp": isoTimestamp.string(from: now),
                "customType": "shepherd.move", "content": [["type": "text", "text": note]], "display": true,
            ]
            entry["parentId"] = parent ?? NSNull()
            guard let line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return false }
            body += line + Data("\n".utf8)
        }
        let suffix = "_\(sessionID).jsonl"
        let name = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).first { $0.hasSuffix(suffix) }
            ?? "\(fileTimestamp.string(from: now))_\(sessionID).jsonl"
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for stale in ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []) where stale.hasSuffix(suffix) && stale != name {
                try? fm.removeItem(at: directory.appendingPathComponent(stale))
            }
            try (headerData + body).write(to: directory.appendingPathComponent(name), options: .atomic)
            return true
        } catch {
            ShepherdLog.info("couldn't install session \(sessionID) in \(directory.path): \(error)")
            return false
        }
    }

    /// Nil on failure, otherwise whether the incoming bytes (not an old local file) establish a resume, and where they
    /// were kept (for the install's proof, stamped by the caller: the bytes were validated before the write).
    static func installMove(_ source: URL?, sessionID: String, cwd: String, sessionsRoot: URL, note: String?, now: Date = Date()) -> (resumes: Bool, file: URL)? {
        let fm = FileManager.default
        var data: Data
        if let source {
            guard let incoming = fm.contents(atPath: source.path) else { return nil }
            data = incoming
        } else {
            let seed: [String: Any] = ["type": "session", "version": version, "id": sessionID, "timestamp": isoTimestamp.string(from: now)]
            guard let header = try? JSONSerialization.data(withJSONObject: seed) else { return nil }
            data = header + Data("\n".utf8)
        }
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              var header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["type"] as? String == "session", header["id"] as? String == sessionID,
              let directory = writableProjectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot) else { return nil }
        if let last = data.lastIndex(of: UInt8(ascii: "\n")) { data = data[...last] }
        header["cwd"] = realPath(cwd)
        guard let headerData = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]),
              var body = linkedMoveBody(data[newline...]) else { return nil }
        let history = moveHistory(body)
        if let note {
            let parent = history.leaf
            var id: String
            repeat { id = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8)) } while history.ids.contains(id)
            var entry: [String: Any] = [
                "type": "custom_message", "id": id, "timestamp": isoTimestamp.string(from: now),
                "customType": "shepherd.move", "content": [["type": "text", "text": note]], "display": true,
            ]
            entry["parentId"] = parent ?? NSNull()
            guard let line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
            body += line + Data("\n".utf8)
        }
        let suffix = "_\(sessionID).jsonl"
        let name = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).first { $0.hasSuffix(suffix) }
            ?? "\(fileTimestamp.string(from: now))_\(sessionID).jsonl"
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for stale in ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []) where stale.hasSuffix(suffix) && stale != name {
                try? fm.removeItem(at: directory.appendingPathComponent(stale))
            }
            let installed = directory.appendingPathComponent(name)
            try (headerData + body).write(to: installed, options: .atomic)
            return (history.resumes, installed)
        } catch {
            ShepherdLog.info("couldn't install session \(sessionID) in \(directory.path): \(error)")
            return nil
        }
    }

    // MARK: - Move history validation

    /// Whether the session file holds a conversation pi resumes: a header for `sessionID`
    /// and a branch with something said (text, a valid image, opaque reasoning, a tool call
    /// or result, or a summary). Reads only; never writes. The receiver checks the bytes
    /// before installing them, and the installed file after, so a corrupt or empty import
    /// never counts as a resume. File work: call it off the main actor.
    static func hasMoveHistory(_ file: URL, sessionID: String) -> Bool {
        guard let data = try? Data(contentsOf: file), let first = data.firstIndex(of: 10), let last = data.lastIndex(of: 10),
              let header = try? JSONSerialization.jsonObject(with: data[..<first]) as? [String: Any],
              header["type"] as? String == "session", header["id"] as? String == sessionID,
              let body = linkedMoveBody(data[first...last]) else { return false }
        return moveHistory(body).resumes
    }

    private static func isMoveMarker(_ row: [String: Any]) -> Bool {
        row["type"] as? String == "custom_message" && row["customType"] as? String == "shepherd.move"
    }

    /// Makes implicit legacy linear links and unparented prior `shepherd.move` dividers
    /// explicit so neither a prior move divider nor a new one hides genuine earlier history.
    /// Never joins separate non-move roots (an explicit null parent) or rewrites a tree's branches.
    private static func linkedMoveBody(_ body: Data) -> Data? {
        let lines = body.split(separator: 10, omittingEmptySubsequences: false).dropFirst().dropLast()
        var parsed: [(index: Data.Index, row: [String: Any])] = []
        var usedIDs: Set<String> = []
        for line in lines {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  row["type"] as? String != "session" else { continue }
            if let id = row["id"] as? String, !id.isEmpty { usedIDs.insert(id) }
            parsed.append((line.startIndex, row))
        }
        guard !parsed.isEmpty else { return body }

        func freshID() -> String {
            while true {
                let candidate = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
                if usedIDs.insert(candidate).inserted { return candidate }
            }
        }

        var updated: [Data.Index: [String: Any]] = [:]
        var inLegacyPrefix = true
        var lastID: String?
        var seenFirst = false

        for (index, original) in parsed {
            var row = original
            var modified = false
            let moveMarker = isMoveMarker(row)
            let existingID = (row["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let parentValue = row["parentId"]

            if let parentID = parentValue as? String, !parentID.isEmpty {
                if !(moveMarker && parentID == lastID) { inLegacyPrefix = false }
                if existingID == nil, moveMarker {
                    let id = freshID()
                    row["id"] = id
                    modified = true
                    lastID = id
                } else if let existingID {
                    lastID = existingID
                }
            } else if parentValue is NSNull {
                if moveMarker, let previous = lastID {
                    // A prior move divider must never start a detached root that hides earlier history.
                    let id = existingID ?? freshID()
                    if existingID == nil { row["id"] = id }
                    row["parentId"] = previous
                    modified = true
                    lastID = id
                } else if !seenFirst {
                    if let existingID {
                        lastID = existingID
                    } else {
                        let id = freshID()
                        row["id"] = id
                        modified = true
                        lastID = id
                    }
                } else {
                    // Explicit separate root on a non-move entry: preserve branch isolation.
                    inLegacyPrefix = false
                    if let existingID { lastID = existingID }
                }
            } else {
                if moveMarker {
                    let id = existingID ?? freshID()
                    if existingID == nil { row["id"] = id }
                    row["parentId"] = lastID ?? NSNull()
                    modified = true
                    lastID = id
                } else if inLegacyPrefix {
                    let id = existingID ?? freshID()
                    if existingID == nil { row["id"] = id }
                    row["parentId"] = lastID ?? NSNull()
                    modified = true
                    lastID = id
                } else if let existingID {
                    lastID = existingID
                }
            }

            seenFirst = true
            if modified { updated[index] = row }
        }

        guard !updated.isEmpty else { return body }
        var result = Data("\n".utf8)
        for line in lines {
            if let row = updated[line.startIndex] {
                guard let encoded = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
                result += encoded
            } else {
                result += line
            }
            result.append(10)
        }
        return result
    }

    /// Whether the linked body holds a resume on pi's branch: plain text export omits
    /// images, reasoning and tool traffic, and a display-only move note is not a turn.
    private static func moveHistory(_ body: Data) -> (leaf: String?, ids: Set<String>, resumes: Bool) {
        let lines = body.split(separator: 10)
        var rows: [(id: String, row: [String: Any], line: Data.SubSequence)] = []
        for line in lines {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  row["type"] as? String != "session",
                  let id = row["id"] as? String, !id.isEmpty else { continue }
            rows.append((id, row, line))
        }
        let ids = Set(rows.map(\.id))
        let leaf = rows.last?.id
        guard !rows.isEmpty else { return (leaf, ids, false) }
        // pi's entries form a tree once the conversation has branched; older files carry no
        // parent links, and then every entry is on the one branch. Explicit separate roots
        // are not a legacy file: pi sits on the last entry alone, so an earlier root's
        // words never count as the branch's history.
        var branch: [(row: [String: Any], line: Data.SubSequence)] = []
        if rows.contains(where: { $0.row["parentId"] is String }) {
            var byID: [String: (row: [String: Any], line: Data.SubSequence)] = [:]
            for entry in rows { byID[entry.id] = (entry.row, entry.line) }
            var cursor: String? = rows.last?.id
            var seen: Set<String> = []
            while let id = cursor, let entry = byID[id], seen.insert(id).inserted {
                branch.append(entry)
                cursor = entry.row["parentId"] as? String
            }
            branch = branch.reversed()
        } else if rows.filter({ $0.row["parentId"] is NSNull }).count > 1, let last = rows.last {
            branch = [(last.row, last.line)]
        } else {
            branch = rows.map { ($0.row, $0.line) }
        }
        // A context edit replaces its target's content, or deletes the target when null.
        // The edit entry's own line carries the replacement the opaque check reads.
        var edits: [String: (replacement: [String: Any]?, line: Data.SubSequence)] = [:]
        for entry in branch where entry.row["type"] as? String == "context_edit" {
            guard let target = entry.row["targetId"] as? String, entry.row.keys.contains("replacement") else { continue }
            edits[target] = (entry.row["replacement"] as? [String: Any], entry.line)
        }
        let decoder = JSONDecoder()
        for entry in branch {
            guard let id = entry.row["id"] as? String else { continue }
            if let edit = edits[id] {
                // A deleted target says nothing.
                guard let replacement = edit.replacement,
                      let messageDict = entry.row["message"] as? [String: Any],
                      let messageData = try? JSONSerialization.data(withJSONObject: messageDict),
                      var message = try? decoder.decode(RPCMessage.self, from: messageData),
                      ["user", "assistant", "toolResult", "custom"].contains(message.role),
                      let blocks = replacementBlocks(replacement) else { continue }
                message.content = blocks
                if moveMessageResumes(message, rawLine: edit.line, isEdited: true) { return (leaf, ids, true) }
                continue
            }
            switch entry.row["type"] as? String {
            case "message":
                guard let messageDict = entry.row["message"] as? [String: Any],
                      let messageData = try? JSONSerialization.data(withJSONObject: messageDict),
                      let message = try? decoder.decode(RPCMessage.self, from: messageData) else { continue }
                if moveMessageResumes(message, rawLine: entry.line, isEdited: false) { return (leaf, ids, true) }
            case "compaction", "branch_summary":
                if isPresent(entry.row["summary"] as? String) { return (leaf, ids, true) }
            default:
                continue
            }
        }
        return (leaf, ids, false)
    }

    /// An edit's replacement content: a string is one text block, anything else decodes as blocks.
    private static func replacementBlocks(_ replacement: [String: Any]) -> [RPCContentBlock]? {
        if let text = replacement["content"] as? String { return [.text(text)] }
        guard let blocks = replacement["content"] as? [[String: Any]],
              let data = try? JSONSerialization.data(withJSONObject: blocks),
              let decoded = try? JSONDecoder().decode([RPCContentBlock].self, from: data) else { return nil }
        return decoded
    }

    private static func moveMessageResumes(_ message: RPCMessage, rawLine: Data.SubSequence, isEdited: Bool) -> Bool {
        func present(_ value: String?) -> Bool { isPresent(value) }
        switch message.role {
        case "compactionSummary", "branchSummary": return present(message.summary)
        case "toolResult": guard present(message.toolName), present(message.toolCallId) else { return false }
        case "user", "assistant": break
        default: return false
        }
        let hasBlock = message.content.contains { block in
            switch block {
            case .text(let text): return present(text)
            case .thinking(let text):
                return message.role == "assistant" && present(text) && text != RPCContentBlock.redactedThinkingPlaceholder
            case .toolCall(let id, let name, let arguments):
                guard message.role == "assistant", present(id), present(name), case .object? = arguments else { return false }
                return true
            case .image(let type, let data, let ref):
                return isValidHistoryImage(mimeType: type, base64: data, ref: ref)
            case .unknown: return false
            }
        }
        return hasBlock || (message.role == "assistant" && hasValidOpaqueThinking(in: rawLine, isEdited: isEdited))
    }

    private static func isPresent(_ value: String?) -> Bool {
        value?.contains(where: { !$0.isWhitespace }) == true
    }

    private static let rawThinkingDecoder = JSONDecoder()

    /// Plaintext reasoning field names pi-ai's `openai-completions` stores in `thinkingSignature`
    /// alongside streamed reasoning deltas; with empty `thinking`, they carry no opaque reasoning.
    private static let plaintextReasoningSignatureFields: Set<String> = [
        "reasoning_content",
        "reasoning",
        "reasoning_text",
    ]

    private struct RawContentEnvelope: Decodable {
        let message: RawMessage?
        let replacement: RawReplacement?

        struct RawMessage: Decodable {
            let content: [RawThinkingBlock]?
            private enum CodingKeys: String, CodingKey { case content }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                content = try? c.decodeIfPresent([RawThinkingBlock].self, forKey: .content)
            }
        }

        struct RawReplacement: Decodable {
            let content: [RawThinkingBlock]?
            private enum CodingKeys: String, CodingKey { case content }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                content = try? c.decodeIfPresent([RawThinkingBlock].self, forKey: .content)
            }
        }

        struct RawThinkingBlock: Decodable {
            let isValidOpaqueThinking: Bool

            private enum CodingKeys: String, CodingKey { case type, thinking, thinkingSignature, redacted }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                guard (try? c.decodeIfPresent(String.self, forKey: .type)) == "thinking" else {
                    isValidOpaqueThinking = false
                    return
                }
                do {
                    _ = try c.decodeIfPresent(String.self, forKey: .thinking)
                    let signature = try c.decodeIfPresent(String.self, forKey: .thinkingSignature)
                    _ = try c.decodeIfPresent(Bool.self, forKey: .redacted)
                    isValidOpaqueThinking = signature.map(PiSessionFile.isValidOpaqueThinkingSignature) ?? false
                } catch {
                    isValidOpaqueThinking = false
                }
            }
        }
    }

    private static func hasValidOpaqueThinking(in rawLine: Data.SubSequence?, isEdited: Bool) -> Bool {
        guard let rawLine,
              let envelope = try? rawThinkingDecoder.decode(RawContentEnvelope.self, from: rawLine) else { return false }
        let blocks = isEdited ? envelope.replacement?.content : envelope.message?.content
        return blocks?.contains(where: \.isValidOpaqueThinking) == true
    }

    /// Validates opaque/encrypted `thinkingSignature` values per Pi's provider schemas:
    /// - OpenAI Responses JSON reasoning object with non-empty `encrypted_content`
    /// - OpenRouter / chat-completions JSON array with a `reasoning.encrypted` item with non-empty `data`
    /// - Provider opaque tokens (Anthropic `redacted_thinking` / omitted display, Gemini/Bedrock signatures)
    /// Rejects empty, whitespace, plaintext field-name markers, and malformed/empty JSON structures.
    private static func isValidOpaqueThinkingSignature(_ signature: String) -> Bool {
        let trimmed = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("{") {
            guard let item = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
                  item["type"] as? String == "reasoning",
                  let encrypted = item["encrypted_content"] as? String else { return false }
            return encrypted.contains(where: { !$0.isWhitespace })
        }
        if trimmed.hasPrefix("[") {
            guard let details = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [[String: Any]] else { return false }
            return details.contains { detail in
                guard detail["type"] as? String == "reasoning.encrypted",
                      let data = detail["data"] as? String else { return false }
                return data.contains(where: { !$0.isWhitespace })
            }
        }
        guard !trimmed.contains(where: \.isWhitespace),
              !plaintextReasoningSignatureFields.contains(trimmed),
              trimmed != "null", trimmed != "true", trimmed != "false",
              !trimmed.hasPrefix("\""), !trimmed.hasPrefix("}"), !trimmed.hasPrefix("]") else { return false }
        return true
    }

    /// Validates an image content block: either a valid `RPCImageRef` (when `base64` is absent), or
    /// real raster image bytes whose decoded format matches `mimeType` (and any accompanying `ref`).
    /// Bounded before anything allocates: an over-long payload never decodes.
    private static func isValidHistoryImage(mimeType: String, base64: String, ref: RPCImageRef?) -> Bool {
        guard NativeImage.threadMimeTypes.contains(mimeType) else { return false }
        if base64.isEmpty {
            guard let ref else { return false }
            return ThreadImages.named(mimeType: mimeType, ref: ref) != nil
        }
        guard base64.utf8.count <= (NativeImage.maxBytes * 4 / 3) + 8,
              let bytes = Data(base64Encoded: base64), !bytes.isEmpty,
              let decoded = decodedImageProperties(bytes), decoded.mimeType == mimeType else { return false }
        if let ref {
            guard let named = ThreadImages.named(mimeType: mimeType, ref: ref),
                  named.byteCount == bytes.count,
                  named.width == decoded.width,
                  named.height == decoded.height else { return false }
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard named.hash == hash else { return false }
        }
        return true
    }

    private static func decodedImageProperties(_ data: Data) -> (mimeType: String, width: Int, height: Int)? {
        guard data.count <= NativeImage.maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let detected = CGImageSourceGetType(source) as String?,
              let mimeType = UTType(detected)?.preferredMIMEType,
              NativeImage.threadMimeTypes.contains(mimeType),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              NativeImage.fitsPixelBound(width: width, height: height),
              // ImageIO forgives a bad checksum or zlib header, so PNGs face a strict stream check too: headers and
              // checksums alone still don't prove the pixels. Bounded by the byte count and pixel dimensions above.
              mimeType != "image/png" || Self.pngStreamIsIntact(data, width: width, height: height),
              // Headers alone don't prove an image: the compressed pixels must decode. Bounded above by the byte
              // count and the pixel dimensions, off the main actor with the rest of install validation.
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
        return (mimeType, width, height)
    }

    /// A PNG's compressed stream, strictly: every chunk's checksum verifies, and the IDAT payload inflates under a
    /// strict decoder into the bounded pixel buffer. Catches corrupt pixels a lenient decoder would still draw.
    private static func pngStreamIsIntact(_ data: Data, width: Int, height: Int) -> Bool {
        guard data.count > 8, data[0..<8].elementsEqual([137, 80, 78, 71, 13, 10, 26, 10] as [UInt8]) else { return false }
        var payload = Data()
        var at = 8
        while at + 12 <= data.count {
            let length = Int(data[at]) << 24 | Int(data[at + 1]) << 16 | Int(data[at + 2]) << 8 | Int(data[at + 3])
            guard length >= 0, at + 12 + length <= data.count else { return false }
            guard Self.crc32(data[(at + 4)..<(at + 8 + length)]) == Self.uint32(data, at: at + 8 + length) else { return false }
            if data[(at + 4)..<(at + 8)].elementsEqual("IDAT".utf8) { payload.append(data[(at + 8)..<(at + 8 + length)]) }
            if data[(at + 4)..<(at + 8)].elementsEqual("IEND".utf8) { break }
            at += 12 + length
        }
        guard !payload.isEmpty else { return false }
        // A scanline per row plus filter bytes, at most four bytes a pixel: the strict decode can't outgrow the pixels.
        let bound = height + width * height * 4 + 64
        var decoded = Data(count: bound)
        let inflated = decoded.withUnsafeMutableBytes { dst in
            payload.withUnsafeBytes { src in
                compression_decode_buffer(dst.baseAddress!, bound, src.baseAddress!, payload.count, nil, COMPRESSION_ZLIB)
            }
        }
        return inflated > 0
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

    private static func uint32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }

    /// What was said in a session, oldest first, as "user: …" and "assistant: …" paragraphs: the
    /// user's and the assistant's text along the branch pi is on (walked back from its last
    /// entry by `parentId`), never thinking, tool calls or their results. Nil when the file
    /// is missing or holds nothing said. File work: call it off the main actor.
    /// What dispatched threads reported, as `origins` (the support folder's `thread-origins`) keeps for `sessionID`, is
    /// "reports: …", never the user's.
    public static func transcript(file: URL, sessionID: String, origins: URL?) -> String? {
        guard let data = FileManager.default.contents(atPath: file.path) else { return nil }
        return SavedTranscript.text(branchMessages(data), sessionID: sessionID, origins: origins)
    }

    static func transcriptSnapshot(file: URL?, sessionID: String, beforeEntryID: String?, origins: ThreadOriginStore?) -> NativeThreadResult {
        var snapshot = PiSessionPreview.empty(sessionID: sessionID, model: nil, thinking: nil)
        snapshot.supportedActions = []
        guard let file else {
            return beforeEntryID == nil ? .snapshot(value: snapshot) : staleTranscriptCursor
        }
        guard let data = try? Data(contentsOf: file) else {
            return .failure(code: "transcript_unavailable", message: "The saved transcript couldn’t be read. Nothing was copied.")
        }
        // A page from a different file revision must never be mixed into the clipboard.
        snapshot.generation = SHA256.hash(data: data).description
        let history = SavedTranscript.rows(branchMessages(data), sessionID: sessionID, origins: origins)
        let end: Int
        if let beforeEntryID {
            guard let index = Int(beforeEntryID), history.indices.contains(index) else { return staleTranscriptCursor }
            end = index
        } else {
            end = history.count
        }
        // Each page reads the whole file, so only the byte budget ends one.
        RPCThreadState.fillPage(&snapshot, from: history, end: end, rowLimit: nil)
        // The thread UI can display a large single row, but it still has to fit on the wire.
        guard end == 0 || (!snapshot.messages.isEmpty && RPCThreadState.bytes(snapshot) < NDJSON.maxPayloadBytes - 1024) else {
            return .failure(code: "transcript_unavailable", message: "A transcript message is too large to copy on this device. Nothing was copied.")
        }
        return .snapshot(value: snapshot)
    }

    private static let staleTranscriptCursor: NativeThreadResult = .failure(
        code: "stale_cursor", message: "The saved transcript changed. Try copying it again."
    )

    static func transcriptMessages(_ data: Data) -> [(role: String, text: String)] {
        KestrelSessionFile.said(branchMessages(data))
    }

    /// The user's and the assistant's messages along the branch pi is on, oldest first: their text and time alone.
    static func branchMessages(_ data: Data) -> [RPCMessage] {
        var entries: [String: [String: Any]] = [:]
        var order: [String] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  entry["type"] as? String != "session" else { continue }
            let id = entry["id"] as? String ?? "#\(order.count)"
            entries[id] = entry
            order.append(id)
        }
        // pi's entries form a tree once the conversation has branched; older files carry no
        // parent links, and then every entry is on the one branch.
        var branch: [String] = []
        var cursor = order.last
        var seen: Set<String> = []
        while let id = cursor, let entry = entries[id], seen.insert(id).inserted {
            branch.append(id)
            cursor = entry["parentId"] as? String
        }
        if branch.count < order.count, !order.contains(where: { entries[$0]?["parentId"] is String }) { branch = order.reversed() }
        return branch.reversed().compactMap { id -> RPCMessage? in
            guard let entry = entries[id], entry["type"] as? String == "message",
                  let message = entry["message"] as? [String: Any],
                  let role = message["role"] as? String, role == "user" || role == "assistant" else { return nil }
            let texts: [String]
            if let plain = message["content"] as? String {
                texts = [plain]
            } else {
                let blocks = message["content"] as? [[String: Any]] ?? []
                texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            }
            return RPCMessage(role: role, content: texts.map { .text($0) }, timestamp: message["timestamp"] as? Double)
        }
    }

    /// `2026-08-22T01:34:01.750Z`
    private static let isoTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter
    }()

    /// `2026-08-22T01-34-01-750Z` (pi's filename-safe rendition).
    private static let fileTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS'Z'"
        return formatter
    }()
}
