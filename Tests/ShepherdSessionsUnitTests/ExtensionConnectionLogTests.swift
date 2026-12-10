import Foundation
import Testing
@testable import ShepherdSessions

/// The host log is 256 KiB and rotates: a one-shot extension connection (connect, one line, close)
/// must not spend two lines of it. Only a connection that lived a while is logged when it goes.
@Suite("Extension connection logging")
struct ExtensionConnectionLogTests {
    @Test func aFreshConnectionIsQuietAndAnOldOneIsLogged() {
        let fresh = SessionServer.ExtensionConnection(fd: -1)
        #expect(!fresh.shouldLogDisconnect)

        let borderline = SessionServer.ExtensionConnection(fd: -1)
        borderline.connectedAt = .now - SessionServer.ExtensionConnection.disconnectLogThreshold + .seconds(1)
        #expect(!borderline.shouldLogDisconnect)

        let aged = SessionServer.ExtensionConnection(fd: -1)
        aged.connectedAt = .now - SessionServer.ExtensionConnection.disconnectLogThreshold - .seconds(1)
        #expect(aged.shouldLogDisconnect)
    }
}
