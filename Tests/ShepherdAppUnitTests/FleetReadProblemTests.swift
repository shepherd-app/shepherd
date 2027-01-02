import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import Testing
@testable import ShepherdApp

/// Why the fleet couldn't be read is kept apart from why an action failed: a read only forgets its own.
@MainActor
struct FleetReadProblemTests {
    @Test func aReadThatFailsBeforeAnythingIsShownSaysWhyAsTheReadsOwn() async {
        let model = FleetSettingsModel()
        model.host = { throw RemoteHostClientError.disconnected }
        await model.refresh()
        #expect(model.readProblem != nil && model.problem == nil)
        #expect(model.shownProblem == model.readProblem)
    }

    @Test func localClaudeActionReplacesInSyncUntilResolved() {
        let model = FleetSettingsModel()
        let peer = FleetSyncStatus.Peer(hostID: UUID(), name: "Peer", state: .inSync)
        func show(_ notice: String?) {
            let status = FleetSyncStatus(peers: [peer], notice: notice)
            model.apply(FleetResult(snapshot: FleetSnapshot(enabled: true, sync: status)))
        }
        for action in [FleetClaudeIssue.signIn, .signOut, .conflict, .unavailable, .legacy] {
            show(action.rawValue)
            #expect(model.syncLine == nil && model.shownProblem == action.rawValue)
            model.problem = "Pairing failed"
            #expect(model.shownProblem == "Pairing failed")
            model.problem = nil
            #expect(model.shownProblem == action.rawValue)
        }
        show("Replaced settings")
        #expect(model.shownProblem == nil && model.syncLine?.tone == .inSync)
        #expect(model.syncLine?.notice == "Replaced settings")
    }
}
