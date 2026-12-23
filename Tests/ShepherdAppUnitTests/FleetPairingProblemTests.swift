import Foundation
import ShepherdRemote
import Testing
@testable import ShepherdApp

/// A pairing code that can't be opened says why in its sheet, not only on the page behind it.
@MainActor
struct FleetPairingProblemTests {
    @Test func aCodeThatCannotBeOpenedSaysWhyInItsSheet() async {
        let model = FleetSettingsModel()
        model.host = { throw RemoteHostClientError.disconnected }
        model.joinEnd = .closed
        await model.startJoin()
        #expect(model.joinProblem != nil && model.joinEnd == nil && model.join == nil)
        await model.startDeviceCode()
        #expect(model.deviceCodeProblem != nil && model.deviceCode == nil)

        model.host = { nil }
        await model.startJoin()
        await model.startDeviceCode()
        #expect(model.joinProblem != nil && model.deviceCodeProblem != nil)
    }

    @Test func withNoHostToAskWhatTheSheetShowsStays() async {
        let model = FleetSettingsModel()
        let code = FleetSettingsModel.Join(code: "482913", expiresAt: Date(timeIntervalSince1970: 0))
        model.join = code
        model.deviceCodeEnd = .closed
        await model.startJoin()
        await model.startDeviceCode()
        #expect(model.join == code && model.joinProblem == nil)
        #expect(model.deviceCodeEnd == .closed && model.deviceCodeProblem == nil)
    }
}
