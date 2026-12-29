import Foundation
import ShepherdCore
import ShepherdProtocol

// The Mac sidebar's thread groups for the iPhone and iPad: Needs you, Working, Done, Pinned and
// Recents, from `FleetModel`'s rows. Pins and what has been seen are this device's own view state, as they are each Mac's:
// never sent to a host.

/// A pinned thread as its row draws it: waiting on you (its reason), or any other state.
public enum FleetPinnedRow: Identifiable, Equatable, Sendable {
    case thread(FleetThreadRow)
    case attention(FleetAttention)

    public var ref: FleetRef {
        switch self {
        case .thread(let row): row.ref
        case .attention(let item): item.ref
        }
    }

    public var id: FleetRef { ref }
}

/// The groups, each thread in one of them.
public struct FleetSidebarGroups: Equatable, Sendable {
    /// Unpinned questions and blocked threads.
    public var needsYou: [FleetAttention] = []
    /// Unpinned threads running on a connected host.
    public var working: [FleetThreadRow] = []
    /// Unpinned finished threads whose completion this device has not seen.
    public var done: [FleetThreadRow] = []
    /// Pinned threads in pin order, oldest pin first, whatever their state.
    public var pinned: [FleetPinnedRow] = []
    /// The rest, designs' rows included.
    public var recents: [FleetThreadRow] = []
    /// Triggered automations' unpinned run threads, one group per automation, the group with the newest run first.
    public var runs: [FleetRunGroup] = []
    /// Automations with a run of their own on screen, in `FleetModel.automations` order. One whose run waits on you is in
    /// Needs you, once, so it is left out here.
    public var automationRuns: [FleetAutomationRow] = []

    public init() {}

    /// The badge's count: every thread waiting on you. Pinning moves a thread's row, never whether it asks, as the Mac's badge has it.
    public var waitingCount: Int {
        needsYou.count + pinned.count { if case .attention = $0 { true } else { false } }
    }
}

/// One triggered automation's run threads, folded under one row as the Mac's Spaces mode does ("pr-loop · 3"): how
/// many, how many unread, whether one is going or waiting on you, and whether its trigger is paused. A run waiting on
/// you stays in Needs you, where it is answered; the group only rolls it up.
public struct FleetRunGroup: Identifiable, Equatable, Sendable {
    public enum Rollup: Equatable, Sendable { case quiet, running, waiting }

    public var key: AutomationKey
    public var name: String
    /// The host's name when rows from several hosts mix.
    public var hostTag: String?
    /// Newest activity first, running ones leading.
    public var rows: [FleetThreadRow]
    public var unread: Int
    public var rollup: Rollup
    public var paused: Bool
    /// Opened on this device (groups start closed).
    public var expanded: Bool

    public var id: AutomationKey { key }
    public var count: Int { rows.count }
}

/// Pins, observed completions and what was seen. Activity changes, including on reconnect, are not proof of completion.
/// Only pins persist. A relaunch observes existing Done threads anew; exact host completion chronology is unavailable.
public struct FleetSidebarState: Equatable, Sendable {
    struct Record: Equatable, Sendable {
        var finished: Bool
        var generation: Int
        var completedAt: Double?
        /// The host's name for the completion (`Agent.completedAt`) and whether the host says it
        /// was opened (`Agent.completionSeen`); nil from an older host.
        var stamp: Double?
        var hostSeen: Bool?
        /// The thread moved after the completion `stamp` names (a send, a crash): its seen mark says nothing of that.
        var movedSince = false
        /// `Agent.lastActiveAt` and `Agent.lastFailure` as last observed.
        var activity: Double?
        var failure: String?
    }
    /// What a thread showed while it was on screen here.
    private struct Opened: Equatable, Sendable {
        let completion: Int
        let activity: Double?
        let failure: String?
    }

    public private(set) var pins: [FleetRef]
    /// Pins `reconcile` let go of, kept for this launch: a moving thread can leave its old Mac before the new one lists it.
    private var droppedPins: [DroppedPin] = []
    private struct DroppedPin: Equatable, Sendable {
        let ref: FleetRef
        let index: Int
    }
    private var records: [FleetRef: Record] = [:]
    private var generation = 0
    private var endpoints: [UUID: String] = [:]
    private var seen: [FleetRef: Int] = [:]
    /// What each thread showed while it was on screen here (`failureSeen`).
    private var opened: [FleetRef: Opened] = [:]
    /// The thread opened last, and the completion it showed while open.
    private var reading: FleetRef?
    private var readingGeneration: Int?
    private var selected: FleetRef?
    /// The run groups opened on this device; they start closed. Not persisted.
    public private(set) var openRunGroups: Set<AutomationKey> = []

    public init(pins: [FleetRef] = []) {
        var unique: [FleetRef] = []
        for pin in pins where !unique.contains(pin) { unique.append(pin) }
        self.pins = unique
    }

    public func isPinned(_ ref: FleetRef) -> Bool { pins.contains(ref) }

    /// What `observe` has seen of each thread's completion, for the sidebar's shared derivation (`ShepherdSidebar`), which reads
    /// the same three facts the Mac does: whether it finished, the completion's generation, and when.
    public var completionStamps: [FleetRef: (finished: Bool, generation: Int, completedAt: Double?)] {
        records.mapValues { ($0.finished, $0.generation, $0.completedAt) }
    }

    /// The completion generation of each thread whose Done row was seen here (`select`, `markSeen`).
    public var seenGenerations: [FleetRef: Int] { seen }

    /// Pinning again moves nothing; unpinning then pinning puts it last, as on the Mac.
    public mutating func pin(_ ref: FleetRef) {
        guard !pins.contains(ref) else { return }
        droppedPins.removeAll { $0.ref.agent == ref.agent }
        pins.append(ref)
    }

    public mutating func unpin(_ ref: FleetRef) {
        pins.removeAll { $0 == ref }
    }

    /// A run group's row: open or close it.
    public mutating func toggleRunGroup(_ key: AutomationKey) {
        if openRunGroups.contains(key) { openRunGroups.remove(key) } else { openRunGroups.insert(key) }
    }

    /// Opens a run group, so the run selected in it is there to see.
    public mutating func openRunGroup(_ key: AutomationKey) {
        openRunGroups.insert(key)
    }

    /// Follows the hosts' pushed state. A pin goes when its host is no longer configured, or when a connected host no longer
    /// has its thread; never for a host that is offline or not reached yet. A thread that moved takes its pin with it, and one listed again where it was pinned takes it back. `sessions` is each connected host's connection id.
    public mutating func reconcile(_ hosts: [FleetHost], sessions _: [UUID: UUID]) {
        let configured = Set(hosts.map(\.id))
        followPins(hosts)
        openRunGroups = openRunGroups.filter { configured.contains($0.host) }
        records = records.filter { configured.contains($0.key.host) }
        seen = seen.filter { configured.contains($0.key.host) }
        opened = opened.filter { configured.contains($0.key.host) }
        endpoints = endpoints.filter { configured.contains($0.key) }
        for host in hosts {
            let endpoint = "\(host.address):\(host.port)"
            if let old = endpoints[host.id], old != endpoint {
                records = records.filter { $0.key.host != host.id }
                seen = seen.filter { $0.key.host != host.id }
                opened = opened.filter { $0.key.host != host.id }
                if reading?.host == host.id { readingGeneration = nil }
            }
            endpoints[host.id] = endpoint
        }
        for host in hosts where host.phase.isConnected {
            let live = Set(host.state.agents.map { FleetRef(host: host.id, agent: $0.id) })
            records = records.filter { $0.key.host != host.id || live.contains($0.key) }
            seen = seen.filter { $0.key.host != host.id || live.contains($0.key) }
            opened = opened.filter { $0.key.host != host.id || live.contains($0.key) }
            for agent in host.state.agents {
                observe(FleetRef(host: host.id, agent: agent.id), finished: agent.status == .done,
                        activity: agent.lastActiveAt, stamp: agent.completedAt, hostSeen: agent.completionSeen,
                        failure: agent.lastFailure)
            }
        }
        if let reading, reading == selected, let record = records[reading], record.finished {
            readingGeneration = record.generation
        }
        if let selected { noteOpened(selected) }
    }

    private mutating func noteOpened(_ ref: FleetRef) {
        guard let record = records[ref] else { return }
        opened[ref] = Opened(completion: record.stamp.map { Int($0) } ?? record.generation, activity: record.activity,
                             failure: record.failure)
    }

    /// Whether a failed last turn of `ref` was seen: the thread was on screen here as it is now, or the host says its
    /// completion was opened on some device, or it was marked seen here. A host relaunched since reports the thread idle,
    /// so this reads the completion, not whether the thread reads Done. A crash or a failed start moves the thread without
    /// completing it, so only the on-screen record speaks for a thread that moved since its completion.
    public func failureSeen(_ ref: FleetRef) -> Bool {
        guard let record = records[ref] else { return false }
        let current = record.stamp.map { Int($0) } ?? record.generation
        if opened[ref] == Opened(completion: current, activity: record.activity, failure: record.failure) { return true }
        return !record.movedSince && (record.hostSeen == true || seen[ref] == current)
    }

    private mutating func followPins(_ hosts: [FleetHost]) {
        let configured = Set(hosts.map(\.id))
        var live: [UUID: Set<AgentID>] = [:]
        var moved: [AgentID: FleetRef] = [:]
        for host in hosts where host.phase.isConnected {
            live[host.id] = Set(host.state.agents.map(\.id))
            for agent in host.state.agents where agent.movedFrom != nil { moved[agent.id] = FleetRef(host: host.id, agent: agent.id) }
        }
        var kept: [FleetRef] = []
        for (index, pin) in pins.enumerated() {
            if !configured.contains(pin.host) || live[pin.host].map({ !$0.contains(pin.agent) }) ?? false {
                droppedPins.append(DroppedPin(ref: pin, index: index))
            } else {
                kept.append(pin)
            }
        }
        for entry in droppedPins {
            let isBack = live[entry.ref.host]?.contains(entry.ref.agent) == true
            guard let now = isBack ? entry.ref : moved[entry.ref.agent] else { continue }
            if !kept.contains(now) { kept.insert(now, at: min(entry.index, kept.count)) }
            droppedPins.removeAll { $0 == entry }
        }
        pins = kept
    }

    /// A host's `stamp` is the completion's generation, the one every device and the host agree on.
    private mutating func observe(_ ref: FleetRef, finished: Bool, activity: Double?, stamp: Double?, hostSeen: Bool?,
                                  failure: String?) {
        let previous = records[ref]
        // ponytail: without a stamp (an older host), observed edges only. A whole run between
        // observations can be missed.
        let completed = finished && previous?.finished != true
        if completed { generation += 1 }
        let observed = completed ? generation : previous?.generation ?? 0
        records[ref] = Record(finished: finished, generation: finished ? stamp.map { Int($0) } ?? observed : observed,
                              completedAt: completed ? activity : previous?.completedAt, stamp: stamp, hostSeen: hostSeen,
                              movedSince: stamp.map { (activity ?? $0) > $0 } ?? false, activity: activity, failure: failure)
    }

    /// The host's completion `generation` names, when it is the host's own: what to tell it was seen.
    private func hostMark(_ ref: FleetRef, _ generation: Int) -> (FleetRef, Double)? {
        guard let record = records[ref], record.hostSeen == false, let stamp = record.stamp, Int(stamp) == generation else { return nil }
        return (ref, stamp)
    }

    /// What `host` was not told: completions seen here that it still calls unseen. Sent again when it reconnects.
    public func unreportedMarks(host: UUID) -> [(FleetRef, Double)] {
        seen.compactMap { ref, generation in ref.host == host ? hostMark(ref, generation) : nil }
    }

    /// The thread on screen changed. Opening another thread marks the one read before seen (the completion it showed);
    /// opening the same one again, or leaving for a page (nil), changes nothing. Returns the completions to tell their
    /// hosts were seen (`RemoteAgentAction.markSeen`), so Done clears on every device.
    @discardableResult
    public mutating func select(_ ref: FleetRef?) -> [(FleetRef, Double)] {
        selected = ref
        if let ref { noteOpened(ref) }
        guard let ref, ref != reading else { return [] }
        var marks: [(FleetRef, Double)] = []
        if let reading, let readingGeneration {
            seen[reading] = readingGeneration
            if let mark = hostMark(reading, readingGeneration) { marks.append(mark) }
        }
        reading = ref
        readingGeneration = records[ref].flatMap { $0.finished ? $0.generation : nil }
        return marks
    }

    /// Mark all seen: these threads' current completions leave Done. A later completion brings one back. Returns the
    /// completions to tell their hosts, as `select` does.
    @discardableResult
    public mutating func markSeen(_ refs: [FleetRef]) -> [(FleetRef, Double)] {
        var marks: [(FleetRef, Double)] = []
        for ref in refs {
            guard let record = records[ref], record.finished else { continue }
            seen[ref] = record.generation
            if let mark = hostMark(ref, record.generation) { marks.append(mark) }
        }
        return marks
    }

    /// The host's word when it has one (an older host's threads: this device's own).
    private func unseenCompletion(_ ref: FleetRef) -> Bool {
        guard let record = records[ref], record.finished, record.hostSeen != true else { return false }
        return seen[ref] != record.generation
    }

    /// The same eligible threads regardless of whether they are shown under Pinned.
    public func supervisionQueues(_ model: FleetModel) -> SupervisionQueues<FleetRef> {
        let groups = groups(model)
        let connected = Set(model.hosts.filter(\.phase.isConnected).map(\.id))
        let pinnedAttention = groups.pinned.compactMap { row -> FleetAttention? in
            if case .attention(let item) = row { return item }
            return nil
        }
        let pinnedDone = groups.pinned.compactMap { row -> FleetThreadRow? in
            guard case .thread(let thread) = row, !thread.offline, thread.status == .done,
                  unseenCompletion(thread.ref) else { return nil }
            return thread
        }
        return SupervisionQueues(
            blocked: (groups.needsYou + pinnedAttention).compactMap {
                guard $0.origin != .project, connected.contains($0.ref.host) else { return nil }
                return .init($0.ref, since: $0.since)
            },
            unseenDone: (groups.done + pinnedDone).map {
                .init($0.ref, since: $0.completedAt ?? $0.lastMoved, changedFiles: $0.checkoutChangedFiles)
            })
    }

    /// Every thread in one group. Automation runs stay with the automations (`FleetModel` never makes them thread rows), a
    /// design is never pinned, and a thread on a host that is offline is never Working or Done. A triggered automation's
    /// run threads (`FleetModel.runOrigins`) fold into its run group unless pinned; `unread` are the runs whose thread
    /// has not been opened, `paused` the automations whose trigger is paused (as their hosts last said).
    public func groups(_ model: FleetModel, unread: Set<FleetRef> = [], paused: Set<AutomationKey> = []) -> FleetSidebarGroups {
        let pinned = Set(pins)
        var groups = FleetSidebarGroups()
        var pinnedRows: [FleetRef: FleetPinnedRow] = [:]
        for item in model.needsYou {
            if item.origin == .thread, pinned.contains(item.ref) {
                if pinnedRows[item.ref] == nil { pinnedRows[item.ref] = .attention(item) }
            } else {
                groups.needsYou.append(item)
            }
        }
        let active = Set(model.running.map(\.ref))
        let running = active.union(model.starting.map(\.ref))
        let asking = Set(model.needsYou.map(\.ref))
        groups.automationRuns = model.automations.filter { row in row.run.map { !asking.contains($0) } ?? false }
        var runRows: [AutomationKey: [FleetThreadRow]] = [:]
        var runOrder: [AutomationKey] = []
        for row in model.recents {
            if row.design == nil, pinned.contains(row.ref) {
                if pinnedRows[row.ref] == nil { pinnedRows[row.ref] = .thread(row) }
            } else if let automation = model.runOrigins[row.ref] {
                let key = AutomationKey(host: row.ref.host, automation: automation)
                if runRows[key] == nil { runOrder.append(key) }
                runRows[key, default: []].append(row)
            } else if running.contains(row.ref) {
                groups.working.append(row)
            } else if row.design == nil, !row.offline, row.status == .done, unseenCompletion(row.ref) {
                groups.done.append(row)
            } else {
                groups.recents.append(row)
            }
        }
        groups.pinned = pins.compactMap { pinnedRows[$0] }
        let waiting = Set(groups.needsYou.compactMap { item in
            model.runOrigins[item.ref].map { AutomationKey(host: item.ref.host, automation: $0) }
        })
        groups.runs = runOrder.map { key in
            let rows = runRows[key] ?? []
            let name = model.automations.first { $0.host == key.host && $0.automationID == key.automation }?.name ?? "Loop"
            return FleetRunGroup(key: key, name: name, hostTag: rows.first?.hostTag, rows: rows,
                                 unread: rows.count { unread.contains($0.ref) },
                                 rollup: waiting.contains(key) ? .waiting : rows.contains { active.contains($0.ref) } ? .running : .quiet,
                                 paused: paused.contains(key), expanded: openRunGroups.contains(key))
        }
        groups.done.sort { a, b in
            let left = records[a.ref], right = records[b.ref]
            let leftTime = left?.completedAt ?? -1, rightTime = right?.completedAt ?? -1
            return leftTime != rightTime ? leftTime > rightTime : (left?.generation ?? 0) > (right?.generation ?? 0)
        }
        return groups
    }
}

/// What a thread's menu offers for a remote host's thread (the Mac's row menu for a connected host, `RemoteRowMenu`): each
/// action only while its host is connected and new enough, and Pin, which is this device's, always for an ordinary thread.
public struct FleetThreadAbilities: Equatable, Sendable {
    public var connected: Bool
    public var worktree: Bool
    public var rename: Bool
    /// Auto Rename: the host names the thread with its Short text model (`RemoteProtocol.agentAutoRenameCapability`).
    public var autoRename: Bool
    public var delete: Bool
    /// Not an automation's run (the next run replaces it) or a design's agent (its design is the row).
    public var pin: Bool
    /// The spaces Move to space lists: the host's visible ones. Empty when moving is not offered (a worktree, a run, an
    /// older or offline host).
    public var moveSpaces: [Space]
    public var review: Bool
    /// Whether the thread's pushes are muted on its host (`Agent.pushMuted`); nil while Mute isn't offered (an
    /// older or offline host).
    public var muted: Bool?
    /// Move to Mac: the host moves its threads to another Mac of its fleet (`RemoteProtocol.fleetMoveViewCapability`). Not offered for a
    /// thread that has moved, an automation's run, a design's agent or a project's thread, which the host refuses.
    public var moveToMac: Bool

    public init(agent: Agent, state: ShepherdState, connected: Bool, capabilities: Set<String>,
                assignmentControlAllowed: Bool = false) {
        let ordinary = state.isSidebarThread(agent)
        let actions = ordinary && connected && capabilities.contains(RemoteProtocol.agentActionsCapability)
        let run = state.automations.contains { $0.agentID == agent.id }
        let readOnlyRemoteLead = agent.orchestrator?.hasActiveRemoteAssignments == true && !assignmentControlAllowed
        self.connected = connected
        worktree = agent.worktreeBranch != nil
        rename = actions && !readOnlyRemoteLead
        autoRename = actions && !readOnlyRemoteLead && capabilities.contains(RemoteProtocol.agentAutoRenameCapability)
        delete = ordinary && !readOnlyRemoteLead && (worktree ? connected && capabilities.contains(RemoteProtocol.worktreeActionsCapability) : actions)
        pin = ordinary && !run
        let moves = actions && !readOnlyRemoteLead && capabilities.contains(RemoteProtocol.moveThreadCapability) && !worktree && !run
        moveSpaces = moves ? state.spaces.filter { !$0.hidden } : []
        review = connected && (capabilities.contains(RemoteProtocol.changesCapability)
            || capabilities.contains(RemoteProtocol.agentInspectionCapability))
        muted = !readOnlyRemoteLead && connected && capabilities.contains(RemoteProtocol.pushMuteCapability) ? agent.pushMuted : nil
        moveToMac = actions && !readOnlyRemoteLead && capabilities.contains(RemoteProtocol.fleetMoveViewCapability) && !run && agent.movedTo == nil
            && !state.isProjectWorker(agent.id) && !state.isProjectCoordinator(agent) && !state.isDesignAgent(agent)
    }
}
