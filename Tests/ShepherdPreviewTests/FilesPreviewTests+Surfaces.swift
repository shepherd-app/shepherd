import Testing

/// Every FilesPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FilesPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case fileOpenSplit
        case treeCollapsed
        case noFileSelected
        case wordWrapEnabled
        case markdownPreviewLightAndDark
        case paneFilesEditing
        case paneFilesReading
        case paneFilesConflict
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .fileOpenSplit: try await fileOpenSplit()
        case .treeCollapsed: try await treeCollapsed()
        case .noFileSelected: try await noFileSelected()
        case .wordWrapEnabled: try await wordWrapEnabled()
        case .markdownPreviewLightAndDark: try await markdownPreviewLightAndDark()
        case .paneFilesEditing: try await paneFilesEditing()
        case .paneFilesReading: try await paneFilesReading()
        case .paneFilesConflict: try await paneFilesConflict()
        }
    }
}
