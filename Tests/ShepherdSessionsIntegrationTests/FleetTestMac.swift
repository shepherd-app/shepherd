import Foundation
import Testing
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// What the suites' scratch Macs share. Each suite's `Mac` configures its host and starts it in its own order.
protocol FleetTestMac: AnyObject, Sendable {
    var host: ScratchServer { get }
    /// The remote listener's port: what another Mac reaches.
    var port: UInt16 { get }
    var name: String { get }
    /// The Mac's own app, on its local socket.
    var local: RemoteHostClient { get }
}

extension FleetTestMac {
    var server: SessionServer { host.server }
    var peersFile: URL { host.dir.appendingPathComponent("fleet/peers.json") }

    func stop(keepFiles: Bool = false) {
        local.disconnect()
        host.stop(keepFiles: keepFiles)
    }

    func read() async throws -> FleetSnapshot { try await local.fleetRead().snapshot }

    func hostID() async throws -> UUID { try #require(try await read().hostID) }

    /// Enters the code `other`'s Join screen shows.
    @discardableResult
    func pair(with other: Self) async throws -> FleetPeerStatus {
        let code = try #require(try await other.local.fleetAction(.startJoin).join).code
        return try #require(try await local.fleetAction(.pair(host: "127.0.0.1", port: other.port, code: code)).paired)
    }

    /// A client authenticated as the Mac `other` is, with the token `other` presents to this one.
    func connectAsPeer(_ other: Self) async throws -> RemoteHostClient {
        let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: other.peersFile)) as? [String: Any])
        let peers = try #require(file["peers"] as? [[String: Any]])
        let token = try #require(peers.first { $0["name"] as? String == name }?["myToken"] as? String)
        let client = RemoteHostClient()
        _ = try await client.connect(host: "127.0.0.1", port: port, token: token, clientName: other.name, capabilities: [],
                                     expectingHostID: nil, fetchesState: false)
        return client
    }
}

/// Opens a scratch Mac's remote listener, on a port that stays free for a restart (0 picks one), and its local socket.
func openFleetListeners(_ host: ScratchServer, port: UInt16) async throws -> (port: UInt16, token: String, socket: String) {
    let server = host.server
    let tokenURL = host.dir.appendingPathComponent("remote-token")
    let socket = host.dir.appendingPathComponent("h.sock").path
    let port = try await RestartablePort.listen(port) { try server.startRemoteListener(port: $0, tokenURL: tokenURL) }
    let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    try server.startLocalListener(path: socket, tokenURL: tokenURL)
    return (port, token, socket)
}
