import Testing

/// Every StopAllPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension StopAllPreviewTests {
    nonisolated static let surfaces: [SurfaceRender<StopAllPreviewTests>] = [
        .init("theConfirmNamesTheCountAndTheFirstFewThreads") { try await $0.theConfirmNamesTheCountAndTheFirstFewThreads() },
        .init("theResultSaysWhatStoppedAndWhatFailedAndWhy") { try await $0.theResultSaysWhatStoppedAndWhatFailedAndWhy() },
    ]

    @Test(arguments: StopAllPreviewTests.surfaces)
    func everySurfaceRenders(_ surface: SurfaceRender<StopAllPreviewTests>) async throws {
        guard Preview.selects(surface.name) else { return }
        try await surface.render(self)
    }
}
