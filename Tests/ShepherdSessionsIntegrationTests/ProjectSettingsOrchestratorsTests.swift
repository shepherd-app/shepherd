import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Project settings protect Orchestrator storage", .integrationTimeLimit)
struct ProjectSettingsOrchestratorsTests {
    @Test func theOrchestratorsFolderNeverBecomesAProjectDirectory() async throws {
        let scratch = try ScratchServer()
        defer { scratch.stop() }
        let home = scratch.dir.appendingPathComponent("home")
        let folders = ["orchestrators", "orchestrators/lead-1"].map { scratch.dir.appendingPathComponent($0) }
        for directory in [home] + folders { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        // The registry sits where the server's does, so the managed folders are its neighbours.
        let store = ProjectSettingsStore(historyURL: scratch.dir.appendingPathComponent("projects.json"), home: home,
                                         sessions: scratch.dir.appendingPathComponent("sessions"))
        for directory in folders {
            let state = ShepherdState(spaces: [Space(name: "owned", path: directory.path)])
            do { _ = try await store.request(.read(directory: directory.path, file: "AGENTS.md"), state: state); Issue.record("Orchestrator storage became a project") }
            catch let error as ProjectFileError { #expect(error.code == "global_settings") }
        }
    }
}
