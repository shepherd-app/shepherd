import ShepherdTestSupport
import Testing

/// Every SettingsPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension SettingsPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case settingsApps
        case threadHeaderApps
        case appsExited
        case newThreadApps
        case settingsHooks
        case settingsHooksEmpty
        case settingsPiSlashCommandsSearching
        case settingsPiSlashCommandsEmpty
        case extensionSupportAndProviderSources
        case damagedPiImportHistory
        case signInUsage
        case providerSignIn
        case settingsExtensionsWithoutAgentPermissions
        case settingsAppearanceProjects
        case settingsSkillsInstalled
        case settingsSkillDetail
        case settingsSkillsFromPi
        case settingsMCPServers
        case settingsMCPServersEdges
        case mcpChooseTools
        case skillsDirectoryFailure
        case settingsInstructionsEdited
        case settingsInstructionsImported
        case settingsExperimentsWithSuggestions
        case updateChannelRows
        case newWorktreeSheet
        case remoteDeleteWorktreeSheet
        case directoryPicker
        case directoryPickerLoading
        case remoteWorktreeSheetWithoutHost
        case settingsPiWithNoPiOfYours
        case settingsPiModelsRow
        case settingsPiSignIn
        case settingsSplitSearch
        case settingsSplitSpacePrompts
        case signInSheet
        case renameDialog
        case renameSpaceDialog
        case deleteWorktreeAgentDialog
        case deleteAgentDialog
        case deleteRemoteAgentDialog
        case removeSpaceDialog
        case stopAllDialog
        case quitDialog
        case revertFileDialog
        case actionErrorDialog
        case settingsHarnesses
        case settingsAdvancedSkippedConfirmations
        case settingsAdvancedEditorsByType
        case settingsAdvancedBackgroundServiceOff
        case resetSettingsDialog
        case settingsExperimentsWaiting

        /// The surfaces that wait until Vision no longer reads their loading text (`Preview.render(untilGone:)`).
        static let readingText: [Surface] = [.newWorktreeSheet, .directoryPicker, .deleteWorktreeAgentDialog]
    }

    @Test(arguments: Surface.allCases.filter { !Surface.readingText.contains($0) })
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .settingsApps: try await settingsApps()
        case .threadHeaderApps: try await threadHeaderApps()
        case .appsExited: try await appsExited()
        case .newThreadApps: try await newThreadApps()
        case .settingsHooks: try await settingsHooks()
        case .settingsHooksEmpty: try await settingsHooksEmpty()
        case .settingsPiSlashCommandsSearching: try await settingsPiSlashCommandsSearching()
        case .settingsPiSlashCommandsEmpty: try await settingsPiSlashCommandsEmpty()
        case .extensionSupportAndProviderSources: try await extensionSupportAndProviderSources()
        case .damagedPiImportHistory: try await damagedPiImportHistory()
        case .signInUsage: try await signInUsage()
        // Drives the real sign-in bridge, which needs node; without it (the CI runner has none) there is nothing to render.
        case .providerSignIn: if TestNode.url != nil { try await providerSignIn() }
        case .settingsExtensionsWithoutAgentPermissions: try await settingsExtensionsWithoutAgentPermissions()
        case .settingsAppearanceProjects: try await settingsAppearanceProjects()
        case .settingsSkillsInstalled: try await settingsSkillsInstalled()
        case .settingsSkillDetail: try await settingsSkillDetail()
        case .settingsSkillsFromPi: try await settingsSkillsFromPi()
        case .settingsMCPServers: try await settingsMCPServers()
        case .settingsMCPServersEdges: try await settingsMCPServersEdges()
        case .mcpChooseTools: try await mcpChooseTools()
        case .skillsDirectoryFailure: try await skillsDirectoryFailure()
        case .settingsInstructionsEdited: try await settingsInstructionsEdited()
        case .settingsInstructionsImported: try await settingsInstructionsImported()
        case .settingsExperimentsWithSuggestions: try await settingsExperimentsWithSuggestions()
        case .updateChannelRows: try await updateChannelRows()
        case .newWorktreeSheet: try await newWorktreeSheet()
        case .remoteDeleteWorktreeSheet: try await remoteDeleteWorktreeSheet()
        case .directoryPicker: try await directoryPicker()
        case .directoryPickerLoading: try await directoryPickerLoading()
        case .remoteWorktreeSheetWithoutHost: try await remoteWorktreeSheetWithoutHost()
        case .settingsPiWithNoPiOfYours: try await settingsPiWithNoPiOfYours()
        case .settingsPiModelsRow: try await settingsPiModelsRow()
        case .settingsPiSignIn: try await settingsPiSignIn()
        case .settingsSplitSearch: try await settingsSplitSearch()
        case .settingsSplitSpacePrompts: try await settingsSplitSpacePrompts()
        case .signInSheet: try await signInSheet()
        case .renameDialog: try await renameDialog()
        case .renameSpaceDialog: try await renameSpaceDialog()
        case .deleteWorktreeAgentDialog: try await deleteWorktreeAgentDialog()
        case .deleteAgentDialog: try await deleteAgentDialog()
        case .deleteRemoteAgentDialog: try await deleteRemoteAgentDialog()
        case .removeSpaceDialog: try await removeSpaceDialog()
        case .stopAllDialog: try await stopAllDialog()
        case .quitDialog: try await quitDialog()
        case .revertFileDialog: try await revertFileDialog()
        case .actionErrorDialog: try await actionErrorDialog()
        case .settingsHarnesses: try await settingsHarnesses()
        case .settingsAdvancedSkippedConfirmations: try await settingsAdvancedSkippedConfirmations()
        case .settingsAdvancedEditorsByType: try await settingsAdvancedEditorsByType()
        case .settingsAdvancedBackgroundServiceOff: try await settingsAdvancedBackgroundServiceOff()
        case .resetSettingsDialog: try await resetSettingsDialog()
        case .settingsExperimentsWaiting: try await settingsExperimentsWaiting()
        }
    }

    @Test(.needsTextRecognition, arguments: Surface.readingText)
    func everySurfaceReadingTextRenders(_ surface: Surface) async throws {
        try await everySurfaceRenders(surface)
    }
}
