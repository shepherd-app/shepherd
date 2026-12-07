import Testing

/// Every FleetPairAnywherePreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FleetPairAnywherePreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case addAMacWithNothingFoundNearbyOffersTheOtherWays
        case addAMacWithALinkOpened
        case addAMacFoundOverSSHAwaitingItsCode
        case addAMacWhenSSHFailsAndWhenALinkCannotBeUsed
        case joinAFleetOffersALinkAndTheRoutes
        case addADeviceOffersALinkToo
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .addAMacWithNothingFoundNearbyOffersTheOtherWays: try await addAMacWithNothingFoundNearbyOffersTheOtherWays()
        case .addAMacWithALinkOpened: try await addAMacWithALinkOpened()
        case .addAMacFoundOverSSHAwaitingItsCode: try await addAMacFoundOverSSHAwaitingItsCode()
        case .addAMacWhenSSHFailsAndWhenALinkCannotBeUsed: try await addAMacWhenSSHFailsAndWhenALinkCannotBeUsed()
        case .joinAFleetOffersALinkAndTheRoutes: try await joinAFleetOffersALinkAndTheRoutes()
        case .addADeviceOffersALinkToo: try await addADeviceOffersALinkToo()
        }
    }
}
