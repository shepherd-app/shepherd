import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol

// Fleet on the iPhone and the iPad: a client reads the Macs, their load and readiness from one Mac that
// serves `fleet.view.v1`, and chooses where work is sent through that Mac's host settings. It holds no
// part of the fleet's store (`FleetAccess.device`). The page is `FleetPagePresentation`, the one the Mac's
// app draws, derived once per change here and never in a view's body.

/// What a client reads the fleet through: its `RemoteHostClient`, or a stand-in in tests. A host that
/// serves `fleet.view.v1` answers `fleetRead` with the cut down view (`FleetSnapshot.clientView`).
public protocol FleetViewClient: SettingsClient {
    func fleetRead() async throws -> FleetResult
    /// Tells the host the Fleet page is on screen (true) or isn't (false): it samples while it is. Answers the view too.
    func fleetWatching(_ on: Bool) async throws -> FleetResult
    /// Asks the host to update Shepherd on a Mac of its fleet, or to stop that (`fleet.update.view.v1`). Answers with the view, which carries the job.
    func fleetUpdate(_ hostID: UUID, _ command: FleetUpdateCommand) async throws -> FleetResult
    /// Asks the host about Shepherd updates on itself (`host.update.v1`).
    func hostUpdate(_ request: RemoteHostUpdateRequest) async throws -> HostUpdateStatus
}

extension RemoteHostClient: FleetViewClient {
    public func fleetWatching(_ on: Bool) async throws -> FleetResult {
        try await fleetAction(.watching(on))
    }

    public func fleetUpdate(_ hostID: UUID, _ command: FleetUpdateCommand) async throws -> FleetResult {
        guard capabilities.contains(RemoteProtocol.fleetUpdateViewCapability) else {
            throw RemoteHostClientError.rejected(code: "unsupported", message: "This Mac can't update another Mac. Update Shepherd on it there.")
        }
        return try await fleetAction(.update(hostID: hostID, command))
    }
}

@MainActor
@Observable
public final class ClientFleet {
    public enum Phase: Equatable, Sendable {
        /// Nothing read yet.
        case idle
        case loaded
        /// The Mac the page reads from refuses: an older Shepherd with Fleet off.
        case off
        /// The last read failed; the page keeps what it had.
        case failed(String)
    }

    public struct UpdateCheck: Equatable, Sendable {
        public enum Phase: Equatable, Sendable {
            case idle
            case checking(macCount: Int)
            case upToDate(version: String?, macCount: Int)
            case available(version: String, macID: UUID, macName: String, offerID: UUID?, macCount: Int)
            case failed(reason: String)
        }

        public var phase: Phase
        public var checkedAt: Date?
        public var installing: Bool

        public init(phase: Phase = .idle, checkedAt: Date? = nil, installing: Bool = false) {
            self.phase = phase
            self.checkedAt = checkedAt
            self.installing = installing
        }
    }

    public private(set) var page = FleetPage.empty
    public private(set) var phase = Phase.idle
    /// The Mac the page is read from, by name.
    public private(set) var sourceName: String?
    /// Why an update the person asked for couldn't be asked of the Mac, in words.
    public private(set) var updateProblem: String?
    /// Manual "Check for updates" state on the Fleet page (FleetUpdatesStates).
    public private(set) var updateCheck = UpdateCheck()
    /// Wait between `.status` polls while a host is checking its feed; tests replace this with `{}`.
    @ObservationIgnored public var updatePoll: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(500)) }
    @ObservationIgnored public var updatePollAttempts = 30

    /// Whether each host shares its settings with other Macs: its fleet has any. No entry until it has said.
    public private(set) var sharing: [UUID: Bool] = [:]

    /// The weights are host settings: shared with the rest of Settings, so one read serves both.
    public let hostSettings: ClientHostSettings
    @ObservationIgnored public var now: () -> Date = Date.init
    @ObservationIgnored private var snapshot = FleetSnapshot()
    @ObservationIgnored private var snapshotAt = Date()
    @ObservationIgnored private var sourceID: UUID?
    @ObservationIgnored private var reads = 0
    /// How often the weights are read again with the snapshot: they rarely change, and each read is a whole settings page.
    static let settingsEvery = 6

    public init(hostSettings: ClientHostSettings) {
        self.hostSettings = hostSettings
    }

    /// The hosts a page can be read from: connected, and serving the view.
    public static func sources(_ hosts: [SettingsHost]) -> [SettingsHost] {
        hosts.filter { $0.serves(RemoteProtocol.fleetViewCapability) && $0.client is any FleetViewClient }
    }

    /// Some connected Mac serves the fleet: the Fleet entries show.
    public static func isAvailable(_ hosts: [SettingsHost]) -> Bool { !sources(hosts).isEmpty }

    private func source(in hosts: [SettingsHost]) -> SettingsHost? {
        let all = Self.sources(hosts)
        return all.first { $0.id == sourceID } ?? all.first
    }

    /// Reads the fleet again from the Mac in use, and the weights now and then. `watching`: the Fleet page is on
    /// screen, so the same request that reads it asks the Mac to sample (and does so again after a reconnect). A read
    /// that fails keeps the page and moves on to the next Mac that serves the view.
    public func refresh(_ hosts: [SettingsHost], watching: Bool = false) async {
        guard let host = source(in: hosts), let client = host.client as? any FleetViewClient else {
            // No Mac to ask: the entries hide; what was drawn stays until one is back.
            sourceID = nil
            return
        }
        sourceID = host.id
        let held = reads
        reads += 1
        do {
            let read = try await (watching ? client.fleetWatching(true) : client.fleetRead()).snapshot
            if held % Self.settingsEvery == 0 || hostSettings.settings(of: host) == nil { await hostSettings.refresh(host) }
            guard sourceID == host.id else { return }
            sourceName = host.name
            snapshot = read
            snapshotAt = now()
            phase = read.enabled ? .loaded : .off
            recompute(host)
        } catch {
            guard sourceID == host.id else { return }
            if case RemoteHostClientError.rejected(let code, _) = error, code == FleetProtocol.Code.off {
                phase = .off
                page = .empty
                return
            }
            phase = .failed(settingsProblem(error))
            let all = Self.sources(hosts)
            if let index = all.firstIndex(where: { $0.id == host.id }), all.count > 1 { sourceID = all[(index + 1) % all.count].id }
        }
    }

    /// Derives the page again: a weight changed, or time passed (a sample the host stopped refreshing goes stale on screen).
    public func recompute(_ hosts: [SettingsHost]) {
        guard let host = source(in: hosts) else { return }
        recompute(host)
    }

    private func recompute(_ host: SettingsHost) {
        guard phase == .loaded || phase == .off else { return }
        let weights = hostSettings.settings(of: host)?.fleetWeights ?? [:]
        let next = FleetPagePresentation.make(snapshot: snapshot, weight: { weights[FleetSendWeight.settingKey(hostID: $0)] ?? .normal },
                                              snapshotAge: max(0, now().timeIntervalSince(snapshotAt)), viewer: .client)
        if next != page { page = next }
    }

    /// Asks `host` whether it is in a fleet with another Mac. Serving the view only says it could be. One that can't be read keeps
    /// what it last said.
    public func readSharing(_ host: SettingsHost) async {
        guard host.isConnected else { return }
        guard host.serves(RemoteProtocol.fleetViewCapability), let client = host.client as? any FleetViewClient else {
            sharing[host.id] = false
            return
        }
        guard let read = try? await client.fleetRead().snapshot else { return }
        sharing[host.id] = read.enabled && !read.peers.isEmpty
    }

    /// The Fleet page left the screen: the Mac stops sampling for it (when nothing else asks). Best effort; a
    /// connection that closes ends it on the host either way.
    public func stopWatching(_ hosts: [SettingsHost]) async {
        guard let client = source(in: hosts)?.client as? any FleetViewClient else { return }
        _ = try? await client.fleetWatching(false)
    }

    /// Send work here: shows `choice` for the Mac `hostID` at once and writes it to the Mac in use as its own host setting,
    /// which it then syncs to the rest. A Mac that refuses it puts the old one back.
    @discardableResult
    public func choose(_ choice: FleetSendWeight, for hostID: UUID, _ hosts: [SettingsHost]) -> Task<Void, Never>? {
        guard let host = source(in: hosts) else { return nil }
        guard let sent = hostSettings.post(.fleetWeight(hostID: hostID, weight: choice), on: host) else { return nil }
        recompute(host)
        return Task { [weak self] in
            await sent.value
            self?.recompute(host)
        }
    }

    /// Why the last weight change, or the last update, was refused, in words.
    public var problem: String? { hostSettings.problem ?? updateProblem }

    public func dismissProblem() {
        hostSettings.dismissProblem()
        updateProblem = nil
    }

    /// The Mac this page is read from can be asked to update Shepherd on a Mac of its fleet (`fleet.update.view.v1`): an older Mac shows no Update.
    public func canUpdate(_ hosts: [SettingsHost]) -> Bool {
        source(in: hosts)?.serves(RemoteProtocol.fleetUpdateViewCapability) == true
    }

    /// Connected hosts that support remote update checks (`host.update.v1`).
    public static func updateTargets(_ hosts: [SettingsHost]) -> [SettingsHost] {
        hosts.filter { $0.isConnected && $0.serves(RemoteProtocol.hostUpdateCapability) && $0.client is any FleetViewClient }
    }

    /// At least one connected Mac can be asked to check for Shepherd updates.
    public func canCheckUpdates(_ hosts: [SettingsHost]) -> Bool {
        !Self.updateTargets(hosts).isEmpty
    }

    /// Ask every connected Mac that supports `host.update.v1` to check its Sparkle feed, and fold the answers into `updateCheck`.
    public func checkForUpdates(_ hosts: [SettingsHost]) async {
        if case .checking = updateCheck.phase { return }
        let targets = Self.updateTargets(hosts)
        guard !targets.isEmpty else {
            updateCheck = UpdateCheck(phase: .failed(reason: "No connected Mac supports update checks."), checkedAt: now())
            return
        }
        updateCheck = UpdateCheck(phase: .checking(macCount: targets.count), checkedAt: updateCheck.checkedAt)

        var available: [(host: SettingsHost, status: HostUpdateStatus)] = []
        var upToDate: [(host: SettingsHost, status: HostUpdateStatus)] = []
        var failures: [(host: SettingsHost, reason: String)] = []

        for host in targets {
            guard let client = host.client as? any FleetViewClient else { continue }
            switch await checkOneHost(host, client: client) {
            case .available(let status): available.append((host, status))
            case .upToDate(let status): upToDate.append((host, status))
            case .failed(let reason): failures.append((host, reason))
            }
        }

        if let first = available.first {
            let offered = (first.status.offeredVersion?.isEmpty == false ? first.status.offeredVersion : nil) ?? first.status.version
            updateCheck = UpdateCheck(
                phase: .available(version: offered, macID: first.host.id, macName: first.host.name, offerID: first.status.offerID, macCount: available.count),
                checkedAt: now()
            )
        } else if let first = failures.first {
            updateCheck = UpdateCheck(phase: .failed(reason: first.reason), checkedAt: now())
        } else {
            let version = upToDate.compactMap { $0.status.version.isEmpty ? nil : $0.status.version }.first
            updateCheck = UpdateCheck(phase: .upToDate(version: version, macCount: upToDate.count), checkedAt: now())
        }
    }

    /// Start installing the update `checkForUpdates` found. Uses fleet update when supported so the host tracks the job;
    /// otherwise asks the Mac directly through `host.update.v1`.
    public func installAvailableUpdate(_ hosts: [SettingsHost]) async {
        guard case .available(_, let macID, let macName, let offerID, _) = updateCheck.phase, !updateCheck.installing else { return }
        updateCheck.installing = true
        defer { updateCheck.installing = false }

        if canUpdate(hosts) {
            await update(macID, .start(when: .idle), hosts)
            if let problem = updateProblem {
                updateCheck.phase = .failed(reason: problem)
            } else {
                updateCheck = UpdateCheck(phase: .idle, checkedAt: now())
            }
            return
        }

        guard let host = hosts.first(where: { $0.id == macID }),
              let client = host.client as? any FleetViewClient,
              let offerID else {
            updateCheck.phase = .failed(reason: "\(macName) isn't connected.")
            return
        }
        do {
            let request: RemoteHostUpdateRequest = host.serves(RemoteProtocol.fleetUpdateCapability)
                ? .installWhenIdle(offerID: offerID, authorized: true)
                : .install(offerID: offerID, authorized: true)
            let status = try await client.hostUpdate(request)
            if let error = status.error, !error.isEmpty {
                updateCheck.phase = .failed(reason: error)
            } else if status.phase == .failed {
                updateCheck.phase = .failed(reason: "\(macName) couldn't start the update.")
            } else {
                updateCheck = UpdateCheck(phase: .idle, checkedAt: now())
            }
        } catch {
            updateCheck.phase = .failed(reason: settingsProblem(error))
        }
    }

    private enum HostCheckOutcome {
        case available(HostUpdateStatus)
        case upToDate(HostUpdateStatus)
        case failed(String)
    }

    private func checkOneHost(_ host: SettingsHost, client: any FleetViewClient) async -> HostCheckOutcome {
        do {
            var status = try await client.hostUpdate(.check)
            var remaining = updatePollAttempts
            while status.phase == .checking && remaining > 0 {
                remaining -= 1
                await updatePoll()
                status = try await client.hostUpdate(.status)
            }
            switch status.phase {
            case .available:
                return .available(status)
            case .upToDate, .idle:
                return .upToDate(status)
            case .downloading, .installing:
                return .available(status)
            case .checking:
                return .failed("\(host.name) didn't respond")
            case .unsupported:
                return .failed(status.error ?? "\(host.name) can't check for updates.")
            case .failed:
                return .failed(status.error ?? "\(host.name) couldn't check for updates.")
            }
        } catch {
            return .failed("\(host.name) didn't respond")
        }
    }

    /// Update Shepherd on the Mac `hostID`, or stop that: an action on that Mac, like starting a thread there, asked through the Mac this page is
    /// read from, which carries it out and keeps the job (the page reads it from the snapshot). Shows what the host answers at once.
    public func update(_ hostID: UUID, _ command: FleetUpdateCommand, _ hosts: [SettingsHost]) async {
        guard let host = source(in: hosts), let client = host.client as? any FleetViewClient else { return }
        do {
            let read = try await client.fleetUpdate(hostID, command).snapshot
            updateProblem = nil
            guard sourceID == host.id else { return }
            snapshot = read
            snapshotAt = now()
            recompute(host)
        } catch {
            updateProblem = settingsProblem(error)
        }
    }
}
