import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Server-queue owned. Independent of live workspace status, which startup resets to idle.
final class AgentRecoveryStore {
    static let attemptLimit = 3

    struct Checkpoint: Codable, Equatable, Sendable {
        var sessionID: String
        var active: Bool
        var items: [RPCThreadState.QueueItem]
        var pending: [RPCThreadState.QueueItem]
        var paused: Bool
        var mode: NativeQueueMode
        var attempts = 0
        var operationID: UUID?
        var token: String?
        var fence: String?
        /// Held after pi stopped on its own: the queue waits, paused, for Retry. Older files decode
        /// it as nil and older binaries ignore it; written only when set.
        var heldAfterExit: Bool?
        /// The background work the turn only waited for, its reply over (`RPCThreadState.backgroundWork`): a restart
        /// ends it, and there is no turn to continue. Older files decode it as nil; written only when set.
        var background: String?
        /// A Claude Code thread had a question open, which a restart drops with the turn that asked it: the thread
        /// says so. Older files decode it as nil; written only when set.
        var question: Bool?
        /// The staged held openings' operations, in order: sends the host accepted before pi
        /// existed or read them. Older files decode it as nil; written only when set.
        var unreadOpenings: [UUID]?
    }

    private let directory: URL
    private var loaded: Set<AgentID> = []
    private var records: [AgentID: Checkpoint] = [:]
    private var revisions: [AgentID: UInt64] = [:]
    private var lastRetirement: [AgentID: UInt64] = [:]
    func permitsRebase(for agent: AgentID, from version: UInt64) -> Bool {
        version >= lastRetirement[agent, default: 0]
    }

    func revision(for agent: AgentID) -> UInt64 { revisions[agent, default: 0] }

    struct Stage: Sendable {
        var url: URL
        var checkpoint: Checkpoint
    }

    /// Same JSON as `save`, including inline images. Older binaries can read every accepted
    /// checkpoint; encoding and file synchronization happen only on the file worker.
    static func stage(_ checkpoint: Checkpoint, at destination: URL) throws -> Stage {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(".recovery-stage-\(UUID().uuidString)")
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: JSONEncoder().encode(checkpoint))
            try file.synchronize()
            try file.close()
            return Stage(url: url, checkpoint: checkpoint)
        } catch {
            try? file.close()
            _ = unlink(url.path)
            throw error
        }
    }

    func commit(_ staged: Stage, for agent: AgentID, version: UInt64) throws {
        guard revision(for: agent) == version else { throw CancellationError() }
        guard rename(staged.url.path, file(for: agent).path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        records[agent] = staged.checkpoint
        loaded.insert(agent)
        revisions[agent, default: 0] &+= 1
    }

    /// A Retry may omit remote operations whose grants were revoked. Stage
    /// only the surviving checkpoint off queue, then fence it at pane bind.
    struct OpeningRetirement: Sendable {
        let agent: AgentID
        let version: UInt64
        let file: URL
        let remaining: Checkpoint?

        func stage() throws -> Stage? {
            try remaining.map { try AgentRecoveryStore.stage($0, at: file) }
        }
    }

    func retiring(_ omitted: [RPCThreadState.QueueItem], for agent: AgentID,
                  conversation: String, launch: Checkpoint?) throws -> OpeningRetirement? {
        guard !omitted.isEmpty else { return nil }
        let saved = try checkpoint(for: agent)
        guard saved == launch else { throw CancellationError() }
        guard var next = saved else { return nil }
        guard next.sessionID == conversation else { throw CancellationError() }
        let ids = Set(omitted.map(\.entry.id))
        // Never erase queued, in-flight or local-review input on an ID match.
        // The unread index and the saved payload must identify the held copy.
        guard ids.count == omitted.count, next.items.allSatisfy({ !ids.contains($0.entry.id) }) else {
            throw CancellationError()
        }
        let matches = next.pending.filter { ids.contains($0.entry.id) }
        guard Set(matches.map(\.entry.id)).count == matches.count,
              matches.allSatisfy({ row in
                  row.remoteHeld == true && row.reviewFingerprint == nil &&
                  next.unreadOpenings?.contains(row.entry.id) == true &&
                  omitted.contains { $0.entry.id == row.entry.id && $0.remoteHeld == true && $0.reviewFingerprint == nil &&
                      RPCThreadState.heldSendFingerprint($0) == RPCThreadState.heldSendFingerprint(row) }
              }) else { throw CancellationError() }
        guard !matches.isEmpty else { return nil }
        next.pending.removeAll { ids.contains($0.entry.id) }
        next.unreadOpenings?.removeAll { ids.contains($0) }
        if next.unreadOpenings?.isEmpty == true { next.unreadOpenings = nil }
        let empty = next.items.isEmpty && next.pending.isEmpty && !next.active && next.operationID == nil && next.question == nil
        return OpeningRetirement(agent: agent, version: revision(for: agent), file: file(for: agent), remaining: empty ? nil : next)
    }

    func commit(_ retirement: OpeningRetirement, staged: Stage?) throws {
        let agent = retirement.agent
        guard retirement.version == revision(for: agent), retirement.remaining == staged?.checkpoint else {
            throw CancellationError()
        }
        if let staged {
            try commit(staged, for: agent, version: retirement.version)
        } else {
            guard unlink(retirement.file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            records[agent] = nil
            revisions[agent, default: 0] &+= 1
        }
        // Equal baselines (including nil) must never let an older stage
        // reintroduce a send that Retry just retired.
        lastRetirement[agent] = revision(for: agent)
    }

    init(directory: URL) { self.directory = directory }

    /// Idle recovery has no file. Never decode (or quarantine) one as part of
    /// automatic deletion: even an unreadable or already quarantined queue wins.
    static func verifyAbsent(_ file: URL) throws {
        let directory = file.deletingLastPathComponent()
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return }
            throw OrchestratorRefusal("Cannot verify the recovery folder.")
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              try !FileManager.default.contentsOfDirectory(atPath: directory.path).contains(where: {
                  $0 == file.lastPathComponent || $0.hasPrefix(file.lastPathComponent + ".corrupt-")
              }) else { throw OrchestratorRefusal("The thread has retained recovery data.") }
    }

    /// Server queue, immediately before removing the record. The directory scan
    /// ran off-queue; a checkpoint landing meanwhile must invalidate its result.
    func stillAbsent(_ agent: AgentID, at version: UInt64) -> Bool {
        var info = stat()
        return revision(for: agent) == version && records[agent] == nil
            && lstat(file(for: agent).path, &info) != 0 && errno == ENOENT
    }

    func checkpoint(for agent: AgentID) throws -> Checkpoint? {
        if !loaded.contains(agent) {
            let url = file(for: agent)
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                do {
                    records[agent] = try JSONDecoder().decode(Checkpoint.self, from: data)
                } catch is DecodingError {
                    // Preserve the unreadable work for inspection; never overwrite it to admit
                    // a new send. A failed quarantine remains an error and blocks replacement.
                    let quarantine = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
                    try FileManager.default.moveItem(at: url, to: quarantine)
                    ShepherdLog.warning("Quarantined an unreadable agent recovery checkpoint")
                }
            }
            loaded.insert(agent)
        }
        return records[agent]
    }

    // Synchronous cancellation/startup/shutdown fences invalidate staged admission. Ordinary
    // changes use stage/commit; no background writer can replace a newer Stop checkpoint.
    func save(_ checkpoint: Checkpoint?, for agent: AgentID, force: Bool = false) throws {
        let previous = try self.checkpoint(for: agent)
        guard force || checkpoint != previous else { return }
        if let checkpoint {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(checkpoint).write(to: file(for: agent), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(for: agent).path)
        } else if previous != nil {
            try FileManager.default.removeItem(at: file(for: agent))
        }
        records[agent] = checkpoint
        revisions[agent, default: 0] &+= 1
    }

    func prune(keeping agents: Set<AgentID>) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let names = Set(agents.map { file(for: $0).lastPathComponent })
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix(".recovery-stage-") || (url.pathExtension == "json" && !names.contains(url.lastPathComponent)) {
            try FileManager.default.removeItem(at: url)
        }
        records = records.filter { agents.contains($0.key) }
        loaded.formIntersection(agents)
    }

    func file(for agent: AgentID) -> URL {
        // IDs are opaque; encoding also keeps imported IDs from becoming filesystem paths.
        let name = Data(agent.rawValue.utf8).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
}

extension AgentRecoveryStore.Checkpoint {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        active = try c.decode(Bool.self, forKey: .active)
        items = try c.decode([RPCThreadState.QueueItem].self, forKey: .items)
        pending = try c.decode([RPCThreadState.QueueItem].self, forKey: .pending)
        paused = try c.decode(Bool.self, forKey: .paused)
        mode = try c.decode(NativeQueueMode.self, forKey: .mode)
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        operationID = try c.decodeIfPresent(UUID.self, forKey: .operationID)
        token = try c.decodeIfPresent(String.self, forKey: .token)
        fence = try c.decodeIfPresent(String.self, forKey: .fence)
        heldAfterExit = try c.decodeIfPresent(Bool.self, forKey: .heldAfterExit)
        background = try c.decodeIfPresent(String.self, forKey: .background)
        question = try c.decodeIfPresent(Bool.self, forKey: .question)
        unreadOpenings = try c.decodeIfPresent([UUID].self, forKey: .unreadOpenings)
    }
}
