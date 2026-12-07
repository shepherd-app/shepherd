import Testing

/// Every SubagentListPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension SubagentListPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case theBoardsFiveRuns
        case aThreadWhoseRunsAllFinished
        case aThreadWithNoRunsYet
        case longNamesQuestionsAndFailuresTruncateAtTheTail
        case aTabWithEveryRunLiveAndALongList
        case theStatusDotInEveryState
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .theBoardsFiveRuns: try await theBoardsFiveRuns()
        case .aThreadWhoseRunsAllFinished: try await aThreadWhoseRunsAllFinished()
        case .aThreadWithNoRunsYet: try await aThreadWithNoRunsYet()
        case .longNamesQuestionsAndFailuresTruncateAtTheTail: try await longNamesQuestionsAndFailuresTruncateAtTheTail()
        case .aTabWithEveryRunLiveAndALongList: try await aTabWithEveryRunLiveAndALongList()
        case .theStatusDotInEveryState: try await theStatusDotInEveryState()
        }
    }
}
