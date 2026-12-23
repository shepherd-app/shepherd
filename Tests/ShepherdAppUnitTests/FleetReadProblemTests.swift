import ShepherdRemote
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
}
