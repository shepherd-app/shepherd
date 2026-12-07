import Testing

/// Every GlancePreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension GlancePreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case watch
        case follow
        case island
        case homeWidgets
        case iPadExtraLarge
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .watch: try await watch()
        case .follow: try await follow()
        case .island: try await island()
        case .homeWidgets: try await homeWidgets()
        case .iPadExtraLarge: try await iPadExtraLarge()
        }
    }
}
