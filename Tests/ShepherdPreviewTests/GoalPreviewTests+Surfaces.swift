import Testing

/// Every GoalPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension GoalPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case theObjectiveOnlyEditorShowsUnchangedAndChangedSaveStates
        case sidebarGoalsKeepTheirNormalAccessories
        case aConversationWithoutAGoalShowsNoGoalChrome
        case theGoalStaysVisibleWhileAQuestionReplacesTheComposer
        case aGoalSharesTheComposerDockWithSubagentsAndQueuedMessages
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .theObjectiveOnlyEditorShowsUnchangedAndChangedSaveStates: try await theObjectiveOnlyEditorShowsUnchangedAndChangedSaveStates()
        case .sidebarGoalsKeepTheirNormalAccessories: try await sidebarGoalsKeepTheirNormalAccessories()
        case .aConversationWithoutAGoalShowsNoGoalChrome: try await aConversationWithoutAGoalShowsNoGoalChrome()
        case .theGoalStaysVisibleWhileAQuestionReplacesTheComposer: try await theGoalStaysVisibleWhileAQuestionReplacesTheComposer()
        case .aGoalSharesTheComposerDockWithSubagentsAndQueuedMessages: try await aGoalSharesTheComposerDockWithSubagentsAndQueuedMessages()
        }
    }
}
