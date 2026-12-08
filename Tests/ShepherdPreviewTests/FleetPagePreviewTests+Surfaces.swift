import Testing

/// Every FleetPagePreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FleetPagePreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case howEachMacIsReached
        case fleetPageSignals
        case fleetPage
        case fleetPageStates
        case aLoneMacInvitesTheOthers
        case manyMacsAndAMacAsleep
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .howEachMacIsReached: try await howEachMacIsReached()
        case .fleetPageSignals: try await fleetPageSignals()
        case .fleetPage: try await fleetPage()
        case .fleetPageStates: try await fleetPageStates()
        case .aLoneMacInvitesTheOthers: try await aLoneMacInvitesTheOthers()
        case .manyMacsAndAMacAsleep: try await manyMacsAndAMacAsleep()
        }
    }
}
