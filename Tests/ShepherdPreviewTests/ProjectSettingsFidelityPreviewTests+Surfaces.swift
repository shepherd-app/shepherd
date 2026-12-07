import Testing

/// Every ProjectSettingsFidelityPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension ProjectSettingsFidelityPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case spacesWithoutASecondHost
        case spacesLinkedOnTwoHostsWithOneSpaceID
        case spacesRunnableOnAnotherMacWithTheSameRepository
        case spacesInTheNarrowestColumnWithLongNames
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .spacesWithoutASecondHost: try await spacesWithoutASecondHost()
        case .spacesLinkedOnTwoHostsWithOneSpaceID: try await spacesLinkedOnTwoHostsWithOneSpaceID()
        case .spacesRunnableOnAnotherMacWithTheSameRepository: try await spacesRunnableOnAnotherMacWithTheSameRepository()
        case .spacesInTheNarrowestColumnWithLongNames: try await spacesInTheNarrowestColumnWithLongNames()
        }
    }
}
