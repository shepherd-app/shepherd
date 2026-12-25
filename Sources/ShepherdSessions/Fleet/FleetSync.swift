import Foundation
import os
import ShepherdProtocol
import ShepherdRemote

/// Fleet's sync engine on one Mac (`fleet.sync.v1`): the store, the materializer that keeps this
/// Mac's real state and the store the same, the watcher, and a session over each peer link that
/// moves ops and blobs. Automatic: there is no push step and no "sync now".
///
/// Every Mac pushes what its peers lack over its own outbound link to each (a hello with the two
/// version vectors, then the missing ops, then live ops as they appear) and fetches the blobs it
/// needs over the same link. Ops are relayed verbatim by whoever holds them, so a Mac that was
/// asleep catches up from any Mac that is awake. All state belongs to the server queue.
///
/// The store folds ops every peer acked into a snapshot (`FleetStore.compact`); a peer behind
/// the fold takes the snapshot chunks and then the tail. A peer that cannot take a snapshot
/// (`fleet.sync.compact.v1` not offered, or one that once resynced renumbered and so holds
/// synth-numbered ops) is sent the same state as ordinary ops in a renumbered space instead:
/// the fold's winners become seqs 1..k per origin and later ops continue after them, translated
/// at this link in both directions (`SynthMapping`).
final class FleetSync: @unchecked Sendable {
    /// A notice about what the first sync replaced stays on the sync line this long.
    static let noticeLifetime: TimeInterval = 24 * 3600
    /// A write that failed (pi held its lock) is tried again after this, at most `retryLimit` times (a minute)
    /// in a row; after that the op stays pending for the next scan.
    static let retryDelay: TimeInterval = 5
    static let retryLimit = 12
    /// Runs `body` on the server queue after `delay`.
    typealias RetryTimer = @Sendable (_ delay: TimeInterval, _ body: @escaping @Sendable () -> Void) -> Void
    /// A Mac about to start pi waits at most this long for its peers' newest sign-ins, then starts with what it has.
    static let fencePatience: TimeInterval = 3
    /// A peer that didn't catch a Mac up within `fencePatience` is not waited for again for this long.
    static let fenceBackoff: TimeInterval = 60

    let store: FleetStore
    private let queue: DispatchQueue
    private let directory: URL
    private let materializer: FleetMaterializer
    private let name: () -> String
    private let clock: @Sendable () -> Date
    private var watcher: FleetWatcher?
    private var sessions: [UUID: Session] = [:]
    /// Snapshot chunks received from a peer, held until the final chunk installs them whole.
    private var snapshotBuffers: [UUID: (base: FleetVersionVector, ops: [FleetOp])] = [:]
    private var fetching: Set<String> = []
    private var started = false
    private var stopped = false
    private var retrying = false
    private let retryDelay: TimeInterval
    private let retryLimit: Int
    private let linkRetryTimer: RetryTimer
    /// Timed retries since a pass last wrote everything, and whether giving up was logged.
    private var retries = 0
    private var gaveUp = false
    /// peer → when waiting for it at a launch starts again (it failed to catch this Mac up in time).
    private var fenceSkips: [UUID: Date] = [:]
    private var noticeURL: URL { directory.appendingPathComponent("notice.json") }
    private var notice: (text: String, at: Double)?

    /// Server queue: sync status changed (what Settings ▸ Fleet's line draws).
    var onChange: (() -> Void)?
    /// Server queue: a pass is about to read this Mac's state (the host brings derived facts, like a space's
    /// repo, up to date first).
    var beforeScan: (() -> Void)?
    /// Server queue: the paired Macs compaction folds against.
    var peersProvider: (() -> [UUID])?

    private final class Session: @unchecked Sendable {
        let peer: UUID
        let client: RemoteHostClient
        /// What the peer holds, as far as we know: its answers and what it sent us, in real seqs.
        var peerVector = FleetVersionVector()
        /// The same in the peer's renumbered space, for a peer sent `SynthMapping` ops.
        var peerSynth = FleetVersionVector()
        /// This peer is spoken to in renumbered space (see the class note); it never gets a snapshot.
        var synth = false
        var helloed = false
        var running = false
        var again = false
        /// Timed retries since a pass last went through, and the one awaited (nil: none).
        var retries = 0
        var retry: UUID?
        init(peer: UUID, client: RemoteHostClient) {
            self.peer = peer
            self.client = client
        }
    }

    /// One old peer's renumbered space, persisted as `synth-<peer>.json`: the fold it was first
    /// resynced from. Its winners are seqs 1..k per origin there; an op past `base` is
    /// `k + (seq - base)`. The mapping never changes under a peer that holds ops in it.
    private struct SynthMapping: Codable {
        var base: FleetVersionVector
        var ops: [FleetOp]
    }

    private struct SynthIndex: Sendable {
        struct Key: Hashable { var mac: UUID; var seq: UInt64 }
        var seqByWinner: [Key: UInt64] = [:]
        var winnerBySynth: [Key: FleetOp] = [:]
        var counts: [UUID: UInt64] = [:]
        init(_ mapping: SynthMapping) {
            for op in mapping.ops {
                let next = (counts[op.mac] ?? 0) + 1
                counts[op.mac] = next
                seqByWinner[Key(mac: op.mac, seq: op.seq)] = next
                winnerBySynth[Key(mac: op.mac, seq: next)] = op
            }
        }
    }

    private var synthMappings: [UUID: SynthMapping] = [:]
    private var synthIndexes: [UUID: SynthIndex] = [:]

    init(queue: DispatchQueue, directory: URL, mac: UUID, name: @escaping () -> String,
         clock: @escaping @Sendable () -> Date = Date.init,
         retryDelay: TimeInterval = FleetSync.retryDelay, retryLimit: Int = FleetSync.retryLimit,
         linkRetryTimer: RetryTimer? = nil) throws {
        self.linkRetryTimer = linkRetryTimer ?? { delay, body in queue.asyncAfter(deadline: .now() + delay) { body() } }
        self.retryDelay = retryDelay
        self.retryLimit = retryLimit
        self.queue = queue
        self.directory = directory
        self.name = name
        self.clock = clock
        store = try FleetStore(directory: directory, mac: mac, clock: clock)
        materializer = FleetMaterializer(store: store, directory: directory, clock: clock)
        if let data = try? Data(contentsOf: noticeURL),
           let saved = try? JSONDecoder().decode(SavedNotice.self, from: data) { notice = (saved.text, saved.at) }
    }

    private struct SavedNotice: Codable {
        var text: String
        var at: Double
    }

    // MARK: Lifecycle (server queue)

    /// Adds a kind of unit. Before `start`, or after it: a source that comes later (the app's
    /// settings) is scanned as soon as it is added.
    func add(_ source: FleetUnitSource) {
        materializer.add(source)
        for file in source.watchedFiles { watcher?.watch(file: file) }
        for file in source.watchedFilesOnly { watcher?.watch(file: file, folder: false) }
        watcher?.watch(trees: materializer.watchedTrees)
        if started { localChanged() }
    }

    /// Reads this Mac's state into the store (a first sync seeds it) and applies what the store holds.
    func start() {
        guard !started else { return }
        started = true
        stopped = false
        let watcher = FleetWatcher(queue: queue) { [weak self] in self?.localChanged() }
        self.watcher = watcher
        for file in materializer.watchedFiles { watcher.watch(file: file) }
        for file in materializer.watchedFilesOnly { watcher.watch(file: file, folder: false) }
        watcher.watch(trees: materializer.watchedTrees)
        StartTimeline.mark("fleet.watching")
        localChanged()
    }

    /// Fleet turned off, or the host is stopping: no scanning, no sessions, nothing served. `start` begins again.
    func stop() {
        started = false
        stopped = true
        watcher?.stop()
        watcher = nil
        sessions = [:]
        snapshotBuffers = [:]
    }

    // MARK: Local changes (server queue)

    /// Something may have changed here (a save, the watcher, the app's settings): turn it into
    /// ops, apply what the store holds, and tell the peers.
    func localChanged() {
        guard started, !stopped else { return }
        StartTimeline.mark("fleet.scan-begin")
        beforeScan?()
        let emitted = materializer.scan(name: name())
        // A folder that came into being with this pass (a dev folder just linked) is watched from now.
        watcher?.watch(trees: materializer.watchedTrees)
        applyStore()
        if !emitted.isEmpty { pumpAll() }
        fetchMissing()
        maybeCompact()
        onChange?()
        StartTimeline.mark("fleet.scan-end")
    }

    /// Writes what the store decided onto this Mac, and keeps what it replaced.
    private func applyStore() {
        let result = materializer.materialize(name: name())
        if !result.notices.isEmpty {
            let saved = SavedNotice(text: Self.notice(for: result.notices), at: (clock().timeIntervalSince1970 * 1000).rounded())
            notice = (saved.text, saved.at)
            if let data = try? JSONEncoder().encode(saved) { FleetStore.write(data, to: noticeURL) }
        }
        guard result.failed else {
            retries = 0
            gaveUp = false
            return
        }
        if retries >= retryLimit {
            // Not dropped: the op stays pending, and every later scan tries it once more.
            if !gaveUp {
                gaveUp = true
                ShepherdLog.warning("fleet: writes still failing after \(retryLimit) tries. They are tried again on the next change.")
            }
        } else if !retrying {
            retrying = true
            retries += 1
            queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
                guard let self else { return }
                self.retrying = false
                self.localChanged()
            }
        }
    }

    /// "Replaced AGENTS.md with Mac mini's. The old copy is in its history."
    static func notice(for replaced: [FleetMaterializer.Notice]) -> String {
        let from = replaced.first.map { $0.from.isEmpty ? "another Mac's" : "\($0.from)'s" } ?? "another Mac's"
        if replaced.count == 1, let unit = replaced.first?.unit {
            return "Replaced \(label(unit)) with \(from). The old copy is in its history."
        }
        return "Replaced \(replaced.count) copies on this Mac with \(from). The old ones are in their history."
    }

    private static func label(_ unit: String) -> String {
        switch FleetUnit.kind(of: unit) {
        case "instruction": FleetUnit.name(of: unit) ?? unit
        case "mcpServer": "the \(FleetUnit.name(of: unit) ?? unit) MCP server"
        case "hook": "a hook"
        case "subagent": FleetUnit.name(of: unit) ?? unit
        case "space": "a space"
        case "usagePrice": "the price of \(FleetUnit.name(of: unit) ?? unit)"
        case "credential": "the \(FleetUnit.name(of: unit) ?? unit) sign-in"
        case "mcpAuth": "an MCP sign-in"
        case "harnessAuth":
            switch FleetUnit.name(of: unit) {
            case "codex": "the Codex sign-in"
            case "claude/api-key": "the Claude Code API key"
            case "claude/subscription": "the Claude Code sign-in"
            case "muse/meta-api": "the Muse Code API key"
            case "muse/meta": "the Muse Code sign-in"
            case "kestrel/openai": "the Kestrel ChatGPT sign-in"
            case let name? where name.hasPrefix("kestrel/"):
                "the Kestrel \(name.dropFirst("kestrel/".count)) API key"
            case let name? where name.hasPrefix("antigravity/"):
                "the Antigravity sign-in"
            default: "a harness sign-in"
            }
        case "skill", "skillstate": "the \(FleetUnit.skillParts(of: unit)?.name ?? unit) skill"
        case "extension", "extmeta": "the \(FleetUnit.name(of: unit)?.split(separator: "/").first.map(String.init) ?? unit) extension"
        default: "the \(FleetUnit.name(of: unit) ?? unit) setting"
        }
    }

    // MARK: Links (server queue)

    /// Folds what the paired Macs have acked into the store's snapshot. Cheap when nothing new
    /// was acked (the store checks its floor), so every ack and scan can call it.
    private func maybeCompact() {
        guard let peersProvider else { return }
        store.setKnownPeers(peersProvider())
        store.compact(now: clock())
    }

    /// Tests: fold as of a later day, so a silent peer is past the bound.
    func compactNow(asOf: Date) {
        guard let peersProvider else { return }
        store.setKnownPeers(peersProvider())
        store.compact(now: asOf)
    }

    /// The link to `peer` came up: say what this Mac holds, and send what it lacks.
    func linkUp(peer: UUID, client: RemoteHostClient) {
        guard !stopped, client.capabilities.contains(RemoteProtocol.fleetSyncCapability) else { return }
        let session = Session(peer: peer, client: client)
        sessions[peer] = session
        // Renumbered once, renumbered for good: a peer with a synth mapping holds synth-numbered
        // ops, so even an upgraded one is translated at this link and never handed a snapshot
        // whose real seqs its log cannot take.
        let hadMapping = synthMappings[peer] != nil || FileManager.default.fileExists(atPath: synthURL(peer).path)
        session.synth = hadMapping || !client.capabilities.contains(RemoteProtocol.fleetSyncCompactCapability)
        store.notePeerCapability(peer, compactCapable: !session.synth)
        if session.synth { _ = mapping(for: peer) }
        maybeCompact()
        pump(session)
        onChange?()
    }

    func linkDown(peer: UUID) {
        snapshotBuffers[peer] = nil
        guard sessions.removeValue(forKey: peer) != nil else { return }
        onChange?()
    }

    private func pumpAll(except peer: UUID? = nil) {
        for session in sessions.values where session.peer != peer { pump(session) }
    }

    private func pump(_ session: Session) {
        guard sessions[session.peer] === session else { return }
        if session.running {
            session.again = true
            return
        }
        session.running = true
        Task { await self.run(session) }
    }

    private func run(_ session: Session) async {
        repeat {
            await queue.run { session.again = false }
            do {
                if await queue.run({ !session.helloed }) {
                    let hello = await queue.run { () -> (vector: FleetVersionVector, synth: Bool) in
                        (self.vectorForPeer(session.peer, session.synth, self.store.vector), session.synth)
                    }
                    let theirsRaw = try await session.client.fleetSyncState(.hello(vector: hello.vector))
                    await queue.run {
                        session.peerSynth = Self.merged(session.peerSynth, theirsRaw)
                        let real = self.realVector(fromSynth: theirsRaw, peer: session.peer, synth: session.synth)
                        session.peerVector = Self.merged(session.peerVector, real)
                        session.helloed = true
                        self.store.noteAck(session.peer, real)
                        if session.synth, theirsRaw.seqs.isEmpty {
                            // It holds nothing in this space: resync it from the current fold.
                            _ = self.regenerateMapping(for: session.peer)
                        }
                        self.maybeCompact()
                    }
                }
                try await push(to: session)
                await fetchMissingNow()
                await queue.run {
                    session.retries = 0
                    session.retry = nil
                }
            } catch {
                await queue.run { self.passFailed(session, error) }
            }
        // Deciding to stop and clearing `running` are one step on the queue: a pump between the two would set
        // `again` on a session that then stops, and its ops would wait for the next unrelated change.
        } while await queue.run({ () -> Bool in
            if session.again && self.sessions[session.peer] === session { return true }
            session.running = false
            self.onChange?()
            return false
        })
    }

    /// A pass failed: the next one says hello again. While the link is still up one is timed, further apart each
    /// time and at most `retryLimit` times in a row, so a peer that always refuses is not asked forever.
    private func passFailed(_ session: Session, _ error: Error) {
        session.helloed = false
        guard sessions[session.peer] === session else { return }
        ShepherdLog.warning("fleet: sync with \(session.peer) failed: \(error)")
        guard session.retry == nil, session.retries < retryLimit else { return }
        let delay = retryDelay * Double(1 << min(session.retries, 6))
        let token = UUID()
        session.retries += 1
        session.retry = token
        linkRetryTimer(delay) { [weak self] in
            guard let self, self.sessions[session.peer] === session, session.retry == token else { return }
            session.retry = nil
            self.pump(session)
        }
    }

    /// Sends the ops the peer lacks until it holds them all. A peer behind the fold first takes
    /// the snapshot chunks (a synth peer takes the fold renumbered, as ordinary ops), then the tail.
    private func push(to session: Session) async throws {
        while true {
            try await pushSnapshot(to: session)
            guard let batch = await queue.run({ () -> (request: FleetSyncRequest, ops: [FleetOp], synth: Bool)? in
                guard self.sessions[session.peer] === session else { return nil }
                let ops = session.synth
                    ? self.synthBatch(peerSynth: session.peerSynth, peer: session.peer)
                    : self.store.ops(after: session.peerVector)
                guard !ops.isEmpty else { return nil }
                return (ops.count == 1 ? .op(ops[0]) : .ops(ops), ops, session.synth)
            }) else { return }
            let theirsRaw = try await session.client.fleetSyncState(batch.request)
            let tookNothing = await queue.run { () -> Bool in
                guard self.sessions[session.peer] === session else { return false }
                if batch.synth {
                    session.peerSynth = Self.merged(session.peerSynth, theirsRaw)
                    let real = self.realVector(fromSynth: theirsRaw, peer: session.peer, synth: true)
                    session.peerVector = Self.merged(session.peerVector, real)
                    self.store.noteAck(session.peer, real)
                } else {
                    session.peerSynth = Self.merged(session.peerSynth, theirsRaw)
                    session.peerVector = Self.merged(session.peerVector, theirsRaw)
                    self.store.noteAck(session.peer, theirsRaw)
                }
                self.maybeCompact()
                let held = batch.synth ? session.peerSynth : session.peerVector
                return batch.ops.allSatisfy { held[$0.mac] < $0.seq }
            }
            if tookNothing { throw RemoteHostClientError.rejected(code: "protocol", message: "The peer took no ops.") }
        }
    }

    /// Sends the whole fold to a snapshot-capable peer still behind it. No-op for a synth peer,
    /// which `synthBatch` resyncs instead; returns when the peer holds the fold as of sending.
    private func pushSnapshot(to session: Session) async throws {
        let fold = await queue.run { () -> (base: FleetVersionVector, chunks: [(ops: [FleetOp], final: Bool)])? in
            guard self.sessions[session.peer] === session, !session.synth,
                  self.store.isBehindBase(session.peerVector) else { return nil }
            return (self.store.base, self.store.snapshotChunks())
        }
        guard let fold else { return }
        var progressed = false
        for chunk in fold.chunks {
            let theirs = try await session.client.fleetSyncState(.snapshotChunk(base: fold.base, ops: chunk.ops, final: chunk.final))
            progressed = await queue.run({ () -> Bool in
                guard self.sessions[session.peer] === session else { return false }
                let before = session.peerVector
                session.peerVector = Self.merged(session.peerVector, theirs)
                self.store.noteAck(session.peer, theirs)
                self.maybeCompact()
                return session.peerVector != before || progressed
            }) || progressed
        }
        // The peer's own hello can state the fold before this reply is read; what matters is that it holds it.
        if !progressed, await !queue.run({ session.peerVector.covers(fold.base) }) {
            throw RemoteHostClientError.rejected(code: "protocol", message: "The peer took no snapshot.")
        }
    }

    // MARK: Renumbered resync for a peer that cannot take a snapshot (server queue)

    private func synthURL(_ peer: UUID) -> URL { directory.appendingPathComponent("synth-\(peer.uuidString).json") }

    /// The peer's renumbered space: its persisted mapping, or a new one from the current fold.
    private func mapping(for peer: UUID) -> SynthMapping {
        if let mapping = synthMappings[peer] { return mapping }
        if let data = try? Data(contentsOf: synthURL(peer)),
           let mapping = try? JSONDecoder().decode(SynthMapping.self, from: data) {
            synthMappings[peer] = mapping
            synthIndexes[peer] = SynthIndex(mapping)
            return mapping
        }
        return regenerateMapping(for: peer)
    }

    private func regenerateMapping(for peer: UUID) -> SynthMapping {
        let mapping = SynthMapping(base: store.base, ops: store.foldedOps)
        synthMappings[peer] = mapping
        synthIndexes[peer] = SynthIndex(mapping)
        if let data = try? JSONEncoder().encode(mapping) { FleetStore.write(data, to: synthURL(peer)) }
        return mapping
    }

    /// Our vector as a synth peer states it: its own ops keep their real seqs (identity), every
    /// other origin past the mapping's fold counts on from its winners.
    private func vectorForPeer(_ peer: UUID, _ synth: Bool, _ real: FleetVersionVector) -> FleetVersionVector {
        guard synth, let index = synthIndexes[peer] else { return real }
        let mapping = mapping(for: peer)
        var out = FleetVersionVector()
        for (origin, seq) in real.seqs {
            if origin == peer { out[origin] = seq } else if seq >= mapping.base[origin] {
                out[origin] = (index.counts[origin] ?? 0) + (seq - mapping.base[origin])
            }
        }
        return out
    }

    /// A synth peer's stated vector in real seqs. A partial fold (below the winners) acks
    /// nothing for that origin: it does not hold the fold yet.
    private func realVector(fromSynth stated: FleetVersionVector, peer: UUID, synth: Bool) -> FleetVersionVector {
        guard synth, let index = synthIndexes[peer] else { return stated }
        let mapping = mapping(for: peer)
        var out = FleetVersionVector()
        for (origin, seq) in stated.seqs {
            if origin == peer { out[origin] = seq; continue }
            let winners = index.counts[origin] ?? 0
            if seq > winners { out[origin] = mapping.base[origin] + (seq - winners) } else if seq == winners, seq > 0 {
                out[origin] = mapping.base[origin]
            }
        }
        return out
    }

    /// A synth peer's ops in real ops, for `take`. Its own ops are already real; a winner it
    /// relays back is the fold op it renumbered; later ops count on from the fold. This reads
    /// the peer's other origins as renumbered by a fold like this one, which holds for a peer
    /// whose first contact with the fold is this link; a peer that already held those origins
    /// in real seqs from capable Macs before it first linked here can have a relayed op
    /// mistranslated.
    private func realOps(_ ops: [FleetOp], from peer: UUID) -> [FleetOp] {
        guard let index = synthIndexes[peer] else { return ops }
        let mapping = mapping(for: peer)
        return ops.compactMap { op in
            if op.mac == peer { return op }
            let winners = index.counts[op.mac] ?? 0
            if op.seq <= winners { return index.winnerBySynth[SynthIndex.Key(mac: op.mac, seq: op.seq)] }
            var real = op
            real.seq = mapping.base[op.mac] + (op.seq - winners)
            return real
        }
    }

    /// The next renumbered batch for a synth peer: the mapping's winners, then every op held
    /// past the mapping's fold renumbered after them. The peer's own ops are never sent: it
    /// holds them under their real seqs, and renumbering them would break its numbering.
    private func synthBatch(peerSynth: FleetVersionVector, peer: UUID) -> [FleetOp] {
        let mapping = mapping(for: peer)
        guard let index = synthIndexes[peer] else { return [] }
        var candidates: [FleetOp] = []
        for op in mapping.ops where op.mac != peer {
            guard let seq = index.seqByWinner[SynthIndex.Key(mac: op.mac, seq: op.seq)] else { continue }
            var synth = op; synth.seq = seq; candidates.append(synth)
        }
        for op in store.heldOps(past: mapping.base) where op.mac != peer {
            var synth = op
            synth.seq = (index.counts[op.mac] ?? 0) + (op.seq - mapping.base[op.mac])
            candidates.append(synth)
        }
        candidates.sort { ($0.mac.uuidString, $0.seq) < ($1.mac.uuidString, $1.seq) }
        var batch: [FleetOp] = [], size = 0
        for op in candidates where op.seq > peerSynth[op.mac] {
            let cost = (try? JSONEncoder().encode(op).count) ?? 0
            if !batch.isEmpty, size + cost > FleetSyncProtocol.maxBatchBytes || batch.count >= FleetSyncProtocol.maxBatchOps { return batch }
            batch.append(op); size += cost
        }
        return batch
    }

    static func merged(_ a: FleetVersionVector, _ b: FleetVersionVector) -> FleetVersionVector {
        var result = a
        for (mac, seq) in b.seqs where seq > result[mac] { result[mac] = seq }
        return result
    }

    // MARK: Credential fence (server queue)

    /// Reads this Mac's sign-ins now: a rewrite pi made that the watcher's debounce hasn't reached is an op at once.
    private func scanCredentials() {
        guard started, !stopped else { return }
        let emitted = materializer.scan(name: name(), credentialsOnly: true)
        if !emitted.isEmpty { pumpAll() }
    }

    /// Before pi starts: an OAuth refresh token rotates, so a pi started with a token another Mac has already
    /// rotated away would fail and could take the grant down for the whole fleet. This Mac reads its own
    /// sign-ins, asks each peer it is connected to for its newest (the peer reads its own first and pushes
    /// what this Mac lacks), and waits until what the peer held is here and written, at most `patience`.
    /// With no peer connected, or none ahead, it returns at once. A peer that doesn't catch this Mac up in
    /// time is not waited for again for a minute; the watcher reconciles whatever arrives later.
    func catchUpCredentials(patience: TimeInterval = FleetSync.fencePatience) async {
        let targets = await queue.run { () -> [Session] in
            guard self.started, !self.stopped else { return [] }
            self.scanCredentials()
            let now = self.clock()
            return self.sessions.values.filter { self.fenceSkips[$0.peer].map { now >= $0 } ?? true }
        }
        guard !targets.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(patience))
        await withTaskGroup(of: Void.self) { group in
            for session in targets { group.addTask { await self.catchUp(from: session, until: deadline) } }
        }
        await queue.run { self.applyStore() }
    }

    private func catchUp(from session: Session, until deadline: ContinuousClock.Instant) async {
        let ours = await queue.run { self.vectorForPeer(session.peer, session.synth, self.store.vector) }
        let theirsRaw = await Self.within(deadline) { try? await session.client.fleetSyncState(.hello(vector: ours, fresh: true)) }
        guard let theirsRaw else { return await skip(session) }
        let theirs = await queue.run { self.realVector(fromSynth: theirsRaw, peer: session.peer, synth: session.synth) }
        while ContinuousClock.now < deadline {
            if await queue.run({ self.store.vector.covers(theirs) || self.sessions[session.peer] !== session }) { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if await !queue.run({ self.store.vector.covers(theirs) }) { await skip(session) }
    }

    private func skip(_ session: Session) async {
        await queue.run { self.fenceSkips[session.peer] = self.clock().addingTimeInterval(Self.fenceBackoff) }
    }

    /// `work`'s answer, or nil once `deadline` passes: a peer that doesn't answer holds nobody up. `work` is
    /// left to finish on its own.
    private static func within<T: Sendable>(_ deadline: ContinuousClock.Instant, _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ value: T?) {
                guard once.withLock({ let first = !$0; $0 = true; return first }) else { return }
                continuation.resume(returning: value)
            }
            Task { finish(await work()) }
            Task {
                try? await ContinuousClock().sleep(until: deadline)
                finish(nil)
            }
        }
    }

    // MARK: Serving a peer (server queue)

    /// Answers a sync request that arrived from `peer` on a connection authenticated as it.
    func serve(_ request: FleetSyncRequest, from peer: UUID) -> Result<FleetSyncReply, FleetSyncRefusal> {
        guard !stopped else { return .failure(FleetSyncRefusal(code: FleetProtocol.Code.off, message: "Fleet is off.")) }
        switch request {
        case .hello(let vector, let fresh):
            // A Mac about to start pi: what pi here rewrote a moment ago (a refreshed token the watcher hasn't
            // read yet) is an op before the answer, and so on its way to the asker.
            if fresh { scanCredentials() }
            let synth = synthMappings[peer] != nil
            let real = realVector(fromSynth: vector, peer: peer, synth: synth)
            if let session = sessions[peer] {
                session.peerSynth = Self.merged(session.peerSynth, vector)
                session.peerVector = Self.merged(session.peerVector, real)
                if !store.vector.seqs.allSatisfy({ session.peerVector[$0.key] >= $0.value }) { pump(session) }
            }
            store.noteAck(peer, real)
            maybeCompact()
            return .success(.state(vector: vectorForPeer(peer, synth, store.vector)))
        case .ops(let ops):
            take(realOps(ops, from: peer), from: peer)
            return .success(.state(vector: vectorForPeer(peer, synthMappings[peer] != nil, store.vector)))
        case .op(let op):
            take(realOps([op], from: peer), from: peer)
            return .success(.state(vector: vectorForPeer(peer, synthMappings[peer] != nil, store.vector)))
        case .snapshotChunk(let chunkBase, let ops, let final):
            return receiveSnapshotChunk(base: chunkBase, ops: ops, final: final, from: peer)
        case .blob(let hash, let offset):
            guard let chunk = store.blobChunk(hash, offset: offset, length: FleetSyncProtocol.blobChunkBytes) else {
                return .failure(FleetSyncRefusal(code: FleetSyncProtocol.Code.notFound, message: "That blob isn't here."))
            }
            return .success(.blob(hash: hash, offset: offset, total: chunk.total, data: chunk.data))
        }
    }

    /// One chunk of a peer's snapshot. Chunks are held whole until `final`: a link that drops
    /// mid-snapshot installs nothing, and the peer sends it again from the next hello.
    private func receiveSnapshotChunk(base: FleetVersionVector, ops: [FleetOp], final: Bool, from peer: UUID) -> Result<FleetSyncReply, FleetSyncRefusal> {
        let invalid = { FleetSyncRefusal(code: FleetSyncProtocol.Code.invalid, message: "That snapshot chunk isn't valid.") }
        // A renumbered peer holds synth-numbered ops; a real fold's seqs cannot land in its log.
        guard synthMappings[peer] == nil else { return .failure(invalid()) }
        guard ops.count <= FleetSyncProtocol.maxBatchOps,
              ops.allSatisfy({ $0.isWellFormed && $0.seq <= base[$0.mac] }) else { return .failure(invalid()) }
        var buffer = snapshotBuffers[peer]
        if buffer?.base != base { buffer = (base: base, ops: []) }
        buffer?.ops.append(contentsOf: ops)
        guard buffer != nil, buffer!.ops.count <= 250_000 else { return .failure(invalid()) }
        snapshotBuffers[peer] = buffer
        if final {
            snapshotBuffers[peer] = nil
            let held = buffer!
            guard store.installSnapshot(base: held.base, ops: held.ops) else { return .failure(invalid()) }
            applyStore()
            pumpAll(except: peer)
            fetchMissing()
            onChange?()
        }
        return .success(.state(vector: store.vector))
    }

    private func take(_ ops: [FleetOp], from peer: UUID) {
        var stored = false
        for op in ops {
            switch store.receive(op) {
            case .stored:
                stored = true
                sessions[peer]?.peerVector[op.mac] = max(sessions[peer]?.peerVector[op.mac] ?? 0, op.seq)
            case .duplicate:
                sessions[peer]?.peerVector[op.mac] = max(sessions[peer]?.peerVector[op.mac] ?? 0, op.seq)
            case .gap, .invalid:
                break
            }
        }
        guard stored else { return }
        applyStore()
        pumpAll(except: peer)
        fetchMissing()
        onChange?()
    }

    // MARK: Blobs (server queue)

    private func fetchMissing() {
        guard !stopped, !store.missingBlobs().isEmpty, !sessions.isEmpty else { return }
        Task { await self.fetchMissingNow() }
    }

    /// Fetches each blob the store's winners need from the first connected peer that has it.
    private func fetchMissingNow() async {
        let wanted = await queue.run { () -> [(hash: String, size: Int, clients: [RemoteHostClient])] in
            let clients = self.sessions.values.map(\.client)
            let missing = self.store.missingBlobs().filter { !self.fetching.contains($0.hash) }
            for blob in missing { self.fetching.insert(blob.hash) }
            return missing.map { ($0.hash, $0.size, clients) }
        }
        var arrived = false
        for blob in wanted {
            for client in blob.clients {
                guard let data = try? await client.fleetBlob(hash: blob.hash, size: blob.size) else { continue }
                if await queue.run({ self.store.putBlob(data, named: blob.hash) }) { arrived = true; break }
            }
            await queue.run { self.fetching.remove(blob.hash) }
        }
        if arrived { await queue.run { self.localChanged() } }
    }

    // MARK: Status (server queue)

    /// Where sync stands with each paired Mac. `peers`: every Mac, oldest pairing first, and whether its link is up.
    func status(peers: [(hostID: UUID, name: String, connected: Bool)]) -> FleetSyncStatus {
        let rows = peers.map { peer -> FleetSyncStatus.Peer in
            guard peer.connected, let session = sessions[peer.hostID] else { return .init(hostID: peer.hostID, name: peer.name, state: .offline) }
            let current = session.helloed && !session.running && session.peerVector == store.vector && store.missingBlobs().isEmpty
            return .init(hostID: peer.hostID, name: peer.name, state: current ? .inSync : .catchingUp)
        }
        let now = clock().timeIntervalSince1970 * 1000
        let text = notice.flatMap { now - $0.at < Self.noticeLifetime * 1000 ? $0.text : nil }
        return FleetSyncStatus(peers: rows, notice: text)
    }

    /// Tests: what each session's `.inSync` answer reads, for a timed-out wait to print.
    func sessionDiagnostics() -> String {
        let rows = sessions.values.map {
            "peer \($0.peer): helloed \($0.helloed), running \($0.running), holds \($0.peerVector.seqs)"
        }
        return "store \(store.vector.seqs), missing blobs \(store.missingBlobs().count); " + rows.joined(separator: "; ")
    }
}

/// A sync request this Mac refuses, for the error reply.
struct FleetSyncRefusal: Error, Equatable {
    var code: String
    var message: String
}
