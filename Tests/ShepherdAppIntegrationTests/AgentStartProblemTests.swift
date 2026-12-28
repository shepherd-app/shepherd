import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// A pi that stops, before it serves or on its own after, keeps its agent, through
/// the real view model and the stub pi launched the way the app launches pi: the pane stays with
/// its thread, which says why, the sidebar row reads "can't start", and Retry starts pi again.
@Suite("Agent start problems", .mainActorExclusive)
@MainActor
struct AgentStartProblemTests {
    /// Makes every stub pi started in `dir` from now on start as `config` says (`stub-pi.py`).
    private static func configurePi(in dir: URL, _ config: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: config).write(to: dir.appendingPathComponent("stub-pi-startup.json"))
    }

    private static func healPi(in dir: URL) throws {
        try FileManager.default.removeItem(at: dir.appendingPathComponent("stub-pi-startup.json"))
    }

    /// The stub pi's history, as pi would have written it into the agent's session file.
    static func writeStubHistory(sessionID: String, cwd: String, sessionsRoot: URL) throws {
        let directory = PiSessionFile.projectDirectory(forCwd: cwd, sessionsRoot: sessionsRoot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"\#(PiSessionFolder.realPath(cwd))"}"#,
            #"{"type":"message","id":"e0","parentId":null,"timestamp":"2026-09-24T00:00:01.000Z","message":{"role":"user","content":"Hello!","timestamp":1733234567890}}"#,
            #"{"type":"message","id":"e1","parentId":"e0","timestamp":"2026-09-24T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Hello! How can I help?"}],"provider":"anthropic","model":"claude-sonnet-4-20250514","stopReason":"stop","timestamp":1733234567891}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: directory.appendingPathComponent("2026-09-24T00-00-00-000Z_\(sessionID).jsonl"))
    }

    nonisolated struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let config: [String: String]
        let kind: NativeStartProblem.Kind
        var testDescription: String { name }
    }

    nonisolated static let cases: [Case] = [
        Case(name: "not signed in", config: [
            "exit": "1",
            "stderr": "\u{1B}[31mNo models available. Use /login to log into a provider via OAuth or API key. See:\n  /pi/docs/providers.md\u{1B}[39m",
        ], kind: .notSignedIn),
        Case(name: "an extension failed to load", config: [
            "exit": "1",
            "stderr": "\u{1B}[31mError: Failed to load extension \"/x/broken.ts\": SyntaxError: Unexpected token\u{1B}[39m\n\u{1B}[33mHint: Start without extensions using \"pi -ne\".\u{1B}[39m",
        ], kind: .extensionFailed),
        // pi goes on after its warning: Shepherd stops it.
        Case(name: "creating a new session in place of the one it resumes", config: ["newSession": "1"], kind: .resumedAsNew),
    ]

    /// A restored agent whose pi stops while it starts keeps its pane, its history from disk and
    /// its place, says why, and comes up on Retry once pi can start.
    @Test(arguments: cases)
    func aRestoredAgentWhosePiCannotStartWaitsWithItsReasonUntilRetry(_ c: Case) async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        try Self.configurePi(in: app.dir, c.config)
        let space = Fixture.space(path: app.dir.path)
        let agent = Fixture.agent("worker", in: space, piSession: SessionID())
        try Self.writeStubHistory(sessionID: agent.agent.effectivePiSessionID, cwd: space.path, sessionsRoot: app.server.pi.sessionsRoot)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let store = vm.threadStores.store(for: agent.agent.id)
        let server = app.server, id = agent.agent.id
        let preview = PiSessionFile.previewLoader(sessionID: agent.agent.effectivePiSessionID, cwd: space.path,
                                                  sessionsRoot: app.server.pi.sessionsRoot)
        let polling = Task { await store.run(request: { try await server.nativeThread(agentID: id, request: $0) }, preview: preview) }
        defer { polling.cancel(); store.stop() }
        let launches = { StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count }

        try await eventuallyOnMain("the thread to say why pi stopped", timeout: .seconds(20)) { store.startProblem != nil }
        #expect(store.startProblem?.kind == c.kind)
        #expect(store.startProblem?.lines.isEmpty == false)
        try await eventuallyOnMain("the agent to wait for Retry") { vm.cannotStart.contains(id) }
        #expect(!store.ready && !store.starting && !store.awaitingPi && !store.acceptsSend && store.loadError == nil)
        // A real snapshot can beat resumed-as-new stderr on the other pipe. Keep that history,
        // or wait for the disk preview if no snapshot landed, without requiring preview mode.
        try await eventuallyOnMain("the stopped thread's history") { !store.messages.isEmpty }
        #expect(store.messages.map(\.entryID) == ["user:1733234567890", "assistant:1733234567891"],
                "the thread keeps its history")
        #expect(vm.state.agents.contains { $0.id == id } && server.state.agents.contains { $0.id == id })
        // The row follows the host's batched state, which can land just after the reason.
        try await eventuallyOnMain("the row in Needs you") { vm.sidebarLists.needsYou.contains { $0.id == .local(id) } }
        if c.kind == .notSignedIn {
            // AgentNotSignedIn: it waits for a sign-in, in Needs you.
            let row = try #require(vm.sidebarLists.needsYou.first { $0.id == .local(id) })
            #expect(row.leading == .dot(.attention) && row.accessory == .reason("sign in"))
        } else {
            // It waits on the person too: its thread says why and offers Retry.
            let row = try #require(vm.sidebarLists.needsYou.first { $0.id == .local(id) })
            #expect(row.leading == .dot(.attention) && row.accessory == .reason("can't start"))
        }
        // A stopped agent's pane never starts pi again on its own.
        #expect(launches() == 1)

        try Self.healPi(in: app.dir)
        vm.retryAgentStart(id)
        #expect(store.startProblem == nil && store.starting, "Retry takes the banner away at once")
        #expect(!vm.cannotStart.contains(id))
        try await eventuallyOnMain("pi to serve after Retry", timeout: .seconds(20)) { store.ready }
        #expect(store.startProblem == nil && launches() == 2)
        #expect(store.messages.map(\.entryID) == ["user:1733234567890", "assistant:1733234567891"])
    }

    /// With its harness and its folder both gone, the banner asks for the harness: its Retry asks for no folder.
    @Test func retryOnAThreadAwaitingItsHarnessAsksForNoFolder() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let gone = app.dir.appendingPathComponent("gone").path
        let space = Fixture.space(path: app.dir.path)
        var fixture = Fixture.agent("worker", in: space, cwd: gone)
        fixture.agent.engine = .claude
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [fixture]))
        let id = fixture.agent.id, server = app.server
        let store = vm.threadStores.store(for: id)
        let polling = Task { await store.run { try await server.nativeThread(agentID: id, request: $0) } }
        defer { polling.cancel(); store.stop() }
        try await eventuallyOnMain("the thread to ask for its harness") { store.startProblem?.kind == .harnessMissing }

        // The banner's own button, which is what the person presses.
        AccessibilityNode.enable()
        vm.selectAgent(id)
        let window = OffscreenWindow(size: CGSize(width: 1100, height: 700), RootView(vm: vm))
        defer { window.close() }
        try await eventuallyOnMain("the banner's Retry") { window.layout(); return window.element("Retry") != nil }
        try window.press("Retry")
        #expect(vm.spacePickerTarget == nil)
        try await eventuallyOnMain("the thread to ask for its harness again") { store.startProblem?.kind == .harnessMissing }
    }

    /// A sign-in a client makes lands in the host's own store, not the app's: the host starts the waiting thread
    /// itself, so a phone's sign-in needs nothing from the Mac.
    @Test func aSignInTheHostServedStartsTheThreadWaitingForIt() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        try Self.configurePi(in: app.dir, ["exit": "1", "stderr": "No models available."])
        let space = Fixture.space(path: app.dir.path)
        let agent = Fixture.agent("worker", in: space, piSession: SessionID())
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let store = vm.threadStores.store(for: agent.agent.id)
        let server = app.server, id = agent.agent.id
        let polling = Task { await store.run(request: { try await server.nativeThread(agentID: id, request: $0) }) }
        defer { polling.cancel(); store.stop() }
        try await eventuallyOnMain("the thread to wait for a sign-in", timeout: .seconds(20)) { store.startProblem?.kind == .notSignedIn }

        try Self.healPi(in: app.dir)
        let auth = PiAuthStore(pi: server.pi)
        let host = try #require(app.host)
        host.restartOnSignIn(auth, on: server)
        _ = auth.landed("anthropic")
        try await eventuallyOnMain("pi to serve with no Retry pressed", timeout: .seconds(20)) { store.ready && store.startProblem == nil }
        await auth.landing?.value
    }

    /// A pi killed from outside while it works keeps the thread: the pane, the draft nobody sent
    /// and the queued follow-up all wait. The thread says it stopped, the row reads "stopped",
    /// and Retry starts pi on the same conversation with the queue paused.
    @Test func aServedAgentWhosePiStopsOnItsOwnKeepsItsThreadDraftAndQueueUntilRetry() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let agent = Fixture.agent("worker", in: space, piSession: SessionID())
        try Self.writeStubHistory(sessionID: agent.agent.effectivePiSessionID, cwd: space.path, sessionsRoot: app.server.pi.sessionsRoot)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let store = vm.threadStores.store(for: agent.agent.id)
        let server = app.server, id = agent.agent.id
        let preview = PiSessionFile.previewLoader(sessionID: agent.agent.effectivePiSessionID, cwd: space.path,
                                                  sessionsRoot: app.server.pi.sessionsRoot)
        let polling = Task { await store.run(request: { try await server.nativeThread(agentID: id, request: $0) }, preview: preview) }
        defer { polling.cancel(); store.stop() }
        let history = ["user:1733234567890", "assistant:1733234567891"]

        try await eventuallyOnMain("pi to serve", timeout: .seconds(20)) { store.ready && store.messages.map(\.entryID) == history }
        await store.send(text: "tools:1 build")
        try await eventuallyOnMain("the run to work") { store.snapshot?.running == true }
        await store.send(text: "tools:0 queued")
        try await eventuallyOnMain("the follow-up to queue") { store.queue.map(\.text) == ["tools:0 queued"] }
        store.draft = "also check the logs"
        let launches = { StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count }
        let launched = launches()
        let conversation = try #require(store.snapshot?.piSessionID)
        #expect(!conversation.isEmpty)

        let pid = try await server.enqueue { @Sendable in try #require(server.rpcThread(forAgent: id)).session.processIdentifier }
        #expect(kill(pid, SIGKILL) == 0)

        try await eventuallyOnMain("the thread to say pi stopped", timeout: .seconds(20)) { store.startProblem?.kind == .stopped }
        #expect(store.startProblem?.signal == 9)
        try await eventuallyOnMain("the agent to wait for Retry") { vm.cannotStart.contains(id) }
        #expect(store.loadError == nil && !store.ready && !store.acceptsSend)
        #expect(vm.state.agents.contains { $0.id == id } && server.state.agents.contains { $0.id == id })
        let row = try #require(vm.sidebarLists.recents.first { $0.id == .local(id) })
        #expect(row.leading == .dot(.failed) && row.accessory == .text("stopped", tone: .failed))
        #expect(vm.sidebarLists.working.isEmpty)
        #expect(store.draft == "also check the logs", "the draft nobody sent stays")
        #expect(launches() == launched, "nothing starts pi again on its own")

        vm.retryAgentStart(id)
        #expect(store.startProblem == nil && store.starting, "Retry takes the banner away at once")
        try await eventuallyOnMain("pi to serve after Retry", timeout: .seconds(20)) { store.ready }
        #expect(!vm.cannotStart.contains(id))
        #expect(store.snapshot?.piSessionID == conversation, "Retry resumes the same conversation")
        #expect(store.messages.map(\.entryID) == history)
        try await eventuallyOnMain("the queue to come back") { store.queue.count == 1 }
        #expect(store.queue.first?.text == "tools:0 queued" && store.queuePaused)
        #expect(store.queueNotice == "The agent stopped unexpectedly, so the queue is waiting.")
        #expect(store.snapshot?.running == false, "the interrupted turn is not continued")
        #expect(store.draft == "also check the logs")
        #expect(launches() == launched + 1)
    }

    /// A new agent whose pi can't reach a model keeps its opening prompt, which pi never read:
    /// Retry sends it to the pi that starts.
    @Test func aNewAgentsOpeningPromptGoesToThePiRetryStarts() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        try Self.configurePi(in: app.dir, ["exit": "1", "stderr": "No models available."])
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: ShepherdState(spaces: [space]))
        var config = ShepherdViewModel.quickAgentConfig(for: space, defaults: app.settings.agentDefaults)
        config.initialPrompt = "Fix the login redirect"
        let id = try await vm.startAgent(config, selectAfter: false)
        let store = vm.threadStores.store(for: id)
        let server = app.server
        let polling = Task { await store.run { try await server.nativeThread(agentID: id, request: $0) } }
        defer { polling.cancel(); store.stop() }

        try await eventuallyOnMain("the thread to say why pi stopped", timeout: .seconds(20)) { store.startProblem?.kind == .notSignedIn }
        #expect(vm.state.agents.contains { $0.id == id })
        #expect(!vm.sidebarOpeningTurns.contains(id))
        #expect(vm.sidebarLists.working.isEmpty)
        #expect(vm.sidebarLists.needsYou.map(\.id) == [.local(id)])

        try Self.healPi(in: app.dir)
        vm.retryAgentStart(id)
        try await eventuallyOnMain("the opening prompt to reach the new pi", timeout: .seconds(20)) {
            store.ready && store.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "Fix the login redirect" } }
        }
    }

    /// pi keeps not finding the conversation: Retry stops it again, and Start new conversation
    /// lets it start one, as pi would on its own.
    @Test func startNewConversationLetsAPiThatCannotFindItsConversationStart() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        try Self.configurePi(in: app.dir, ["newSession": "1"])
        let space = Fixture.space(path: app.dir.path)
        let agent = Fixture.agent("worker", in: space, piSession: SessionID())
        try Self.writeStubHistory(sessionID: agent.agent.effectivePiSessionID, cwd: space.path, sessionsRoot: app.server.pi.sessionsRoot)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let store = vm.threadStores.store(for: agent.agent.id)
        let server = app.server, id = agent.agent.id
        let polling = Task { await store.run { try await server.nativeThread(agentID: id, request: $0) } }
        defer { polling.cancel(); store.stop() }
        let launches = { StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count }

        try await eventuallyOnMain("pi to be stopped", timeout: .seconds(20)) { store.startProblem?.kind == .resumedAsNew }
        vm.retryAgentStart(id)
        try await eventuallyOnMain("Retry to meet the same problem", timeout: .seconds(20)) {
            store.startProblem?.kind == .resumedAsNew && launches() == 2
        }
        vm.retryAgentStart(id, newConversation: true)
        try await eventuallyOnMain("pi to serve its new conversation", timeout: .seconds(20)) { store.ready }
        #expect(store.startProblem == nil && !vm.cannotStart.contains(id))
    }

    /// The Mac's Retry carries what its card reviewed: two held messages go exactly once
    /// each on it. (A bare Retry would refuse a multi-message hold as unreviewed.)
    @Test func retryFromTheMacSendsEveryHeldMessageOnce() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let gate = app.dir.appendingPathComponent("hold-messages")
        try Self.configurePi(in: app.dir, ["gate": gate.lastPathComponent])
        let space = Fixture.space(path: app.dir.path)
        var fixture = Fixture.agent("worker", in: space, piSession: SessionID())
        fixture.agent.model = "stub/model-a"
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [fixture]))
        let id = fixture.agent.id, server = app.server
        let store = vm.threadStores.store(for: id)
        let polling = Task { await store.run(request: { try await server.nativeThread(agentID: id, request: $0) }) }
        defer { polling.cancel(); store.stop() }
        let launches = { StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count }
        try await eventuallyOnMain("pi to start and wait at the gate", timeout: .seconds(20)) { launches() == 1 }
        for text in ["held alpha", "held bravo"] {
            let sent = try await server.nativeThread(agentID: id, request: .send(expectedSessionID: "",
                generation: "", operationID: UUID(), text: text, delivery: .followUp))
            guard case .accepted = sent else { Issue.record("send not held: \(sent)"); return }
        }
        let pid = try await server.enqueue { @Sendable [server] in
            try #require(server.rpcThread(forAgent: id)).session.processIdentifier
        }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventuallyOnMain("the card to review the hold", timeout: .seconds(20)) { store.startProblem?.heldOpening != nil }
        #expect(store.startProblem?.heldOpening?.operations?.count == 2, "the Mac reviews both held messages")
        try Self.healPi(in: app.dir)
        vm.retryAgentStart(id)
        #expect(store.startProblem == nil && store.starting, "Retry takes the banner away at once")
        try await eventuallyOnMain("pi to serve after Retry", timeout: .seconds(20)) { store.ready }
        #expect(launches() == 2)
        try await eventuallyOnMain("both held messages to send", timeout: .seconds(20)) {
            store.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "held alpha" } }
                && store.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "held bravo" } }
        }
        let users = store.messages.filter { $0.role == "user" }.flatMap(\.blocks).map(\.text)
        #expect(users.filter { $0 == "held alpha" }.count == 1)
        #expect(users.filter { $0 == "held bravo" }.count == 1)
    }

    /// Another client stages its choice while this Mac's card still reviews its own: the
    /// Mac's Retry names the superseded choice and is refused, starting nothing, and the
    /// stage and the hold stand. (The stale mirror is pinned: sync would heal it after.)
    @Test func retryFromAStaleMacCardRefusesTheSupersededChoice() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let gate = app.dir.appendingPathComponent("hold-one")
        try Self.configurePi(in: app.dir, ["gate": gate.lastPathComponent])
        let space = Fixture.space(path: app.dir.path)
        var fixture = Fixture.agent("worker", in: space, piSession: SessionID())
        fixture.agent.model = "stub/model-a"
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [fixture]))
        let id = fixture.agent.id, server = app.server
        let store = vm.threadStores.store(for: id)
        let polling = Task { await store.run(request: { try await server.nativeThread(agentID: id, request: $0) }) }
        defer { polling.cancel(); store.stop() }
        let launches = { StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }.count }
        try await eventuallyOnMain("pi to start and wait at the gate", timeout: .seconds(20)) { launches() == 1 }
        let sent = try await server.nativeThread(agentID: id, request: .send(expectedSessionID: "",
            generation: "", operationID: UUID(), text: "held solo", delivery: .followUp))
        guard case .accepted = sent else { Issue.record("send not held: \(sent)"); return }
        let pid = try await server.enqueue { @Sendable [server] in
            try #require(server.rpcThread(forAgent: id)).session.processIdentifier
        }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventuallyOnMain("the card to review the hold", timeout: .seconds(20)) { store.startProblem?.heldOpening != nil }
        let held = try #require(store.startProblem?.heldOpening)
        try await eventuallyOnMain("the mirror to show the reviewed model") {
            vm.state.agents.first { $0.id == id }?.model == "stub/model-a"
        }
        // Another client stages its choice; this Mac's mirror still reviews its own.
        let staged = try await server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "stub/model-b"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }
        if let index = vm.state.agents.firstIndex(where: { $0.id == id }) {
            vm.state.agents[index].model = "stub/model-a"
        }
        vm.retryAgentStart(id)
        try await eventuallyOnMain("the refusal to surface", timeout: .seconds(20)) {
            vm.actionError?.title == "Couldn’t start the agent"
        }
        #expect(vm.actionError?.message.contains("model changed") == true)
        #expect(launches() == 1, "nothing starts on a superseded choice")
        #expect(server.state.agents.first { $0.id == id }?.model == "stub/model-b")
        guard case .snapshot(let snapshot) = try await server.nativeThread(agentID: id, request: .snapshot()),
              snapshot.startProblem?.heldOpening == held else {
            Issue.record("the hold changed under the refused Retry"); return
        }
    }
}
