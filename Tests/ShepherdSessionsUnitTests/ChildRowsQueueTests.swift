import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// Subagent rows queued for a remote client leave room for the largest reply behind them.
@Suite("Child rows queue")
struct ChildRowsQueueTests {
    @Test func rowsLeaveRoomForOneWholeReply() {
        let frame = NDJSON.maxPayloadBytes + 1
        #expect(SessionServer.childRowsFit(5_000, behind: 0))
        #expect(SessionServer.childRowsFit(frame - 3, behind: 1))
        #expect(!SessionServer.childRowsFit(frame - 2, behind: 1))
        #expect(!SessionServer.childRowsFit(5_000, behind: frame - 5_000))
    }
}
