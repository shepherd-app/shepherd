import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Anthropic's usage limit mid-turn on the background host, with the app as its client over
/// `host.sock`: the host's turn errors and banners are wired as `Shepherd --host` wires them
/// (`HostStores.serveTurnErrors`, `ThreadBanners.observeServer`). The stub pi's "limit" turn fails
/// with the 429 and, continued from its checkpoint, answers "Recovered: …".
@Suite("A usage limit on the background host", .mainActorExclusive)
@MainActor
struct UsageLimitHostTests {
    @MainActor struct Setup {
        let host: ScratchServer
        let vm: ShepherdViewModel
        let hosts: RemoteHostStore
        let connection: RemoteHostStore.Connection
        let ref: RemoteAgentRef
        let banners: Locked<[AgentBanner]>
        let observer: ThreadBanners
        let clientDir: URL

        func stop() {
            for connection in hosts.allConnections { hosts.removeHost(id: connection.id) }
            try? FileManager.default.removeItem(at: clientDir)
            host.stop()
        }

        func snapshot(_ other: RemoteAgentRef? = nil) async throws -> NativeThreadSnapshot? {
            if case .snapshot(let value)? = try? await hosts.nativeThread(other ?? ref, request: .snapshot()) { return value }
            return nil
        }

        /// Another thread on the same account, whose first turn is `prompt`.
        @MainActor func thread(_ prompt: String) async throws -> RemoteAgentRef {
            let before = Set(host.server.state.agents.map(\.id))
            vm.openNewThread(in: try #require(host.server.state.spaces.first).id)
            vm.newThread.prompt = prompt
            try await eventuallyOnMain("the host's defaults") { vm.newThread.blocker(vm) == nil }
            vm.newThread.send(vm)
            try await eventuallyOnMain("the host's next thread", timeout: .seconds(20)) {
                vm.selectedAgentID.map { id in !before.contains(id) && host.server.state.agents.contains { $0.id == id } } == true
            }
            return RemoteAgentRef(hostID: connection.id, agentID: try #require(vm.selectedAgentID))
        }

        /// How many of a settled thread's replies failed, once its last reply is `last` (an error when nil).
        func failures(_ other: RemoteAgentRef, endingIn last: String?) async throws -> Int? {
            guard let thread = try await snapshot(other), !thread.running, let reply = thread.messages.last,
                  last.map({ reply.blocks.first?.text == $0 }) ?? (reply.status == "error") else { return nil }
            return thread.messages.filter { $0.status == "error" }.count
        }
    }

    /// `accounts`: two saved Anthropic accounts with rotation on (the second one active), else none.
    func start(accounts: Bool, prompt: String = "limit now") async throws -> Setup {
        try StubPi.installAsEngine()
        _ = NSApplication.shared
        let host = try ScratchServer()
        host.server.serveThreads(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "anthropic/claude-fixture-4", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        // Its own conversation for each thread, as pi has: two that fail in the same millisecond are otherwise one failure.
        try Data(#"{"sessionIdFromArgs": true}"#.utf8).write(to: host.dir.appendingPathComponent("stub-pi-startup.json"))
        let pi = host.server.pi
        try FileManager.default.createDirectory(at: pi.files.directory, withIntermediateDirectories: true)
        // The home is the whole process's: an earlier test's switch would still be moments ago.
        for name in ["auth.json", PiAccounts.fileName] {
            let file = pi.files.directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        if accounts {
            let auth = PiSettingsFile(url: pi.files.directory.appendingPathComponent("auth.json"))
            let saved = PiAccounts(home: pi.files)
            _ = try auth.update { $0["anthropic"] = ["type": "oauth", "refresh": "A1"]; return [] }
            try saved.beginAdding("anthropic")
            _ = try auth.update { $0["anthropic"] = ["type": "oauth", "refresh": "B1"]; return [] }
            _ = try saved.landed("anthropic", adding: true)
            try saved.setRotate("anthropic", true)
        }
        // As `Shepherd --host` does: its turn errors, then its banners.
        HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
                   subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi),
                   yourPi: YourPiModel(pi: pi), remoteSignIns: RemoteSignIns()).serveTurnErrors(on: host.server)
        let banners = Locked<[AgentBanner]>([])
        let observer = ThreadBanners(server: host.server, state: { host.server.state }, sink: .init(
            post: { banner in banners.withValue { $0.append(banner) } }, remove: { _ in },
            isWatching: { _ in false }, notifyOnTurnFinished: { true }))
        // A busy machine can take longer to hand over the checkpoint than a person should wait for the banner.
        observer.checkpointDelay = defaultWaitTimeout
        observer.observeServer()

        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let space = Space(name: "acme-web", path: host.dir.path)
        try await host.server.addSpace(space)
        let (vm, hosts, _, connection, clientDir, _) = try await LocalClientTests.app(socket: socket, token: token, host: host)

        vm.openNewThread(in: space.id)
        vm.newThread.prompt = prompt
        try await eventuallyOnMain("the host's defaults") { vm.newThread.blocker(vm) == nil }
        vm.newThread.send(vm)
        try await eventuallyOnMain("the host's new thread", timeout: .seconds(20)) {
            vm.selectedAgentID.map { id in host.server.state.agents.contains { $0.id == id } } == true
        }
        let ref = RemoteAgentRef(hostID: connection.id, agentID: try #require(vm.selectedAgentID))
        return Setup(host: host, vm: vm, hosts: hosts, connection: connection, ref: ref, banners: banners, observer: observer,
                     clientDir: clientDir)
    }

    /// The status extension's reports, which the stub pi doesn't send itself.
    func report(_ status: AgentStatus, for s: Setup) throws {
        s.host.server.extensionPeerCheck = { _, _ in true }
        try ExtensionClient(path: s.host.socketPath).send(.setAgentStatus(agentID: s.ref.agentID, status: status))
    }

    @Test func withNoOtherAccountTheTurnFailsVisiblyWithRetry() async throws {
        let s = try await start(accounts: false)
        defer { s.stop() }
        try report(.working, for: s)
        try await eventuallyAsync("the failed turn in the app's thread", timeout: .seconds(10)) {
            guard let thread = try await s.snapshot() else { return false }
            return !thread.running && thread.messages.last?.status == "error"
                && thread.messages.last?.blocks.contains { $0.text.contains("rate_limit_error") } == true
        }
        try report(.done, for: s)
        try await eventuallyOnMain("the app's row to read failed") {
            s.connection.state.agents.first { $0.id == s.ref.agentID }?.lastFailure?.contains("rate_limit_error") == true
        }
        #expect(s.vm.failedTurns.contains(s.ref.agentID), "the push that said done said it failed, so the app's banner does too")
        try await eventuallyOnMain("the host's Turn failed banner") {
            s.banners.current.contains { $0.subtitle == "Turn failed" && $0.actions.contains(.retry) && $0.recovery != nil }
        }
        #expect(s.vm.threadStores.existing(for: s.ref.agentID)?.notice == nil, "no account switched")
    }

    @Test func withAnotherAccountItSwitchesAndTheTurnGoesOn() async throws {
        let s = try await start(accounts: true)
        defer { s.stop() }
        let line = PiAuthText.switched("anthropic", (from: "Account 2", to: "Account 1"))
        try await eventuallyOnMain("the thread to say it switched", timeout: .seconds(10)) {
            s.vm.threadStores.existing(for: s.ref.agentID)?.notice == line
        }
        try await eventuallyAsync("the turn to go on and finish on the new account", timeout: .seconds(10)) {
            guard let thread = try await s.snapshot() else { return false }
            return !thread.running && thread.messages.last?.blocks.first?.text == "Recovered: limit now"
        }
        let auth = try Data(contentsOf: s.host.server.pi.files.directory.appendingPathComponent("auth.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: auth) as? [String: Any])
        #expect((json["anthropic"] as? [String: Any])?["refresh"] as? String == "A1")
    }

    @Test func threadsThatHitTheLimitTogetherAllGoOn() async throws {
        let s = try await start(accounts: true)
        defer { s.stop() }
        let second = try await s.thread("limit too")
        try await eventuallyAsync("both turns to finish on the new account", timeout: .seconds(20)) {
            let first = try await s.failures(s.ref, endingIn: "Recovered: limit now")
            let other = try await s.failures(second, endingIn: "Recovered: limit too")
            return first != nil && other != nil
        }
        #expect(try await s.failures(s.ref, endingIn: "Recovered: limit now") == 1)
        #expect(try await s.failures(second, endingIn: "Recovered: limit too") == 1)
        let auth = try Data(contentsOf: s.host.server.pi.files.directory.appendingPathComponent("auth.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: auth) as? [String: Any])
        #expect((json["anthropic"] as? [String: Any])?["refresh"] as? String == "A1", "one switch: a second would be back on B1")
        #expect(PiAccounts(home: s.host.server.pi.files).lists()["anthropic"]?.accounts.filter { $0.limitedUntil != nil }.count == 1)
    }

    @Test func aTurnThatHitsTheNewAccountsLimitAtOnceIsContinuedOnlyOnce() async throws {
        let s = try await start(accounts: true, prompt: "limit again")
        defer { s.stop() }
        try await eventuallyAsync("the continued turn to fail too", timeout: .seconds(20)) {
            try await s.failures(s.ref, endingIn: nil) == 2
        }
        // A later thread's whole continuation: a third try of the first would have gone out before it.
        let later = try await s.thread("limit later")
        try await eventuallyAsync("the later thread to finish", timeout: .seconds(20)) {
            try await s.failures(later, endingIn: "Recovered: limit later") != nil
        }
        #expect(try await s.failures(s.ref, endingIn: nil) == 2)
    }
}
