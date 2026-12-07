import Testing

/// Every FleetMovePreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FleetMovePreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case aMoveWaitingForTheTurnIsALineWithCancel
        case aMoveThatFailedSaysItAndTheThreadIsStillHere
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .aMoveWaitingForTheTurnIsALineWithCancel: try await aMoveWaitingForTheTurnIsALineWithCancel()
        case .aMoveThatFailedSaysItAndTheThreadIsStillHere: try await aMoveThatFailedSaysItAndTheThreadIsStillHere()
        }
    }
}
