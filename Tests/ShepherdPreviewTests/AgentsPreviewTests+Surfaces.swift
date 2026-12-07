import Testing

/// Every AgentsPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension AgentsPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case subagentTray
        case taskNamedSubagentTray
        case threadSubagentsLive
        case threadSubagentsDone
        case threadSubagentsQueue
        case threadSubagentInspector
        case threadSubagentInspectorAsked
        case subagentReply
        case threadSubagentInspectorFinished
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .subagentTray: try await subagentTray()
        case .taskNamedSubagentTray: try await taskNamedSubagentTray()
        case .threadSubagentsLive: try await threadSubagentsLive()
        case .threadSubagentsDone: try await threadSubagentsDone()
        case .threadSubagentsQueue: try await threadSubagentsQueue()
        case .threadSubagentInspector: try await threadSubagentInspector()
        case .threadSubagentInspectorAsked: try await threadSubagentInspectorAsked()
        case .subagentReply: try await subagentReply()
        case .threadSubagentInspectorFinished: try await threadSubagentInspectorFinished()
        }
    }
}
