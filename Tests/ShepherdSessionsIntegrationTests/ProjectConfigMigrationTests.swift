import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Shepherd's own project folder only: a project's `.pi/` is standalone pi's, so it is never
/// inventoried, read, edited or merged into a thread's context.
@Suite("Project configuration", .integrationTimeLimit)
struct ProjectConfigMigrationTests {
    @Test func existingProjectsReadLiveShepherdFilesWithoutCopyingAcrossRestarts() async throws {
        let scratch = try makeScratchDirectory("cfg"), fm = FileManager.default
        let support = scratch.appendingPathComponent("support"), project = scratch.appendingPathComponent("project")
        try fm.createDirectory(at: project.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        try fm.createDirectory(at: project.appendingPathComponent(".pi"), withIntermediateDirectories: true)
        let file = project.appendingPathComponent(".shepherd/settings.json")
        try Data("{\"theme\":\"light\"}".utf8).write(to: file)
        try Data("{\"theme\":\"pi\"}".utf8).write(to: project.appendingPathComponent(".pi/settings.json"))
        let state = ShepherdState(spaces: [Space(name: "project", path: project.path)])
        func store() -> ProjectSettingsStore {
            ProjectSettingsStore(historyURL: support.appendingPathComponent("projects.json"), home: scratch.appendingPathComponent("home"), sessions: support.appendingPathComponent("sessions"))
        }
        for value in ["{\"theme\":\"light\"}", "{\"theme\":\"dark\"}"] {
            try Data(value.utf8).write(to: file)
            let projects = store()
            projects.migrateExistingProjectConfiguration(in: state)
            guard case .text(let text) = try await projects.request(.read(directory: project.path, file: ".shepherd/settings.json"), state: state) else { Issue.record("Expected Shepherd settings"); return }
            #expect(text.text == value)
            await #expect(throws: ProjectFileError.self) { _ = try await projects.request(.read(directory: project.path, file: ".pi/settings.json"), state: state) }
            #expect(!fm.fileExists(atPath: support.appendingPathComponent("project-config-migration.json").path))
        }
    }

    @Test func onlyTheShepherdRootIsInventoriedAndMerged() async throws {
        let scratch = try makeScratchDirectory("cfg"), fm = FileManager.default
        let project = scratch.appendingPathComponent("project"), support = scratch.appendingPathComponent("support")
        for base in [".pi", ".shepherd"] {
            try fm.createDirectory(at: project.appendingPathComponent(base + "/skills/test"), withIntermediateDirectories: true)
            try Data("---\nname: test\ndescription: fixture\n---\n".utf8).write(to: project.appendingPathComponent(base + "/skills/test/SKILL.md"))
            try Data("{\"theme\":\"\(base)\"}".utf8).write(to: project.appendingPathComponent(base + "/settings.json"))
            try Data("{\"mcpServers\":{\"\(base.dropFirst())\":{\"command\":\"fixture\"}}}".utf8).write(to: project.appendingPathComponent(base + "/mcp.json"))
        }
        let state = ShepherdState(spaces: [Space(name: "project", path: project.path)])
        let projects = ProjectSettingsStore(historyURL: support.appendingPathComponent("projects.json"), home: scratch.appendingPathComponent("home"), sessions: support.appendingPathComponent("sessions"))
        guard case .files(let files) = try await projects.request(.files(directory: project.path), state: state) else { Issue.record("Expected inventory"); return }
        #expect(files.contains { $0.path == ".shepherd/settings.json" && $0.exists })
        #expect(files.contains { $0.path == ".shepherd/skills/test/SKILL.md" && $0.exists })
        #expect(!files.contains { $0.path.hasPrefix(".pi/") }, "standalone pi's folder is not inventoried: \(files.map(\.path))")
        #expect(ProjectConfiguration.file("settings.json", in: project) == ".shepherd/settings.json")
        _ = try await projects.request(.save(directory: project.path, file: ".shepherd/settings.json", text: "{}", expected: "{\"theme\":\".shepherd\"}"), state: state)
        #expect(try String(contentsOf: project.appendingPathComponent(".shepherd/settings.json"), encoding: .utf8) == "{}")
        #expect(try String(contentsOf: project.appendingPathComponent(".pi/settings.json"), encoding: .utf8) == "{\"theme\":\".pi\"}", "the .pi file is left alone")
        guard case .context(let context) = try await projects.request(.context(directory: project.path), state: state) else { Issue.record("Expected context"); return }
        #expect(context.mcpServers == 1, "only .shepherd/mcp.json merges")
        try #"{"packages":["./local-package"]}"#.write(to: project.appendingPathComponent(".shepherd/settings.json"), atomically: true, encoding: .utf8)
        guard case .context(let mergedContext) = try await projects.request(.context(directory: project.path), state: state) else { Issue.record("missing context"); return }
        #expect(mergedContext.resources == 2, "the .shepherd skill and its one package; .pi contributes neither")
        let preferred = project.appendingPathComponent(".shepherd/settings.json")
        try fm.removeItem(at: preferred)
        try fm.createSymbolicLink(at: preferred, withDestinationURL: project.appendingPathComponent("missing.json"))
        #expect(ProjectConfiguration.file("settings.json", in: project) == ".shepherd/settings.json")
        await #expect(throws: ProjectFileError.self) {
            _ = try await projects.request(.context(directory: project.path), state: state)
        }
    }

    @Test func symlinkAndSecretFileProtectionsStillHold() async throws {
        let base = ".shepherd"
        let scratch = try makeScratchDirectory("cfg"), fm = FileManager.default
        let project = scratch.appendingPathComponent("project"), outside = scratch.appendingPathComponent("outside")
        for folder in [project, outside] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("{}".utf8).write(to: outside.appendingPathComponent("settings.json"))
        try fm.createSymbolicLink(at: project.appendingPathComponent(base), withDestinationURL: outside)
        let state = ShepherdState(spaces: [Space(name: "project", path: project.path)])
        let projects = ProjectSettingsStore(historyURL: scratch.appendingPathComponent("support/projects.json"), home: scratch.appendingPathComponent("home"), sessions: scratch.appendingPathComponent("sessions"))
        for file in [base + "/settings.json", base + "/auth.json", base + "/../outside/settings.json"] {
            await #expect(throws: ProjectFileError.self) { _ = try await projects.request(.read(directory: project.path, file: file), state: state) }
        }
        await #expect(throws: ProjectFileError.self) { _ = try await projects.request(.save(directory: project.path, file: base + "/settings.json", text: "{\"bad\":true}", expected: "{}"), state: state) }
        #expect(try String(contentsOf: outside.appendingPathComponent("settings.json"), encoding: .utf8) == "{}")
    }

}
