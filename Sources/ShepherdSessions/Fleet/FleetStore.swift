import Foundation
import ShepherdProtocol

/// One superseded or losing value of a unit, kept so it can be put back (`history/<unit>/<hlc>.json`).
struct FleetHistoryEntry: Codable, Equatable {
    var unit: String
    var mac: UUID
    var macName: String
    var seq: UInt64
    var hlc: FleetHLC
    var change: FleetChange
    /// Epoch milliseconds when it was set aside.
    var recordedAt: Double
    /// Why: "superseded", "lost" (an older write arrived late), "replaced" (a copy this Mac held
    /// that the first sync replaced).
    var reason: String
    /// True when the op set aside was a seed; nil otherwise, and in entries written before this was kept.
    var seed: Bool? = nil
}

/// Fleet's store (`<support>/fleet/store/`): one append only op log per origin Mac, content
/// addressed blobs, and the history of what each unit used to hold. Every file is mode 0600.
///
/// The logs are bounded by compaction: `compact(now:)` folds every op each known peer has acked
/// (or that is older than `compactionStaleAge`) into `snapshot.json`, the latest op per unit up
/// to `base`, and the log files keep only the tail after `base`. A peer still behind `base` is
/// handed the snapshot (`installSnapshot`) and then the tail. A deletion tombstone leaves the
/// fold only once every known peer acked past it — an acked peer has already cleared its copy,
/// so dropping it cannot resurrect anything here or there. `acks.json` holds what each peer
/// last said it holds, when it was first and last seen, and whether it can take a snapshot.
///
/// Not thread safe: it belongs to the server queue, like the rest of the fleet's state. The
/// files are small (settings, two instruction files), so reads and writes happen in place.
/// Nothing here writes a real file of the user's: only `FleetMaterializer` does that.
final class FleetStore {
    /// Versions of a unit kept in `history/`, and for how long.
    static let historyLimit = 100
    static let historyLifetime: TimeInterval = 30 * 24 * 3600
    /// How long a peer may stay silent, and an op may sit unacked, before compaction folds past
    /// it anyway. The peer resyncs from the snapshot when it returns.
    static let compactionStaleAge: TimeInterval = 30 * 24 * 3600

    /// What a peer acked, as persisted in `acks.json`.
    private struct PeerAck: Codable {
        var vector = FleetVersionVector()
        var firstSeenMs: Double = 0
        var lastSeenMs: Double = 0
        var compactCapable = false
    }

    private struct AcksFile: Codable {
        struct Entry: Codable {
            var peer: UUID
            var vector: FleetVersionVector
            var firstSeenMs: Double
            var lastSeenMs: Double
            var compactCapable: Bool
        }
        var acks: [Entry] = []
    }

    /// `snapshot.json`: the folded winners and the vector they cover.
    struct StoredSnapshot: Codable {
        var base: FleetVersionVector
        var ops: [FleetOp]
    }

    enum Received: Equatable {
        /// Stored. `won`: it now decides its unit.
        case stored(won: Bool)
        case duplicate
        /// It skips an op of its origin: the sender has to send the ones in between first.
        case gap
        case invalid
    }

    let directory: URL
    let mac: UUID
    private let clock: @Sendable () -> Date

    private(set) var vector = FleetVersionVector()
    /// The ops folded into `snapshot.json` are covered up to here; the log files hold only the tail.
    private(set) var base = FleetVersionVector()
    /// The winning op per unit as of `base`, tombstones included until every peer has acked past
    /// them (or they have aged out with their peers). Sorted by (origin, seq).
    private(set) var foldedOps: [FleetOp] = []
    private var logs: [UUID: [FleetOp]] = [:]
    private var winners: [String: FleetOp] = [:]
    private var lastHLC = FleetHLC(wallMs: 0)
    private var acks: [UUID: PeerAck] = [:]
    private var knownPeers: Set<UUID> = []

    init(directory: URL, mac: UUID, clock: @escaping @Sendable () -> Date = Date.init) throws {
        self.directory = directory
        self.mac = mac
        self.clock = clock
        try Self.makeDirectory(directory)
        try Self.makeDirectory(blobsDirectory)
        try Self.makeDirectory(historyDirectory)
        load()
    }

    // MARK: Reading

    /// The op that decides `unit` now.
    func winner(of unit: String) -> FleetOp? { winners[unit] }

    var units: [String] { Array(winners.keys) }

    /// Whether `other` is behind the fold on some origin: it holds ops the log no longer has, so
    /// it must take the snapshot first (see `snapshotChunks`).
    func isBehindBase(_ other: FleetVersionVector) -> Bool {
        base.seqs.contains { other[$0.key] < $0.value }
    }

    /// Ops held whole: the folded winners plus every tail op. What a bound on the log means.
    var retainedOpCount: Int { foldedOps.count + logs.values.reduce(0) { $0 + $1.count } }

    /// The folded winners in batches a peer behind the fold takes as snapshot chunks, each with
    /// whether it is the last. At least one chunk, so an empty fold still hands over `base`.
    func snapshotChunks(limit: Int = FleetSyncProtocol.maxBatchOps, bytes: Int = FleetSyncProtocol.maxBatchBytes) -> [(ops: [FleetOp], final: Bool)] {
        var batches: [[FleetOp]] = [], current: [FleetOp] = [], size = 0
        for op in foldedOps {
            let cost = (try? JSONEncoder().encode(op).count) ?? 0
            if !current.isEmpty, size + cost > bytes || current.count >= limit {
                batches.append(current); current = []; size = 0
            }
            current.append(op); size += cost
        }
        batches.append(current)
        return batches.enumerated().map { (ops: $0.element, final: $0.offset == batches.count - 1) }
    }

    /// Every op held past `floor`: folded winners beyond it plus the tail, in (origin, seq) order.
    /// For renumbering a resync to a peer that cannot take the snapshot itself.
    func heldOps(past floor: FleetVersionVector) -> [FleetOp] {
        (foldedOps.filter { $0.seq > floor[$0.mac] } + logs.values.flatMap { $0 }.filter { $0.seq > floor[$0.mac] })
            .sorted { ($0.mac.uuidString, $0.seq) < ($1.mac.uuidString, $1.seq) }
    }

    /// The ops of every origin that `other` lacks, in order per origin, at most `limit` of them and about `bytes` encoded.
    /// `other` must cover `base` (see `isBehindBase`); an origin it is behind on is skipped, never sent from the middle.
    func ops(after other: FleetVersionVector, limit: Int = FleetSyncProtocol.maxBatchOps, bytes: Int = FleetSyncProtocol.maxBatchBytes) -> [FleetOp] {
        var batch: [FleetOp] = [], size = 0
        for (origin, log) in logs.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard other[origin] >= base[origin] else { continue }
            let skip = Int(min(other[origin] - base[origin], UInt64(log.count)))
            for op in log.dropFirst(skip) {
                let cost = (try? JSONEncoder().encode(op).count) ?? 0
                if !batch.isEmpty, size + cost > bytes || batch.count >= limit { return batch }
                batch.append(op)
                size += cost
            }
        }
        return batch
    }

    /// Whether another Mac's op of `unit` ever carried exactly `content`: a copy the fleet already has.
    func otherMacsHeld(_ content: Data, in unit: String) -> Bool {
        otherMacsHeld(hash: FleetSyncProtocol.hash(content), in: unit)
    }

    /// The same, by the content's hash. Folded winners and history losers count too: compaction
    /// dropped their ops, not the fact that another Mac held that copy.
    func otherMacsHeld(hash: String, in unit: String) -> Bool {
        func held(_ change: FleetChange) -> Bool {
            switch change {
            case .value(let text): return FleetSyncProtocol.hash(Data(text.utf8)) == hash
            case .blob(let named, _): return named == hash
            case .deletion: return false
            }
        }
        if foldedOps.contains(where: { $0.mac != mac && $0.unit == unit && held($0.change) }) { return true }
        if logs.contains(where: { $0.key != mac && $0.value.contains { $0.unit == unit && held($0.change) } }) { return true }
        return history(of: unit).contains { $0.mac != mac && held($0.change) }
    }

    /// This Mac's newest op of `unit`, folded or in the tail.
    func lastOwnOp(of unit: String) -> FleetOp? {
        logs[mac]?.last { $0.unit == unit } ?? foldedOps.last { $0.mac == mac && $0.unit == unit }
    }

    /// Whether this Mac's newest op of `unit` was a seed. Compaction can drop that op before what
    /// replaced it is written here, and then only its history entry still says so.
    func lastOwnOpWasSeed(of unit: String) -> Bool {
        if let op = lastOwnOp(of: unit) { return op.seed }
        return history(of: unit).first { $0.mac == mac && $0.seq > 0 }?.seed == true
    }

    // MARK: Writing ops

    /// Records a change this Mac made, with the next clock reading.
    @discardableResult
    func appendLocal(unit: String, change: FleetChange, seed: Bool, name: String) -> FleetOp? {
        let now = UInt64(max(0, clock().timeIntervalSince1970 * 1000))
        let hlc = lastHLC.next(now: now)
        let op = FleetOp(mac: mac, seq: vector[mac] + 1, hlc: hlc, unit: unit, change: change, seed: seed, macName: name)
        guard persist(op) else { return nil }
        accept(op)
        return op
    }

    /// Takes an op another Mac sent (or relayed). Ops of one origin arrive in order, so `seq` is
    /// always the next one; a skipped one is a `gap` and the sender resends from the vector.
    func receive(_ op: FleetOp) -> Received {
        guard op.isWellFormed else { return .invalid }
        if op.seq <= vector[op.mac] { return .duplicate }
        guard op.seq == vector[op.mac] + 1 else { return .gap }
        guard persist(op) else { return .invalid }
        return .stored(won: accept(op))
    }

    /// Adds `op` to memory; true when it decides its unit now. A previous winner it replaces, and an
    /// op that loses, go to history.
    @discardableResult
    private func accept(_ op: FleetOp) -> Bool {
        logs[op.mac, default: []].append(op)
        vector[op.mac] = op.seq
        lastHLC = max(lastHLC, op.hlc)
        guard let current = winners[op.unit] else {
            winners[op.unit] = op
            return true
        }
        if op.supersedes(current) {
            winners[op.unit] = op
            record(current, reason: "superseded")
            return true
        }
        record(op, reason: "lost")
        return false
    }

    // MARK: Acks and compaction

    private var acksURL: URL { directory.appendingPathComponent("acks.json") }
    private var snapshotURL: URL { directory.appendingPathComponent("snapshot.json") }

    private var nowMs: Double { (clock().timeIntervalSince1970 * 1000).rounded() }

    /// A peer said it holds `vector`: every op up to it can fold once the others have said as much.
    func noteAck(_ peer: UUID, _ vector: FleetVersionVector) {
        guard peer != mac else { return }
        var ack = acks[peer] ?? PeerAck(firstSeenMs: nowMs)
        var changed = acks[peer] == nil
        for (origin, seq) in vector.seqs where seq > ack.vector[origin] { ack.vector[origin] = seq; changed = true }
        ack.lastSeenMs = nowMs
        acks[peer] = ack
        if changed { persistAcks() }
    }

    /// Whether a peer can take a snapshot (`fleet.sync.compact.v1`), as it offered when its link
    /// came up. Until a peer has said, it counts as one that can't.
    func notePeerCapability(_ peer: UUID, compactCapable: Bool) {
        guard peer != mac else { return }
        var ack = acks[peer] ?? PeerAck(firstSeenMs: nowMs)
        let changed = acks[peer] == nil || ack.compactCapable != compactCapable
        ack.compactCapable = compactCapable
        ack.lastSeenMs = nowMs
        acks[peer] = ack
        if changed { persistAcks() }
    }

    /// The paired Macs compaction may fold against. A peer that left stops blocking; a new one is
    /// noted from now, so `compactionStaleAge` runs from its pairing, not from ops before it.
    func setKnownPeers(_ peers: [UUID]) {
        let known = Set(peers).subtracting([mac])
        var changed = known != knownPeers
        knownPeers = known
        let before = acks.count
        acks = acks.filter { known.contains($0.key) }
        changed = changed || acks.count != before
        for peer in known where acks[peer] == nil {
            acks[peer] = PeerAck(firstSeenMs: nowMs)
            changed = true
        }
        if changed { persistAcks() }
    }

    /// Folds every op each known peer has acked — or, for peers that can take a snapshot, every op
    /// older than `compactionStaleAge` — into the snapshot, and trims the logs to the tail after
    /// it. A peer without the capability blocks the aged path entirely: it cannot resync from a
    /// snapshot, so its ack is a hard floor. With no known peer nothing folds: a Mac that pairs
    /// later must still be able to take the whole log. Winners in memory do not change.
    @discardableResult
    func compact(now: Date) -> Bool {
        guard !knownPeers.isEmpty else { return false }
        let nowMs = now.timeIntervalSince1970 * 1000
        let cutoffMs = nowMs - Self.compactionStaleAge * 1000
        let others = knownPeers
        let anyOldPeer = others.contains { acks[$0]?.compactCapable != true }
        var floor = base
        for origin in Set(vector.seqs.keys).union(base.seqs.keys) {
            var ackFloor: UInt64 = vector[origin]
            for peer in others { ackFloor = min(ackFloor, acks[peer]?.vector[origin] ?? 0) }
            var folded = max(base[origin], min(ackFloor, vector[origin]))
            if !anyOldPeer {
                var aged = base[origin]
                for op in logs[origin] ?? [] {
                    guard Double(op.hlc.wallMs) <= cutoffMs else { break }
                    aged = max(aged, op.seq)
                }
                folded = max(folded, min(aged, vector[origin]))
            }
            floor[origin] = folded
        }
        // The winners as of the floor: the old fold plus the tail ops it now covers.
        var folded: [String: FleetOp] = [:]
        for op in foldedOps { folded[op.unit] = op }
        for (origin, log) in logs {
            for op in log where op.seq <= floor[origin] {
                if let current = folded[op.unit], !op.supersedes(current) { continue }
                folded[op.unit] = op
            }
        }
        let retained = folded.values.filter { op in
            if case .deletion = op.change { return !isDroppableTombstone(op, others: others) }
            return true
        }.sorted { ($0.mac.uuidString, $0.seq) < ($1.mac.uuidString, $1.seq) }
        guard floor != base || retained != foldedOps else { return false }
        let snapshot = StoredSnapshot(base: floor, ops: retained)
        guard let data = try? JSONEncoder().encode(snapshot), Self.write(data, to: snapshotURL) else { return false }
        base = floor
        foldedOps = retained
        trimLogs(keepAbove: floor)
        return true
    }

    /// Whether a deletion tombstone can leave the snapshot: every known peer has acked past it.
    /// Acked means the peer took the deletion (or a fold still holding it) and cleared its copy,
    /// so no returning peer can resurrect the unit from it. A peer that has not acked — however
    /// long silent — keeps the tombstone in the fold until it resyncs and acks.
    private func isDroppableTombstone(_ op: FleetOp, others: Set<UUID>) -> Bool {
        others.allSatisfy { (acks[$0]?.vector[op.mac] ?? 0) >= op.seq }
    }

    /// Takes a peer's snapshot: folds `ops` (one winner per unit up to `base`) together with what
    /// this Mac already folded, at the wider of the two bases. Winners the snapshot supersedes go
    /// to history, as do this Mac's copies of units the fold no longer holds (a dropped tombstone
    /// deleted them); this Mac's ops past the bases stay, and still decide their units.
    @discardableResult
    func installSnapshot(base newBase: FleetVersionVector, ops: [FleetOp]) -> Bool {
        guard !base.covers(newBase) else { return true }
        var incoming: [String: FleetOp] = [:]
        for op in ops {
            guard op.isWellFormed, op.seq <= newBase[op.mac] else { return false }
            if let current = incoming[op.unit], !op.supersedes(current) { continue }
            incoming[op.unit] = op
        }
        var mergedBase = base
        for (origin, seq) in newBase.seqs { mergedBase[origin] = max(mergedBase[origin], seq) }
        var candidate: [String: FleetOp] = [:]
        for op in foldedOps { candidate[op.unit] = op }
        for (unit, op) in incoming {
            if let current = candidate[unit], !op.supersedes(current) { continue }
            candidate[unit] = op
        }
        let retained = candidate.values.sorted { ($0.mac.uuidString, $0.seq) < ($1.mac.uuidString, $1.seq) }
        let snapshot = StoredSnapshot(base: mergedBase, ops: retained)
        guard let data = try? JSONEncoder().encode(snapshot), Self.write(data, to: snapshotURL) else { return false }
        let before = winners
        for op in candidate.values {
            guard let current = before[op.unit] else { winners[op.unit] = op; continue }
            if op == current { continue }
            if op.supersedes(current) {
                winners[op.unit] = op
                record(current, reason: "superseded")
            } else {
                record(op, reason: "lost")
            }
        }
        for (unit, old) in before where old.seq <= mergedBase[old.mac] && candidate[unit] == nil {
            winners[unit] = nil
            record(old, reason: "superseded")
        }
        base = mergedBase
        foldedOps = retained
        for (origin, seq) in mergedBase.seqs { vector[origin] = max(vector[origin], seq) }
        trimLogs(keepAbove: mergedBase)
        return true
    }

    /// Drops every log op the fold covers (`seq <= floor[origin]`) and rewrites those files.
    private func trimLogs(keepAbove floor: FleetVersionVector) {
        for origin in Array(logs.keys) {
            let kept = (logs[origin] ?? []).filter { $0.seq > floor[origin] }
            guard kept.count != logs[origin]?.count else { continue }
            logs[origin] = kept
            rewriteLog(origin)
        }
    }

    private func rewriteLog(_ origin: UUID) {
        var data = Data()
        for op in logs[origin] ?? [] {
            guard var line = try? JSONEncoder().encode(op) else { continue }
            line.append(0x0A)
            data.append(line)
        }
        _ = Self.write(data, to: logURL(origin))
    }

    private func persistAcks() {
        let file = AcksFile(acks: acks.map { peer, ack in
            AcksFile.Entry(peer: peer, vector: ack.vector, firstSeenMs: ack.firstSeenMs,
                           lastSeenMs: ack.lastSeenMs, compactCapable: ack.compactCapable)
        }.sorted { $0.peer.uuidString < $1.peer.uuidString })
        if let data = try? JSONEncoder().encode(file) { Self.write(data, to: acksURL) }
    }

    // MARK: Blobs

    private var blobsDirectory: URL { directory.appendingPathComponent("blobs", isDirectory: true) }
    private var historyDirectory: URL { directory.appendingPathComponent("history", isDirectory: true) }

    func hasBlob(_ hash: String) -> Bool {
        FleetSyncProtocol.isHash(hash) && FileManager.default.fileExists(atPath: blobURL(hash).path)
    }

    func blob(_ hash: String) -> Data? {
        FleetSyncProtocol.isHash(hash) ? try? Data(contentsOf: blobURL(hash)) : nil
    }

    /// Bytes `offset ..< offset + length` of a blob, and its size.
    func blobChunk(_ hash: String, offset: Int, length: Int) -> (data: Data, total: Int)? {
        guard let data = blob(hash), offset >= 0, offset <= data.count else { return nil }
        return (data.subdata(in: offset..<min(data.count, offset + length)), data.count)
    }

    /// Stores `data` under its own hash.
    @discardableResult
    func putBlob(_ data: Data) -> String? {
        guard data.count <= FleetSyncProtocol.maxBlobBytes else { return nil }
        let hash = FleetSyncProtocol.hash(data)
        if hasBlob(hash) { return hash }
        return Self.write(data, to: blobURL(hash)) ? hash : nil
    }

    /// Stores `data` only if it is the blob called `hash`.
    func putBlob(_ data: Data, named hash: String) -> Bool {
        FleetSyncProtocol.hash(data) == hash && putBlob(data) == hash
    }

    /// The blobs this Mac needs and doesn't hold, to fetch from a peer: the winners' (to write them)
    /// and the history's (a version set aside is only kept if its text is).
    func missingBlobs() -> [(hash: String, size: Int)] {
        var wanted: [String: Int] = [:]
        for op in winners.values { if case .blob(let hash, let size) = op.change { wanted[hash] = size } }
        for (hash, size) in keptBlobs { wanted[hash] = size }
        return wanted.filter { !hasBlob($0.key) }.map { ($0.key, $0.value) }.sorted { $0.hash < $1.hash }
    }

    /// Blobs named by history entries made here (a loser that arrived without its text), until held or pruned.
    private var keptBlobs: [String: Int] = [:]

    private func blobURL(_ hash: String) -> URL { blobsDirectory.appendingPathComponent(hash) }

    // MARK: History

    /// Sets aside a copy of `unit` this Mac held and the sync is about to replace.
    func preserve(unit: String, content: Data, storingInline: Bool, name: String) {
        let change: FleetChange
        if storingInline {
            change = .value(String(decoding: content, as: UTF8.self))
        } else if let hash = putBlob(content) {
            change = .blob(hash: hash, size: content.count)
        } else { return }
        let now = UInt64(max(0, clock().timeIntervalSince1970 * 1000))
        lastHLC = lastHLC.next(now: now)
        record(FleetOp(mac: mac, seq: 0, hlc: lastHLC, unit: unit, change: change, macName: name), reason: "replaced")
    }

    /// The saved versions of `unit`, newest first.
    func history(of unit: String) -> [FleetHistoryEntry] {
        let folder = historyFolder(unit)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return files.compactMap { try? JSONDecoder().decode(FleetHistoryEntry.self, from: Data(contentsOf: folder.appendingPathComponent($0))) }
            .sorted { ($0.hlc, $0.mac.uuidString) > ($1.hlc, $1.mac.uuidString) }
    }

    private func record(_ op: FleetOp, reason: String) {
        let entry = FleetHistoryEntry(unit: op.unit, mac: op.mac, macName: op.macName, seq: op.seq, hlc: op.hlc, change: op.change,
                                      recordedAt: (clock().timeIntervalSince1970 * 1000).rounded(), reason: reason,
                                      seed: op.seed ? true : nil)
        let folder = historyFolder(op.unit)
        try? Self.makeDirectory(folder)
        let name = String(format: "%016llx-%08x", op.hlc.wallMs, op.hlc.counter) + "-\(op.mac.uuidString.prefix(8))-\(op.seq).json"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entry), Self.write(data, to: folder.appendingPathComponent(name)) else { return }
        if case .blob(let hash, let size) = op.change { keptBlobs[hash] = size }
        prune(folder)
    }

    /// Keeps the newest `historyLimit` versions younger than `historyLifetime`; the blob of one
    /// dropped goes with it unless a winner or another version still names it.
    private func prune(_ folder: URL) {
        let manager = FileManager.default
        let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted(by: >)
        let cutoff = (clock().timeIntervalSince1970 - Self.historyLifetime) * 1000
        for (index, name) in names.enumerated() {
            let url = folder.appendingPathComponent(name)
            let entry = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(FleetHistoryEntry.self, from: $0) }
            guard index >= Self.historyLimit || (entry.map { $0.recordedAt < cutoff } ?? false) else { continue }
            try? manager.removeItem(at: url)
            if case .blob(let hash, _)? = entry?.change, !isReferenced(hash) {
                try? manager.removeItem(at: blobURL(hash))
                keptBlobs[hash] = nil
            }
        }
    }

    private func isReferenced(_ hash: String) -> Bool {
        if winners.values.contains(where: { $0.blobHash == hash }) { return true }
        let manager = FileManager.default
        for unit in (try? manager.contentsOfDirectory(atPath: historyDirectory.path)) ?? [] {
            let folder = historyDirectory.appendingPathComponent(unit, isDirectory: true)
            for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
                if let entry = (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap({ try? JSONDecoder().decode(FleetHistoryEntry.self, from: $0) }),
                   case .blob(let named, _) = entry.change, named == hash { return true }
            }
        }
        return false
    }

    /// `history/<unit>/`: the unit's name with anything outside a file name's safe set escaped.
    private func historyFolder(_ unit: String) -> URL {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let name = unit.unicodeScalars.map { safe.contains($0) ? String($0) : String(format: "%%%02X", $0.value & 0xFF) }.joined()
        return historyDirectory.appendingPathComponent(name, isDirectory: true)
    }

    // MARK: Persistence

    private func logURL(_ origin: UUID) -> URL { directory.appendingPathComponent("ops-\(origin.uuidString).ndjson") }

    private func persist(_ op: FleetOp) -> Bool {
        guard var line = try? JSONEncoder().encode(op) else { return false }
        line.append(0x0A)
        let url = logURL(op.mac)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, line.count) } == line.count
    }

    /// Reads the snapshot and every origin's tail log. A log is only ever read up to its first
    /// line that isn't the next op past the fold, so a torn last line from a crash is dropped and
    /// rewritten by the peer; lines the fold covers are skipped, so a log not yet rewritten when
    /// a fold landed still gives up its tail.
    private func load() {
        if let data = try? Data(contentsOf: snapshotURL),
           let snapshot = try? JSONDecoder().decode(StoredSnapshot.self, from: data) {
            base = snapshot.base
            foldedOps = snapshot.ops.filter { $0.isWellFormed && $0.seq <= snapshot.base[$0.mac] }
                .sorted { ($0.mac.uuidString, $0.seq) < ($1.mac.uuidString, $1.seq) }
            vector = snapshot.base
            for op in foldedOps {
                lastHLC = max(lastHLC, op.hlc)
                if let current = winners[op.unit], !op.supersedes(current) { continue }
                winners[op.unit] = op
            }
        }
        if let data = try? Data(contentsOf: acksURL),
           let file = try? JSONDecoder().decode(AcksFile.self, from: data) {
            for entry in file.acks {
                acks[entry.peer] = PeerAck(vector: entry.vector, firstSeenMs: entry.firstSeenMs,
                                           lastSeenMs: entry.lastSeenMs, compactCapable: entry.compactCapable)
            }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("ops-") && name.hasSuffix(".ndjson") {
            guard let origin = UUID(uuidString: String(name.dropFirst(4).dropLast(7))),
                  let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) else { continue }
            var expected = base[origin] + 1
            var validBytes = 0
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let op = try? JSONDecoder().decode(FleetOp.self, from: Data(line.utf8)), op.mac == origin, op.isWellFormed else { break }
                if op.seq <= base[origin] {
                    validBytes += line.utf8.count + 1
                    continue
                }
                guard op.seq == expected else { break }
                logs[origin, default: []].append(op)
                lastHLC = max(lastHLC, op.hlc)
                expected += 1
                validBytes += line.utf8.count + 1
            }
            vector[origin] = expected - 1
            // Drop a torn tail so the next append continues the log.
            if validBytes < text.utf8.count, let handle = try? FileHandle(forWritingTo: directory.appendingPathComponent(name)) {
                try? handle.truncate(atOffset: UInt64(validBytes))
                try? handle.close()
            }
        }
        for log in logs.values {
            for op in log where winners[op.unit].map({ op.supersedes($0) }) ?? true { winners[op.unit] = op }
        }
        // History entries whose text never arrived are still wanted.
        let manager = FileManager.default
        for unit in (try? manager.contentsOfDirectory(atPath: historyDirectory.path)) ?? [] {
            let folder = historyDirectory.appendingPathComponent(unit, isDirectory: true)
            for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
                guard let entry = (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap({ try? JSONDecoder().decode(FleetHistoryEntry.self, from: $0) }),
                      case .blob(let hash, let size) = entry.change, !hasBlob(hash) else { continue }
                keptBlobs[hash] = size
            }
        }
    }

    static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Writes by temp file and rename, mode 0600.
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }
}
