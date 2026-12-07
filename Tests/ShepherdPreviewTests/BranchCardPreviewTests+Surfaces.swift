import Testing

/// Every BranchCardPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension BranchCardPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case theSwitchBranchPicker
        case theCardWithItsPicker
        case theSwitchBranchPickerMovesToAnotherCheckout
        case theNewThreadBranchPicker
        case theNameSheets
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .theSwitchBranchPicker: try await theSwitchBranchPicker()
        case .theCardWithItsPicker: try await theCardWithItsPicker()
        case .theSwitchBranchPickerMovesToAnotherCheckout: try await theSwitchBranchPickerMovesToAnotherCheckout()
        case .theNewThreadBranchPicker: try await theNewThreadBranchPicker()
        case .theNameSheets: try await theNameSheets()
        }
    }
}
