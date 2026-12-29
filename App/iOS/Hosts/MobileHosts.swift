import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One host the phone knows, and its live connection. Views observe the record, the phase, the
/// pushed state and `session`; the transport under them is unobserved.
@MainActor
@Observable
final class MobileHost: Identifiable {
    let id: UUID
    fileprivate(set) var record: RemoteHostRecord
    fileprivate(set) var phase: RemoteHostPhase = .disconnected
    /// Whether the host has answered since the app started, or since it last came back to the front, by connecting or by failing to. Until
    /// it has, what the lists show of it is the state it last said (`HostStateCache`), not a connection that dropped: a thread of it is
    /// waiting, not offline.
    fileprivate(set) var answered = false
    /// `answered`, but never taken back: an open thread says its Mac is away when a try on the way back takes long (`HostLink`).
    fileprivate(set) var answeredSinceLaunch = false
    /// Why the last attempt to connect failed, until one succeeds. Home's notice keeps these words while the next attempt is under way, so
    /// it does not shrink to "Connecting…" and grow back at every retry. From the last launch (`HostFacts.unreachable`) until the first
    /// attempt of this one ends, when a new launch is likely to meet the same failure: the notice is there from the first frame.
    fileprivate(set) var lastFailure: RemoteHostFailure?
    /// Whether this host's agents took images the last time a thread said (`ComposerAttachPlan`); nil until one has. Kept across launches.
    fileprivate(set) var takesImages: Bool?
    /// The host's last pushed state. It stays after a disconnect, so lists show the last known
    /// agents dimmed until the host is back.
    fileprivate(set) var state = ShepherdState()
    /// Renames submitted here that `state` does not show yet: `agent(_:)` and `threadState` present them.
    /// An overlay, so a stale or late snapshot never undoes one and none overwrites the host's state.
    private(set) var pendingRenames = PendingAgentRenames<AgentID>()
    /// Threads the host is writing a name for (`AgentActions.autoRename`).
    var autoRenames: Set<AgentID> = []
    /// Membership-only observers (Files retention) need not scan stores on status pushes.
    private(set) var agentIDs: Set<AgentID> = []
    /// Agents this device is closing: lists leave them out (`threadState`) until the host retires them or refuses.
    private(set) var closingAgents: Set<AgentID> = []
    /// A new value for every connection that finishes its handshake; nil while none is live.
    /// Work tied to one connection (a thread's poll loop) keys on it.
    fileprivate(set) var session: UUID? {
        didSet { modelCatalogID = session }
    }
    /// The catalog can also change during a connection (a sign-in or a harness switch).
    fileprivate(set) var modelCatalogID: UUID?
    /// Retargeting or replacing credentials invalidates Project drafts' cached authority.
    fileprivate(set) var projectBinding = UUID()
    fileprivate(set) var capabilities: Set<String> = []
    /// Orchestrator leads this device has verified assignment-control access for on the current
    /// live session. Starts empty (controls disabled until verified) and clears on disconnect,
    /// reconnect, capability change, or refusal.
    fileprivate(set) var verifiedAssignmentLeads: Set<AgentID> = []
    /// Remote-bearing leads already probed in the current session so state pushes only query newly
    /// remote-bearing leads rather than polling on every status update.
    @ObservationIgnored fileprivate var checkedAssignmentLeads: Set<AgentID> = []
    /// When this device's connection to it last ended (saved apart from the record).
    fileprivate(set) var lastSeen: Date?
    /// The Mac's fleet host id, as its `helloOk` said, kept across launches (`MobileHosts.fleetIDKey`): how the Fleet screen
    /// finds this pairing among the fleet's Macs while the Mac is away. nil until it has said.
    fileprivate(set) var fleetID: UUID?
    /// Which fleet this device learned the Mac from (`FleetFollowPlan.group`), kept across launches (`MobileHosts.fleetGroupKey`); nil for a
    /// Mac the user added themselves.
    fileprivate(set) var fleetGroup: UUID?
    /// The index in `record.routes` of the route the live connection runs on.
    @ObservationIgnored fileprivate(set) var routeIndex: Int?
    /// The route that last connected, tried first; kept across disconnects, not across launches.
    @ObservationIgnored fileprivate var lastRoute: RemoteHostRoute?
    /// Reading the fleet is under way (and, when set, wanted again once it ends).
    @ObservationIgnored fileprivate var following = false
    @ObservationIgnored fileprivate var followAgain = false
    /// Looking at the routes before the one in use.
    @ObservationIgnored fileprivate var recheck: Task<Void, Never>?
    /// Refusals of the token still to be retried: a Mac the fleet just added may not have taken this device in yet.
    @ObservationIgnored fileprivate var tokenGrace = 0

    @ObservationIgnored fileprivate(set) var client: RemoteHostClient? {
        didSet { tunnelSlot.hub = client?.tunnels }
    }
    /// The connection's Browser tunnels, for a page's forwarded ports (`BrowserPagePorts`): filled
    /// with each new client, emptied when it goes, so a connection to a held port with no host resets.
    @ObservationIgnored let tunnelSlot = BrowserTunnelHubSlot()
    @ObservationIgnored fileprivate var attempt = UUID()
    @ObservationIgnored fileprivate var connectTask: Task<Void, Never>?
    @ObservationIgnored fileprivate var retryTask: Task<Void, Never>?
    @ObservationIgnored fileprivate var backoff = RemoteReconnectBackoff()
    @ObservationIgnored fileprivate var stateRevision = 0
    /// The host pushed a change to a design this device watches (`designs.v1`): its files'
    /// revision, its comments' revision, or both. Set by `HostDesignLibraries`, which hands it to
    /// the iPhone's and the iPad's designs alike.
    @ObservationIgnored var onDesignChanged: ((DesignID, UInt64?, UInt64?) -> Void)?
    /// The host's design systems changed (`design.systems.v1`). Set by `HostDesignLibraries`.
    @ObservationIgnored var onDesignSystemsChanged: (() -> Void)?
    init(record: RemoteHostRecord) {
        id = record.id
        self.record = record
    }

    var name: String { record.name }

    /// The client, while connected.
    var connectedClient: RemoteHostClient? { phase == .connected ? client : nil }

    func supports(_ capability: String) -> Bool { capabilities.contains(capability) }

    /// True only after this live session verified `assignmentAccess` for `lead`.
    func canControlAssignments(lead: AgentID) -> Bool {
        connectedClient != nil && supports(RemoteProtocol.assignmentControlCapability) && verifiedAssignmentLeads.contains(lead)
    }

    /// Queries the host for `lead`'s live assignment-control grant on this session. Fails closed
    /// on disconnect, reconnect, error, or missing capability.
    @discardableResult
    func refreshAssignmentAccess(lead: AgentID) async -> Bool {
        guard let session, let client = connectedClient, supports(RemoteProtocol.assignmentControlCapability) else {
            verifiedAssignmentLeads.remove(lead)
            return false
        }
        let allowed = await client.canControlAssignments(lead: lead)
        guard self.session == session, self.connectedClient === client,
              supports(RemoteProtocol.assignmentControlCapability) else {
            verifiedAssignmentLeads.remove(lead)
            return false
        }
        if allowed { verifiedAssignmentLeads.insert(lead) } else { verifiedAssignmentLeads.remove(lead) }
        return allowed
    }

    /// Immediately disables assignment controls locally (e.g., on refusal, disconnect, or capability drop).
    func clearAssignmentAccess(lead: AgentID? = nil) {
        if let lead {
            verifiedAssignmentLeads.remove(lead)
            checkedAssignmentLeads.remove(lead)
        } else {
            if !verifiedAssignmentLeads.isEmpty { verifiedAssignmentLeads.removeAll() }
            checkedAssignmentLeads.removeAll()
        }
    }

    /// The agent as lists and its thread show it: a pending rename's name stands in for the host's.
    func agent(_ id: AgentID) -> Agent? {
        guard var agent = state.agents.first(where: { $0.id == id }) else { return nil }
        agent.name = pendingRenames.presented(id, hostName: agent.name)
        return agent
    }

    /// A rename the person submitted: false when there is no such agent or it already shows `name`;
    /// else true when a request should start now (`beginRename`).
    func submitRename(_ id: AgentID, to name: String) -> Bool {
        guard let current = state.agents.first(where: { $0.id == id })?.name,
              pendingRenames.presented(id, hostName: current) != name else { return false }
        return pendingRenames.submit(id, name: name, hostName: current)
    }

    func beginRename(_ id: AgentID) -> String? { pendingRenames.beginSend(id) }

    /// The request for `sent` ended; says what to do next (`PendingAgentRenames.Completion`).
    func endRename(_ id: AgentID, sent: String, failed: Bool) -> PendingAgentRenames<AgentID>.Completion {
        let completion = pendingRenames.completed(id, sent: sent, failed: failed)
        if completion == .settled { observeRenames() }
        return completion
    }

    private func observeRenames() {
        guard !pendingRenames.isEmpty else { return }
        var next = pendingRenames
        for id in next.keys { next.observe(id, hostName: state.agents.first { $0.id == id }?.name) }
        if next != pendingRenames { pendingRenames = next }
    }

    fileprivate func set(_ phase: RemoteHostPhase) {
        if self.phase != phase { self.phase = phase }
        switch phase {
        case .connected:
            if !answered { answered = true }
            if !answeredSinceLaunch { answeredSinceLaunch = true }
            if lastFailure != nil { lastFailure = nil }
        case .failed(let failure):
            if !answered { answered = true }
            if !answeredSinceLaunch { answeredSinceLaunch = true }
            if lastFailure != failure { lastFailure = failure }
        case .disconnected, .connecting: break
        }
    }

    fileprivate func adopt(_ state: ShepherdState) {
        guard self.state != state else { return }
        self.state = state
        observeRenames()
        let ids = Set(state.agents.map(\.id))
        if agentIDs != ids { agentIDs = ids }
        // The host retired them (or never had them): nothing left to hide.
        if !closingAgents.isEmpty, !closingAgents.isSubset(of: ids) { closingAgents.formIntersection(ids) }
        if !verifiedAssignmentLeads.isEmpty || !checkedAssignmentLeads.isEmpty {
            let leads = Set(state.agents.compactMap { $0.orchestrator == nil ? nil : $0.id })
            if !verifiedAssignmentLeads.isSubset(of: leads) { verifiedAssignmentLeads.formIntersection(leads) }
            checkedAssignmentLeads.formIntersection(leads)
        }
    }

    func setClosing(_ agent: AgentID, _ closing: Bool) {
        if closing { closingAgents.insert(agent) } else { closingAgents.remove(agent) }
    }
}

// Lives beside the host so the portable checks that compile this file without ShepherdUI
// have it too.
extension MobileHost {
    /// The host's state as thread lists read it. Home, the sidebar, Search, New thread and the
    /// widgets all list from this.
    var threadState: ShepherdState {
        var presented = state.hiding(closingAgents)
        guard !pendingRenames.isEmpty else { return presented }
        for index in presented.agents.indices {
            let agent = presented.agents[index]
            presented.agents[index].name = pendingRenames.presented(agent.id, hostName: agent.name)
        }
        return presented
    }
}

/// Every host the phone knows, each with its own `RemoteHostClient`, connected while the app is
/// in the foreground and reconnecting with backoff (1, 2, 4… up to 30 s) when one drops or cannot
/// be reached. A host that refuses the token or speaks another protocol waits for Edit or Retry.
/// Records are saved in preferences (`shepherd.ios.hosts`), tokens through `HostTokens` (the
/// Keychain). The first client's single saved host migrates on first launch, without a token: there is no token shared by every
/// client any more, so it pairs again with a code (and so does a host whose saved token was that one: the Mac says so, `RemoteHostFailure`).
@MainActor
@Observable
final class MobileHosts {
    static let recordsKey = "shepherd.ios.hosts"
    /// How long a route may take to open when another follows it (one a network drops silently gives no answer at all), and when
    /// none does.
    static let routeOpenTimeout: TimeInterval = 4
    static let lastRouteOpenTimeout: TimeInterval = 10
    /// The first client's one host (`{name, host, port}`).
    static let legacyKey = "shepherd.ios.host"
    /// When each host's connection last ended, by id (seconds since 1970): "Last seen" for a host
    /// the phone cannot reach now. Apart from the records, which hold only what the user entered.
    static let lastSeenKey = "shepherd.ios.hosts.lastSeen"
    /// Each host's fleet host id, by id.
    static let fleetIDKey = "shepherd.ios.hosts.fleetID"
    /// Each host's fleet group (`FleetFollowPlan.group`), by id: the Macs this device learned from one fleet, which it keeps in step with it.
    static let fleetGroupKey = "shepherd.ios.hosts.fleetGroup"
    /// The fleet Macs (by their fleet id) the user forgot: they are not added again when the fleet lists them.
    static let fleetIgnoredKey = "shepherd.ios.hosts.fleetIgnored"

    private(set) var hosts: [MobileHost] = []

    /// A pairing link opened from Messages, AirDrop or Files (`shepherd://fleet/join?…`): Add a Mac fills it in, then clears it.
    var incomingPairingLink: String?

    /// What this device tells a Mac of a fleet about itself when it pairs.
    struct DeviceDescription: Equatable {
        var name: String
        var kind: FleetDeviceKind

        static let phone = DeviceDescription(name: "iPhone", kind: .iphone)
    }

    /// The identity this device presents to every Mac it is paired with. Kept in the Keychain.
    struct DeviceIdentity: Codable, Equatable {
        var id: UUID
        var token: String
    }

    /// What the phone tells a host it reads: the client's list, and previews of idle threads
    /// (`nativeThreadPreviewCapability`), so Home reads a thread without starting its pi.
    static let clientCapabilities = RemoteProtocol.clientCapabilities + [RemoteProtocol.nativeThreadPreviewCapability, RemoteProtocol.fleetFollowCapability,
                                                                       RemoteProtocol.harnessAccountsCapability]

    /// Where the phone keeps its preferences: the hosts' records here, and Settings' own
    /// (`SettingsStore`).
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let tokens: HostTokens
    /// Each host's state as it last said it, read as the app starts and written as the host pushes (`HostStateCache`).
    @ObservationIgnored private let stateCache: HostStateCache
    /// Each host's save waiting its turn, and whether it is a short wait (`keep`).
    @ObservationIgnored private var stateSaves: [UUID: (soon: Bool, task: Task<Void, Never>)] = [:]
    /// What was last handed to `stateWriter` for each host: an equal state is not written again.
    @ObservationIgnored private var written: [UUID: (state: ShepherdState, facts: HostFacts)] = [:]
    /// One write after another, so an older one never lands last.
    @ObservationIgnored private let stateWriter = DispatchQueue(label: "com.bailycase.shepherd.host-state", qos: .utility)
    /// Writes handed to `stateWriter` (checks count them).
    @ObservationIgnored private(set) var stateWrites = 0
    @ObservationIgnored private let clientName: String
    @ObservationIgnored private let device: DeviceDescription
    @ObservationIgnored private let makeClient: () -> RemoteHostClient
    /// Asks whether the Mac `host:port` is the one at the other end (its fleet id), without a token.
    @ObservationIgnored private let probe: (String, UInt16) async -> UUID?
    /// The fleet Macs the user forgot, by fleet id.
    @ObservationIgnored private var ignoredFleetIDs: Set<UUID> = []
    /// What each connected host last said its fleet holds (its Macs' fleet ids), by saved id: a Mac that left the fleet says a smaller one.
    @ObservationIgnored private var fleetViews: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private let pause: (Duration) async throws -> Void
    @ObservationIgnored private(set) var foreground = false
    /// Called when a host transitions to `.connected`: PushManager renews, a Browser page takes its ports again.
    @ObservationIgnored var onHostConnected: ((MobileHost) -> Void)?
    /// A connected host said its models may have changed (a sign-in, a harness switched).
    @ObservationIgnored var onModelsChanged: ((MobileHost) -> Void)?
    /// A connected host pushed a new state.
    @ObservationIgnored var onHostStateChanged: ((MobileHost) -> Void)?
    /// A host's connection ended (it dropped, the app went to the background, Retry, Forget).
    @ObservationIgnored var onHostDisconnected: ((MobileHost) -> Void)?
    /// The fleet no longer has a Mac and it was dropped (its record and token are gone): the app clears what it kept for it.
    @ObservationIgnored var onFleetLeft: ((UUID) -> Void)?
    /// The app came to the foreground or left it (`setForeground`).
    @ObservationIgnored var onForegroundChanged: ((Bool) -> Void)?
    /// A thread a host watches for this device moved (`native.revisions.v1`): a hint to read
    /// again, never content. One app-level owner (`ThreadRevisionHints`) sets it.
    @ObservationIgnored var onNativeThreadChanged: ((MobileHost, AgentID) -> Void)?

    init(defaults: UserDefaults = .standard, tokens: HostTokens = .keychain, clientName: String = "Shepherd iOS",
         device: DeviceDescription = .phone, stateCache: HostStateCache = .none,
         makeClient: @escaping () -> RemoteHostClient = { RemoteHostClient() },
         pause: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         probe: @escaping (String, UInt16) async -> UUID? = { await RemoteHostClient.fleetProbe(host: $0, port: $1)?.hostID }) {
        self.probe = probe
        self.defaults = defaults
        self.tokens = tokens
        self.stateCache = stateCache
        self.clientName = clientName
        self.device = device
        self.makeClient = makeClient
        self.pause = pause
        var records = RemoteHostRecord.decodeList(defaults.data(forKey: Self.recordsKey))
        if records.isEmpty, let legacy = RemoteHostRecord.migrating(legacy: defaults.data(forKey: Self.legacyKey), id: UUID()) {
            records = [legacy]
            defaults.set(RemoteHostRecord.encodeList(records), forKey: Self.recordsKey)
        }
        defaults.removeObject(forKey: Self.legacyKey)
        hosts = records.map(MobileHost.init)
        // The lists draw from the first frame with what each host last said; its answer replaces it.
        for host in hosts {
            let kept = stateCache.load(host.id)
            if let kept { host.adopt(kept) }
            let facts = stateCache.facts(host.id)
            if let kept { written[host.id] = (kept, facts) }
            host.lastFailure = facts.unreachable
            host.takesImages = facts.takesImages
        }
        let seen = defaults.dictionary(forKey: Self.lastSeenKey) as? [String: Double] ?? [:]
        for host in hosts { host.lastSeen = seen[host.id.uuidString].map(Date.init(timeIntervalSince1970:)) }
        let fleetIDs = defaults.dictionary(forKey: Self.fleetIDKey) as? [String: String] ?? [:]
        for host in hosts { host.fleetID = fleetIDs[host.id.uuidString].flatMap(UUID.init(uuidString:)) }
        let groups = defaults.dictionary(forKey: Self.fleetGroupKey) as? [String: String] ?? [:]
        for host in hosts { host.fleetGroup = groups[host.id.uuidString].flatMap(UUID.init(uuidString:)) }
        ignoredFleetIDs = Set((defaults.stringArray(forKey: Self.fleetIgnoredKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    // MARK: Reading

    func host(_ id: UUID) -> MobileHost? { hosts.first { $0.id == id } }

    func agent(_ ref: AgentRef) -> Agent? { host(ref.host)?.agent(ref.agent) }

    /// The saved token, for a form editing the host.
    func token(for id: UUID) throws -> String? { try tokens.read(id) }

    // MARK: Pairing

    /// This device's identity: made and saved on first use, then the same for every Mac. `renew` makes a
    /// new one (the old one was revoked).
    func deviceIdentity(renew: Bool = false) throws -> DeviceIdentity {
        if !renew, let saved = try tokens.readDevice(), let identity = try? JSONDecoder().decode(DeviceIdentity.self, from: Data(saved.utf8)) {
            return identity
        }
        let identity = DeviceIdentity(id: UUID(), token: FleetProtocol.makeToken())
        try tokens.saveDevice(String(decoding: try JSONEncoder().encode(identity), as: UTF8.self))
        return identity
    }

    private func introduction(_ identity: DeviceIdentity) -> FleetDeviceIntroduction {
        FleetDeviceIntroduction(deviceID: identity.id, name: device.name, kind: device.kind, tokenHash: FleetProtocol.hash(identity.token))
    }

    /// Pairs with the Mac at `address`:`port` using the code it shows (Add a device), then adds it and every
    /// other Mac of its fleet, each with this device's own token. `expecting` is the Mac's id hash when a QR
    /// named it; `expectingID` is the Mac's id when a pairing link named it; both are checked before the code is sent. Returns the ids of the hosts
    /// added or updated. Nothing but the code is typed.
    @discardableResult
    func pair(address: String, port: UInt16, code: String, expecting: String? = nil, expectingID: UUID? = nil) async throws -> [UUID] {
        var identity = try deviceIdentity()
        func attempt() async throws -> (result: FleetDevicesResult, identity: RemoteHostClient.FleetPeerIdentity) {
            try await RemoteHostClient.fleetPairDevice(host: address, port: port, code: code, device: introduction(identity),
                                                       expecting: expectingID, expectingIDHash: expecting)
        }
        var answered: (result: FleetDevicesResult, identity: RemoteHostClient.FleetPeerIdentity)
        do {
            answered = try await attempt()
        } catch RemoteHostClientError.rejected(FleetProtocol.Code.deviceRevoked, _) {
            // The Mac removed this device's identity: it pairs again as a new one, with the same code.
            identity = try deviceIdentity(renew: true)
            answered = try await attempt()
        }
        var found = [(fleetID: answered.identity.hostID, name: answered.result.name, address: address, port: port)]
        for member in answered.result.members {
            guard let host = member.host else { continue }
            found.append((member.hostID, member.name, host, member.port))
        }
        var ids: [UUID] = []
        for (index, mac) in found.enumerated() {
            ignoredFleetIDs.remove(mac.fleetID)
            if let existing = hosts.first(where: { $0.fleetID == mac.fleetID }) ?? hosts.first(where: { $0.record.address == mac.address && $0.record.port == mac.port }) {
                try tokens.save(identity.token, existing.id)
                existing.fleetID = mac.fleetID
                // The address that just answered goes first. A member's address is only what the answering Mac last used.
                if index == 0 { prefer(address: mac.address, port: mac.port, on: existing) }
                if foreground { retry(existing.id) }
                ids.append(existing.id)
            } else if let entry = try? RemoteHostEntry(name: mac.name, address: mac.address, port: String(mac.port), token: identity.token) {
                let id = try add(entry)
                host(id)?.fleetID = mac.fleetID
                ids.append(id)
            }
        }
        // The Macs one pairing brought are one fleet, which a later read of it keeps them in step with.
        let group = ids.lazy.compactMap { self.host($0)?.fleetGroup }.first ?? UUID()
        for id in ids { host(id)?.fleetGroup = group }
        persistFleetIDs()
        persistFleetGroups()
        defaults.set(ignoredFleetIDs.map(\.uuidString).sorted(), forKey: Self.fleetIgnoredKey)
        return ids
    }

    private func prefer(address: String, port: UInt16, on host: MobileHost) {
        var record = host.record
        let held = record.routes.first { $0.host == address && $0.port == port }
        record.routes.removeAll { $0.host == address && $0.port == port }
        record.routes.insert(held ?? RemoteHostRoute(host: address, port: port), at: 0)
        guard host.record != record else { return }
        host.record = record
        host.lastRoute = nil
        persist()
    }

    // MARK: Editing

    /// Adds a host (its entry must carry a token) and connects to it while in the foreground.
    @discardableResult
    func add(_ entry: RemoteHostEntry) throws -> UUID {
        guard let token = entry.token else { throw RemoteHostEntry.Problem.token }
        let record = RemoteHostRecord(name: entry.name, address: entry.address, port: entry.port)
        try tokens.save(token, record.id)
        let host = MobileHost(record: record)
        hosts.append(host)
        persist()
        connect(host)
        return record.id
    }

    /// Changes a host's name, address or port, and its token when the entry carries one. A new
    /// address, port or token reconnects; a new name alone does not.
    func edit(_ id: UUID, _ entry: RemoteHostEntry) throws {
        guard let host = host(id) else { return }
        if let token = entry.token { try tokens.save(token, id) }
        var record = host.record
        let renamed = record.name != entry.name
        // An emptied name arrives as the address (`RemoteHostEntry`): the fleet names the Mac again.
        if renamed { record.named = entry.name != entry.address }
        record.name = entry.name
        let unnamed = host.record.named && !record.named
        let retargeted = record.address != entry.address || record.port != entry.port
        let moved = retargeted || entry.token != nil
        // An address the user typed is the one way to reach it; the fleet lists the others again when it next reads it.
        if retargeted { record.routes = [RemoteHostRoute(host: entry.address, port: entry.port)] }
        if host.record != record { host.record = record }
        persist()
        if retargeted, host.fleetID != nil {
            // Whatever answers there may not be the Mac it was: its id is learned again at the next connection.
            host.fleetID = nil
            persistFleetIDs()
        }
        if moved {
            host.projectBinding = UUID()
            var state = host.state
            state.projects = []
            state.projectSummaries = nil
            host.adopt(state)
            retry(id)
        } else if unnamed {
            follow(host)
        }
    }

    /// Disconnects, deletes the token, and drops the host with its last known state. A Mac of a fleet that the user forgets is not
    /// added again when the fleet lists it.
    func forget(_ id: UUID) throws {
        if let host = host(id), let fleetID = host.fleetID, host.fleetGroup != nil {
            ignoredFleetIDs.insert(fleetID)
            defaults.set(ignoredFleetIDs.map(\.uuidString).sorted(), forKey: Self.fleetIgnoredKey)
        }
        try drop(id)
    }

    /// How long a save waits for the pushes of the moment to land, and the least time between two saves of pushes after that:
    /// the file is read only at the next launch.
    static let soonSave: Duration = .seconds(2)
    static let pushSave: Duration = .seconds(30)

    /// Writes `host`'s state for the next launch: one write however many pushes arrive before it, off the main thread, reading the
    /// state as it fires. `soon` is for what should not wait out a long turn (a connection, a failure, what the composer needs); it
    /// takes a long wait's place.
    private func keep(_ host: MobileHost, soon: Bool) {
        guard stateCache.directory != nil else { return }
        if let waiting = stateSaves[host.id] {
            guard soon, !waiting.soon else { return }
            waiting.task.cancel()
        }
        let delay = soon ? Self.soonSave : Self.pushSave
        stateSaves[host.id] = (soon, Task { [weak self, weak host] in
            try? await self?.pause(delay)
            // A cancelled wait was replaced or dropped: the slot is no longer its own.
            guard !Task.isCancelled, let self, let host else { return }
            self.stateSaves[host.id] = nil
            self.write(host)
        })
    }

    private func write(_ host: MobileHost) {
        let state = host.state, facts = HostFacts(unreachable: host.lastFailure.flatMap { $0.persists ? $0 : nil }, takesImages: host.takesImages)
        if let last = written[host.id], last.state == state, last.facts == facts { return }
        written[host.id] = (state, facts)
        stateWrites += 1
        let cache = stateCache, id = host.id
        stateWriter.async { cache.save(state, for: id, facts: facts) }
    }

    /// Leaving the front: what was waiting is written now, and iOS is asked to let it land before it suspends the app.
    private func flushSaves() {
        let waiting = stateSaves
        stateSaves = [:]
        for (id, save) in waiting {
            save.task.cancel()
            if let host = host(id) { write(host) }
        }
        #if os(iOS)
        let writer = stateWriter
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving hosts") { @Sendable expired in
            // Held until the queued writes are done; told to stop, there is nothing to undo.
            if !expired { writer.sync {} }
        }
        #endif
    }

    /// A thread of `id` said whether its agent takes images: kept for the next launch's first frame (`ComposerAttachPlan`).
    func noteTakesImages(_ takes: Bool, host id: UUID) {
        guard let host = host(id), host.takesImages != takes else { return }
        host.takesImages = takes
        keep(host, soon: true)
    }

    private func drop(_ id: UUID) throws {
        guard let index = hosts.firstIndex(where: { $0.id == id }) else { return }
        try tokens.remove(id)
        stateSaves.removeValue(forKey: id)?.task.cancel()
        written[id] = nil
        // Behind any write under way, which would otherwise bring the file back.
        let cache = stateCache
        stateWriter.sync { cache.forget(id) }
        let host = hosts.remove(at: index)
        disconnect(host)
        fleetViews[id] = nil
        persist()
        persistLastSeen()
        persistFleetIDs()
        persistFleetGroups()
    }

    private func persistFleetGroups() {
        defaults.set(Dictionary(uniqueKeysWithValues: hosts.compactMap { host in host.fleetGroup.map { (host.id.uuidString, $0.uuidString) } }),
                     forKey: Self.fleetGroupKey)
    }

    private func persistFleetIDs() {
        defaults.set(Dictionary(uniqueKeysWithValues: hosts.compactMap { host in host.fleetID.map { (host.id.uuidString, $0.uuidString) } }),
                     forKey: Self.fleetIDKey)
    }

    private func persist() {
        defaults.set(RemoteHostRecord.encodeList(hosts.map(\.record)), forKey: Self.recordsKey)
    }

    private func persistLastSeen() {
        let seen = Dictionary(uniqueKeysWithValues: hosts.compactMap { host in
            host.lastSeen.map { (host.id.uuidString, $0.timeIntervalSince1970) }
        })
        defaults.set(seen, forKey: Self.lastSeenKey)
    }

    // MARK: The fleet

    /// This device's own token, nil while there is no identity yet or the Keychain can't be read.
    private func deviceToken() -> String? {
        guard let saved = try? tokens.readDevice(), let identity = try? JSONDecoder().decode(DeviceIdentity.self, from: Data(saved.utf8)) else { return nil }
        return identity.token
    }

    /// The fleet id `host` must answer with before its token is sent: a Mac of a fleet is asked who it is first, so a stale route
    /// that now leads to another Mac never gets it. nil for a Mac reached with a token it wasn't given by a fleet.
    func expectedFleetID(_ host: MobileHost, token: String? = nil) -> UUID? {
        guard let fleetID = host.fleetID, let token = token ?? (try? tokens.read(host.id)), token == deviceToken() else { return nil }
        return fleetID
    }

    /// Keeps the saved Macs in step with the fleet the connected host `host` is in (`RemoteProtocol.fleetFollowCapability`): reads its Macs
    /// and their routes, and applies what changed. Runs when a host connects and again when it says the fleet changed; a host that
    /// doesn't offer it, or that this device reaches with a token it wasn't given by a fleet, is left as it is.
    private func follow(_ host: MobileHost) {
        guard host.supports(RemoteProtocol.fleetFollowCapability), host.supports(RemoteProtocol.fleetViewCapability),
              let client = host.connectedClient, let token = deviceToken(), (try? tokens.read(host.id)) == token else { return }
        guard !host.following else {
            host.followAgain = true
            return
        }
        host.following = true
        let attempt = host.attempt
        Task { [weak self, weak host] in
            defer { host?.following = false }
            while let self, let host, host.attempt == attempt {
                host.followAgain = false
                // A Mac with Fleet off, or one that fails this read, changes nothing; the next connection or push reads again.
                if let members = try? await client.fleetRead().snapshot.members, host.attempt == attempt { self.reconcile(from: host, members) }
                guard host.followAgain else { return }
            }
        }
    }

    private func reconcile(from source: MobileHost, _ members: [FleetViewMember]) {
        guard let token = deviceToken() else { return }
        let saved = hosts.map {
            FleetFollowSaved(id: $0.id, fleetID: $0.fleetID, name: $0.record.name, routes: $0.record.routes, group: $0.fleetGroup,
                             ownsToken: (try? tokens.read($0.id)) == token, named: $0.record.named)
        }
        // A Mac that hasn't said yet what its fleet holds might hold the bigger half of a split: it is waited for, not removed.
        let awaiting = Set(hosts.filter { $0 !== source && ($0.phase == .connecting || ($0.phase == .connected && $0.supports(RemoteProtocol.fleetFollowCapability) && fleetViews[$0.id] == nil)) }.map(\.id))
        let view = Set(members.map(\.hostID))
        let heard = source.phase == .connected && fleetViews[source.id] != view
        if source.phase == .connected { fleetViews[source.id] = view }
        defer { if heard { refollow(except: source) } }
        guard let plan = FleetFollow.plan(source: source.id, members: members, saved: saved, ignored: ignoredFleetIDs, views: fleetViews, awaiting: awaiting) else { return }
        for id in plan.remove {
            guard (try? drop(id)) != nil else { continue }
            onFleetLeft?(id)
        }
        for change in plan.update {
            guard let host = host(change.id) else { continue }
            let routed = host.record.routes != change.routes
            var record = host.record
            record.name = change.name
            record.routes = change.routes
            if host.record != record { host.record = record }
            host.fleetGroup = change.group
            // A Mac that couldn't be reached by what was saved is tried by what the fleet says now.
            if routed, foreground, !host.phase.isConnected { retry(host.id) }
        }
        for member in plan.add {
            let record = RemoteHostRecord(name: member.name, routes: FleetFollow.routes(of: member))
            guard (try? tokens.save(token, record.id)) != nil else { continue }
            let host = MobileHost(record: record)
            host.fleetID = member.hostID
            host.fleetGroup = plan.group
            host.tokenGrace = 5
            hosts.append(host)
            connect(host)
        }
        source.fleetGroup = plan.group
        persist()
        persistFleetIDs()
        persistFleetGroups()
    }

    /// What a Mac says of its fleet is what the others are weighed against, so each connected one reads it again when one of them says
    /// something new or can't be reached.
    private func refollow(except host: MobileHost) {
        for other in hosts where other !== host && other.phase == .connected { follow(other) }
    }

    /// The network changed (the app's path monitor says so): a host carried by a later route than its first looks at the earlier ones and
    /// moves to the first that answers as the Mac it should be; a host that is down tries again now rather than at the end of its backoff.
    /// Nothing runs while the app is in the background.
    func networkChanged() {
        guard foreground else { return }
        for host in hosts {
            switch host.phase {
            case .connected:
                recheckEarlierRoutes(host)
            case .failed(let failure) where failure.retries:
                retry(host.id)
            case .failed, .disconnected, .connecting:
                break
            }
        }
    }

    /// A connected host carried by a later route than its first asks the earlier ones, and moves to the first that answers as the
    /// Mac it should be.
    private func recheckEarlierRoutes(_ host: MobileHost) {
        guard let carried = host.routeIndex, carried > 0, host.recheck == nil else { return }
        let attempt = host.attempt, expected = host.fleetID, earlier = host.record.routes[..<carried]
        host.recheck = Task { [weak self, weak host] in
            for route in earlier {
                guard let answered = await self?.probe(route.host, route.port), expected == nil || answered == expected else { continue }
                guard let self, let host, !Task.isCancelled, host.attempt == attempt else { return }
                host.lastRoute = route
                self.retry(host.id)
                return
            }
            host?.recheck = nil
        }
    }

    // MARK: Connections

    /// The app came to the foreground (connect every host) or went to the background (drop
    /// every socket: iOS would suspend them anyway, and the agents keep running on the host).
    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        for host in hosts {
            if active {
                retry(host.id)
            } else {
                // A socket the app drops itself is no outage: on the way back a connected host reads as it does at launch.
                let connected = host.phase == .connected
                disconnect(host)
                if connected { host.answered = false }
            }
        }
        if !active { flushSaves() }
        onForegroundChanged?(active)
    }

    /// Reconnects now, with the backoff reset.
    func retry(_ id: UUID) {
        guard let host = host(id) else { return }
        disconnect(host)
        host.backoff.reset()
        connect(host)
    }

    func retryAll() {
        for host in hosts where !host.phase.isConnected { retry(host.id) }
    }

    /// Drops the host's connection and any pending retry; it stays disconnected until `retry`.
    func disconnect(_ id: UUID) {
        if let host = host(id) { disconnect(host) }
    }

    private func disconnect(_ host: MobileHost) {
        host.attempt = UUID()
        host.connectTask?.cancel()
        host.connectTask = nil
        host.retryTask?.cancel()
        host.retryTask = nil
        host.recheck?.cancel()
        host.recheck = nil
        host.routeIndex = nil
        fleetViews[host.id] = nil
        let client = host.client
        host.client = nil
        client?.disconnect()
        if host.session != nil { host.session = nil }
        host.clearAssignmentAccess()
        // A connection ending (it dropped, or the app went to the background) is when the host
        // was last seen.
        if host.phase == .connected {
            host.lastSeen = Date()
            persistLastSeen()
        }
        host.set(.disconnected)
        onHostDisconnected?(host)
    }

    /// Connects to the first of the host's routes that answers (`RemoteHostRecord.firstRoute`): the one that last did,
    /// then the others in order. A route with others after it gets a shorter time to open.
    private func connect(_ host: MobileHost) {
        guard foreground, hosts.contains(where: { $0 === host }) else { return }
        let token: String
        do {
            guard let saved = try tokens.read(host.id), !saved.isEmpty else {
                host.set(.failed(RemoteHostFailure(kind: .tokenMissing, detail: "no token saved")))
                keep(host, soon: true)
                return
            }
            token = saved
        } catch {
            host.set(.failed(RemoteHostFailure(kind: .tokenUnreadable, detail: error.localizedDescription)))
            return
        }
        let attempt = UUID()
        host.attempt = attempt
        host.set(.connecting)
        let revision = host.stateRevision
        let record = host.record
        let expecting = expectedFleetID(host, token: token)
        // The one that last connected goes first, when it isn't first already.
        let remembered = host.lastRoute.flatMap { last in record.routes.firstIndex { $0.host == last.host && $0.port == last.port } }
            .flatMap { $0 > 0 ? $0 : nil }
        let order = remembered.map { first in [first] + record.routes.indices.filter { $0 != first } } ?? Array(record.routes.indices)
        host.connectTask = Task { [weak self, weak host] in
            do {
                // A newer attempt always cancels this one's task (`disconnect`), which ends the round.
                try await record.firstRoute(order: order) { index, route in
                    guard let self, let host, host.attempt == attempt else { throw CancellationError() }
                    let client = self.makeClient(for: host, attempt: attempt)
                    host.client = client
                    let state: ShepherdState
                    do {
                        state = try await client.connect(host: route.host, port: route.port, token: token, clientName: self.clientName,
                                                         capabilities: Self.clientCapabilities, expectingHostID: expecting,
                                                         connectTimeout: index == order.last ? Self.lastRouteOpenTimeout : Self.routeOpenTimeout)
                    } catch {
                        client.disconnect()
                        throw error
                    }
                    guard !Task.isCancelled, host.attempt == attempt else {
                        client.disconnect()
                        throw CancellationError()
                    }
                    // A push can land before the handshake's own fetch resumes here.
                    if host.stateRevision == revision { host.adopt(state) }
                    self.keep(host, soon: true)
                    if host.capabilities != client.capabilities { host.capabilities = client.capabilities }
                    host.clearAssignmentAccess()
                    host.session = UUID()
                    host.routeIndex = index
                    host.lastRoute = route
                    if let fleetID = client.hostID, host.fleetID != fleetID {
                        host.fleetID = fleetID
                        self.persistFleetIDs()
                    }
                    host.set(.connected)
                    host.backoff.reset()
                    host.tokenGrace = 0
                    self.onHostConnected?(host)
                    self.follow(host)
                    self.refreshAssignmentAccess(on: host)
                    // Reached by memory, not by order: the routes before it may answer again (the phone came home).
                    if index == remembered { self.recheckEarlierRoutes(host) }
                }
            } catch {
                guard let self, let host, !Task.isCancelled else { return }
                self.failed(host, RemoteHostFailure(error), attempt: attempt)
            }
        }
    }

    /// A client for one connection of `host`, with the host's pushes handled for it.
    private func makeClient(for host: MobileHost, attempt: UUID) -> RemoteHostClient {
        let client = makeClient()
        // The client calls back on the main queue.
        client.onStateChanged = { [weak self, weak host] state in
            MainActor.assumeIsolated {
                guard let self, let host, host.attempt == attempt else { return }
                host.stateRevision &+= 1
                host.adopt(state)
                self.keep(host, soon: false)
                if host.phase == .connected {
                    self.refreshAssignmentAccess(on: host, onlyUnchecked: true)
                    self.onHostStateChanged?(host)
                }
            }
        }
        // A host turning an experiment on or off (the Design tool) says so without reconnecting.
        client.onCapabilitiesChanged = { [weak self, weak host] capabilities in
            MainActor.assumeIsolated {
                guard let host, host.attempt == attempt, host.phase == .connected, host.capabilities != capabilities else { return }
                host.capabilities = capabilities
                host.clearAssignmentAccess()
                self?.refreshAssignmentAccess(on: host)
            }
        }
        client.onSettingsChanged = { [weak self, weak host] page in
            MainActor.assumeIsolated {
                guard page == .harnessAccounts, let host, host.attempt == attempt, host.session != nil else { return }
                host.modelCatalogID = UUID()
                self?.onModelsChanged?(host)
            }
        }
        client.onNativeThreadChanged = { [weak self, weak host] agentID in
            MainActor.assumeIsolated {
                guard let self, let host, host.attempt == attempt else { return }
                if host.phase == .connected, host.supports(RemoteProtocol.assignmentControlCapability),
                   host.agent(agentID)?.orchestrator?.hasRemoteAssignments == true {
                    let session = host.session
                    Task { [weak host] in
                        guard let host, host.session == session else { return }
                        _ = await host.refreshAssignmentAccess(lead: agentID)
                    }
                }
                self.onNativeThreadChanged?(host, agentID)
            }
        }
        client.onDesignChanged = { [weak host] design, revision, comments in
            MainActor.assumeIsolated {
                guard let host, host.attempt == attempt else { return }
                host.onDesignChanged?(design, revision, comments)
            }
        }
        client.onDesignSystemsChanged = { [weak host] in
            MainActor.assumeIsolated {
                guard let host, host.attempt == attempt else { return }
                host.onDesignSystemsChanged?()
            }
        }
        client.onFleetViewChanged = { [weak self, weak host] in
            MainActor.assumeIsolated {
                guard let self, let host, host.attempt == attempt, host.phase == .connected else { return }
                self.follow(host)
            }
        }
        client.onDisconnected = { [weak self, weak host] reason in
            MainActor.assumeIsolated {
                guard let self, let host, host.attempt == attempt else { return }
                self.failed(host, RemoteHostFailure(disconnect: reason), attempt: attempt)
            }
        }
        return client
    }

    /// Verifies assignment-control access on `host` for leads with remote work. Controls stay
    /// disabled until verification returns `true` for the current session.
    private func refreshAssignmentAccess(on host: MobileHost, onlyUnchecked: Bool = false) {
        guard host.phase == .connected, host.supports(RemoteProtocol.assignmentControlCapability) else {
            host.clearAssignmentAccess()
            return
        }
        let leads = host.state.agents.compactMap { agent -> AgentID? in
            guard agent.orchestrator?.hasRemoteAssignments == true else { return nil }
            if onlyUnchecked && host.checkedAssignmentLeads.contains(agent.id) { return nil }
            return agent.id
        }
        guard !leads.isEmpty else { return }
        host.checkedAssignmentLeads.formUnion(leads)
        let session = host.session
        Task { [weak host] in
            for lead in leads {
                guard let host, host.session == session else { return }
                _ = await host.refreshAssignmentAccess(lead: lead)
            }
        }
    }

    private func failed(_ host: MobileHost, _ failure: RemoteHostFailure, attempt: UUID) {
        guard host.attempt == attempt else { return }
        let firstFailure = host.backoff.upcoming == host.backoff.initial
        disconnect(host)
        host.set(.failed(failure))
        keep(host, soon: true)
        // Macs that were waiting for this one to say what its fleet holds weigh it as gone.
        if firstFailure { refollow(except: host) }
        // A Mac the fleet just added may not have taken this device in yet: its first refusals are tried again.
        let retried = failure.retries || ((failure.kind == .tokenRefused || failure.kind == .sharedTokenRetired) && host.tokenGrace > 0)
        if !failure.retries && retried { host.tokenGrace -= 1 }
        guard foreground, retried else { return }
        let retryAttempt = host.attempt
        let delay = host.backoff.next()
        let pause = self.pause
        host.retryTask = Task { [weak self, weak host] in
            do { try await pause(delay) } catch { return }
            guard !Task.isCancelled, let self, let host, host.attempt == retryAttempt else { return }
            self.connect(host)
        }
    }
}
