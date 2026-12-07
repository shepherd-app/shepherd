import Testing

/// Every FleetDispatchPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FleetDispatchPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case checkoutNoticesOnTheResultCard
        case theDispatchedThreadOnlineAndOffline
        case everyStateCard
        case settingsDispatchSection
        case fleetPagePlacementCard
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .checkoutNoticesOnTheResultCard: try await checkoutNoticesOnTheResultCard()
        case .theDispatchedThreadOnlineAndOffline: try await theDispatchedThreadOnlineAndOffline()
        case .everyStateCard: try await everyStateCard()
        case .settingsDispatchSection: try await settingsDispatchSection()
        case .fleetPagePlacementCard: try await fleetPagePlacementCard()
        }
    }
}
