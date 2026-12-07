import Testing

/// Every DesignPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension DesignPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case designGitOpened
        case designsPageOpenFromGit
        case designJumpLanded
        case designReferenceStates
        case designThreadNotesDamageBanner
        case designSystemSections
        case designsPageSystems
        case designsPage
        case designScreenModelPicker
        case designTweakControls
        case designScreenActionsPagesAndNotes
        case appWindowDesigns
        case newThreadStartADesign
        case designCardMenu
        case lifecycleMenus
        case designToolbarMore
        case systemDeleteFailedToast
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .designGitOpened: try await designGitOpened()
        case .designsPageOpenFromGit: try await designsPageOpenFromGit()
        case .designJumpLanded: try await designJumpLanded()
        case .designReferenceStates: try await designReferenceStates()
        case .designThreadNotesDamageBanner: try await designThreadNotesDamageBanner()
        case .designSystemSections: try await designSystemSections()
        case .designsPageSystems: try await designsPageSystems()
        case .designsPage: try await designsPage()
        case .designScreenModelPicker: try await designScreenModelPicker()
        case .designTweakControls: try await designTweakControls()
        case .designScreenActionsPagesAndNotes: try await designScreenActionsPagesAndNotes()
        case .appWindowDesigns: try await appWindowDesigns()
        case .newThreadStartADesign: try await newThreadStartADesign()
        case .designCardMenu: try await designCardMenu()
        case .lifecycleMenus: try await lifecycleMenus()
        case .designToolbarMore: try await designToolbarMore()
        case .systemDeleteFailedToast: try await systemDeleteFailedToast()
        }
    }
}
