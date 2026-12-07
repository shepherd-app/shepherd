import Foundation
import SwiftUI
import Testing
import ShepherdCore
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdApp

/// The coordinator's decision cards, from the runtime that produces them: the stub engine's coordinator asks two decisions and
/// closes one through real `projectRuntime` requests (`owner_call` in stub-pi.py), so the dock holds an open card with its
/// recommendation and a closed one saying why. The words are the fixture author's.
extension LogicalProjectPreviewTests {
    @Test func decisionCardsOpenAndClosed() async throws {
        try StubPi.installAsEngine()
        let (world, projects) = try await world(projects: [("Sample App", "Build a shared reading list for a small team")])
        defer { world.stop() }
        let vm = world.vm
        let ref = LogicalProjectRef(home: .local, id: projects[0].id)
        let ask = "Set up storage for the reading list.", replaced = UUID().uuidString.lowercased()
        let items: [[String: Any]] = [
            ["text": "Two choices are yours before the threads start."],
            ["owner": ["project_ask_decision": ["question": "Where should the reading list keep saved links?",
                "options": [["label": "SQLite", "tradeoff": "One file on the server; simple backups, slower bulk imports."],
                            ["label": "Flat JSON files", "tradeoff": "Easy to read by hand; no queries across lists."],
                            ["label": "Hosted database", "tradeoff": "Scales past one server; adds a monthly cost."]],
                "recommended": "SQLite", "allowText": true]]],
            ["owner": ["project_ask_decision": ["operationID": replaced, "question": "Ship the widget before the API?",
                "options": [["label": "Yes"], ["label": "No"]]]]],
            ["owner": ["project_close_decision": ["decisionID": replaced, "reason": "superseded", "note": "The storage choice decides this."]]],
        ]
        let folder = world.dir.appendingPathComponent("logical-projects/\(ref.id.rawValue)")
        try JSONSerialization.data(withJSONObject: ["prompts": [ask: items], "socket": world.scratch.socketPath])
            .write(to: folder.appendingPathComponent("project-script.json"))
        #expect(await vm.logicalProjects.sendMessage(ref, text: ask))
        vm.openLogicalProject(ref)
        vm.logicalProjectPaneOpen = false
        let ready: @MainActor () -> Bool = {
            guard let project = vm.state.projects.first(where: { $0.id == ref.id }) else { return false }
            return project.decisionCards.map(\.phase) == [.open, .closed]
        }
        try await Preview.renderMatrix("lead-decision-cards", size: CGSize(width: 1600, height: 900), scales: [1], ready: ready) { window(vm, style: .projects) }
    }
}
