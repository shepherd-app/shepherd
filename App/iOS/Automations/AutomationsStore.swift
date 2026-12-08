import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Every host's automations (automations track): the rows and details the screens draw,
/// derived once per change (`AutomationsModel`) from each host's pushed state and the runs it
/// kept, and the changes sent from here. Views read `model` and `details` and never derive.
///
/// Runs are read only while an Automations screen is on screen (`watch()`): once for every
/// automation on a host that serves them, and again for one whose run starts, ends or changes
/// state, which the host's pushed state says.
@MainActor
@Observable
final class AutomationsStore {
    struct Failure: Equatable, Identifiable {
        let id = UUID()
        let message: String
    }

    private(set) var model = AutomationsModel()
    /// One ordered list for iPad, so a row keeps its identity as its run starts or stops.
    private(set) var liveFirst: [AutomationListRow] = []
    /// Each automation's detail, reused until its own inputs or displayed calendar day change.
    private(set) var details: [AutomationKey: AutomationDetail] = [:]
    /// One line per connected host whose automations are read-only here, saying why.
    private(set) var readOnlyNotes: [String] = []
    /// Switches flipped here, until the host's state agrees or the change fails.
    private(set) var pendingEnabled: [AutomationKey: Bool] = [:]
    /// Automations with a change on its way: their controls wait.
    private(set) var busy: Set<AutomationKey> = []
    /// Hosts whose every trigger is paused (Pause all triggers), as their statuses say.
    private(set) var allPaused: [UUID: Bool] = [:]
    /// The hosts that draw a Pause all triggers switch.
    private(set) var pauseAllHosts: [AutomationsPauseAll.Host] = []
    /// Pause all triggers flipped here, until a status agrees or the change fails.
    private(set) var pendingAllPaused: [UUID: Bool] = [:]
    /// Each host's time zone as its trigger statuses last said: a schedule's times on that host
    /// (Next run, Checked, the editor's preview) are worked out in it, a new automation's too.
    private(set) var hostZones: [UUID: String] = [:]
    /// Under a detail's times, per host, while they are another zone's than this device's.
    private(set) var zoneNotes: [UUID: String] = [:]
    /// Runs whose thread has not been opened, by thread; and the automations whose trigger is
    /// paused (its own, or Pause all): the sidebar's run groups roll them up.
    private(set) var unreadRuns: Set<FleetRef> = []
    private(set) var pausedTriggers: Set<AutomationKey> = []
    /// What the sidebar's automation rows read: each automation's trigger status as its host last said, and how many of its runs
    /// nobody has opened.
    private(set) var triggerStatuses: [AutomationKey: AutomationTriggerStatus] = [:]
    private(set) var unreadRunCounts: [AutomationKey: Int] = [:]
    /// The last change a host refused.
    var failure: Failure?
    /// Hosts whose Settings ▸ Experiments ▸ Loops is on, as their settings last said: their
    /// automations are Loops, Goal loops among them.
    private(set) var loopsOn: Set<UUID> = []
    /// Each Goal loop on a host with Loops on, as its host last sent it.
    private(set) var loops: [AutomationKey: LoopRecord] = [:]
    /// Each host's daily digest of its loops.
    private(set) var digests: [UUID: LoopDigest] = [:]
    /// A Goal loop page the open editor pushes, then clears (a fixture's page; nil otherwise).
    var editorPage: LoopEditorPage?
    /// The automation the iPad shows beside the list; the first one when nil or gone.
    var chosen: AutomationKey? {
        didSet { if let chosen, forgotten.contains(chosen.host) { self.chosen = nil } }
    }
    /// The destructive change a detail asks about, over the control that asked (Stop, or the
    /// ••• menu's Delete).
    var confirming: Confirmation? {
        didSet { if let confirming, forgotten.contains(confirming.key.host) { self.confirming = nil } }
    }

    var selection: AutomationKey? {
        if let chosen, model.row(chosen) != nil { return chosen }
        return model.rows.first?.key
    }

    struct Confirmation: Equatable {
        enum Kind: Equatable { case stop, delete }
        var key: AutomationKey
        var kind: Kind
    }

    @ObservationIgnored private let hosts: MobileHosts
    @ObservationIgnored private let readRuns: (RemoteHostClient, AutomationID) async throws -> [AutomationRun]
    @ObservationIgnored private let readStatus: (RemoteHostClient, AutomationID) async throws -> AutomationTriggerStatus
    @ObservationIgnored private let dates: () -> (now: Date, locale: Locale, zone: TimeZone)
    @ObservationIgnored private let readLoopsOn: (RemoteHostClient) async throws -> Bool
    @ObservationIgnored private let loopRequest: (RemoteHostClient, AutomationID, RemoteAutomationRequest) async throws -> RemoteAutomationResult
    #if DEBUG
    // Counters distinguish cache hits from equality-suppressed publication in portable checks.
    @ObservationIgnored private(set) var inputRevision = 0
    @ObservationIgnored private(set) var detailDerivations: [AutomationKey: Int] = [:]
    #endif
    @ObservationIgnored private var inputs: [AutomationHost] = []
    @ObservationIgnored private var detailInputs: [AutomationKey: DetailInput] = [:]

    private struct DetailInput: Equatable {
        var row: AutomationListRow
        var runs: [AutomationRun]?
        var status: AutomationTriggerStatus?
        var runsProblem: String?
        var day: Date
        var timeZone: TimeZone
        var locale: Locale
    }
    @ObservationIgnored private var runs: [AutomationKey: [AutomationRun]] = [:]
    /// Why a host can't give an automation's runs: its run history file is damaged.
    @ObservationIgnored private var runsProblems: [AutomationKey: String] = [:]
    /// Each triggered automation's trigger, on a host that serves `automationTriggersCapability`.
    @ObservationIgnored private var statuses: [AutomationKey: AutomationTriggerStatus] = [:]
    /// What each automation's run looked like when its runs were last read (its agent and status).
    @ObservationIgnored private var readAt: [AutomationKey: String] = [:]
    @ObservationIgnored private var sessions: [UUID: UUID] = [:]
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var forgotten: Set<UUID> = []
    @ObservationIgnored private var failureHost: UUID?

    private static var stores: [ObjectIdentifier: AutomationsStore] = [:]
    /// What `choose` asked for before a store existed.
    private static var firstChoice: AutomationKey?
    private static var forgottenHosts: Set<UUID> = []

    /// Shows `key` beside the iPad's list, whenever that list appears.
    static func choose(_ key: AutomationKey) {
        guard !forgottenHosts.contains(key.host) else { return }
        firstChoice = key
        for store in stores.values where !store.forgotten.contains(key.host) { store.chosen = key }
    }

    /// The store of the app's hosts: one per `MobileHosts`, made on first use.
    static func of(_ hosts: MobileHosts,
                   readRuns: @escaping (RemoteHostClient, AutomationID) async throws -> [AutomationRun] = { try await $0.automationRuns($1) }) -> AutomationsStore {
        if let store = stores[ObjectIdentifier(hosts)] { return store }
        let store = AutomationsStore(hosts: hosts, readRuns: readRuns)
        stores[ObjectIdentifier(hosts)] = store
        return store
    }

    static func forget(host: UUID, in hosts: MobileHosts) {
        forgottenHosts.insert(host)
        if firstChoice?.host == host { firstChoice = nil }
        guard let store = stores[ObjectIdentifier(hosts)] else { return }
        store.forgotten.insert(host)
        store.inputs.removeAll { $0.id == host }
        store.runs = store.runs.filter { $0.key.host != host }
        store.readAt = store.readAt.filter { $0.key.host != host }
        store.statuses = store.statuses.filter { $0.key.host != host }
        store.loopsOn.remove(host)
        store.loops = store.loops.filter { $0.key.host != host }
        store.digests[host] = nil
        store.hostZones[host] = nil
        store.allPaused[host] = nil
        store.pendingAllPaused[host] = nil
        store.sessions[host] = nil
        store.pendingEnabled = store.pendingEnabled.filter { $0.key.host != host }
        store.busy = store.busy.filter { $0.host != host }
        if store.chosen?.host == host { store.chosen = nil }
        if store.confirming?.key.host == host { store.confirming = nil }
        if store.failureHost == host { store.failure = nil; store.failureHost = nil }
        store.derive()
    }

    init(hosts: MobileHosts, readRuns: @escaping (RemoteHostClient, AutomationID) async throws -> [AutomationRun],
         readStatus: @escaping (RemoteHostClient, AutomationID) async throws -> AutomationTriggerStatus = { try await $0.automationStatus($1) },
         dates: @escaping () -> (now: Date, locale: Locale, zone: TimeZone) = { (Date(), .current, .current) },
         readLoopsOn: @escaping (RemoteHostClient) async throws -> Bool = { try await $0.hostSettings(.fetch).loopsEnabled },
         loopRequest: @escaping (RemoteHostClient, AutomationID, RemoteAutomationRequest) async throws -> RemoteAutomationResult = {
             try await $0.automation($1, request: $2)
         }) {
        self.hosts = hosts
        self.readRuns = readRuns
        self.readStatus = readStatus
        self.dates = dates
        self.readLoopsOn = readLoopsOn
        self.loopRequest = loopRequest
        chosen = Self.firstChoice
        forgotten = Self.forgottenHosts
        track()
    }

    /// The switch as drawn: a change sent from here shows at once.
    func isOn(_ row: AutomationListRow) -> Bool {
        pendingEnabled[row.key] ?? row.enabled
    }

    /// Pause all triggers as drawn on `host`.
    func isAllPaused(_ host: UUID) -> Bool {
        pendingAllPaused[host] ?? allPaused[host] ?? false
    }

    /// The zone `host`'s schedules run in: its own when a status said, else this device's.
    func zone(_ host: UUID) -> AutomationHostZone {
        AutomationHostZone(identifier: hostZones[host], device: dates().zone)
    }

    /// Whether `host` takes triggers from here (the editor's trigger sections, the inbox).
    func supportsTriggers(_ host: UUID) -> Bool {
        hosts.host(host)?.supports(RemoteProtocol.automationTriggersCapability) == true
    }

    /// Hosts a new automation can be saved on: connected, and serving automations.
    var editableHosts: [MobileHost] {
        hosts.hosts.filter { $0.phase.isConnected && $0.supports(RemoteProtocol.automationsCapability) }
    }

    // MARK: Inputs

    private func track() {
        #if DEBUG
        defer { inputRevision += 1 }
        #endif
        let (next, connections) = withObservationTracking {
            (hosts.hosts.filter { !forgotten.contains($0.id) }.map { host in
                AutomationHost(id: host.id, name: host.name, connected: host.phase.isConnected,
                               manageable: host.supports(RemoteProtocol.automationsCapability), state: host.state,
                               triggers: host.supports(RemoteProtocol.automationTriggersCapability))
            }, Dictionary(hosts.hosts.compactMap { host in host.session.map { (host.id, $0) } }, uniquingKeysWith: { a, _ in a }))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        let reconnected = connections != sessions
        if reconnected {
            // A new connection reads every run again, even if its presentation is unchanged, and
            // whether its Loops are on; its loops' changes reach here as the host pushes them.
            sessions = connections
            readAt = [:]
            listenForLoops()
            Task { await refreshLoopsOn() }
        }
        guard !next.elementsEqual(inputs, by: { $0.hasSameAutomationInputs(as: $1) }) else {
            if reconnected, watchers > 0 { Task { await refreshRuns() } }
            return
        }
        inputs = next
        let live = Set(next.flatMap { host in host.state.automations.map { AutomationKey(host: host.id, automation: $0.id) } })
        runs = runs.filter { live.contains($0.key) }
        runsProblems = runsProblems.filter { live.contains($0.key) }
        statuses = statuses.filter { live.contains($0.key) }
        for (key, enabled) in pendingEnabled where Self.automation(key, in: next)?.enabled == enabled || !live.contains(key) {
            pendingEnabled[key] = nil
        }
        derive()
        if watchers > 0 { Task { await refreshRuns() } }
    }

    private func derive() {
        let next = AutomationsModel(hosts: inputs, runs: runs, statuses: statuses)
        let (now, locale, deviceZone) = dates()
        var nextDetails: [AutomationKey: AutomationDetail] = [:]
        var nextDetailInputs: [AutomationKey: DetailInput] = [:]
        for row in next.rows {
            let hostZone = zone(row.key.host)
            let input = DetailInput(row: row, runs: runs[row.key], status: statuses[row.key],
                                    runsProblem: runsProblems[row.key], day: hostZone.calendar.startOfDay(for: now), timeZone: hostZone.timeZone, locale: locale)
            nextDetailInputs[row.key] = input
            if detailInputs[row.key] == input {
                nextDetails[row.key] = details[row.key]
            } else {
                #if DEBUG
                detailDerivations[row.key, default: 0] += 1
                #endif
                var detail = AutomationsModel.detail(row: row, runs: input.runs, status: input.status, now: now,
                                                     timeZone: input.timeZone, locale: input.locale)
                detail.runsProblem = input.runsProblem
                nextDetails[row.key] = detail
            }
        }
        detailInputs = nextDetailInputs
        var zoneLines: [UUID: String] = [:]
        for host in inputs {
            zoneLines[host.id] = zone(host.id).note(hostName: host.name, device: deviceZone, locale: locale)
        }
        if zoneLines != zoneNotes { zoneNotes = zoneLines }
        var unread = Set<FleetRef>()
        var counts: [AutomationKey: Int] = [:]
        for (key, list) in runs {
            for run in list where run.unread {
                if let agent = run.agentID { unread.insert(FleetRef(host: key.host, agent: agent)) }
                counts[key, default: 0] += 1
            }
        }
        if unread != unreadRuns { unreadRuns = unread }
        if counts != unreadRunCounts { unreadRunCounts = counts }
        if statuses != triggerStatuses { triggerStatuses = statuses }
        let paused = Set(statuses.filter { $0.value.allPaused || $0.value.state == .paused }.keys)
        if paused != pausedTriggers { pausedTriggers = paused }
        var hostsPaused: [UUID: Bool] = [:]
        for (key, status) in statuses { hostsPaused[key.host] = status.allPaused }
        for (host, value) in pendingAllPaused where hostsPaused[host] == value { pendingAllPaused[host] = nil }
        if hostsPaused != allPaused { allPaused = hostsPaused }
        let pauseHosts = AutomationsPauseAll.hosts(next.rows)
        if pauseHosts != pauseAllHosts { pauseAllHosts = pauseHosts }
        var seen = Set<String>()
        let notes = next.rows.compactMap { row -> String? in
            guard !row.offline, let reason = row.abilities.readOnlyReason, seen.insert(reason).inserted else { return nil }
            return reason
        }
        if next != model {
            model = next
            let ordered = next.live + next.quiet
            if ordered != liveFirst { liveFirst = ordered }
        }
        if nextDetails != details { details = nextDetails }
        if notes != readOnlyNotes { readOnlyNotes = notes }
    }

    private static func automation(_ key: AutomationKey, in hosts: [AutomationHost]) -> Automation? {
        hosts.first { $0.id == key.host }?.state.automations.first { $0.id == key.automation }
    }

    /// What decides whether an automation's runs need reading again: its agent and that agent's
    /// status, and a triggered one's run threads and theirs.
    private static func signature(_ key: AutomationKey, in hosts: [AutomationHost]) -> String {
        guard let host = hosts.first(where: { $0.id == key.host }),
              let automation = host.state.automations.first(where: { $0.id == key.automation }) else { return "" }
        let threads = host.state.agents.filter { $0.automationOrigin?.automationID == key.automation }
            .map { "\($0.id.rawValue):\($0.status.rawValue)" }.joined(separator: ",")
        guard let agentID = automation.agentID else { return "none|" + threads }
        let status = host.state.agents.first { $0.id == agentID }?.status.rawValue ?? "gone"
        return "\(agentID.rawValue):\(status)|" + threads
    }

    // MARK: Runs

    /// Keeps the runs fresh while the calling view is on screen: run it from the view's `.task`.
    func watch() async {
        watchers += 1
        // Off-screen details may have crossed midnight or a locale/time-zone change.
        derive()
        await refreshRuns()
        await refreshStatuses()
        await refreshLoopsOn()
        await loadLoops()
        // Pending events and checks change on the host without a state push: read the triggers
        // again while a screen shows them, never off screen.
        while !Task.isCancelled {
            // Wake at a host's midnight too: Today/Yesterday must age even on a quiet host.
            let now = dates().now
            let midnight = inputs.compactMap { host -> Date? in
                zone(host.id).calendar.dateInterval(of: .day, for: now)?.end
            }.min()
            let interval = midnight.map { min(Self.statusInterval, .seconds($0.timeIntervalSince(now))) } ?? Self.statusInterval
            try? await Task.sleep(for: interval)
            if !Task.isCancelled {
                // Date labels do not wait for the host's status requests to finish.
                derive()
                await refreshStatuses()
                // Loops turned on or off on the Mac reach here too.
                await refreshLoopsOn()
            }
        }
        watchers -= 1
    }

    /// Reads the runs of every automation whose run moved since they were last read.
    func refreshRuns() async {
        var changed = false
        var movedLoops: [AutomationKey] = []
        defer { if !movedLoops.isEmpty { Task { for key in movedLoops { await loadLoop(key) } } } }
        for host in hosts.hosts where !forgotten.contains(host.id) {
            guard let client = host.connectedClient, host.supports(RemoteProtocol.automationsCapability) else { continue }
            for automation in host.state.automations {
                guard !forgotten.contains(host.id) else { break }
                let key = AutomationKey(host: host.id, automation: automation.id)
                let signature = Self.signature(key, in: inputs)
                guard readAt[key] != signature else { continue }
                readAt[key] = signature
                // A step thread started or settled: the cycle moved.
                if automation.loop != nil, servesLoops(host.id) { movedLoops.append(key) }
                let read: [AutomationRun]
                do {
                    read = try await readRuns(client, automation.id)
                } catch {
                    // Read again next time, so a repaired file clears the notice.
                    readAt[key] = nil
                    if case RemoteHostClientError.rejected(RemoteAutomationRequest.runHistoryDamagedCode, let message) = error,
                       runsProblems[key] != message {
                        runsProblems[key] = message
                        changed = true
                    }
                    continue
                }
                guard !forgotten.contains(host.id) else { break }
                if runsProblems[key] != nil {
                    runsProblems[key] = nil
                    changed = true
                }
                if runs[key] != read {
                    runs[key] = read
                    changed = true
                }
            }
        }
        if changed { derive() }
    }

    static let statusInterval: Duration = .seconds(30)

    /// Reads every triggered automation's trigger on the hosts that serve them.
    func refreshStatuses() async {
        var next = statuses
        for host in hosts.hosts where !forgotten.contains(host.id) {
            guard let client = host.connectedClient, host.supports(RemoteProtocol.automationTriggersCapability) else { continue }
            for automation in host.state.automations where automation.isTriggered {
                let key = AutomationKey(host: host.id, automation: automation.id)
                if let status = try? await readStatus(client, automation.id) { next[key] = status }
            }
        }
        next = next.filter { !forgotten.contains($0.key.host) }
        var zones = hostZones
        for (key, status) in next { if let zone = status.timeZone { zones[key.host] = zone } }
        if next != statuses { statuses = next }
        if zones != hostZones { hostZones = zones }
        // Even unchanged statuses can cross a day boundary or device locale/time-zone change.
        // Per-detail input equality keeps the ordinary poll free of run formatting.
        derive()
    }

    /// Pull to refresh: the runs and the triggers.
    func refresh() async {
        await refreshRuns()
        await refreshStatuses()
        await refreshLoopsOn()
        await loadLoops()
    }

    // MARK: Changes

    func setEnabled(_ key: AutomationKey, _ on: Bool) {
        guard !forgotten.contains(key.host) else { return }
        pendingEnabled[key] = on
        send(key, .setEnabled(enabled: on)) { [weak self] ok in
            if ok { self?.reread(key) } else { self?.pendingEnabled[key] = nil }
        }
    }

    func run(_ key: AutomationKey) { send(key, .run) { [weak self] ok in if ok { self?.reread(key) } } }

    func pause(_ key: AutomationKey) { send(key, .pause) { [weak self] ok in if ok { self?.reread(key) } } }

    func resume(_ key: AutomationKey) { send(key, .resume) { [weak self] ok in if ok { self?.reread(key) } } }

    /// Starts a pending event's run now, past the caps.
    func runEvent(_ key: AutomationKey, eventID: String) {
        send(key, .runEvent(eventID: eventID)) { [weak self] ok in if ok { self?.reread(key) } }
    }

    func dismissEvent(_ key: AutomationKey, eventID: String) {
        send(key, .dismissEvent(eventID: eventID)) { [weak self] ok in if ok { self?.reread(key) } }
    }

    /// Clears a run's unread dot when its thread is opened from here. Quiet: a dot that stays is
    /// no reason for a banner.
    func markRead(_ key: AutomationKey, runID: UUID) {
        guard !forgotten.contains(key.host), supportsTriggers(key.host), let client = hosts.host(key.host)?.connectedClient else { return }
        if var list = runs[key], let index = list.firstIndex(where: { $0.id == runID }), list[index].unread {
            list[index].unread = false
            runs[key] = list
            derive()
        }
        Task { try? await client.automation(key.automation, request: .markRead(runID: runID)) }
    }

    /// A run's thread opened from the sidebar: its unread dot clears as from the detail.
    func markRead(thread: FleetRef) {
        for (key, list) in runs where key.host == thread.host {
            if let run = list.first(where: { $0.agentID == thread.agent && $0.unread }) { return markRead(key, runID: run.id) }
        }
    }

    /// Pause all triggers on `host` (the request names any of its automations).
    func setAllPaused(host: UUID, _ paused: Bool) {
        guard let key = model.rows.first(where: { $0.key.host == host && $0.triggered })?.key else { return }
        pendingAllPaused[host] = paused
        send(key, .setAllPaused(paused: paused)) { [weak self] ok in
            if ok { Task { await self?.refreshStatuses() } } else { self?.pendingAllPaused[host] = nil }
        }
    }

    /// After a change: the automation's runs and every trigger, read again.
    private func reread(_ key: AutomationKey) {
        readAt[key] = nil
        Task {
            await refreshRuns()
            await refreshStatuses()
        }
    }

    func stop(_ key: AutomationKey) { send(key, .stop) }

    /// `deleted` runs once the host has removed it.
    func delete(_ key: AutomationKey, deleted: @escaping () -> Void = {}) {
        send(key, .delete) { ok in if ok { deleted() } }
    }

    /// Saves a new automation (`key` names the id this client minted) or an edited one. Throws
    /// the host's reason when it refuses.
    func save(_ key: AutomationKey, draft: RemoteAutomationDraft, creating: Bool) async throws {
        guard !forgotten.contains(key.host), let client = hosts.host(key.host)?.connectedClient else { throw RemoteHostClientError.disconnected }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            try await client.automation(key.automation, request: creating ? .create(draft: draft) : .update(draft: draft))
        } catch RemoteHostClientError.rejected(let code, _) where creating && code == "conflict" {
            // The host already has this id, which only this form minted: an earlier save whose
            // answer never came back landed.
        }
        guard !forgotten.contains(key.host) else { throw CancellationError() }
        if draft.settings != nil { reread(key) }
    }

    // MARK: Loops

    /// How many cycles and journal entries a loop's screens read.
    static let loopCycleLimit = 20
    static let loopJournalLimit = 200

    /// Loops show (the tab, the list's Goals and Runs, the sidebar's words): a connected host has
    /// Settings ▸ Experiments ▸ Loops on. Off everywhere, every screen is Automations.
    var loopsShown: Bool {
        hosts.hosts.contains { loopsOn.contains($0.id) && $0.phase.isConnected && !forgotten.contains($0.id) }
    }

    /// `host` serves Goal loops here: it has the experiment on and takes `loops.v1`. A host without
    /// it gets Run loops only: no Goal, no built-ins.
    func servesLoops(_ host: UUID) -> Bool {
        loopsOn.contains(host) && hosts.host(host)?.supports(RemoteProtocol.loopsCapability) == true
    }

    /// The automation as its host saved it.
    func saved(_ key: AutomationKey) -> Automation? {
        hosts.host(key.host)?.state.automations.first { $0.id == key.automation }
    }

    /// A Goal loop, while its host has Loops on (off, it is an automation like any other).
    func isGoalLoop(_ key: AutomationKey) -> Bool {
        servesLoops(key.host) && saved(key)?.loop != nil
    }

    /// Each Goal loop's newest cycle, for the sidebar's words and a waiting Pick in Needs you.
    var loopCycles: [AutomationKey: LoopCycle] {
        loops.compactMapValues(\.latest).filter { isGoalLoop($0.key) }
    }

    /// Settings ▸ Experiments ▸ Loops switched here: shown at once, before the host is read again.
    func setLoopsOn(_ host: UUID, _ on: Bool) {
        guard !forgotten.contains(host) else { return }
        if on { loopsOn.insert(host) } else { loopsOn.remove(host) }
        if on { Task { await loadLoops() } }
    }

    /// Reads whether each connected host has Loops on. A host that can't say keeps what it said.
    func refreshLoopsOn() async {
        var next = loopsOn
        for host in hosts.hosts where !forgotten.contains(host.id) {
            guard let client = host.connectedClient, host.supports(RemoteProtocol.loopsExperimentCapability) else {
                if !host.phase.isConnected || !host.supports(RemoteProtocol.loopsExperimentCapability) { next.remove(host.id) }
                continue
            }
            if let on = try? await readLoopsOn(client) {
                if on { next.insert(host.id) } else { next.remove(host.id) }
            }
        }
        next = next.filter { !forgotten.contains($0) }
        if next != loopsOn {
            let turnedOn = !next.subtracting(loopsOn).isEmpty
            loopsOn = next
            loops = loops.filter { servesLoops($0.key.host) }
            if turnedOn { await loadLoops() }
        }
    }

    /// Each host's loop pushes (`automationsChanged` naming a loop) read that loop again.
    private func listenForLoops() {
        for host in hosts.hosts where !forgotten.contains(host.id) {
            let id = host.id
            host.connectedClient?.onAutomationsChanged = { [weak self] automationID, _ in
                guard let automationID else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.servesLoops(id) else { return }
                    await self.loadLoop(AutomationKey(host: id, automation: automationID))
                }
            }
        }
    }

    /// Reads every Goal loop on the hosts with Loops on, and each host's digest. Gone loops drop.
    func loadLoops() async {
        var keys: [AutomationKey] = []
        for host in hosts.hosts where servesLoops(host.id) && host.phase.isConnected {
            keys += host.state.automations.filter { $0.loop != nil }.map { AutomationKey(host: host.id, automation: $0.id) }
        }
        for key in keys { await loadLoop(key) }
        let live = Set(keys)
        let kept = loops.filter { live.contains($0.key) || !(hosts.host($0.key.host)?.phase.isConnected ?? false) }
        if kept != loops { loops = kept }
        for host in hosts.hosts where servesLoops(host.id) {
            guard let key = keys.first(where: { $0.host == host.id }), let client = host.connectedClient else { continue }
            if case .digest(let digest)? = try? await loopRequest(client, key.automation, .digest(day: nil)), digests[host.id] != digest {
                digests[host.id] = digest
            }
        }
    }

    /// Reads one loop's cycles, readings and journal (as many entries as were shown, so an entry
    /// pinned or deleted further down changes too). A host that can't answer keeps what was read
    /// before and says why.
    func loadLoop(_ key: AutomationKey) async {
        guard isGoalLoop(key), let client = hosts.host(key.host)?.connectedClient else { return }
        var record = loops[key] ?? LoopRecord()
        do {
            if case .cycles(let cycles) = try await loopRequest(client, key.automation, .cycles(limit: Self.loopCycleLimit)) {
                record.cycles = cycles.sorted { $0.number < $1.number }
            }
            if case .readings(let readings) = try await loopRequest(client, key.automation, .readings(since: nil)) {
                record.readings = readings
            }
            let shown = max(Self.loopJournalLimit, record.journal.count)
            var entries: [LoopJournalEntry] = []
            var page = LoopJournalPage(entries: [], hasMore: true)
            while page.hasMore, entries.count < shown {
                let last = entries.last
                guard case .journal(let next) = try await loopRequest(client, key.automation, .journal(
                    before: last?.at, limit: Self.loopJournalLimit, kind: nil, beforeID: last?.id)) else { break }
                page = next
                entries += next.entries
                if next.entries.isEmpty { break }
            }
            record.journal = entries
            record.journalHasMore = page.hasMore
            record.problem = page.problem
        } catch {
            record.problem = Self.loopProblem(error)
        }
        guard !forgotten.contains(key.host), isGoalLoop(key) else { return }
        if loops[key] != record { loops[key] = record }
    }

    /// The journal's next page, from the last entry shown: its time and its id, so entries
    /// written in the same instant are never skipped.
    func loadOlderJournal(_ key: AutomationKey) async {
        guard var record = loops[key], record.journalHasMore, let last = record.journal.last,
              let client = hosts.host(key.host)?.connectedClient else { return }
        do {
            guard case .journal(let page) = try await loopRequest(client, key.automation, .journal(
                before: last.at, limit: Self.loopJournalLimit, kind: nil, beforeID: last.id)) else { return }
            let known = Set(record.journal.map(\.id))
            record.journal += page.entries.filter { !known.contains($0.id) }
            record.journalHasMore = page.hasMore && !page.entries.isEmpty
        } catch {
            record.problem = Self.loopProblem(error)
        }
        guard !forgotten.contains(key.host) else { return }
        if loops[key] != record { loops[key] = record }
    }

    /// Answers a waiting Pick with an option or your own words, fenced by the cycle's revision.
    /// Throws what to say: a cycle that moved on (`stale_revision`, `not_picking`, `cycle_over`,
    /// `no_such_option`) is read again and the words say so; others are the host's words.
    func pick(_ key: AutomationKey, cycle: LoopCycle, optionID: String?, text: String?) async throws {
        try await loopControl(key, .pick(cycleID: cycle.id, revision: cycle.revision, optionID: optionID, text: text))
    }

    /// Sends one cycle control or journal edit, then reads the loop again. Throws the words to show.
    func loopControl(_ key: AutomationKey, _ request: RemoteAutomationRequest) async throws {
        guard !forgotten.contains(key.host), let client = hosts.host(key.host)?.connectedClient else {
            throw LoopControlFailure(message: "The host is offline.", moved: false)
        }
        busy.insert(key)
        defer {
            busy.remove(key)
            Task { await loadLoop(key) }
        }
        do {
            _ = try await loopRequest(client, key.automation, request)
        } catch RemoteHostClientError.rejected(let code, _) where Self.movedCodes.contains(code) {
            throw LoopControlFailure(message: "The cycle moved on while you looked. It shows where it stands now.", moved: true)
        } catch {
            throw LoopControlFailure(message: AutomationsModel.failureText(request, error), moved: false)
        }
    }

    /// A control from a screen (Retry step, Stop cycle, a journal edit, Read now): a refusal shows
    /// as the list's or detail's failure banner.
    func sendLoopControl(_ key: AutomationKey, _ request: RemoteAutomationRequest) {
        Task {
            do { try await loopControl(key, request) } catch {
                failureHost = key.host
                self.failure = Failure(message: (error as? LoopControlFailure)?.message ?? String(describing: error))
            }
        }
    }

    /// The refusals that mean the cycle moved on before the control arrived.
    static let movedCodes: Set<String> = [RemoteAutomationRequest.staleRevisionCode, RemoteAutomationRequest.notPickingCode,
                                          "cycle_over", "no_such_option", "not_exploring", "nothing_to_retry"]

    /// What a loop request's failure says. A damaged file's message names the file and the fix.
    static func loopProblem(_ error: Error) -> String {
        if case RemoteHostClientError.rejected(_, let message) = error { return message }
        return String(describing: error)
    }

    private func send(_ key: AutomationKey, _ request: RemoteAutomationRequest, done: ((Bool) -> Void)? = nil) {
        guard !forgotten.contains(key.host), !busy.contains(key) else { return }
        guard let client = hosts.host(key.host)?.connectedClient else {
            failureHost = key.host
            failure = Failure(message: "The host is offline.")
            done?(false)
            return
        }
        busy.insert(key)
        Task {
            defer { busy.remove(key) }
            do {
                try await client.automation(key.automation, request: request)
                guard !forgotten.contains(key.host) else { return }
                done?(true)
            } catch {
                guard !forgotten.contains(key.host) else { return }
                failureHost = key.host
                failure = Failure(message: AutomationsModel.failureText(request, error))
                done?(false)
            }
        }
    }
}

/// A Goal loop as this device last read it from its host.
struct LoopRecord: Equatable {
    /// Its newest cycles, oldest first.
    var cycles: [LoopCycle] = []
    /// Its metric's readings, oldest first.
    var readings: [LoopReading] = []
    /// Its journal's newest entries, newest first: a page, and the older pages read since.
    var journal: [LoopJournalEntry] = []
    /// Older entries are on the host than `journal` holds.
    var journalHasMore = false
    /// Why part of it couldn't be read: the host's damaged-file message, or skipped journal lines.
    var problem: String?

    var latest: LoopCycle? { cycles.last }
}

/// A cycle control the host refused, in words to show. `moved`: the cycle moved on, and was read again.
struct LoopControlFailure: Error, Equatable {
    let message: String
    let moved: Bool
}
