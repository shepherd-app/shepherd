import Testing

/// Every GitSharingPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension GitSharingPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case chip
        case panelScrolls
        case mergeDialog
        case mergeCards
        case intro
        case notices
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .chip: try await chip()
        case .panelScrolls: try await panelScrolls()
        case .mergeDialog: try await mergeDialog()
        case .mergeCards: try await mergeCards()
        case .intro: try await intro()
        case .notices: try await notices()
        }
    }
}
