import Testing

/// Every DictationPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension DictationPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case idle
        case listening
        case inserted
        case settingsReady
        case settingsNeeded
        case settingsDownloading
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .idle: try await idle()
        case .listening: try await listening()
        case .inserted: try await inserted()
        case .settingsReady: try await settingsReady()
        case .settingsNeeded: try await settingsNeeded()
        case .settingsDownloading: try await settingsDownloading()
        }
    }
}
