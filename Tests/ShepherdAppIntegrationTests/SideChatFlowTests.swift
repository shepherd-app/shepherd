import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// `/btw <question>` (SlashBtw): a side chat forked from a thread, through the real view model, host and the stub pi as the
/// engine. The thread keeps working and gains nothing; the side chat starts from the thread's conversation, read-only.
@Suite("Side chat", .mainActorExclusive)
@MainActor
struct SideChatFlowTests {
    /// A thread working through a "slow" turn (it pauses until `continue-1` appears), with two turns in its pi session file.
    private struct Busy {
        let app: AppHarness
        let vm: ShepherdViewModel
        let parent: AgentID
        let log: URL
        let store: NativeThreadStore
        let polling: Task<Void, Never>
        /// The prior turns' words, which the side chat's conversation must hold.
        static let priorQuestion = "Where does the refund webhook retry?"
        static let priorAnswer = "In RetryPolicy.swift, with backoff."

        @MainActor func stop() { polling.cancel(); store.stop(); app.stop() }
    }

    private func busyThread() async throws -> Busy {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        let log = app.dir.appendingPathComponent("parent-pi.log")
        let space = Fixture.space(path: app.dir.path)
        let parent = try await app.liveAgent(in: space, log: log)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [parent]))
        let store = vm.threadStores.store(for: parent.agent.id)
        let server = app.server, id = parent.agent.id
        let polling = Task { await store.run { try await server.nativeThread(agentID: id, request: $0) } }
        try await eventuallyOnMain("the thread to connect") { store.ready }
        store.draft = "slow"
        await store.send()
        try await eventuallyOnMain("the thread to be working") { store.running }
        try Self.writeEarlierTurns(of: id, in: space, on: app.server)
        return Busy(app: app, vm: vm, parent: id, log: log, store: store, polling: polling)
    }

    /// What pi wrote of the thread so far, on the host it runs on, where the side chat forks it from.
    private static func writeEarlierTurns(of id: AgentID, in space: Space, on server: SessionServer) throws {
        let sessionID = try #require(server.state.agents.first { $0.id == id }).effectivePiSessionID
        let directory = PiSessionFile.projectDirectory(forCwd: space.path, sessionsRoot: server.pi.sessionsRoot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"\#(PiSessionFolder.realPath(space.path))"}"#,
            #"{"type":"message","id":"e0","parentId":null,"timestamp":"2026-09-24T00:00:01.000Z","message":{"role":"user","content":"\#(Busy.priorQuestion)","timestamp":1}}"#,
            #"{"type":"message","id":"e1","parentId":"e0","timestamp":"2026-09-24T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"\#(Busy.priorAnswer)"}],"provider":"anthropic","model":"claude-sonnet-4-5","stopReason":"stop","timestamp":2}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: directory.appendingPathComponent("2026-09-24T00-00-00-000Z_\(sessionID).jsonl"))
    }

    /// Another Mac running one thread, paired with this Mac's app.
    private struct Paired {
        let local: AppHarness
        let remote: RemoteHostHarness
        let vm: ShepherdViewModel
        let parent: AgentID
        let log: URL
        let owner: SidePaneOwner
        @MainActor func stop() { local.stop(); remote.stop() }
    }

    private func pairedThread(sideChatCapable: Bool = true) async throws -> Paired {
        try StubPi.installAsEngine()
        let local = try AppHarness(), remote = try RemoteHostHarness()
        if !sideChatCapable { remote.host.server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.sideChatCapability } }
        let log = remote.host.dir.appendingPathComponent("parent-pi.log")
        let space = Fixture.space(path: remote.host.dir.path)
        let parent = try await remote.host.liveAgent(in: space, log: log)
        try await remote.host.start(with: Fixture.state(spaces: [space], agents: [parent]))
        _ = try await remote.host.readyThread(parent.agent.id)
        try Self.writeEarlierTurns(of: parent.agent.id, in: space, on: remote.host.server)
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts)
        return Paired(local: local, remote: remote, vm: vm, parent: parent.agent.id, log: log,
                      owner: .remote(RemoteAgentRef(hostID: connection.id, agentID: parent.agent.id)))
    }

    private func snapshot(_ server: SessionServer, _ id: AgentID) async throws -> NativeThreadSnapshot {
        guard case .snapshot(let value) = try await server.nativeThread(agentID: id, request: .snapshot()) else {
            throw CommandFailure("snapshot", "no snapshot")
        }
        return value
    }

    @Test func btwWhileTheThreadWorksForksItsConversationIntoAReadOnlySideChatAndLeavesTheThreadAlone() async throws {
        let busy = try await busyThread()
        defer { busy.stop() }
        let (vm, server, parent) = (busy.vm, busy.app.server, busy.parent)
        let before = try await snapshot(server, parent)
        #expect(before.running)

        vm.startSideChat(from: .local(parent), question: "why retry there?")

        try await eventuallyOnMain("the side chat to exist", timeout: .seconds(20)) { vm.sideChat(of: parent) != nil }
        let sideChatID = try #require(vm.sideChat(of: parent))
        let sideChat = try #require(vm.state.agents.first { $0.id == sideChatID })
        #expect(sideChat.sideChatOf == parent)
        #expect(!vm.state.isSidebarThread(sideChat), "a side chat is in no thread list")
        // The pane opens on the side chat, beside the thread.
        try await eventuallyOnMain("the side pane to open on the side chat") {
            vm.subagentInspector.open.contains(.local(parent)) && vm.subagentInspector.tab(for: .local(parent)) == .sideChat
        }

        // Forked: its own pi session, holding the thread's earlier turns, which its pi resumes.
        let forked = try #require(sideChat.piSessionID)
        let parentSession = try #require(vm.state.agents.first { $0.id == parent }).effectivePiSessionID
        #expect(forked != parentSession)
        let file = try #require(PiSessionFile.file(sessionID: forked, cwd: busy.app.dir.path, sessionsRoot: server.pi.sessionsRoot))
        let transcript = try String(contentsOf: file, encoding: .utf8)
        #expect(transcript.contains(Busy.priorQuestion) && transcript.contains(Busy.priorAnswer))
        try await eventuallyOnMain("the side chat's pi to start", timeout: .seconds(20)) {
            StubPi.launches().contains { $0.argv.contains(forked) }
        }
        let launch = try #require(StubPi.launches().last { $0.argv.contains(forked) })
        let tools = try #require(launch.argv.firstIndex(of: "--tools"))
        #expect(launch.argv[tools + 1] == "read,grep,find,ls" && launch.argv.contains("--no-mcp"), "read-only: \(launch.argv)")

        // The question went to the side chat.
        try await eventuallyAsync("the question to reach the side chat", timeout: .seconds(20)) {
            let side = try? await snapshot(server, sideChatID)
            return side?.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text.contains("why retry there?") } } == true
        }

        // The thread: still in its turn, nothing new in its conversation or queue, and its pi never saw the question.
        let after = try await snapshot(server, parent)
        #expect(after.running, "the thread's turn goes on")
        #expect(after.messages.map(\.entryID) == before.messages.map(\.entryID))
        #expect(after.queue?.items.isEmpty ?? true)
        #expect(!AppHarness.prompts(in: busy.log).contains { $0.contains("why retry there?") })
        #expect(AppHarness.prompts(in: busy.log) == ["slow"])
    }

    @Test func aSecondBtwReplacesTheSideChatAndEndDeletesIt() async throws {
        let busy = try await busyThread()
        defer { busy.stop() }
        let (vm, server, parent) = (busy.vm, busy.app.server, busy.parent)
        vm.startSideChat(from: .local(parent), question: "first")
        try await eventuallyOnMain("the first side chat", timeout: .seconds(20)) { vm.sideChat(of: parent) != nil }
        let first = try #require(vm.sideChat(of: parent))

        vm.startSideChat(from: .local(parent), question: "second")
        try await eventuallyOnMain("the second side chat, alone", timeout: .seconds(20)) {
            vm.state.agents.filter { $0.sideChatOf == parent }.map(\.id).count == 1 && vm.sideChat(of: parent) != first
        }
        #expect(!server.state.agents.contains { $0.id == first })

        vm.endSideChat(of: .local(parent))
        try await eventuallyOnMain("the side chat to go", timeout: .seconds(20)) {
            !server.state.agents.contains { $0.sideChatOf == parent }
        }
        #expect(server.state.agents.contains { $0.id == parent }, "the thread stays")
        #expect(vm.subagentInspector.tab(for: .local(parent)) == .changes)
    }

    @Test func deletingTheThreadDeletesItsSideChat() async throws {
        let busy = try await busyThread()
        defer { busy.stop() }
        let (vm, server, parent) = (busy.vm, busy.app.server, busy.parent)
        vm.startSideChat(from: .local(parent), question: "first")
        try await eventuallyOnMain("the side chat", timeout: .seconds(20)) { vm.sideChat(of: parent) != nil }

        try await server.deleteAgent(parent)

        #expect(!server.state.agents.contains { $0.id == parent || $0.sideChatOf == parent })
    }

    /// A side chat lives only while it is open: hiding the pane while it shows the side chat ends it on the host, and the pane has
    /// no Side chat tab to bring it back.
    @Test func closingThePaneOnTheSideChatDeletesItForGood() async throws {
        let busy = try await busyThread()
        defer { busy.stop() }
        let (vm, server, parent) = (busy.vm, busy.app.server, busy.parent)
        let owner = SidePaneOwner.local(parent)
        vm.startSideChat(from: owner, question: "first")
        try await eventuallyOnMain("the pane on the side chat", timeout: .seconds(20)) {
            vm.subagentInspector.open.contains(owner) && vm.subagentInspector.tab(for: owner) == .sideChat
        }
        let sideChat = try #require(vm.sideChat(of: parent))

        // The pane's close button and ⇧⌘B both hide it this way.
        vm.hideSidePane(owner)

        try await eventuallyOnMain("the side chat to be deleted on its host", timeout: .seconds(20)) {
            !server.state.agents.contains { $0.id == sideChat } && vm.sideChat(of: parent) == nil
        }
        #expect(server.state.agents.contains { $0.id == parent }, "the thread stays")
        #expect(!vm.subagentInspector.open.contains(owner), "closing the pane does not open it again on Changes")
        vm.showSidePane(owner)
        #expect(!vm.sidePaneTabs(for: owner).contains(.sideChat), "no tab brings it back")
        #expect(vm.subagentInspector.tab(for: owner) == .changes)
    }

    /// Hiding the pane on another tab leaves the side chat as it is: only closing the side chat ends it.
    @Test func hidingThePaneOnAnotherTabKeepsTheSideChat() async throws {
        let busy = try await busyThread()
        defer { busy.stop() }
        let (vm, server, parent) = (busy.vm, busy.app.server, busy.parent)
        let owner = SidePaneOwner.local(parent)
        vm.startSideChat(from: owner, question: "first")
        try await eventuallyOnMain("the pane on the side chat", timeout: .seconds(20)) { vm.subagentInspector.tab(for: owner) == .sideChat }
        vm.showSidePane(owner, tab: .files)
        vm.hideSidePane(owner)
        await busy.app.settle()
        #expect(server.state.agents.contains { $0.sideChatOf == parent })
        #expect(vm.sidePaneTabs(for: owner).contains(.sideChat))
    }

    /// The thread runs on another Mac: `/btw` there has that Mac fork it and run the side chat, read-only, from its own copy of the
    /// conversation. This Mac's side pane shows it; nothing is made on this Mac's own host, and the thread is sent nothing.
    @Test func btwOnAnotherMacsThreadRunsOnThatMac() async throws {
        let paired = try await pairedThread()
        defer { paired.stop() }
        let (vm, remote, owner) = (paired.vm, paired.remote.host.server, paired.owner)

        vm.startSideChat(from: owner, question: "why retry there?")

        try await eventuallyOnMain("the side chat on the other Mac", timeout: .seconds(20)) { vm.sideChat(of: owner) != nil }
        guard case .remote(let sideChat)? = vm.sideChat(of: owner) else { Issue.record("the side chat is the other Mac's"); return }
        let record = try #require(remote.state.agents.first { $0.id == sideChat.agentID })
        #expect(record.sideChatOf == paired.parent)
        #expect(!remote.state.isSidebarThread(record))
        #expect(!paired.local.server.state.agents.contains { $0.sideChatOf != nil }, "nothing runs on this Mac")
        try await eventuallyOnMain("the side pane to open on the side chat") {
            vm.subagentInspector.open.contains(owner) && vm.subagentInspector.tab(for: owner) == .sideChat
        }
        #expect(vm.sidePaneTabs(for: owner).contains(.sideChat))

        // Forked on that Mac, from its copy of the conversation, and launched read-only there.
        let forked = try #require(record.piSessionID)
        let file = try #require(PiSessionFile.file(sessionID: forked, cwd: paired.remote.host.dir.path, sessionsRoot: remote.pi.sessionsRoot))
        let transcript = try String(contentsOf: file, encoding: .utf8)
        #expect(transcript.contains(Busy.priorQuestion) && transcript.contains(Busy.priorAnswer))
        try await eventuallyOnMain("the side chat's pi to start", timeout: .seconds(20)) {
            StubPi.launches().contains { $0.argv.contains(forked) }
        }
        let launch = try #require(StubPi.launches().last { $0.argv.contains(forked) })
        let tools = try #require(launch.argv.firstIndex(of: "--tools"))
        #expect(launch.argv[tools + 1] == "read,grep,find,ls" && launch.argv.contains("--no-mcp"), "read-only: \(launch.argv)")
        try await eventuallyAsync("the question to reach the side chat", timeout: .seconds(20)) {
            guard case .snapshot(let side)? = try? await remote.nativeThread(agentID: sideChat.agentID, request: .snapshot()) else { return false }
            return side.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text.contains("why retry there?") } }
        }
        #expect(!AppHarness.prompts(in: paired.log).contains { $0.contains("why retry there?") }, "the thread is sent nothing")

        // End reaches that Mac too.
        vm.endSideChat(of: owner)
        try await eventuallyOnMain("the side chat to go from the other Mac", timeout: .seconds(20)) {
            !remote.state.agents.contains { $0.sideChatOf == paired.parent } && vm.sideChat(of: owner) == nil
        }
    }

    /// A Mac too old for `/btw` is asked nothing: this Mac says to update it at once, and never waits on it.
    @Test func anOlderMacRefusesBtwWithAClearUpdate() async throws {
        let paired = try await pairedThread(sideChatCapable: false)
        defer { paired.stop() }
        let (vm, owner) = (paired.vm, paired.owner)

        vm.startSideChat(from: owner, question: "why retry there?")

        try await eventuallyOnMain("the refusal", timeout: .seconds(5)) { vm.actionError != nil }
        #expect(vm.actionError?.title == "Couldn’t start a side chat")
        #expect(vm.actionError?.message.contains("Update Shepherd on the Mac this thread runs on") == true, "\(String(describing: vm.actionError))")
        #expect(!paired.remote.host.server.state.agents.contains { $0.sideChatOf != nil })
        #expect(vm.sideChat(of: owner) == nil)
    }
}
