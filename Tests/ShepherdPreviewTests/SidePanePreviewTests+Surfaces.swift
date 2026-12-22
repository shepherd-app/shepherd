import Testing

/// Every SidePanePreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension SidePanePreviewTests {
    nonisolated static let surfaces: [SurfaceRender<SidePanePreviewTests>] = [
        .init("gxSidePane") { try await $0.gxSidePane() },
        .init("gxSidePaneTabs") { try await $0.gxSidePaneTabs() },
        .init("gxSubagentInspectorInTheWindow") { try await $0.gxSubagentInspectorInTheWindow() },
        .init("sideChatTab") { try await $0.sideChatTab() },
    ]

    @Test(arguments: SidePanePreviewTests.surfaces)
    func everySurfaceRenders(_ surface: SurfaceRender<SidePanePreviewTests>) async throws {
        guard Preview.selects(surface.name) else { return }
        try await surface.render(self)
    }
}
