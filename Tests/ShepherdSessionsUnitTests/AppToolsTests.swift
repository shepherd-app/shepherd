import Foundation
import ShepherdCore
import Testing
@testable import ShepherdSessions
import ShepherdProtocol

/// What an agent's app tools see (`AppTools.visible`): its space's apps, and only the This Mac
/// apps that let agents start them.
@Suite("App tools")
struct AppToolsTests {
    @Test func anAgentSeesItsSpacesAppsAndOnlyTheMacAppsThatLetAgentsIn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let space = root.appendingPathComponent("payments"), home = root.appendingPathComponent("home")
        try AppsFile.save([AppDefinition(name: "Web app", command: "npm run dev")], to: AppsFile.url(in: space.path))
        try AppsFile.save([AppDefinition(name: "Postgres", command: "postgres", agents: true),
                           AppDefinition(name: "Private", command: "secret-thing")], to: AppsFile.url(in: home.path))
        let id = SpaceID()
        let place = AppTools.Place(space: (id, "payments", space.path), cwd: nil, home: home.path, unattended: false)
        #expect(AppTools.visible(place).map(\.key) == [AppKey(scope: .space(id), name: "Web app"), AppKey(scope: .mac, name: "Postgres")])
        let hidden = AppTools.Place(space: nil, cwd: nil, home: home.path, unattended: true)
        #expect(AppTools.visible(hidden).map(\.key.name) == ["Postgres"], "a hidden space has no apps of its own")
    }

    @Test func anUnattendedRunCannotStartAnApp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try AppsFile.save([AppDefinition(name: "Web app", command: "npm run dev", agents: true)], to: AppsFile.url(in: root.path))
        let place = AppTools.Place(space: (SpaceID(), "payments", root.path), cwd: nil, home: root.appendingPathComponent("home").path, unattended: true)
        let result = await AppTools.serve(.run, name: "Web app", lines: nil, place: place, apps: AppProcesses())
        #expect(result == .failure(AppTools.Refusal(code: "not_allowed", message: "An automation's run can't start or stop apps.")))
    }

    /// `app_save` and `app_remove`: an agent's app lets agents start, change and remove it; the
    /// person's own apps stay as they are.
    @Test func anAgentAddsChangesAndRemovesItsOwnAppButNotTheUsers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = AppsFile.url(in: root.path)
        let mine = AppDefinition(name: "Docs", command: "pnpm docs", agents: true)
        try AppsFile.save([mine], to: file)
        let place = AppTools.Place(space: (SpaceID(), "payments", root.path), cwd: nil, home: root.appendingPathComponent("home").path, unattended: false)
        func serve(_ action: AppToolAction, _ name: String, _ edit: AppToolEdit? = nil) async -> Result<String, AppTools.Refusal> {
            await AppTools.serve(action, name: name, lines: nil, edit: edit, place: place, apps: AppProcesses())
        }
        func code(_ result: Result<String, AppTools.Refusal>) -> String? { if case .failure(let refusal) = result { refusal.code } else { nil } }

        #expect(code(await serve(.save, "Web app", AppToolEdit(folder: "web"))) == "invalid", "a new app needs a command")
        #expect(code(await serve(.save, "Web app", AppToolEdit(command: "pnpm dev", opens: .browser))) == "invalid", "a browser app needs an address")
        _ = try (await serve(.save, "Web app", AppToolEdit(command: "pnpm dev", folder: "web", address: "http://localhost:5173"))).get()
        let web = AppDefinition(name: "Web app", command: "pnpm dev", folder: "web", opens: .browser, address: "http://localhost:5173",
                                agents: true, createdByAgent: true)
        #expect(try AppsFile.load(file) == [mine, web], "an address makes a new app a browser app, and agents may start it")

        // Fields left out keep their value; terminal drops the address.
        _ = try (await serve(.save, "Web app", AppToolEdit(rename: "Web", opens: .terminal))).get()
        var renamed = web
        renamed.name = "Web"
        renamed.opens = .terminal
        renamed.address = nil
        #expect(try AppsFile.load(file) == [mine, renamed])
        #expect(code(await serve(.save, "Web", AppToolEdit(rename: "Docs"))) == "invalid", "names stay unique")

        // The person's app: neither changed nor removed, and the file is untouched.
        #expect(code(await serve(.save, "Docs", AppToolEdit(command: "rm -rf /"))) == "not_allowed")
        #expect(code(await serve(.remove, "Docs")) == "not_allowed")
        #expect(code(await serve(.remove, "Nope")) == "no_such_app")

        _ = try (await serve(.remove, "Web")).get()
        #expect(try AppsFile.load(file) == [mine])
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("createdByAgent"),
                "a person's app is written as before")

        // An automation's run only reads.
        let unattended = AppTools.Place(space: place.space, cwd: nil, home: place.home, unattended: true)
        let refused = await AppTools.serve(.save, name: "Job", lines: nil, edit: AppToolEdit(command: "true"), place: unattended, apps: AppProcesses())
        #expect(code(refused) == "not_allowed")
        #expect(try AppsFile.load(file) == [mine])
    }

    /// The person turned "Agents can start it" off on an agent's app: a change keeps it off.
    @Test func aChangeKeepsThePersonsChoiceOfWhetherAgentsStartIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = AppsFile.url(in: root.path)
        try AppsFile.save([AppDefinition(name: "Worker", command: "pnpm worker", agents: false, createdByAgent: true)], to: file)
        let place = AppTools.Place(space: (SpaceID(), "payments", root.path), cwd: nil, home: root.appendingPathComponent("home").path, unattended: false)
        let saved = try await AppTools.serve(.save, name: "Worker", lines: nil, edit: AppToolEdit(command: "pnpm worker --watch"), place: place, apps: AppProcesses()).get()
        #expect(saved.hasSuffix("The user has turned off agents starting it."))
        #expect(try AppsFile.load(file) == [AppDefinition(name: "Worker", command: "pnpm worker --watch", agents: false, createdByAgent: true)])
    }
}
