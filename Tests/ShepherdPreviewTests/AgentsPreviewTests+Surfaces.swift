import Testing

/// Every AgentsPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension AgentsPreviewTests {
    nonisolated static let surfaces: [SurfaceRender<AgentsPreviewTests>] = [
        .init("subagentTray") { try await $0.subagentTray() },
        .init("taskNamedSubagentTray") { try await $0.taskNamedSubagentTray() },
        .init("threadSubagentsLive") { try await $0.threadSubagentsLive() },
        .init("threadSubagentsDone") { try await $0.threadSubagentsDone() },
        .init("threadSubagentsQueue") { try await $0.threadSubagentsQueue() },
        .init("threadSubagentInspector") { try await $0.threadSubagentInspector() },
        .init("threadSubagentInspectorAsked") { try await $0.threadSubagentInspectorAsked() },
        .init("subagentReply") { try await $0.subagentReply() },
        .init("threadSubagentInspectorFinished") { try await $0.threadSubagentInspectorFinished() },
    ]

    @Test(arguments: AgentsPreviewTests.surfaces)
    func everySurfaceRenders(_ surface: SurfaceRender<AgentsPreviewTests>) async throws {
        guard Preview.selects(surface.name) else { return }
        try await surface.render(self)
    }
}
