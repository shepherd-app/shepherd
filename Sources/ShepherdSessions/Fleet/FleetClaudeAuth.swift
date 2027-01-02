import Darwin
import Foundation
import ShepherdProtocol

/// Claude refreshes can race on disconnected Macs. As for Muse, keep one head
/// per origin and durable ends in the existing Mac-only credential namespace.
/// A later Fleet clock says nothing about which OAuth pair is newer.
struct FleetClaudeAuth {
    let entry: FleetSecurityKeychainEntry
    let keychain: any FleetSecurityKeychain
    let exclusions: URL
    var offer: HarnessOffer?
    var onWrite: (@Sendable (FleetSecurityKeychainEntry) -> Void)?

    // Leave room for a 48 KiB value and its JSON envelope under the inline cap.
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

        // Expiry can veto a regression. It cannot order independent branches.
        func advances(_ previous: Credential) -> Bool {
            guard let expiry, let old = previous.expiry else { return false }
            return expiry > old
        }
    }

    private struct Head: Codable {
        let raw: String
        let ancestors: [String]
        // A signed-out Mac may accept a new login that follows its end,
        // never a previously disconnected sibling.
        let afterLogout: String?
    }

    private struct History {
        var heads: [String: Head] = [:]
        var retired = Set<String>()
        var ended = Set<String>()

        init(_ store: FleetStore) {
            for unit in store.units where unit.hasPrefix(head) || unit.hasPrefix(end) {
                guard let op = store.winner(of: unit), !op.seed, case .value(let text) = op.change else { continue }
                let data = Data(text.utf8)
                if unit == head + op.mac.uuidString,
                   let value = try? JSONDecoder().decode(Head.self, from: data),
                   let id = Credential(value.raw)?.id, !value.ancestors.contains(id),
                   value.ancestors.count <= maxAncestors,
                   value.afterLogout.map(FleetSyncProtocol.isHash) ?? true,
                   value.ancestors.allSatisfy(FleetSyncProtocol.isHash) {
                    heads[id] = value
                    retired.formUnion(value.ancestors)
                } else if unit.hasPrefix(end), let ids = try? JSONDecoder().decode([String].self, from: data),
                          ids.count <= maxAncestors + 1, let id = ids.last, unit == end + id, ids.allSatisfy(FleetSyncProtocol.isHash) {
                    ended.insert(id)
                    retired.formUnion(ids)
                }
            }
        }
    }

    // Only hashes cross the app/host boundary. Remember both slots so losing
    // the primary never promotes a previously shadowed fallback.
    private struct State: Codable, Equatable {
        var current: String?
        var slots: [String: String] = [:]
        var pending: [String]?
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
        guard FileManager.default.fileExists(atPath: receipt.path), allowed else { return try command() }
        try locked {
            guard var local = try? state(), let id = local.current, let before = try? read(),
                  active(before)?.id == id, hashes(before) == local.slots, allowed else { return try command() }
            try command()
            guard allowed, let after = try? read(), after[entry.account] == nil,
                  after.allSatisfy({ before[$0.key] == $0.value }) else { return }
            local.pending = local.ancestors + [id]
            local.blocked = id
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
                    let text = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
                    guard allowed, let op = store.appendLocal(unit: Self.end + id, change: .value(text),
                                                               seed: false, name: name) else { return }
                    emitted.append(op)
                    local.pending = nil
                    try save(local)
                }
                let slots = try read()
                guard let token = active(slots), token.id != local.blocked else { return }
                if slots[entry.account] == nil {
                    guard local.slots[entry.account] == nil, local.blocked == nil else { return }
                    if local.current == nil, let legacy {
                        guard let payload = FleetSecurityKeychainSource.encodePayload(token.raw),
                              FleetSyncProtocol.hash(payload) == legacy else { return }
                    }
                }
                let history = History(store)
                guard !history.retired.contains(token.id) else { return }
                if token.id == local.current {
                    // A changed shadow account is an unobserved edit, never a deletion target.
                    return
                }
                var ancestors: [String] = []
                if let previous = local.current {
                    guard !history.retired.contains(previous),
                          let parent = history.heads[previous], let old = Credential(parent.raw),
                          token.advances(old) else { return }
                    ancestors = Array((local.ancestors + [previous]).suffix(Self.maxAncestors))
                }
                guard try read() == slots, allowed else { return }
                if let existing = history.heads[token.id] {
                    ancestors = existing.ancestors
                    local.blocked = existing.afterLogout
                } else {
                    let value = Head(raw: token.raw, ancestors: ancestors, afterLogout: local.blocked)
                    let data = try JSONEncoder().encode(value)
                    guard data.count <= FleetSyncProtocol.maxInlineValueBytes,
                          let op = store.appendLocal(unit: Self.head + store.mac.uuidString,
                              change: .value(String(decoding: data, as: UTF8.self)), seed: false, name: name) else { return }
                    emitted.append(op)
                }
                local.current = token.id
                local.slots = hashes(slots)
                local.ancestors = ancestors
                try save(local)
            }
        } catch { /* A busy, excluded or unreadable source makes no implicit edit. */ }
        return emitted
    }

    func apply(store: FleetStore, legacy: String?) throws {
        try locked {
            guard allowed, var local = try? state(), local.pending == nil else { return }
            // Upgrade with an absent but previously seen primary is also an
            // ambiguous read. Wait for a valid observation before installing.
            if local.current == nil, local.blocked == nil, let legacy, legacy != "-" { return }
            let history = History(store)
            guard !history.heads.isEmpty || !history.ended.isEmpty else { return }
            guard var slots = try? read(), hashes(slots) == local.slots else { return }
            var writing = false
            defer { if writing { onWrite?(entry) } }
            func replace(_ account: String, with value: String?) throws {
                guard allowed, try read() == slots, allowed else { throw CocoaError(.fileWriteUnknown) }
                if !writing {
                    offer?.invalidate(entry.engine)
                    writing = true
                }
                try keychain.write(value, service: entry.service, account: account)
                slots[account] = value
                local.slots = hashes(slots)
            }

            if let id = local.current, history.ended.contains(id) {
                guard active(slots)?.id == id else { return }
                local.blocked = id
            }
            if let blocked = local.blocked, history.ended.contains(blocked),
               local.current == blocked || (local.current == nil && !slots.isEmpty) {
                // Delete the shadow first. Persist each successful step so a
                // failed second mutation cannot expose or erase a new login.
                for account in entry.fallbackAccounts + [entry.account] where slots[account] != nil {
                    try replace(account, with: nil)
                    if slots.isEmpty {
                        local.current = nil
                        local.ancestors = []
                    }
                    try save(local)
                }
                return
            }

            let candidates = history.heads.filter { id, head in
                guard id != local.blocked, !history.retired.contains(id) else { return false }
                if let current = local.current {
                    guard let index = head.ancestors.firstIndex(of: current),
                          let old = active(slots), old.id == current,
                          let next = Credential(head.raw), next.advances(old) else { return false }
                    return history.ended.isDisjoint(with: head.ancestors[index...])
                }
                if let blocked = local.blocked, head.afterLogout != blocked { return false }
                return history.ended.isDisjoint(with: head.ancestors)
            }
            guard candidates.count == 1, let (id, value) = candidates.first else { return }
            try replace(entry.account, with: value.raw)
            local.current = id
            local.ancestors = value.ancestors
            local.blocked = value.afterLogout
            try save(local)
        }
    }
}
