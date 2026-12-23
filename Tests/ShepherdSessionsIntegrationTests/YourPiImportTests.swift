import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// Shepherd's own pi-home state: what was brought over long ago (now Shepherd's own files) and
/// the extensions switched on or added since. Shepherd never reads standalone pi's home, so
/// these tests seed Shepherd's home and its state file directly; there is no copy and no
/// re-import to exercise.
@Suite("Shepherd's pi home state", .integrationTimeLimit)
struct YourPiImportTests {
    struct Setup {
        let dir: URL
        let home: PiHome
        let userHome: String
        let logged = Locked<[String]>([])

        init() throws {
            dir = try makeScratchDirectory("imp")
            userHome = dir.appendingPathComponent("user", isDirectory: true).path
            try FileManager.default.createDirectory(atPath: userHome, withIntermediateDirectories: true)
            home = PiHome(directory: dir.appendingPathComponent("support/pi", isDirectory: true),
                          engine: PiEngine(command: ["/nonexistent/pi"], packageDirectory: nil, version: nil, node: .onPath("node")))
            try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        func importer() -> YourPiImport {
            let logged = logged
            return YourPiImport(home: home, userHome: userHome,
                                log: { line in logged.withValue { $0.append(line) } })
        }

        func json(_ name: String) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: home.directory.appendingPathComponent(name))) as? [String: Any])
        }

        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    @Test func anExtensionIsOptInAndFailsClosed() throws {
        let setup = try Setup()
        defer { setup.remove() }
        let destination = "your-extensions/files/a.ts"
        let entry = setup.home.directory.appendingPathComponent(destination)
        try FileManager.default.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("export default function () {}\n".utf8).write(to: entry)
        try setup.importer().updateState { state in
            state.copied = true
            state.copies = [YourPiCopy(kind: .extensions, name: "a", source: "/elsewhere/a.ts", destination: destination, entries: [""])]
        }
        let entryPath = entry.standardizedFileURL.path
        _ = try PiSettingsFile(url: setup.home.settings).update { settings in settings["extensions"] = ["/own/extension.ts"]; return [] }
        #expect(setup.importer().survey().extensions.map(\.on) == [false])

        try setup.importer().setExtension(destination, on: true)
        #expect(try setup.json("settings.json")["extensions"] as? [String] == ["/own/extension.ts", entryPath])

        #expect(try setup.importer().extensionFailed(path: "/own/extension.ts", reason: "boom") == nil)
        #expect(try setup.importer().extensionFailed(path: entryPath, reason: "Cannot find module 'turndown'\n    at require") == "a")
        #expect(try setup.json("settings.json")["extensions"] as? [String] == ["/own/extension.ts"])
        let row = try #require(setup.importer().survey().extensions.first)
        #expect(row.on && row.failure == "Cannot find module 'turndown'")

        // Unchanged, it stays out at every launch; a change to its file tries it again.
        try setup.importer().applyExtensions()
        #expect(try setup.json("settings.json")["extensions"] as? [String] == ["/own/extension.ts"])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: entryPath)
        try setup.importer().applyExtensions()
        #expect(try setup.json("settings.json")["extensions"] as? [String] == ["/own/extension.ts", entryPath])
        #expect(setup.importer().state()?.extensionFailures.isEmpty == true)

        // Its files gone: left out, and said why.
        try FileManager.default.removeItem(atPath: entryPath)
        try setup.importer().applyExtensions()
        #expect(try setup.json("settings.json")["extensions"] as? [String] == ["/own/extension.ts"])
        #expect(setup.importer().state()?.extensionFailures[destination]?.reason.contains("missing") == true)

        try setup.importer().setExtension(destination, on: false)
        #expect(setup.importer().state()?.extensionsOn.isEmpty == true)
    }

    /// pi's words for extensions that failed to load, from its stderr.
    @Test func piFailureLinesNameThePathAndTheReason() {
        let failures = YourPiImport.extensionFailures(in: [
            #"Error: Failed to load extension "/h/your-extensions/files/a.ts": Failed to load extension: Cannot find module 'x'"#,
            "Run with --no-extensions to start without extensions.",
            #"Error: Failed to load extension "/h/b/index.ts": Extension does not export a valid factory function: /h/b/index.ts"#,
        ])
        #expect(failures.map(\.path) == ["/h/your-extensions/files/a.ts", "/h/b/index.ts"])
        #expect(failures.map(\.reason) == ["Cannot find module 'x'", "Extension does not export a valid factory function: /h/b/index.ts"])
    }

    /// Settings \u25b8 Skills manages Shepherd's own skills folder: a skill brought over into the pi home
    /// before Shepherd had that folder moves there when the host starts and still says where it came
    /// from; one installed later lands beside it; and nothing is reported from anywhere else.
    @Test func settingsSkillsListsShepherdsOwnPiSkillsWithWhereEachWasCopiedFrom() throws {
        let setup = try Setup()
        defer { setup.remove() }
        let pi = PiSetup(engine: setup.home.engine, home: setup.home.directory, userHome: setup.userHome)
        let support = setup.home.directory.deletingLastPathComponent()
        try setup.importer().updateState { state in
            state.copied = true
            state.copies = [YourPiCopy(kind: .skills, name: "fixture-skill", source: "/elsewhere/skills/fixture-skill", destination: "skills/fixture-skill")]
        }
        func writeSkill(_ folder: URL, _ name: String, _ description: String) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("---\nname: \(name)\ndescription: \(description)\n---\n".utf8).write(to: folder.appendingPathComponent("SKILL.md"))
        }
        try writeSkill(setup.home.directory.appendingPathComponent("skills/fixture-skill"), "fixture-skill", "Fixture.")
        let server = SessionServer(socketPath: support.appendingPathComponent("s.sock").path,
                                   stateURL: support.appendingPathComponent("state.json"), pi: pi, modelCatalog: { ScratchServer.standInModels })
        try writeSkill(server.skills.directory.appendingPathComponent("hand-made"), "hand-made", "Mine.")

        guard case .skills(let snapshot) = try server.skills.perform(.fetch) else { Issue.record("no skills"); return }

        #expect(Set(snapshot.skills.map(\.name)) == ["fixture-skill", "hand-made"])
        #expect(snapshot.skill("fixture-skill")?.copiedFrom == "/elsewhere/skills/fixture-skill")
        #expect(snapshot.skill("hand-made")?.copiedFrom == nil)
        #expect(snapshot.pi?.skills.isEmpty == true, "nothing outside the home, and said so")

        // Off moves it out of pi's sight; nothing outside the home can change it any more.
        try server.skills.setOn("fixture-skill", on: false)
        #expect(!FileManager.default.fileExists(atPath: server.skills.directory.appendingPathComponent("fixture-skill").path))
    }

    /// The survey reads Shepherd's own home only: its sign-ins, keys masked, custom providers.
    @Test func theSurveyShowsShepherdsOwnSignInsAndKeysMasked() throws {
        let setup = try Setup()
        defer { setup.remove() }
        let credential: [String: Any] = ["type": "api_key", "key": "sk-ant-secret1234"]
        try JSONSerialization.data(withJSONObject: ["anthropic": credential])
            .write(to: setup.home.directory.appendingPathComponent("auth.json"))
        let digest = try #require(PiDigest.of(credential))
        try setup.importer().updateState { state in
            state.copied = true
            state.digests = ["login:anthropic": digest]
        }
        let survey = setup.importer().survey()
        #expect(survey.logins.contains { $0.provider == "anthropic" && $0.shepherd == .apiKey(.literal) })
        #expect(survey.keys["anthropic"]?.masked?.contains("1234") == true)
        #expect(survey.keys["anthropic"]?.masked?.contains("secret") == false)
        #expect(survey.copiedLogins.contains("anthropic"))
        #expect(survey.canStartAgents)
        #expect(survey.missingSignIns(for: ["anthropic/claude", "openai/gpt"]) == ["openai"])
        #expect(survey.problems.isEmpty)
    }

    /// A state file that can't be read is reported, never silently treated as never run.
    @Test func surveyReportsADamagedStateFile() throws {
        let setup = try Setup()
        defer { setup.remove() }
        try Data("not json".utf8).write(to: setup.home.directory.appendingPathComponent(YourPiImport.stateName))
        let survey = setup.importer().survey()
        #expect(survey.stateProblem != nil && survey.copied)
        #expect(survey.problems.first == survey.stateProblem)
    }
}
