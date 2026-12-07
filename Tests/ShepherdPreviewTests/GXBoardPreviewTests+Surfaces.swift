import Testing

/// Every GXBoardPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension GXBoardPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case thread
        case sidePane
        case fleetWithNoMac
        case designsWithNone
        case newThread
        case palette
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .thread: try await thread()
        case .sidePane: try await sidePane()
        case .fleetWithNoMac: try await fleetWithNoMac()
        case .designsWithNone: try await designsWithNone()
        case .newThread: try await newThread()
        case .palette: try await palette()
        }
    }
}
