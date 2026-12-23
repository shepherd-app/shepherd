import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Settings ▸ Skills over the listener: a client reads the host's skills, looks up a repository,
/// installs from it on the host, turns a skill off and removes it with undo, and the host's GUI
/// hears about every change a client makes (and nothing else).
@Suite("Remote skills", .integrationTimeLimit)
struct RemoteSkillsTests {
    static func repository() throws -> URL {
        try makeScratchRepo(files: [
            "skills/pdf/SKILL.md": "---\nname: pdf\ndescription: Read, fill, merge and split PDFs.\n---\n# PDF\n",
            "skills/docx/SKILL.md": "---\nname: docx\ndescription: Create and edit Word documents.\n---\n# Word\n",
        ])
    }

    /// A host's skills answer carries what its own pi loads from elsewhere, for the client's
    /// read-only groups; a change's answer does too, so they never drop off the page.
    @Test func aClientSeesTheSkillsTheHostsPiLoadsFromElsewhere() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let pi = PiSkills(agentDirectory: "~/.pi/agent", skills: [
            PiSkill(name: "review", summary: "Reviews a diff.", path: "~/.pi/agent/skills/review/SKILL.md", origin: .agentDirectory),
            PiSkill(name: "postgres", summary: "Query plans.", path: "~/.pi/agent/npm/node_modules/@acme/db/postgres/SKILL.md",
                    origin: .package, package: "@acme/db"),
        ])
        host.server.skills.piSkills = { _ in pi }
        let client = try await host.typed()
        defer { client.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.piSkillsCapability))
        guard case .skills(let fetched) = try await client.skills() else { Issue.record("expected the host's skills"); return }
        #expect(fetched.pi == pi)
        guard case .skills(let configured) = try await client.skills(.configure(autoUpdate: true)) else {
            Issue.record("expected the host's skills")
            return
        }
        #expect(configured.pi == pi)
    }

    @Test func aClientInstallsTurnsOffAndRemovesTheHostsSkills() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let heard = Locked<[SkillsSnapshot]>([])
        host.server.onSkillsChanged = { snapshot in heard.withValue { $0.append(snapshot) } }
        let client = try await host.typed()
        defer { client.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.skillsCapability))
        let repo = try "file://" + Self.repository().path

        guard case .skills(let empty) = try await client.skills() else { Issue.record("expected the host's skills"); return }
        #expect(empty.skills.isEmpty)
        #expect(empty.directory.hasSuffix("agent-skills"))

        guard case .repo(let found) = try await client.skills(.lookUp(repo: repo)) else { Issue.record("expected the repository"); return }
        #expect(found.skills.map(\.name) == ["docx", "pdf"])

        guard case .skills(let installed) = try await client.skills(.install(repo: repo, paths: ["skills/pdf"], commit: found.commit,
                                                                          invocation: .slashOnly)) else {
            Issue.record("expected the host's skills")
            return
        }
        #expect(installed.skill("pdf")?.invocation == .slashOnly)
        let onDisk = host.host.dir.appendingPathComponent("agent-skills/pdf/SKILL.md")
        #expect(FileManager.default.fileExists(atPath: onDisk.path))

        guard case .skills(let off) = try await client.skills(.setOn(name: "pdf", on: false)) else { Issue.record("expected skills"); return }
        #expect(off.skill("pdf")?.isOn == false)
        #expect(!FileManager.default.fileExists(atPath: onDisk.path))

        guard case .skills(let removed) = try await client.skills(.remove(name: "pdf")) else { Issue.record("expected skills"); return }
        #expect(removed.skills.isEmpty)
        guard case .skills(let restored) = try await client.skills(.restore(name: "pdf")) else { Issue.record("expected skills"); return }
        #expect(restored.skill("pdf")?.isOn == false)
        #expect(host.server.skills.snapshot() == restored)

        try await eventually("the GUI to hear all four changes") { heard.current.count == 4 }
        #expect(heard.current.last == restored)
    }

    @Test func readingOrLookingUpTellsTheGUINothing() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let heard = Locked<Int>(0)
        host.server.onSkillsChanged = { _ in heard.withValue { $0 += 1 } }
        let client = try await host.typed()
        defer { client.disconnect() }
        let repo = try "file://" + Self.repository().path
        _ = try await client.skills(.fetch)
        _ = try await client.skills(.lookUp(repo: repo))
        // A change afterwards is heard, so the two reads before it weren't.
        _ = try await client.skills(.configure(autoUpdate: true))
        try await eventually("the GUI to hear the change") { heard.current == 1 }
        #expect(heard.current == 1)
    }

    /// The host's daily update check finds a newer commit: this Mac's app is told, so its Skills
    /// page reads it again.
    @Test func anUpdateTheHostFindsReachesThisMacsApp() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let path = host.host.dir.appendingPathComponent("h.sock").path, tokenURL = host.host.dir.appendingPathComponent("local-token")
        try host.server.startLocalListener(path: path, tokenURL: tokenURL)
        let app = RemoteHostClient(localSocket: path)
        let heard = Locked<[RemoteSettingsPage]>([])
        app.onSettingsChanged = { page in heard.withValue { $0.append(page) } }
        _ = try await app.connect(host: "", port: 0, token: try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                                  clientName: "Shepherd", capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.localThreadsCapability])
        defer { app.disconnect() }
        let repository = try Self.repository()
        let repo = "file://" + repository.path
        guard case .repo(let found) = try await app.skills(.lookUp(repo: repo)) else { Issue.record("expected the repository"); return }
        _ = try await app.skills(.install(repo: repo, paths: ["skills/pdf"], commit: found.commit, invocation: nil))
        try await eventually("the install heard") { heard.current == [.skills] }
        try "---\nname: pdf\ndescription: Read and fill PDFs.\n---\n# PDF v2\n".write(
            to: repository.appendingPathComponent("skills/pdf/SKILL.md"), atomically: true, encoding: .utf8)
        try git(["commit", "-qam", "pdf v2"], in: repository)

        host.server.checkSkillUpdatesIfDue()

        try await eventually("the update heard") { heard.current == [.skills, .skills] }
        #expect(host.server.skills.snapshot().skill("pdf")?.update != nil)
    }

    /// A look-up stuck in git holds up no request that needs no git.
    @Test func skillsAreReadAndChangedWhileGitIsStuck() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        // A git server that takes the request and never answers, until it is stopped.
        let stuck = try LoopbackServer { fd in while LoopbackServer.readExactly(fd, 1) != nil {} }
        defer { stuck.stop() }
        let client = try await host.typed()
        defer { client.disconnect() }
        let lookUp = Task { try await client.skills(.lookUp(repo: "http://127.0.0.1:\(stuck.port)/skills.git")) }
        try await eventually("git to reach the server") { stuck.connections.current > 0 }

        guard case .skills = try await client.skills(.fetch) else { Issue.record("expected the host's skills"); return }
        guard case .skills = try await client.skills(.configure(autoUpdate: true)) else { Issue.record("expected skills"); return }

        stuck.stop()
        await #expect(throws: (any Error).self) { _ = try await lookUp.value }
    }

    /// An update still waiting behind git when its skill is removed doesn't bring it back.
    @Test func aSkillRemovedWhileItsUpdateWaitsForGitStaysRemoved() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let repo = try "file://" + Self.repository().path
        try host.server.skills.install(repo: repo, paths: ["skills/pdf"], commit: nil, invocation: nil)
        let stuck = try LoopbackServer { fd in while LoopbackServer.readExactly(fd, 1) != nil {} }
        defer { stuck.stop() }
        let raw = try await host.raw()
        try raw.send(.skills(id: 1, request: .lookUp(repo: "http://127.0.0.1:\(stuck.port)/skills.git")))
        try await eventually("git to reach the server") { stuck.connections.current > 0 }

        try raw.send(.skills(id: 2, request: .install(repo: repo, paths: ["skills/pdf"], commit: nil, invocation: nil)))
        try raw.send(.skills(id: 3, request: .remove(name: "pdf")))
        _ = try await raw.frames { if case .skills(3, _) = $0 { true } else { false } }
        stuck.stop()

        let frames = try await raw.frames { if case .skills(2, _) = $0 { true } else { false } }
        guard case .skills(_, .skills(let updated))? = frames.last else { Issue.record("expected the host's skills"); return }
        #expect(updated.skills.isEmpty)
        #expect(host.server.skills.snapshot().skills.isEmpty)
    }

    @Test func aSkillTheHostDoesntHaveIsRefused() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let raw = try await host.raw()

        try raw.send(.skills(id: 7, request: .setOn(name: "nothing", on: false)))

        guard case .error(7, let code, _) = try await raw.next() else { Issue.record("expected an error"); return }
        #expect(code == "no_such_skill")
    }
}
