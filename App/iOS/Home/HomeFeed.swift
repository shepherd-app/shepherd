import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Home across every host (home track): Needs you, Recents, the hosts' cards and the
/// automations, derived once per change (`FleetModel`) from each host's pushed state and one
/// thread snapshot per agent that matters. Views read `model` and never derive rows.
///
/// Snapshots are asked for only while a Home surface or the glance surfaces want them (`watch()`,
/// less often for the glance alone; a thread a push makes ask is read at once), and only for
/// agents that run, wait on the user, or have subagents still running (`FleetDigest.watches`;
/// an unchanged thread costs one small answer). A thread open on this device is read from its
/// own store (`openSnapshot`) instead. The rest are read once per connection, a few per poll,
/// only from a host that serves them as previews from pi's session file without starting pi
/// (`nativeThreadPreviewCapability`); on an older host a snapshot request starts the agent's pi,
/// and a paired phone must not wake every idle agent (L23), so there their rows come from the
/// host's pushed state alone (`Agent.lastActiveAt`, `waitingOn`). Hosts are swept
/// concurrently, and a changed digest is published at once when none was in the last
/// `publishInterval`, else together with the others when that has passed (and at the end of its
/// host's sweep), so neither a slow host nor a slow thread later in a host's sweep holds back
/// what was already read, and many changing threads do not redraw Home one by one. After a
/// reconnect, a thread already digested is asked with its revision: the host's `unchanged` (same
/// pi session, generation and revision, which together name the thread's content) keeps the
/// digest without a page. A preview (pi not running) has no such revision: it is kept while the
/// pushed state shows no turn or message since it was read (`PushedStamp`), and pull to refresh
/// reads it again. A host with `native.fleetDigest.v1` answers with the digest alone, never a
/// conversation page; a digest too large to send, a Project's thread and an older host read
/// snapshots as before. A revision hint (`invalidate`) only marks a thread to read again.
@MainActor
@Observable
final class HomeFeed {
    /// Everything Home draws; written only when it changes.
    private(set) var model = FleetModel()
    private(set) var supervisionQueues = SupervisionQueues<FleetRef>(blocked: [], unseenDone: [])
    /// Needs you items whose answer is on its way, by id.
    private(set) var answering: Set<String> = []
    /// Why an answer from Home did not land, by item id.
    private(set) var failures: [String: String] = [:]

    @ObservationIgnored private let hosts: MobileHosts
    @ObservationIgnored private let sidebar: SidebarThreads
    @ObservationIgnored private var queueSidebarState: FleetSidebarState?
    @ObservationIgnored var projectNative: ((AgentRef, NativeThreadRequest) async throws -> NativeThreadResult)?
    /// The snapshot a thread store already holds for an agent (`ThreadStores`), when one does.
    @ObservationIgnored var openSnapshot: ((AgentRef) -> NativeThreadSnapshot?)?
    @ObservationIgnored private var inputs: [FleetHost] = []
    @ObservationIgnored private var sessions: [UUID: UUID] = [:]
    @ObservationIgnored private var digests: [FleetRef: FleetDigest] = [:]
    /// The host connection each digest was read in: a new connection reads every thread again.
    @ObservationIgnored private var readIn: [FleetRef: UUID] = [:]
    /// For a preview's digest, what the pushed state said of its thread before it was asked for.
    @ObservationIgnored private var previewed: [FleetRef: PushedStamp] = [:]
    /// Threads whose digest's revision no longer names their content (another pi session or
    /// generation answered, or an answer was just sent): read whole next time.
    @ObservationIgnored private var readWhole: Set<FleetRef> = []
    /// Threads whose digest the host refused as too large: read by snapshot until one lands.
    @ObservationIgnored private var snapshotOnly: Set<FleetRef> = []
    /// A changed digest waits for `publish()`: its turn (`publishInterval`) or the sweep's end.
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var publishScheduled = false
    @ObservationIgnored private var lastPublish: ContinuousClock.Instant?
    /// The least time between two publications of changed digests mid-sweep (tests lengthen it).
    @ObservationIgnored var publishInterval: Duration = .milliseconds(250)
    @ObservationIgnored private var watchers = 0
    /// The watchers that draw a list (`Watcher.list`).
    @ObservationIgnored private var lists = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// The loop's wait between sweeps, which a list appearing cuts short.
    @ObservationIgnored private var nap: Task<Void, Never>?
    /// Threads a push made ask, to be read outside the sweep, one at a time per host.
    @ObservationIgnored private var asked: [UUID: [AgentID]] = [:]
    @ObservationIgnored private var readingAsked: Set<UUID> = []
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var again = false

    /// Who keeps the digests fresh (`watch`): a list on screen, or only the widgets and activities.
    enum Watcher { case list, glance }

    /// Between polls of the threads that run or wait: while a list shows them, and while only the
    /// glance surfaces do.
    static func interval(lists: Int) -> Duration { lists > 0 ? .seconds(3) : .seconds(15) }
    /// Threads read once per connection as previews, at most this many per poll, so a host with
    /// many agents is read a few at a time.
    static let quietReadsPerPoll = 6
    /// A host answering `busy` (its digest reads per second) is waited out at most this many
    /// times per sweep, this long each; the rest of its threads wait for the next poll.
    static let busyWaitsPerSweep = 3
    static let busyWait: Duration = .seconds(1)

    private static var feeds: [ObjectIdentifier: HomeFeed] = [:]

    /// The feed of the app's hosts: one per `MobileHosts`, made on first use.
    static func of(_ hosts: MobileHosts) -> HomeFeed {
        if let feed = feeds[ObjectIdentifier(hosts)] { return feed }
        let feed = HomeFeed(hosts: hosts)
        feeds[ObjectIdentifier(hosts)] = feed
        return feed
    }

    private init(hosts: MobileHosts) {
        self.hosts = hosts
        sidebar = SidebarThreads.of(hosts)
        track()
    }

    // MARK: Inputs

    /// Reads the hosts under observation tracking, derives when they changed, and tracks again.
    private func track() {
        let designs = MobileDesigns.of(hosts)
        let (next, connections, sidebarState) = withObservationTracking {
            (hosts.hosts.map { host in
                // A Mac that could not be reached says why from the first frame (the last launch's reason, until this one has tried), and
                // keeps saying it while it is tried again: its notice is there already when the connection fails, and the same height at
                // every retry, instead of moving the list when it appears and at each "Connecting…" (`MobileHost.lastFailure`).
                let failure = host.phase.isConnected ? nil : host.lastFailure
                return FleetHost(id: host.id, name: host.name, address: host.record.address, port: host.record.port,
                                 phase: failure.map(RemoteHostPhase.failed) ?? host.phase, state: host.threadState,
                                 awaiting: !host.answered && failure == nil, retrying: failure != nil && host.phase == .connecting,
                                 lastSeen: host.lastSeen, designs: designs.serving.contains(host.id))
            }, Dictionary(hosts.hosts.compactMap { host in host.session.map { (host.id, $0) } }, uniquingKeysWith: { a, _ in a }),
              sidebar.state)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        let reconnected = connections != sessions
        sessions = connections
        if next != inputs {
            let asking = watchers > 0 ? Self.newlyBlocked(from: inputs, to: next) : []
            inputs = next
            prune()
            derive()
            for ref in asking { readNow(ref) }
        } else if sidebarState != queueSidebarState {
            derive()
        }
        if reconnected, watchers > 0 { Task { await refresh() } }
    }

    /// The threads a connected host's push made blocked, or asking something else.
    private static func newlyBlocked(from old: [FleetHost], to new: [FleetHost]) -> [FleetRef] {
        new.flatMap { host -> [FleetRef] in
            guard host.phase.isConnected, let before = old.first(where: { $0.id == host.id }), before.phase.isConnected else { return [] }
            let were = Dictionary(before.state.agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return host.state.agents.compactMap { agent -> FleetRef? in
                guard agent.status == .blocked, let was = were[agent.id], was.status != .blocked || was.waitingOn != agent.waitingOn,
                      !host.state.isDesignAgent(agent), agent.sideChatOf == nil else { return nil }
                return FleetRef(host: host.id, agent: agent.id)
            }
        }
    }

    private func prune() {
        let live = Set(inputs.flatMap { host in host.state.agents.map { FleetRef(host: host.id, agent: $0.id) } })
        for ref in digests.keys where !live.contains(ref) { digests[ref] = nil }
        for ref in readIn.keys where !live.contains(ref) { readIn[ref] = nil }
        for ref in previewed.keys where !live.contains(ref) { previewed[ref] = nil }
        readWhole.formIntersection(live)
        snapshotOnly.formIntersection(live)
    }

    private func derive() {
        pending = false
        let next = FleetModel(hosts: inputs, digests: digests)
        let sidebarState = sidebar.state
        let modelChanged = next != model
        guard modelChanged || sidebarState != queueSidebarState else { return }
        if modelChanged { model = next }
        queueSidebarState = sidebarState
        let queues = sidebarState.supervisionQueues(next)
        if queues != supervisionQueues { supervisionQueues = queues }
    }

    /// A digest changed: Home shows it in one derive with every other change made before its
    /// turn, which is at once after a quiet `publishInterval`.
    private func publishSoon() {
        pending = true
        guard !publishScheduled else { return }
        publishScheduled = true
        let wait = lastPublish.map { publishInterval - (ContinuousClock.now - $0) } ?? .zero
        Task { @MainActor [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard let self else { return }
            publishScheduled = false
            publish()
        }
    }

    private func publish() {
        guard pending else { return }
        lastPublish = .now
        derive()
    }

    // MARK: Polling

    /// Keeps the threads' digests fresh while the caller is on screen: run it from the view's
    /// `.task`. Every caller shares one poll, at the list's pace while any list watches.
    func watch(_ watcher: Watcher = .list) async {
        watchers += 1
        if watcher == .list {
            lists += 1
            // A list appearing over the glance's long wait sweeps now.
            if lists == 1 { nap?.cancel() }
        }
        if loop == nil {
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refresh()
                    guard let nap = self?.startNap() else { return }
                    await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
                }
            }
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
        watchers -= 1
        if watcher == .list { lists -= 1 }
        if watchers == 0 {
            loop?.cancel()
            loop = nil
        }
    }

    private func startNap() -> Task<Void, Never> {
        let wait = Self.interval(lists: lists)
        let task: Task<Void, Never> = Task { _ = try? await Task.sleep(for: wait) }
        nap = task
        return task
    }

    /// A thread that just asked is read now: in the sweep it would wait behind every one ahead of it.
    private func readNow(_ ref: FleetRef) {
        if asked[ref.host]?.contains(ref.agent) != true { asked[ref.host, default: []].append(ref.agent) }
        guard readingAsked.insert(ref.host).inserted else { return }
        Task { await readAsked(ref.host) }
    }

    /// One read at a time beside the host's sweep. A failed one is left to the next sweep.
    private func readAsked(_ hostID: UUID) async {
        defer { readingAsked.remove(hostID) }
        while watchers > 0, let agentID = asked[hostID]?.first {
            asked[hostID]?.removeFirst()
            let ref = FleetRef(host: hostID, agent: agentID)
            guard let host = hosts.host(hostID), let client = host.connectedClient, let session = host.session,
                  host.supports(RemoteProtocol.nativeFleetDigestCapability),
                  let agent = host.state.agents.first(where: { $0.id == agentID }),
                  openSnapshot?(ref.agentRef) == nil, !snapshotOnly.contains(ref),
                  agent.coordinatorFor == nil, agent.projectWorkerFor == nil else { continue }
            let digest = digests[ref]
            let asking = revisionToAsk(ref, digest)
            let stamp = PushedStamp(agent)
            guard let reply = try? await client.fleetDigest(agentID: agentID, session: asking?.session, revision: asking?.revision),
                  hosts.host(hostID)?.session == session else { continue }
            switch reply {
            case .digest(let next): adopt(next, for: ref, session: session, stamp: stamp)
            case .unchanged(let piSessionID, let generation, let revision):
                unchanged(ref, digest: digest, piSessionID: piSessionID, generation: generation, revision: revision,
                          asked: asking != nil, session: session)
            }
        }
        asked[hostID] = nil
    }

    /// The digest a read asks about: none for a thread to be read whole, nor for revision 0 (a
    /// preview, a start problem, a pi not yet answered), which names no content.
    private func revisionToAsk(_ ref: FleetRef, _ digest: FleetDigest?) -> FleetDigest? {
        readWhole.contains(ref) ? nil : digest.flatMap { $0.revision == 0 ? nil : $0 }
    }

    /// Reads what changed on every connected host now (a new connection; pull to refresh, which
    /// also reads again the idle threads kept while they have not moved).
    func refresh(rereadQuiet: Bool = false) async {
        if rereadQuiet {
            // Both: a thread read on this connection would otherwise lose its stamp without a new read.
            for ref in previewed.keys { readIn[ref] = nil }
            previewed.removeAll()
        }
        guard !refreshing else {
            again = true
            return
        }
        refreshing = true
        defer { refreshing = false }
        repeat {
            again = false
            // One sequential sweep per host, all hosts at once; each publishes as it reads.
            await withTaskGroup(of: Void.self) { group in
                for host in hosts.hosts {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        await self.sweep(host)
                        self.publish()
                    }
                }
            }
        } while again
    }

    /// Reads one host's threads that matter, publishing what changed as it goes.
    private func sweep(_ host: MobileHost) async {
        guard let client = host.connectedClient, let session = host.session,
              host.supports(RemoteProtocol.nativeThreadCapability) else { return }
        let previews = host.supports(RemoteProtocol.nativeThreadPreviewCapability)
        let digestReads = host.supports(RemoteProtocol.nativeFleetDigestCapability)
        var quietReads = 0
        var busyWaits = 0
        // A design's agent has no thread row to read for (its design is the row).
        let state = host.threadState
        // Nor has a side chat (`/btw`): its thread's side pane reads it.
        threads: for agent in sweepOrder(state.agents, of: host.id) where !state.isDesignAgent(agent) && agent.sideChatOf == nil {
            let ref = FleetRef(host: host.id, agent: agent.id)
            let digest = digests[ref]
            // A thread open on this device was read by its own store: Home takes that.
            if let value = openSnapshot?(ref.agentRef) {
                adopt(FleetDigest(value), for: ref, session: session)
                continue
            }
            // Read on this connection, or a preview whose thread has had no turn since.
            let stamp = PushedStamp(agent)
            let current = readIn[ref] == session || (!readWhole.contains(ref) && stamp != nil && previewed[ref] == stamp)
            if !FleetDigest.watches(status: agent.status, digest: digest) {
                // A digest host reads an idle thread from its session file and never starts pi.
                guard previews || digestReads, !current, quietReads < Self.quietReadsPerPoll else { continue }
                quietReads += 1
            }
            // Its digest's pi session, generation and revision even on a new connection: the host
            // says `unchanged` only when all three still name the thread's content (never for a
            // preview), and the answer is checked against them again here.
            let asking = revisionToAsk(ref, digest)
            if digestReads, !snapshotOnly.contains(ref), !isProjectAgent(agent) {
                while true {
                    do {
                        let reply = try await client.fleetDigest(agentID: agent.id, session: asking?.session, revision: asking?.revision)
                        // A Home that went away, or a reply from a connection that has ended, is not kept.
                        guard !Task.isCancelled, hosts.host(host.id)?.session == session else { break threads }
                        switch reply {
                        case .digest(let next): adopt(next, for: ref, session: session, stamp: stamp)
                        case .unchanged(let piSessionID, let generation, let revision):
                            unchanged(ref, digest: digest, piSessionID: piSessionID, generation: generation, revision: revision,
                                      asked: asking != nil, session: session)
                        }
                        continue threads
                    } catch RemoteHostClientError.rejected(let code, _) where code == "too_large" {
                        // A question too big for a digest: its snapshot carries it whole.
                        snapshotOnly.insert(ref)
                    } catch RemoteHostClientError.rejected(let code, _) where code == "busy" {
                        // The host's per-second read budget: wait out its window a few times, then
                        // leave the rest of this host to the next poll.
                        busyWaits += 1
                        guard busyWaits <= Self.busyWaitsPerSweep else { break threads }
                        try? await Task.sleep(for: Self.busyWait)
                        guard !Task.isCancelled, hosts.host(host.id)?.session == session else { break threads }
                        continue
                    } catch RemoteHostClientError.rejected(let code, _) where code == "stale_session" {
                        readIn[ref] = nil
                        readWhole.insert(ref)
                        continue threads
                    } catch RemoteHostClientError.rejected(let code, _) where code != "native_limit" {
                        // None to read yet (pi starting) or any more: the host's other threads still answer.
                        readIn[ref] = session
                        continue threads
                    } catch {
                        // The connection is going; its host reports a lost connection itself.
                        break threads
                    }
                    break
                }
            }
            let request = NativeThreadRequest.snapshot(afterRevision: asking?.revision)
            let result: NativeThreadResult
            do {
                result = try await native(ref.agentRef, client: client, request: request)
            } catch RemoteHostClientError.rejected(let code, _) where code != "native_limit" {
                // This thread has none to read yet (pi starting) or any more (pi gone): the
                // host's other threads still answer.
                readIn[ref] = session
                continue
            } catch {
                // The connection is going, or the host asks for fewer requests; its host
                // reports a lost connection itself.
                break
            }
            guard !Task.isCancelled, hosts.host(host.id)?.session == session else { break }
            switch result {
            case .snapshot(let value):
                adopt(FleetDigest(value), for: ref, session: session, stamp: stamp)
                // Its next read tries a digest again: the question that was too big may be gone.
                snapshotOnly.remove(ref)
            case .unchanged(let piSessionID, let generation, let revision):
                unchanged(ref, digest: digest, piSessionID: piSessionID, generation: generation, revision: revision,
                          asked: asking != nil, session: session)
            case .failure, .accepted, .transcript, .imageChunk, .backgroundOutput:
                // A thread still starting, or one that has none: try again next connection.
                readIn[ref] = session
            }
        }
    }

    /// Blocked threads whose question is not known yet, the other blocked ones, the other watched
    /// ones (each in the host's order), then the quiet ones, last active first: they are read a few
    /// per poll.
    private func sweepOrder(_ agents: [Agent], of host: UUID) -> [Agent] {
        let ranked: [(rank: Int, age: Double, index: Int, agent: Agent)] = agents.enumerated().map { index, agent in
            let digest = digests[FleetRef(host: host, agent: agent.id)]
            let quiet = !FleetDigest.watches(status: agent.status, digest: digest)
            let rank = agent.status == .blocked ? (digest?.question == nil ? 0 : 1) : quiet ? 3 : 2
            return (rank, quiet ? -(agent.lastActiveAt ?? -.infinity) : 0, index, agent)
        }
        return ranked.sorted { ($0.rank, $0.age, $0.index) < ($1.rank, $1.age, $1.index) }.map { $0.agent }
    }

    /// `stamp`: the pushed state's word on the thread before `next` was asked for.
    private func adopt(_ next: FleetDigest, for ref: FleetRef, session: UUID, stamp: PushedStamp? = nil) {
        // A sweep and a read of a thread that just asked can cross: the older answer of the same pi is dropped.
        if next.revision != 0, let kept = digests[ref], kept.session == next.session, next.revision < kept.revision { return }
        // Revision 0 names no content, so only the pushed state can say the thread has not moved.
        previewed[ref] = next.revision == 0 ? stamp : nil
        if next != digests[ref] {
            digests[ref] = next
            publishSoon()
        }
        readIn[ref] = session
        readWhole.remove(ref)
    }

    /// The host says the thread has not moved: kept only when it names the digest's own pi
    /// session, generation and revision, and only for a read that asked with them.
    private func unchanged(_ ref: FleetRef, digest: FleetDigest?, piSessionID: String, generation: String, revision: UInt64,
                           asked: Bool, session: UUID) {
        if asked, revision != 0, digest?.matches(piSessionID: piSessionID, generation: generation, revision: revision) == true {
            readIn[ref] = session
        } else {
            // Another session or generation: read the whole thread next time.
            readIn[ref] = nil
            readWhole.insert(ref)
        }
    }

    /// A Project's coordinator or worker reads through Projects (`projectNative`), never a digest.
    private func isProjectAgent(_ agent: Agent) -> Bool {
        agent.coordinatorFor != nil || agent.projectWorkerFor != nil
    }

    /// A revision hint for a thread (`ThreadRevisionHints`): its digest is read again on the next
    /// poll, with its session and revision, so an unmoved thread still costs one `unchanged`.
    func invalidate(_ ref: FleetRef) {
        readIn[ref] = nil
        previewed[ref] = nil
    }

    // MARK: Answering

    /// Picks one of the offered options: pi's select takes it as its answer.
    func choose(_ item: FleetAttention, _ option: String) async {
        await answer(item, .select(value: option))
    }

    private func native(_ ref: AgentRef, client: RemoteHostClient, request: NativeThreadRequest) async throws -> NativeThreadResult {
        if let agent = hosts.host(ref.host)?.state.agents.first(where: { $0.id == ref.agent }),
           agent.coordinatorFor != nil || agent.projectWorkerFor != nil, let projectNative {
            return try await projectNative(ref, request)
        }
        return try await client.nativeThread(agentID: ref.agent, request: request)
    }

    /// Answers pi's question from Home.
    func answer(_ item: FleetAttention, _ answer: NativeDialogAnswer) async {
        await send(item) { session in
            guard let dialogID = item.dialogID else { return nil }
            return .answer(expectedSessionID: session.piSessionID, generation: session.generation, operationID: UUID(),
                           dialogID: dialogID, answer: answer)
        }
    }

    /// Sends the answer, then reads its thread again.
    private func send(_ item: FleetAttention, _ request: (NativeThreadSession) -> NativeThreadRequest?) async {
        guard let session = item.session, let request = request(session), !answering.contains(item.id),
              let client = hosts.host(item.ref.host)?.connectedClient else { return }
        answering.insert(item.id)
        failures[item.id] = nil
        defer { answering.remove(item.id) }
        do {
            let result = try await native(item.ref.agentRef, client: client, request: request)
            if case .failure(_, let message) = result { failures[item.id] = message }
        } catch RemoteHostClientError.rejected(_, let message), RemoteHostClientError.outcomeUnknown(let message) {
            failures[item.id] = message
        } catch {
            failures[item.id] = String(describing: error)
        }
        readIn[item.ref] = nil
        readWhole.insert(item.ref)
        await refresh()
    }
}

/// What a pushed `Agent` says that moves on every send and every turn's start and end.
private struct PushedStamp: Equatable {
    var lastActiveAt: Double
    var completedAt: Double?
    var piSessionID: String

    /// nil when the host gives no `lastActiveAt`: nothing then says the thread has not moved.
    init?(_ agent: Agent) {
        guard let lastActiveAt = agent.lastActiveAt else { return nil }
        self.lastActiveAt = lastActiveAt
        completedAt = agent.completedAt
        piSessionID = agent.effectivePiSessionID
    }
}
