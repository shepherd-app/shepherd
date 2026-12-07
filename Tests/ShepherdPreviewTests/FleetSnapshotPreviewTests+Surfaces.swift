import Testing

/// Every FleetSnapshotPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FleetSnapshotPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case sendingCard
        case theParentThreadWhileTheSnapshotIsSending
        case theFleetPageWhileADispatchIsSending
        case settingsCode
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .sendingCard: try await sendingCard()
        case .theParentThreadWhileTheSnapshotIsSending: try await theParentThreadWhileTheSnapshotIsSending()
        case .theFleetPageWhileADispatchIsSending: try await theFleetPageWhileADispatchIsSending()
        case .settingsCode: try await settingsCode()
        }
    }
}
