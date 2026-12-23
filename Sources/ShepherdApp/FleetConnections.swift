import Foundation
import ShepherdProtocol
import ShepherdRemote

/// A Mac connects to another only by joining its fleet. This app holds one connection to each Mac its host has paired, to draw their
/// threads (`RemoteHostStore`), and none to any other. The host makes this app a device of the fleet (`FleetAction.enrollApp`), so one
/// token of its own works on every Mac and none uses the shared one. The connection's id is the Mac's fleet id, the same one Projects
/// and dispatches name it by; a connection held from before keeps the id and binding it had.
@MainActor
final class FleetConnections {
    private let hosts: RemoteHostStore
    private let fleet: FleetSettingsModel
    /// How long a Mac that didn't take the token yet waits before the next try.
    var retryDelay: Duration = .seconds(10)
    var deviceName = Host.current().localizedName ?? "Mac"

    private var syncing = false
    private var again = false
    private var retry: Task<Void, Never>?

    init(hosts: RemoteHostStore, fleet: FleetSettingsModel) {
        self.hosts = hosts
        self.fleet = fleet
        hosts.onFleetTokenRefused = { [weak self] in
            guard let self else { return }
            self.snapshotChanged(self.fleet.snapshot)
        }
    }

    /// The host's fleet changed: the connections follow it, one pass at a time.
    func snapshotChanged(_ snapshot: FleetSnapshot) {
        guard snapshot.enabled else { return }
        guard !syncing else { again = true; return }
        syncing = true
        Task {
            repeat {
                again = false
                await sync(fleet.snapshot)
            } while again
            syncing = false
        }
    }

    /// The token the host enrolled this app with. The host makes a new device on every `enrollApp`, so the app enrolls again only
    /// when it has none saved or its device was revoked: a Mac it can't reach yet is retried on the same token, not a new device each try.
    private func appToken() async -> String? {
        if let saved = hosts.appEnrollment, let device = saved.deviceID,
           fleet.snapshot.devices?.devices.contains(where: { $0.deviceID == device }) ?? true {
            return saved.token
        }
        guard let enrolled = await fleet.enrollApp(name: deviceName) else { return nil }
        if enrolled.deviceID != nil { hosts.appEnrollment = enrolled }
        return enrolled.token
    }

    /// Whether the Mac takes `token` at one of `routes`, asked who it is first.
    private func answers(_ routes: [RemoteHostRoute], token: String, hostID: UUID) async -> Bool {
        for route in routes {
            let probe = RemoteHostClient()
            defer { probe.disconnect() }
            if (try? await probe.connect(host: route.host, port: route.port, token: token, clientName: deviceName, capabilities: [],
                                         expectingHostID: hostID, fetchesState: false, connectTimeout: 4)) != nil { return true }
        }
        return false
    }

    /// Adds a connection for each Mac of the fleet that has none, follows the addresses and name of those that have one, and removes
    /// those whose Mac left the fleet. A Mac that doesn't answer with the token yet (it hasn't taken the device in) is tried again.
    func sync(_ snapshot: FleetSnapshot) async {
        guard snapshot.enabled else { return }
        func connection(of peer: FleetPeerStatus) -> RemoteHostStore.Connection? {
            hosts.pairedConnections.first { $0.id == peer.hostID || $0.fleetID == peer.hostID }
                ?? hosts.pairedConnections.first { $0.config.host == peer.host && $0.config.port == peer.port }
        }
        var members = hosts.fleetMembers
        for held in hosts.pairedConnections where members.contains(held.id) && !snapshot.peers.contains(where: { connection(of: $0) === held }) {
            hosts.removeHost(id: held.id)
            members.remove(held.id)
        }
        defer { if members != hosts.fleetMembers { hosts.fleetMembers = members } }
        var owed = false
        var token = hosts.pairedConnections.first { $0.config.ownToken && !$0.tokenRefused }?.config.token
        for peer in snapshot.peers where peer.kind == .mac {
            guard let host = peer.host, let port = peer.port else { continue }
            let held = connection(of: peer)
            // A connection the fleet didn't make is not the fleet's to follow.
            if let held, !held.config.fleetManaged { continue }
            if let held { members.insert(held.id) }
            // Every other way the host knows to reach it: the address it is on now may be one only that host can use.
            let routes = (snapshot.members.first { $0.hostID == peer.hostID }.map(FleetFollow.routes(of:)) ?? [])
                .filter { $0.host != host || $0.port != port }
            // A token the Mac refused (its device was revoked) is replaced as a missing one is; following it would never connect.
            if let held, held.config.ownToken, !held.tokenRefused {
                hosts.follow(id: held.id, name: peer.name, host: host, port: port, routes: routes, fleetHostID: peer.hostID)
                continue
            }
            if token == nil { token = await appToken() }
            guard let token else { owed = true; continue }
            guard await answers([RemoteHostRoute(host: host, port: port)] + routes, token: token, hostID: peer.hostID) else {
                owed = true
                continue
            }
            if let held {
                // A Mac reached with the shared token moves to the app's own, so it can stop accepting the shared one.
                hosts.follow(id: held.id, name: peer.name, host: host, port: port, routes: routes, fleetHostID: peer.hostID)
                hosts.useOwnToken(id: held.id, token: token)
            } else if connection(of: peer) == nil {
                hosts.addHost(id: peer.hostID, name: peer.name, host: host, port: port, token: token, ownToken: true, fleetManaged: true,
                              routes: routes, fleetHostID: peer.hostID)
                members.insert(peer.hostID)
            }
        }
        retry?.cancel()
        retry = nil
        if owed {
            retry = Task { [weak self] in
                try? await Task.sleep(for: self?.retryDelay ?? .seconds(10))
                guard !Task.isCancelled, let self else { return }
                self.snapshotChanged(self.fleet.snapshot)
            }
        }
    }
}
