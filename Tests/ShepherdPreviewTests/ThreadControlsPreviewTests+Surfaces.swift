import Testing

/// Every ThreadControlsPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension ThreadControlsPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case idleWithNothingTyped
        case workingWithNothingTyped
        case workingWithWords
        case workingWithALongDraft
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .idleWithNothingTyped: try await idleWithNothingTyped()
        case .workingWithNothingTyped: try await workingWithNothingTyped()
        case .workingWithWords: try await workingWithWords()
        case .workingWithALongDraft: try await workingWithALongDraft()
        }
    }
}
