import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Harness-specific title and commit generation", .integrationTimeLimit)
struct TextGenerationTests {
    /// A single `complete` reply, without an account, network, Node, or an agent turn.
    private func engine(in dir: URL) -> KestrelEngine {
        let script = #"""
        import json, sys
        args = sys.argv[1:]
        assert '--no-session' in args and args[args.index('--provider') + 1] == 'openai'
        assert args[args.index('--model') + 1] == 'mini'
        request = json.loads(sys.stdin.readline())
        assert request['type'] == 'complete'
        if request.get('tools'):
            assert request['tools'][0]['name'] == 'propose_title'
            data = {'toolCalls':[{'name':'propose_title','arguments':{'title':'Fix badge.'}}]}
        else:
            assert 'notes.txt' in request['prompt']
            data = {'text':'Add notes\n\nDocument the release.'}
        print(json.dumps(dict(type='response', id=request['id'], command='complete', success=True, data=data)), flush=True)
        sys.stdin.read()
        """#
        var engine = KestrelEngine(command: ["/usr/bin/python3", "-c", script], home: dir)
        engine.environment = ["HOME": dir.path, "ZDOTDIR": dir.path]
        return engine
    }

    @Test func piNamerUsesOnlyTheNativeModelFromItsLaunch() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.harnesses[.kestrel] = KestrelHarness(engine(in: h.dir))
        let agentID = AgentID()
        let session = try await h.server.createSession(params: CreateSessionParams(cwd: h.dir.path, command: StubPi.command,
            env: ["SHEPHERD_AGENT_ID": agentID.rawValue, "SHEPHERD_TEXT_GENERATION_MODELS": "kestrel:openai-codex/mini"], runtime: .rpc))
        let space = Space(name: "test", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(sessionID: session.id, cwd: h.dir.path)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        try await h.server.addAgent(Agent(id: agentID, name: "pending", spaceID: space.id, tabID: tab.id, paneID: pane.id), withTab: tab)
        let client = try ExtensionClient(path: h.socketPath)
        let request = ExtensionMessage.generateTitle(id: 7, agentID: agentID, prompt: "Fix the sidebar badge")
        try client.send(request)
        #expect(try await client.reply() == .generatedTitle(id: 7, text: "Fix badge"))
        h.useRealPeerCheck()
        try client.send(request)
        guard case .error(7, "wrong_process", _) = try await client.reply() else { Issue.record("Expected peer refusal"); return }
    }

    @Test @MainActor func nativeDraftSkipsPiAndFallsBackToFilesWhenUnavailable() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        try git(["init", "-q"], in: h.dir)
        try "Release notes".write(to: h.dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let pi = PiSetup(engine: .missing(app: h.dir), home: h.dir.appendingPathComponent("unused-pi"), userHome: h.dir.path)
        func draft(_ engine: KestrelEngine?) async -> (title: String, body: String, drafted: Bool) {
            await ReviewCommitGit.draftMessage(root: h.dir.path, paths: ["notes.txt"], model: "kestrel:openai-codex/mini", pi: pi, kestrel: engine) { _, _ in
                Issue.record("Must not invoke Pi")
                return .init(status: 1, stdout: "", stderr: "")
            }
        }
        let result = await draft(engine(in: h.dir))
        #expect(result.drafted && result.title == "Add notes" && result.body == "Document the release.")
        let fallback = await draft(nil)
        #expect(!fallback.drafted && fallback.title.contains("notes.txt"))
    }
}
