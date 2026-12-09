import ShepherdTestSupport
import Testing

/// Every LogicalProjectPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension LogicalProjectPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case boardWorkerThreadWithAnAssignmentAndAPersonsSteer
        case taskSummaryCollapsedAndExpanded
        case taskSummaryCapsFiveTasks
        case startedWithThreeWorkingThreads
        case questionWithOneWaitingOneSettledOneWorking
        case pausedAsTheRuntimeActuallyLeavesIt
        case fullWindowStartedAndEmptyAndSettings
        case threadsPaneAtDefaultWideAndNarrowWidths
        case usagePaneFromTheThreadsSessionFiles
        case activitySidebarListsProjectsBetweenDoneAndRecents
        case spacesSidebarPutsProjectsAboveSpaces
        case sidebarWithNoProjectsStillOffersNewProject
        case settingsWithNothingInThem
        case deleteConfirmationSaysTheFilesStay
        case projectComposerModelAndReasoningWhileItsCoordinatorIsHeldOff
        case decisionCardsOpenAndClosed

        /// The surfaces that wait until Vision no longer reads their loading text (`Preview.render(untilGone:)`).
        static let readingText: [Surface] = [.usagePaneFromTheThreadsSessionFiles]
    }

    @Test(arguments: Surface.allCases.filter { !Surface.readingText.contains($0) })
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .boardWorkerThreadWithAnAssignmentAndAPersonsSteer: try await boardWorkerThreadWithAnAssignmentAndAPersonsSteer()
        case .taskSummaryCollapsedAndExpanded: try await taskSummaryCollapsedAndExpanded()
        case .taskSummaryCapsFiveTasks: try await taskSummaryCapsFiveTasks()
        case .startedWithThreeWorkingThreads: try await startedWithThreeWorkingThreads()
        case .questionWithOneWaitingOneSettledOneWorking: try await questionWithOneWaitingOneSettledOneWorking()
        case .pausedAsTheRuntimeActuallyLeavesIt: try await pausedAsTheRuntimeActuallyLeavesIt()
        case .fullWindowStartedAndEmptyAndSettings: try await fullWindowStartedAndEmptyAndSettings()
        case .threadsPaneAtDefaultWideAndNarrowWidths: try await threadsPaneAtDefaultWideAndNarrowWidths()
        case .usagePaneFromTheThreadsSessionFiles: try await usagePaneFromTheThreadsSessionFiles()
        case .activitySidebarListsProjectsBetweenDoneAndRecents: try await activitySidebarListsProjectsBetweenDoneAndRecents()
        case .spacesSidebarPutsProjectsAboveSpaces: try await spacesSidebarPutsProjectsAboveSpaces()
        case .sidebarWithNoProjectsStillOffersNewProject: try await sidebarWithNoProjectsStillOffersNewProject()
        case .settingsWithNothingInThem: try await settingsWithNothingInThem()
        case .deleteConfirmationSaysTheFilesStay: try await deleteConfirmationSaysTheFilesStay()
        case .projectComposerModelAndReasoningWhileItsCoordinatorIsHeldOff: try await projectComposerModelAndReasoningWhileItsCoordinatorIsHeldOff()
        case .decisionCardsOpenAndClosed: try await decisionCardsOpenAndClosed()
        }
    }

    @Test(.needsTextRecognition, arguments: Surface.readingText)
    func everySurfaceReadingTextRenders(_ surface: Surface) async throws {
        try await everySurfaceRenders(surface)
    }
}
