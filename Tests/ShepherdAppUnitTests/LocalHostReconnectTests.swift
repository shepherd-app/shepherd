import Foundation
import Testing
@testable import ShepherdApp

/// How soon the app tries This Mac's host again once it is gone: a host restarts in seconds, and a try is a local connect.
@Suite("Local host reconnect")
@MainActor
struct LocalHostReconnectTests {
    /// The waits a run of failed tries sees, from the store's own backoff (1 s doubling to 30 s).
    private func waits(local: Bool, tries: Int) -> [Duration] {
        var backoff = Duration.seconds(1)
        var result: [Duration] = []
        for _ in 0..<tries {
            result.append(RemoteHostStore.reconnectDelay(isLocalHost: local, backoff: backoff))
            backoff = min(.seconds(30), backoff * 2)
        }
        return result
    }

    @Test func thisMacsHostIsTriedAgainWithinHalfASecondHoweverLongItIsGone() {
        let delays = waits(local: true, tries: 40)
        #expect(delays.first == .milliseconds(250))
        #expect(delays.allSatisfy { $0 <= .milliseconds(500) }, "it used to wait up to 2 s between tries, so an app could land 2 s after the socket opened")
        #expect(delays.prefix(2) == [.milliseconds(250), .milliseconds(500)])
    }

    @Test func anotherMacBacksOffAsBefore() {
        #expect(waits(local: false, tries: 7) == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)])
    }
}
