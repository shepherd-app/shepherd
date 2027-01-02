import Darwin
import Foundation
import ShepherdProtocol

/// Local Fleet status only. Fixed messages never interpolate Keychain data,
/// peer names, account identifiers, provider errors or operation contents.
package enum FleetClaudeIssue: String {
    case signIn = "Claude sign-in pending. Open Settings ▸ Claude Code on this Mac and sign in to your subscription."
    case signOut = "Claude sign-out pending. Open Settings ▸ Claude Code on this Mac and sign out of your subscription."
    case conflict = "Claude sign-ins differ. In Settings ▸ Claude Code on this Mac, sign out and sign back in with the subscription you want to use."
    case unavailable = "Claude sync paused. Unlock this Mac’s Keychain and check your subscription in Settings ▸ Claude Code."
    case legacy = "Claude sync pending. Update Shepherd on the other Mac, then check your subscription in Settings ▸ Claude Code on this Mac."
}

/// Claude refreshes can race on disconnected Macs. As for Muse, keep one head
/// per origin and durable ends in the existing Mac-only credential namespace.
/// A later Fleet clock says nothing about which OAuth pair is newer.
struct FleetClaudeAuth {
    let entry: FleetSecurityKeychainEntry
    let keychain: any FleetSecurityKeychain
    let exclusions: URL

    private static let maxAncestors = 192
    private static let head = FleetUnit.harnessAuth("claude/subscription/v2/head/")
    private static let end = FleetUnit.harnessAuth("claude/subscription/v2/end/")
    private var directory: URL { exclusions.deletingLastPathComponent() }
    private var receipt: URL { directory.appendingPathComponent("claude-subscription.json") }

    private struct Credential {
        let raw: String
        let id: String
        let expiry: Int64?

        init?(_ raw: String) {
            struct Envelope: Decodable {
                struct OAuth: Decodable {
                    let accessToken: String
                    let refreshToken: String
                    let expiresAt: Int64?
                }
                let claudeAiOauth: OAuth
            }
            guard raw.utf8.count <= FleetSecurityKeychainSource.maxValueBytes,
                  let oauth = try? JSONDecoder().decode(Envelope.self, from: Data(raw.utf8)).claudeAiOauth,
                  oauth.expiresAt.map({ $0 > 0 }) ?? true,
                  [oauth.accessToken, oauth.refreshToken].allSatisfy({
                      !$0.isEmpty && $0.utf8.allSatisfy { (33...126).contains($0) }
                  }),
                  let pair = FleetPiSettingsSource.canonical([oauth.accessToken, oauth.refreshToken]) else { return nil }
            self.raw = raw
            id = FleetSyncProtocol.hash(pair)
            expiry = oauth.expiresAt
        }
    }

    // A Mac can recognize a matching local session and retire its predecessors
    // without ever sharing the tokens. No CLI operation can condition a change
    // on both slots and an independent logout, even on a seemingly empty Mac.
    private struct Head: Codable {
        let generation: String
        let ancestors: [String]
        let afterLogout: String?
        let acknowledged: [String]?
    }

    private struct End: Codable {
        let generations: [String]
        let afterLogout: String?
    }

    private struct History {
        var heads: [String: Head] = [:]
        var retired = Set<String>()
        // Each end covers the observed generation and its proven predecessors.
        // Preserve the link across a complete offline login/logout cycle.
        var ended = Set<String>()
        var previousEnd: [String: String] = [:]
        var covered: [String: Set<String>] = [:]

        var live: [String: Head] {
            heads.filter { !retired.contains($0.key) && ended.isDisjoint(with: $0.value.ancestors) }
        }

        func follows(_ blocked: String, from latest: String?) -> Bool {
            var cursor = latest
            var seen = Set<String>()
            while let id = cursor, seen.insert(id).inserted {
                if id == blocked || covered[id]?.contains(blocked) == true { return true }
                cursor = previousEnd[id]
            }
            return false
        }

        init(_ store: FleetStore) {
            for unit in store.units where unit.hasPrefix(head) || unit.hasPrefix(end) {
                guard let op = store.winner(of: unit), !op.seed, case .value(let text) = op.change else { continue }
                let data = Data(text.utf8)
                if unit == head + op.mac.uuidString,
                   let value = try? JSONDecoder().decode(Head.self, from: data),
                   FleetSyncProtocol.isHash(value.generation), !value.ancestors.contains(value.generation),
                   (value.acknowledged ?? []).allSatisfy(FleetSyncProtocol.isHash),
                   value.ancestors.count <= maxAncestors,
                   value.afterLogout.map(FleetSyncProtocol.isHash) ?? true,
                   value.ancestors.allSatisfy(FleetSyncProtocol.isHash) {
                    heads[value.generation] = value
                    retired.formUnion(value.ancestors)
                } else if unit.hasPrefix(end) {
                    let logout = try? JSONDecoder().decode(End.self, from: data)
                    guard let ids = logout?.generations ?? (try? JSONDecoder().decode([String].self, from: data)),
                          ids.count <= maxAncestors + 1, let id = ids.last, unit == end + id,
                          ids.allSatisfy(FleetSyncProtocol.isHash) else { continue }
                    if let previous = logout?.afterLogout, FleetSyncProtocol.isHash(previous) {
                        previousEnd[id] = previous
                    }
                    covered[id] = Set(ids)
                    ended.formUnion(ids)
                    retired.formUnion(ids)
                }
            }
        }
    }

    // The receipt stores only hashes and expiry metadata. Remember both slots so losing
    // the primary never promotes a previously shadowed fallback.
    private struct State: Codable, Equatable {
        var current: String?
        var slots: [String: String] = [:]
        var pending: [String]?
        var previousEnd: String?
        var expiry: Int64?
        var shadow: String?
        // A locally completed sign-in can satisfy earlier requests even
        // when Claude issues a different pair on each Mac.
        var requested: [String]?
        var acknowledged: [String]?
        var localLogout: Bool?
        var blocked: String?
        var ancestors: [String] = []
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
            return try entry.exclusionNames.isDisjoint(with: JSONDecoder().decode([String].self, from: data))
        } catch { return false }
    }

    private func state() throws -> State {
        guard let data = try bytes(receipt) else { return State() }
        return try JSONDecoder().decode(State.self, from: data)
    }

    private func save(_ value: State) throws {
        try FleetHarnessAuthSource.writePrivateAtomic(JSONEncoder().encode(value), to: receipt)
    }

    // Serialize app logout and host reconciliation without waiting on the server queue.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
        return try body()
    }

    private typealias Slots = [String: String]
    private func read() throws -> Slots {
        var values = Slots()
        for account in entry.fallbackAccounts + [entry.account] {
            if let raw = try keychain.read(service: entry.service, account: account) {
                guard Credential(raw) != nil else { throw CocoaError(.fileReadCorruptFile) }
                values[account] = raw
            }
        }
        return values
    }

    private func hashes(_ slots: Slots) -> Slots {
        slots.mapValues { FleetSyncProtocol.hash(Data($0.utf8)) }
    }

    private func active(_ slots: Slots) -> Credential? {
        ([entry.account] + entry.fallbackAccounts).lazy.compactMap { slots[$0].flatMap(Credential.init) }.first
    }

    static func logout(root: URL, command: () throws -> Void) throws {
        let support = root.deletingLastPathComponent()
        guard let keys = SecurityCLIKeychain.forHost(),
              let entry = FleetSecurityKeychainEntry.defaults(supportDirectory: support).first(where: { $0.id == "claude/subscription" })
        else { return try command() }
        let sync = Self(entry: entry, keychain: keys,
                        exclusions: support.appendingPathComponent("fleet/credentials-excluded.json"))
        try sync.logout(command: command)
    }

    func logout(command: () throws -> Void) throws {
        guard FileManager.default.fileExists(atPath: directory.path), allowed else { return try command() }
        try locked {
            guard var local = try? state(), allowed else { return try command() }
            let before = try? read()
            try command()
            guard allowed, let after = try? read() else { return }
            // Before the first scan, or on an unobserved rotation, protect
            // this Mac's decision locally without ending any peer generation.
            if let before, let account = ([entry.account] + entry.fallbackAccounts).first(where: { before[$0] != nil }) {
                guard after[account] == nil, after.allSatisfy({ before[$0.key] == $0.value }) else { return }
                if let id = local.current, active(before)?.id == id, hashes(before) == local.slots {
                    local.pending = local.ancestors + [id]
                    local.previousEnd = local.blocked
                }
                local.blocked = active(before)?.id
                local.expiry = active(before)?.expiry
            } else {
                guard after.isEmpty else { return }
            }
            local.localLogout = true
            local.requested = nil
            local.acknowledged = nil
            if let before, before[entry.account] != nil {
                local.shadow = entry.fallbackAccounts.compactMap { before[$0].flatMap(Credential.init)?.id }.first
            }
            local.current = nil
            local.ancestors = []
            local.slots = hashes(after)
            try save(local)
        }
    }

    func scan(store: FleetStore, name: String, legacy: String?) -> [FleetOp] {
        var emitted: [FleetOp] = []
        do {
            try locked {
                guard allowed else { return }
                var local = try state()
                if let ids = local.pending, let id = ids.last {
                    let end = End(generations: ids, afterLogout: local.previousEnd)
                    let text = String(decoding: try JSONEncoder().encode(end), as: UTF8.self)
                    if store.winner(of: Self.end + id) == nil {
                        guard allowed, let op = store.appendLocal(unit: Self.end + id, change: .value(text),
                                                                  seed: false, name: name) else { return }
                        emitted.append(op)
                    }
                    local.pending = nil
                    local.previousEnd = nil
                    try save(local)
                }
                let slots = try read()
                guard let token = active(slots), token.id != local.blocked else { return }
                let history = History(store)
                if slots[entry.account] == nil {
                    guard local.slots[entry.account] == nil, token.id != local.shadow else { return }
                    if local.current == nil, local.blocked == nil, local.localLogout != true {
                        // Without a receipt we can't tell a previously shadowed
                        // account from a new one once this store has seen Claude.
                        guard history.heads.isEmpty, history.ended.isEmpty else { return }
                        if let legacy, legacy != "-" {
                            guard let payload = FleetSecurityKeychainSource.encodePayload(token.raw),
                                  FleetSyncProtocol.hash(payload) == legacy else { return }
                        }
                    } else if local.current == nil {
                        guard let expiry = token.expiry, expiry > (local.expiry ?? 0) else { return }
                    }
                }
                if token.id == local.current {
                    // JSON formatting is not a rotation. Only refresh the raw
                    // hash of the active slot, never bless a new shadow item.
                    guard let account = ([entry.account] + entry.fallbackAccounts).first(where: { slots[$0] != nil }),
                          local.slots[account] != nil, hashes(slots) != local.slots else { return }
                    var updated = local.slots
                    updated[account] = hashes(slots)[account]
                    guard updated == hashes(slots), try read() == slots, allowed else { return }
                    local.slots = updated
                    try save(local)
                    return
                }
                guard !history.retired.contains(token.id) else { return }
                var ancestors: [String] = []
                if let previous = local.current, history.heads[token.id] == nil {
                    // A remote rotation can replace the only head containing
                    // our predecessor. Keep independent local rotations siblings.
                    guard !history.ended.contains(previous), let prior = local.expiry, let expiry = token.expiry,
                          expiry > prior else { return }
                    ancestors = Array((local.ancestors + [previous]).suffix(Self.maxAncestors))
                }
                guard try read() == slots, allowed else { return }
                if local.current == nil {
                    let requests = local.localLogout == true ? Array(history.live.keys) : local.requested
                    local.acknowledged = requests?.filter { $0 != token.id }.sorted()
                }
                let own = Self.head + store.mac.uuidString
                let existing = history.heads[token.id]
                if let existing {
                    ancestors = existing.ancestors
                    local.blocked = existing.afterLogout
                }
                // If this Mac previously advertised a different branch, retire
                // that advertisement when the person adopts a known session.
                if existing == nil || (local.current != nil && store.winner(of: own) != nil) {
                    let value = existing ?? Head(generation: token.id, ancestors: ancestors, afterLogout: local.blocked,
                                                 acknowledged: local.acknowledged)
                    let data = try JSONEncoder().encode(value)
                    guard data.count <= FleetSyncProtocol.maxInlineValueBytes,
                          let op = store.appendLocal(unit: own,
                              change: .value(String(decoding: data, as: UTF8.self)), seed: false, name: name) else { return }
                    emitted.append(op)
                }
                local.current = token.id
                local.requested = nil
                local.localLogout = nil
                local.expiry = token.expiry
                local.slots = hashes(slots)
                local.ancestors = ancestors
                try save(local)
            }
        } catch { /* A busy, excluded or unreadable source makes no implicit edit. */ }
        return emitted
    }

    /// Reconcile intent only. A pending action is steady state, never a failed
    /// write for Fleet's retry timer. Recompute it on scans, receipt and restart.
    func issue(store: FleetStore) -> FleetClaudeIssue? {
        do {
            return try locked {
                guard allowed else { return nil }
                var local = try state()
                guard local.pending == nil else { return .unavailable }
                let history = History(store)
                let slots = try read()
                let token = active(slots)
                if local.slots[entry.account] != nil, slots[entry.account] == nil { return .unavailable }
                if let token, history.ended.contains(token.id) { return .signOut }
                if local.localLogout == true, token?.id == local.shadow, token != nil { return .signOut }
                if let current = local.current {
                    guard token?.id == current, hashes(slots) == local.slots else {
                        return token == nil ? .unavailable : .conflict
                    }
                    let different = history.live.contains { id, head in
                        id != current && local.acknowledged?.contains(id) != true
                            && head.acknowledged?.contains(current) != true
                    }
                    return different ? .conflict : nil
                }
                if token != nil { return .conflict }
                let requests = history.live.filter { _, head in
                    if let blocked = local.blocked { return history.follows(blocked, from: head.afterLogout) }
                    return local.localLogout != true
                }.keys.sorted()
                if !requests.isEmpty {
                    // Track requests, never a deletion inferred from absence.
                    if local.requested != requests {
                        local.requested = requests
                        try save(local)
                    }
                    return .signIn
                }
                if local.localLogout != true, history.heads.isEmpty, history.ended.isEmpty,
                   let old = store.winner(of: entry.unit), old.mac != store.mac,
                   case .value = old.change { return .legacy }
                return nil
            }
        } catch { return .unavailable }
    }
}
