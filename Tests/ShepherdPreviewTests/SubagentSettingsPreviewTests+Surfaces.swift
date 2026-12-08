import Testing

/// Every SubagentSettingsPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension SubagentSettingsPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case theManagerAndEditorRenderFromOwnedMarkdownInEveryAppearance
        case theModelPickerSearchesAThousandProxyModels
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .theManagerAndEditorRenderFromOwnedMarkdownInEveryAppearance: try await theManagerAndEditorRenderFromOwnedMarkdownInEveryAppearance()
        case .theModelPickerSearchesAThousandProxyModels: try await theModelPickerSearchesAThousandProxyModels()
        }
    }
}
