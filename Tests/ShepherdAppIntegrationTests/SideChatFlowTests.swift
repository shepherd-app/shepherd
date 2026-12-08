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
        // What pi wrote of the thread so far, where the side chat forks it from.
        let sessionID = try #require(vm.state.agents.first { $0.id == id }).effectivePiSessionID
        let directory = PiSessionFile.projectDirectory(forCwd: space.path, sessionsRoot: app.server.pi.sessionsRoot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-09-24T00:00:00.000Z","cwd":"\#(PiSessionFile.realPath(space.path))"}"#,
            #"{"type":"message","id":"e0","parentId":null,"timestamp":"2026-09-24T00:00:01.000Z","message":{"role":"user","content":"\#(Busy.priorQuestion)","timestamp":1}}"#,
            #"{"type":"message","id":"e1","parentId":"e0","timestamp":"2026-09-24T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"\#(Busy.priorAnswer)"}],"provider":"anthropic","model":"claude-sonnet-4-5","stopReason":"stop","timestamp":2}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: directory.appendingPathComponent("2026-09-24T00-00-00-000Z_\(sessionID).jsonl"))
        return Busy(app: app, vm: vm, parent: id, log: log, store: store, polling: polling)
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

        vm.startSideChat(from: parent, question: "why retry there?")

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
        vm.startSideChat(from: parent, question: "first")
        try await eventuallyOnMain("the first side chat", timeout: .seconds(20)) { vm.sideChat(of: parent) != nil }
        let first = try #require(vm.sideChat(of: parent))

        vm.startSideChat(from: parent, question: "second")
        try await eventuallyOnMain("the second side chat, alone", timeout: .seconds(20)) {
            vm.state.agents.filter { $0.sideChatOf == parent }.map(\.id).count == 1 && vm.sideChat(of: parent) != first
        }
        #expect(!server.state.agents.contains { $0.id == first })

        vm.endSideChat(of: parent)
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
        vm.startSideChat(from: parent, question: "first")
        try await eventuallyOnMain("the side chat", timeout: .seconds(20)) { vm.sideChat(of: parent) != nil }

        try await server.deleteAgent(parent)

        #expect(!server.state.agents.contains { $0.id == parent || $0.sideChatOf == parent })
    }
}
