import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A thread whose engine can't be started (its harness isn't installed, or its folder is gone): its snapshot says why, never
/// "starting" for ever, and one waiting only for its harness starts again once that is installed.
@Suite("A thread that could not start", .mainActorExclusive, .integrationTimeLimit)
@MainActor
struct RefusedStartTests {
    private struct Rig {
        let host: ScratchServer
        let client: RemoteHostClient
        let agent: Agent
        let folder: URL
        var server: SessionServer { host.server }

        func snapshot() async throws -> NativeThreadSnapshot? {
            try await client.nativeThread(agentID: agent.id, request: .snapshot()).snapshotValue
        }

        /// What the thread reads as, `nil` while the host only says it is starting.
        func presented() async -> NativeThreadSnapshot? { (try? await snapshot()) ?? nil }

        func serves() async throws {
            try await eventually("the thread to serve") {
                await presented().map { $0.startProblem == nil && !$0.isPreview && !$0.piSessionID.isEmpty } == true
            }
        }

        func problem() async throws -> NativeStartProblem {
            var found: NativeStartProblem?
            try await eventually("the thread to say why it can't start") {
                found = await presented()?.startProblem
                return found != nil
            }
            return try #require(found)
        }

        func says(_ kind: NativeStartProblem.Kind) async throws {
            try await eventually("the thread to say \(kind.rawValue)") { await presented()?.startProblem?.kind == kind }
        }

        /// The idle thread's engine stopped as a move to a new build stops it, its conversation and queue kept.
        func stopEngine() async throws {
            let session = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.leaves.first?.sessionID)
            await server.stopKeepingAgent(sessionID: session)
            try await eventually("the engine to stop") { await server.sessionInfo(sessionID: session)?.isAlive != true }
        }

        func stop() {
            client.disconnect()
            host.stop()
        }
    }

    nonisolated private static let programs: [(AgentEngine, String)] = [
        (.claude, "claude"), (.muse, "Helpers/muse"), (.codex, CodexInstallation.program), (.antigravity, AntigravityInstallation.program),
        (.kestrel, "Helpers/kestrel"),
    ]

    nonisolated static func install(_ engine: AgentEngine, in dir: URL) throws {
        let root = dir.appendingPathComponent("harnesses/\(engine.rawValue)")
        let program = try #require(programs.first { $0.0 == engine }?.1)
        // Muse's versions are its maker's own shape.
        let version = engine == .muse ? "1.0.0-R1.1" : "1.0.0"
        let executable = root.appendingPathComponent("versions/\(version)/\(program)")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try Data(#"{"active":"\#(version)"}"#.utf8).write(to: root.appendingPathComponent("current.json"), options: .atomic)
    }

    nonisolated fileprivate static func uninstall(_ engine: AgentEngine, in dir: URL) throws {
        try FileManager.default.removeItem(at: dir.appendingPathComponent("harnesses/\(engine.rawValue)"))
    }

    /// `managed`: a build that downloads Pi and Kestrel too.
    private func rig(_ engine: AgentEngine, managed: Bool = false) async throws -> Rig {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("refused")
        #if SHEPHERD_MANAGED_ENGINES
        let runs = managed ? PiEngine.managed(root: dir.appendingPathComponent("harnesses")) : PiSetup.app.engine
        #else
        let runs = PiSetup.app.engine
        #endif
        let h = try ScratchServer(dir: dir, pi: PiSetup(engine: runs, home: dir.appendingPathComponent("pi"), userHome: dir.path))
        h.server.harnesses = [engine: StubbedHarness(id: engine)]
        h.server.serveStubThreads()
        let folder = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "acme-web", path: dir.path)
        try await h.server.addSpace(space)
        let id = AgentID()
        let pane = LeafPane(cwd: folder.path, agentID: id)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: "Idle", spaceID: space.id, tabID: tab.id, paneID: pane.id, model: "fixture/fixture")
        agent.engine = engine == .pi ? nil : engine
        try await h.server.addAgent(agent, withTab: tab)
        let path = dir.appendingPathComponent("h.sock").path
        let tokenURL = dir.appendingPathComponent("remote-token")
        try h.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        return Rig(host: h, client: client, agent: agent, folder: folder)
    }

    private func sentence(_ name: String) -> String { "Install \(name) in Settings → \(name) to resume this thread." }

    @Test(arguments: [AgentEngine.claude, .muse, .codex, .antigravity])
    func aRestartThatFindsNoHarnessSaysSoAndStartsOnceItIsInstalled(engine: AgentEngine) async throws {
        let rig = try await rig(engine)
        defer { rig.stop() }
        try Self.install(engine, in: rig.host.dir)
        try await rig.serves()
        try await rig.stopEngine()
        try Self.uninstall(engine, in: rig.host.dir)

        await #expect(throws: AgentStartFailure.self) {
            _ = try await rig.server.respawnAgent(AgentSpawn(agent: rig.agent, cwd: "", settings: AgentLaunchSettings()))
        }
        let problem = try await rig.problem()
        #expect(problem.kind == .harnessMissing)
        #expect(problem.title(for: engine) == sentence(rig.server.harnessName(engine)))

        // A change that installs nothing for it leaves it waiting.
        rig.server.harnessInstallationChanged()
        #expect(try await rig.problem().kind == .harnessMissing)

        try Self.install(engine, in: rig.host.dir)
        rig.server.harnessInstallationChanged()
        try await rig.serves()
    }

    #if SHEPHERD_MANAGED_ENGINES
    @Test func aManagedKestrelThreadStartsOnceKestrelIsInstalledAgain() async throws {
        let rig = try await rig(.kestrel, managed: true)
        defer { rig.stop() }
        #expect(try await rig.problem().title(for: .kestrel) == sentence(rig.server.harnessName(.kestrel)))
        try Self.install(.kestrel, in: rig.host.dir)
        rig.server.harnessInstallationChanged()
        try await rig.serves()
    }

    @Test func aManagedPiThreadWithoutPiSaysSo() async throws {
        let rig = try await rig(.pi, managed: true)
        defer { rig.stop() }
        let problem = try await rig.problem()
        #expect(problem.kind == .harnessMissing && problem.lines == [sentence("Pi")])
    }
    #endif

    @Test func openingAThreadWithoutItsHarnessSaysSoAndRetryStartsIt() async throws {
        let rig = try await rig(.claude)
        defer { rig.stop() }
        #expect(try await rig.problem().kind == .harnessMissing)
        // Retry while it is still missing says so again, and never reads as starting for ever.
        try await rig.client.agentAction(agentID: rig.agent.id, action: .restartPi(newConversation: false))
        #expect(try await rig.problem().kind == .harnessMissing)

        try Self.install(.claude, in: rig.host.dir)
        try await rig.client.agentAction(agentID: rig.agent.id, action: .restartPi(newConversation: false))
        try await rig.serves()
    }

    /// A hand-off's restore that gives up waiting on an engine still running leaves the thread on that engine.
    @Test func aStartGivenUpOnWhileItsEngineRunsKeepsThePaneOnIt() async throws {
        let rig = try await rig(.claude)
        defer { rig.stop() }
        try Self.install(.claude, in: rig.host.dir)
        try await rig.serves()
        func bound() -> SessionID? { rig.server.state.tabs.first { $0.id == rig.agent.tabID }?.layout.leaves.first?.sessionID }
        let session = try #require(bound())

        await rig.server.keepRefusedStart(rig.agent.id, error: AgentStartFailure(message: "It did not start in time."), silentOnly: true)
        #expect(bound() == session)
        #expect(await rig.server.sessionInfo(sessionID: session)?.isAlive == true)
        #expect(await rig.presented()?.startProblem == nil)
    }

    /// The new engine starts but its pane can't be saved: the thread says so rather than "starting" for ever.
    @Test func aStartItsPaneRefusesSaysWhy() async throws {
        let rig = try await rig(.claude)
        defer { rig.stop() }
        try Self.install(.claude, in: rig.host.dir)
        try await rig.serves()
        try await rig.stopEngine()
        let file = rig.host.stateURL.path
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file) }
        var spawn = AgentSpawn(agent: rig.agent, cwd: "", settings: AgentLaunchSettings())
        spawn.stillWanted = { (try? FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)) != nil }

        do {
            _ = try await rig.server.respawnAgent(spawn)
            Issue.record("the pane took the engine")
        } catch let failed as PaneBindingFailed {
            rig.server.killSession(failed.sessionID)
        }
        #expect(try await rig.problem().kind == .refused)
    }

    /// After a relaunch the pane holds no engine to keep the reason on: the thread still says it, and holds no message.
    @Test func aFirstStartItsPaneRefusesSaysWhyUntilRetried() async throws {
        let rig = try await rig(.claude)
        defer { rig.stop() }
        try Self.install(.claude, in: rig.host.dir)
        try await rig.serves()
        try await rig.stopEngine()
        let leaf = try #require(rig.server.state.tabs.first { $0.id == rig.agent.tabID }?.layout.leaves.first)
        try await rig.server.updatePaneSession(tabID: rig.agent.tabID, paneID: leaf.id, sessionID: nil)
        let file = rig.host.stateURL.path
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file) }
        var spawn = AgentSpawn(agent: rig.agent, cwd: "", settings: AgentLaunchSettings())
        spawn.stillWanted = { (try? FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)) != nil }

        do {
            _ = try await rig.server.respawnAgent(spawn)
            Issue.record("the pane took the engine")
        } catch let failed as PaneBindingFailed {
            rig.server.killSession(failed.sessionID)
        }
        #expect(try await rig.problem().kind == .refused)
        // Refused, never "accepted" and held where nothing would send it.
        await #expect(throws: (any Error).self) {
            _ = try await rig.server.nativeThread(agentID: rig.agent.id, request: .send(
                expectedSessionID: rig.agent.effectivePiSessionID, generation: SessionServer.startProblemGeneration,
                operationID: UUID(), text: "hello", delivery: .followUp))
        }

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file)
        try await rig.client.agentAction(agentID: rig.agent.id, action: .restartPi(newConversation: false))
        try await rig.serves()
    }

    @Test func aStoppedThreadWhoseFolderIsGoneSaysSoAndNothingMakesItAgain() async throws {
        let rig = try await rig(.claude)
        defer { rig.stop() }
        try Self.install(.claude, in: rig.host.dir)
        try await rig.serves()
        try await rig.stopEngine()
        try FileManager.default.removeItem(at: rig.folder)

        _ = try await rig.server.respawnAgent(AgentSpawn(agent: rig.agent, cwd: "", settings: AgentLaunchSettings()))
        let problem = try await rig.problem()
        #expect(problem.kind == .folderMissing)
        // The line names the thread's own harness, never pi.
        #expect(problem.lines == ["Shepherd won't start \(rig.server.harnessName(.claude)): folder missing: \(rig.folder.path)"])
        #expect(!FileManager.default.fileExists(atPath: rig.folder.path))
    }

    /// The user's case: both gone, then the harness comes back.
    @Test func installingTheHarnessOfAThreadWhoseFolderIsGoneThenSaysTheFolderIsMissing() async throws {
        let rig = try await rig(.claude)
        defer { rig.stop() }
        try FileManager.default.removeItem(at: rig.folder)
        #expect(try await rig.problem().kind == .harnessMissing)
        try Self.install(.claude, in: rig.host.dir)
        rig.server.harnessInstallationChanged()
        try await rig.says(.folderMissing)
        #expect(!FileManager.default.fileExists(atPath: rig.folder.path))
    }
}

/// The host becoming the next build (`HostHandoff`): an idle thread's engine is replaced only when its replacement can start,
/// and a thread the build before left stopped is not left "starting". Each in a process of its own: a server handed over from
/// is frozen for good.
@Suite("A thread that could not start, across an update", .integrationTimeLimit)
struct RefusedStartHandoffTests {
    /// A Claude Code thread served by the stub, with Claude Code installed.
    private static func claudeThread(on h: ScratchServer) async throws -> (Agent, SessionID) {
        try StubPi.installAsEngine()
        h.server.harnesses = [.claude: StubbedHarness(id: .claude)]
        try RefusedStartTests.install(.claude, in: h.server.pi.home.deletingLastPathComponent())
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let id = AgentID()
        let pane = LeafPane(cwd: h.dir.path, agentID: id)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: "Idle", spaceID: space.id, tabID: tab.id, paneID: pane.id, model: "fixture/fixture")
        agent.engine = .claude
        try await h.server.addAgent(agent, withTab: tab)
        let server = h.server, made = agent
        let info = try #require(try await server.respawnAgent(AgentSpawn(agent: made, cwd: "", settings: AgentLaunchSettings())))
        try await eventually("the thread to serve") { await server.threadServes(sessionID: info.id) }
        return (made, info.id)
    }

    private static func session(_ agent: Agent, on server: SessionServer) -> SessionID? {
        server.state.tabs.first { $0.id == agent.tabID }?.layout.leaves.first?.sessionID
    }

    @Test func anEngineIsKeptWhileItsHarnessIsMissingAndMovesOnceItIsInstalled() async {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let (agent, session) = try await RefusedStartHandoffTests.claudeThread(on: old)
                let next = try await HostHandoffTests.handOver(old) { $0.harnesses = [.claude: StubbedHarness(id: .claude)] }
                defer { next.stop() }
                let server = next.server, root = server.pi.home.deletingLastPathComponent()
                try RefusedStartTests.uninstall(.claude, in: root)
                #expect(await server.enqueueValue { !server.canRefreshEngine(session, idleFor: .zero) })
                #expect(await server.sessionInfo(sessionID: session)?.isAlive == true)

                try RefusedStartTests.install(.claude, in: root)
                let refresh = Task {
                    await server.refreshAdoptedEngines(every: .milliseconds(20), idleFor: .zero) {
                        AgentSpawn(agent: $0, cwd: "", settings: AgentLaunchSettings())
                    }
                }
                defer { refresh.cancel() }
                try await eventually("the thread to move to a new engine") {
                    guard let moved = RefusedStartHandoffTests.session(agent, on: server), moved != session else { return false }
                    return await server.threadServes(sessionID: moved)
                }
            }
        }
    }

    @Test func aStoppedThreadStillReadsStoppedInTheNextBuild() async {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let (agent, session) = try await RefusedStartHandoffTests.claudeThread(on: old)
                await old.server.stopKeepingAgent(sessionID: session)
                try await eventually("the engine to stop") { await old.server.sessionInfo(sessionID: session)?.isAlive != true }

                // As one that stopped on its own is handed over.
                let next = try await HostHandoffTests.handOver(old, edit: { handoff in
                    for index in handoff.held.kept.indices { handoff.held.kept[index].problem = NativeStartProblem(kind: .stopped) }
                })
                defer { next.stop() }
                try await eventually("its row to say stopped") {
                    next.server.state.agents.first { $0.id == agent.id }?.harnessStopped == true
                }
            }
        }
    }

    @Test func aThreadTheBuildBeforeLeftStoppedStartsWhenItIsOpened() async {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let (agent, session) = try await RefusedStartHandoffTests.claudeThread(on: old)
                await old.server.stopKeepingAgent(sessionID: session)
                try await eventually("the engine to stop") { await old.server.sessionInfo(sessionID: session)?.isAlive != true }

                let next = try await HostHandoffTests.handOver(old) { $0.harnesses = [.claude: StubbedHarness(id: .claude)] }
                defer { next.stop() }
                let server = next.server
                await server.serveStubThreads()
                let path = next.dir.appendingPathComponent("h.sock").path
                let tokenURL = next.dir.appendingPathComponent("remote-token")
                try server.startLocalListener(path: path, tokenURL: tokenURL)
                let client = RemoteHostClient(localSocket: path)
                let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
                defer { client.disconnect() }
                try await eventually("opening it to start it") {
                    _ = try? await client.nativeThread(agentID: agent.id, request: .snapshot())
                    guard let started = RefusedStartHandoffTests.session(agent, on: server), started != session else { return false }
                    return await server.threadServes(sessionID: started)
                }
            }
        }
    }
}
