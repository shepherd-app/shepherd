import Darwin
import Foundation
import ShepherdProtocol

/// Muse is not a last-writer-wins file. Each Mac advertises its latest OAuth pair
/// and its predecessors. A concurrent refresh is a sibling, never a successor.
/// Ends are durable, non-secret values, not Fleet deletions. Old builds relay
/// these credential units but don't own them, even after snapshot compaction.
struct FleetMuseAuth {
    let file: URL
    let exclusions: URL
    let onWrite: (@Sendable () -> Void)?

    private static let head = FleetUnit.harnessAuth("muse/v2/head/")
    private static let end = FleetUnit.harnessAuth("muse/v2/end/")
    private var directory: URL { file.deletingLastPathComponent() }
    private var receipt: URL { directory.appendingPathComponent(".shepherd-muse-sync.json") }

    private struct State: Codable, Equatable {
        var current: String?
        var ancestors: [String]?
        var pending: String?
        var blocked: String?
    }

    // Keep retirement of older generations even after the next sign-in replaces
    // this Mac's head. The proof contains no credentials.
    private struct Logout: Codable {
        let generation: String
        let ancestors: [String]
    }

    private struct Head: Codable {
        var meta: Data
        var ancestors: [String]

        var generation: String? {
            guard let slot = try? JSONSerialization.jsonObject(with: meta) as? [String: Any],
                  slot["api_key"] == nil,
                  slot["storage"] == nil || slot["storage"] as? String == "file",
                  slot["mechanism"] == nil || slot["mechanism"] as? String == "oauth",
                  let access = slot["access_token"] as? String,
                  let refresh = slot["refresh_token"] as? String,
                  [access, refresh].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  let pair = FleetPiSettingsSource.canonical([access, refresh]) else { return nil }
            return FleetSyncProtocol.hash(pair)
        }
    }

    private struct History {
        var heads: [String: Head] = [:]
        var ended = Set<String>()
        var superseded = Set<String>()

        init(_ store: FleetStore) {
            for unit in store.units where unit.hasPrefix(head) || unit.hasPrefix(end) {
                guard let op = store.winner(of: unit), !op.seed, case .value(let text) = op.change else { continue }
                if unit == head + op.mac.uuidString,
                   let value = try? JSONDecoder().decode(Head.self, from: Data(text.utf8)),
                   let id = value.generation, !value.ancestors.contains(id),
                   value.ancestors.allSatisfy(FleetSyncProtocol.isHash) {
                    heads[id] = value
                    superseded.formUnion(value.ancestors)
                } else if let logout = try? JSONDecoder().decode(Logout.self, from: Data(text.utf8)),
                          unit == end + logout.generation, FleetSyncProtocol.isHash(logout.generation),
                          logout.ancestors.allSatisfy(FleetSyncProtocol.isHash) {
                    ended.insert(logout.generation)
                    superseded.formUnion(logout.ancestors)
                }
            }
        }
    }

    private func bytes(_ url: URL) throws -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try Data(contentsOf: url)
    }

    private var allowed: Bool {
        do {
            guard let data = try bytes(exclusions) else { return true }
            let names = try JSONDecoder().decode([String].self, from: data)
            return FleetHarnessAuthSource.Kind.muse.exclusionNames.isDisjoint(with: names)
        } catch { return false }
    }

    private func state() throws -> State {
        guard let data = try bytes(receipt) else { return State() }
        return try JSONDecoder().decode(State.self, from: data)
    }

    private func save(_ value: State) throws {
        try FleetHarnessAuthSource.writePrivateAtomic(JSONEncoder().encode(value), to: receipt)
    }

    private struct Document {
        let raw: Data?
        var root: [String: Any]
        var providers: [String: Any]
        var slot: Data? { providers["meta"].flatMap(FleetPiSettingsSource.canonical) }
        var generation: String? { slot.flatMap { Head(meta: $0, ancestors: []).generation } }

        init(_ data: Data?) throws {
            raw = data
            guard let data else {
                root = ["schema_version": 1]
                providers = [:]
                return
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = object["providers"] as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            root = object
            providers = entries
        }
    }

    /// Shared by the app's account control and the host. Never wait on the server queue.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent(".shepherd-muse.lock").path,
                      O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        return try body()
    }

    static func logout(home: URL, exchange: (@escaping () throws -> Void) throws -> Bool) throws {
        let sync = Self(file: home.appendingPathComponent("config/muse/auth.json"),
                        exclusions: home.deletingLastPathComponent().appendingPathComponent("fleet/credentials-excluded.json"),
                        onWrite: nil)
        try sync.locked {
            let before = try? Document(sync.bytes(sync.file))
            let eligible = sync.allowed
            let sent = try exchange {
                // account/read may itself have rotated the pair.
                guard let before, before.slot == nil || before.generation != nil,
                      try sync.bytes(sync.file) == before.raw else { throw CocoaError(.fileWriteUnknown) }
            }
            guard sent, let before, let id = before.generation,
                  let after = try? Document(sync.bytes(sync.file)), after.slot == nil else { return }
            // A helper may unlink or recreate the document; retain every non-Meta entry.
            var providers = before.providers
            providers["meta"] = nil
            providers.merge(after.providers) { _, newer in newer }
            var root = before.root.merging(after.root) { _, newer in newer }
            root["providers"] = providers
            try sync.replace(root, expecting: after.raw)
            var local = try sync.state()
            local.blocked = id
            if eligible, sync.allowed, local.current == id { local.pending = id }
            try sync.save(local)
        }
    }

    private func replace(_ root: [String: Any], expecting raw: Data?) throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        try FleetHarnessAuthSource.writePrivateAtomic(data, to: file) {
            guard try bytes(file) == raw else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    func scan(store: FleetStore, name: String) -> [FleetOp] {
        var ops: [FleetOp] = []
        do {
            try locked {
                guard allowed else { return }
                let history = History(store)
                let initial = try state()
                var local = initial
                if let id = local.pending, local.current == id {
                    if history.heads[id] != nil, !history.ended.contains(id), !history.superseded.contains(id) {
                        let logout = Logout(generation: id, ancestors: local.ancestors ?? [])
                        let text = String(decoding: try JSONEncoder().encode(logout), as: UTF8.self)
                        guard let op = store.appendLocal(unit: Self.end + id, change: .value(text), seed: false, name: name) else { return }
                        ops.append(op)
                    }
                    local.pending = nil
                    local.current = nil
                    local.ancestors = nil
                    try save(local)
                }
                let document = try Document(bytes(file))
                guard let id = document.generation, let meta = document.slot,
                      id != local.blocked, !history.ended.contains(id), !history.superseded.contains(id) else { return }
                if history.heads[id] == nil {
                    var ancestors: [String] = []
                    if let parent = local.current, parent != local.blocked {
                        // A refresh racing a received end isn't a fresh sign-in.
                        guard !history.ended.contains(parent), !history.superseded.contains(parent),
                              let previous = history.heads[parent] else { return }
                        ancestors = Array((previous.ancestors + [parent]).suffix(512))
                    }
                    let data = try JSONEncoder().encode(Head(meta: meta, ancestors: ancestors))
                    guard data.count <= FleetSyncProtocol.maxInlineValueBytes, try bytes(file) == document.raw,
                          let op = store.appendLocal(unit: Self.head + store.mac.uuidString,
                              change: .value(String(decoding: data, as: UTF8.self)), seed: false, name: name) else { return }
                    ops.append(op)
                    local.ancestors = ancestors
                } else {
                    local.ancestors = history.heads[id]?.ancestors
                }
                local.current = id
                if local != initial { try save(local) }
            }
        } catch { /* An unreadable or busy source has no edits. */ }
        return ops
    }

    func apply(store: FleetStore) throws {
        let history = History(store)
        let changed = try locked {
            guard allowed, var local = try? state(), local.pending == nil,
                  var document = try? Document(bytes(file)) else { return false }
            let current = document.generation
            // Never replace a local key, reference, partial slot or unscanned edit.
            guard document.slot == nil || (current != nil && current == local.current) else { return false }
            if let id = current, history.ended.contains(id) {
                document.providers["meta"] = nil
                local.blocked = id
                local.current = nil
                local.ancestors = nil
            } else {
                let candidates = history.heads.filter { id, head in
                    guard id != local.blocked, !history.ended.contains(id),
                          !history.superseded.contains(id) else { return false }
                    // An end for an older pair cannot stop two already rotated
                    // peers from continuing to sync their shared successor.
                    if let base = local.current, !history.ended.contains(base) {
                        guard let index = head.ancestors.firstIndex(of: base) else { return false }
                        return history.ended.isDisjoint(with: head.ancestors[index...])
                    }
                    return history.ended.isDisjoint(with: head.ancestors)
                }
                guard candidates.count == 1, let (id, head) = candidates.first else { return false }
                document.providers["meta"] = try JSONSerialization.jsonObject(with: head.meta)
                local.current = id
                local.ancestors = head.ancestors
            }
            document.root["providers"] = document.providers
            try replace(document.root, expecting: document.raw)
            try save(local)
            return true
        }
        if changed { onWrite?() }
    }
}
