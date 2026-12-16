import Testing

/// Every PreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension PreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case forgePullRequest
        case forgePullRequestTeam
        case forgeLineCommentBar
        case forgeFiltered
        case forgePullRequestMergeMenu
        case forgePullRequestChanges
        case forgePullRequestChecks
        case forgeLoading
        case forgeEmpty
        case forgeSectionFailed
        case forgeNarrowSidebarHidden
        case forgeNarrowIssue
        case forgeGhMissing
        case forgeSidebarPinned
        case automationEditorGitHub
        case browserEmpty
        case browserRemoteEmpty
        case browserRemotePage
        case browserRemoteWaitingAndRefused
        case browserRemoteAgentIsUsingIt
        case browserRemoteSuperseded
        case browserPage
        case browserFind
        case browserViewportMenu
        case browserAgentIsUsingIt
        case browserAgentIsUsingItAtAPhonesWidth
        case browserElementChips
        case automationsPage
        case automationsPageFiltered
        case automationsPageEmpty
        case automationEditor
        case sidebarProjectsWithHosts
        case sidebarProjectRows
        case sidebarRemoteThreads
        case remoteAgentHostReconnecting
        case thisMacHostNotAnswering
        case sidebarNeedsYouReasons
        case sidebarPullRequestBadges
        case sidebarCannotStart
        case sidebarWaitingAndNotSignedIn
        case sidebarPinnedDigits
        case appWindowSidePaneNews
        case appWindowMinimumWithSidebarOverlay
        case appWindowReviewBesideASplitLayout
        case appWindowTerminalRunningTab
        case appWindowTerminalMenu
        case terminalParts
        case sidebarHiddenHeader
        case newThreadSlashMenu
        case newThreadPlaceMenu
        case newThreadPlaceMenuOverflow
        case commandPaletteIdle
        case commandPaletteAgents
        case commandPaletteGoTo
        case loopCycle
        case loopJournal
        case loopEditor
        case loopEditorNew
        case commandPaletteTerminalCommands
        case threadToolbar
        case threadIdle
        case threadRunning
        case threadQuestion
        case threadEmpty
        case composerSlashMenu
        case composerSlashLogin
        case composerSlashLoginArguments
        case composerModelPicker
        case composerSpeedStandard
        case composerSpeedFast
        case composerSpeedMenuStandard
        case composerSpeedMenuFast
        case composerModelPickerLegacyScrollers
        case componentGallery
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .forgePullRequest: try await forgePullRequest()
        case .forgePullRequestTeam: try await forgePullRequestTeam()
        case .forgeLineCommentBar: try await forgeLineCommentBar()
        case .forgeFiltered: try await forgeFiltered()
        case .forgePullRequestMergeMenu: try await forgePullRequestMergeMenu()
        case .forgePullRequestChanges: try await forgePullRequestChanges()
        case .forgePullRequestChecks: try await forgePullRequestChecks()
        case .forgeLoading: try await forgeLoading()
        case .forgeEmpty: try await forgeEmpty()
        case .forgeSectionFailed: try await forgeSectionFailed()
        case .forgeNarrowSidebarHidden: try await forgeNarrowSidebarHidden()
        case .forgeNarrowIssue: try await forgeNarrowIssue()
        case .forgeGhMissing: try await forgeGhMissing()
        case .forgeSidebarPinned: try await forgeSidebarPinned()
        case .automationEditorGitHub: try await automationEditorGitHub()
        case .browserEmpty: try await browserEmpty()
        case .browserRemoteEmpty: try await browserRemoteEmpty()
        case .browserRemotePage: try await browserRemotePage()
        case .browserRemoteWaitingAndRefused: try await browserRemoteWaitingAndRefused()
        case .browserRemoteAgentIsUsingIt: try await browserRemoteAgentIsUsingIt()
        case .browserRemoteSuperseded: try await browserRemoteSuperseded()
        case .browserPage: try await browserPage()
        case .browserFind: try await browserFind()
        case .browserViewportMenu: try await browserViewportMenu()
        case .browserAgentIsUsingIt: try await browserAgentIsUsingIt()
        case .browserAgentIsUsingItAtAPhonesWidth: try await browserAgentIsUsingItAtAPhonesWidth()
        case .browserElementChips: try await browserElementChips()
        case .automationsPage: try await automationsPage()
        case .automationsPageFiltered: try await automationsPageFiltered()
        case .automationsPageEmpty: try await automationsPageEmpty()
        case .automationEditor: try await automationEditor()
        case .sidebarProjectsWithHosts: try await sidebarProjectsWithHosts()
        case .sidebarProjectRows: try await sidebarProjectRows()
        case .sidebarRemoteThreads: try await sidebarRemoteThreads()
        case .remoteAgentHostReconnecting: try await remoteAgentHostReconnecting()
        case .thisMacHostNotAnswering: try await thisMacHostNotAnswering()
        case .sidebarNeedsYouReasons: try await sidebarNeedsYouReasons()
        case .sidebarPullRequestBadges: try await sidebarPullRequestBadges()
        case .sidebarCannotStart: try await sidebarCannotStart()
        case .sidebarWaitingAndNotSignedIn: try await sidebarWaitingAndNotSignedIn()
        case .sidebarPinnedDigits: try await sidebarPinnedDigits()
        case .appWindowSidePaneNews: try await appWindowSidePaneNews()
        case .appWindowMinimumWithSidebarOverlay: try await appWindowMinimumWithSidebarOverlay()
        case .appWindowReviewBesideASplitLayout: try await appWindowReviewBesideASplitLayout()
        case .appWindowTerminalRunningTab: try await appWindowTerminalRunningTab()
        case .appWindowTerminalMenu: try await appWindowTerminalMenu()
        case .terminalParts: try await terminalParts()
        case .sidebarHiddenHeader: try await sidebarHiddenHeader()
        case .newThreadSlashMenu: try await newThreadSlashMenu()
        case .newThreadPlaceMenu: try await newThreadPlaceMenu()
        case .newThreadPlaceMenuOverflow: try await newThreadPlaceMenuOverflow()
        case .commandPaletteIdle: try await commandPaletteIdle()
        case .commandPaletteAgents: try await commandPaletteAgents()
        case .commandPaletteGoTo: try await commandPaletteGoTo()
        case .loopCycle: try await loopCycle()
        case .loopJournal: try await loopJournal()
        case .loopEditor: try await loopEditor()
        case .loopEditorNew: try await loopEditorNew()
        case .commandPaletteTerminalCommands: try await commandPaletteTerminalCommands()
        case .threadToolbar: try await threadToolbar()
        case .threadIdle: try await threadIdle()
        case .threadRunning: try await threadRunning()
        case .threadQuestion: try await threadQuestion()
        case .threadEmpty: try await threadEmpty()
        case .composerSlashMenu: try await composerSlashMenu()
        case .composerSlashLogin: try await composerSlashLogin()
        case .composerSlashLoginArguments: try await composerSlashLoginArguments()
        case .composerModelPicker: try await composerModelPicker()
        case .composerSpeedStandard: try await composerSpeedStandard()
        case .composerSpeedFast: try await composerSpeedFast()
        case .composerSpeedMenuStandard: try await composerSpeedMenuStandard()
        case .composerSpeedMenuFast: try await composerSpeedMenuFast()
        case .composerModelPickerLegacyScrollers: try await composerModelPickerLegacyScrollers()
        case .componentGallery: try await componentGallery()
        }
    }
}
