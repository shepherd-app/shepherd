import Foundation
@testable import ShepherdApp
import ShepherdSessions
import ShepherdTestSupport

extension LocalClientTests {
    @MainActor
    static func app(socket: String, host: ScratchServer, settings: AppSettings? = nil, hooks: HooksModel? = nil) async throws
        -> (ShepherdViewModel, RemoteHostStore, SessionServer, RemoteHostStore.Connection, URL, ScratchDefaults) {
        try await app(socket: socket, token: "", host: host, settings: settings, hooks: hooks)
    }

    @MainActor
    static func close(_ hosts: RemoteHostStore, _ clientDir: URL) {
        for connection in hosts.allConnections { hosts.removeHost(id: connection.id) }
        try? FileManager.default.removeItem(at: clientDir)
    }
}
