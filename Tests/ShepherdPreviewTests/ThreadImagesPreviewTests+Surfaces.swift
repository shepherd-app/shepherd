import Testing

/// Every ThreadImagesPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension ThreadImagesPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case queuedMessageWithPictures
        case interleavedTurnWithPictures
        case viewerOverTheThreadFirst
        case viewerOverTheThreadInASmallWindow
        case viewerOverTheThreadSecond
        case viewerOverTheThreadOneImage
        case viewerInAWideAndANarrowWindow
        case viewerOverTheThreadWhileLoading
        case viewerOverTheThreadWhenItCouldNotLoad
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .queuedMessageWithPictures: try await queuedMessageWithPictures()
        case .interleavedTurnWithPictures: try await interleavedTurnWithPictures()
        case .viewerOverTheThreadFirst: try await viewerOverTheThreadFirst()
        case .viewerOverTheThreadInASmallWindow: try await viewerOverTheThreadInASmallWindow()
        case .viewerOverTheThreadSecond: try await viewerOverTheThreadSecond()
        case .viewerOverTheThreadOneImage: try await viewerOverTheThreadOneImage()
        case .viewerInAWideAndANarrowWindow: try await viewerInAWideAndANarrowWindow()
        case .viewerOverTheThreadWhileLoading: try await viewerOverTheThreadWhileLoading()
        case .viewerOverTheThreadWhenItCouldNotLoad: try await viewerOverTheThreadWhenItCouldNotLoad()
        }
    }
}
