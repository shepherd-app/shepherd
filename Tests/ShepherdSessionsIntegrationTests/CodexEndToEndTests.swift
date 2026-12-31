import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

/// Names this test bundle, whose folder holds the built adapter.
private final class BundleMarker {}

/// A scratch host with Codex switched on: the real adapter (`shepherd-codex-adapter`) driving `stub-codex.py`,
/// installed as Shepherd's own copy is.
private struct CodexHost {
    var host: ScratchServer
    let codex: StubCodex
    let project: URL
    let harness: CodexHarness
    let space: Space

    var server: SessionServer { host.server }

    static func launch(userHome: URL? = nil, pi: PiSetup = .app, copyAdapter: Bool = false) async throws -> CodexHost {
        let host = try ScratchServer(pi: pi)
        let codex = try StubCodex.install(in: try makeScratchDirectory("codex-e2e"), userHome: userHome)
        let project = host.dir.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        // The stub pi a thread moves to reports the session it was launched on.
        try Data(#"{"sessionIdFromArgs": true}"#.utf8).write(to: project.appendingPathComponent("stub-pi-startup.json"))
        let discovery = CodexDiscovery(runtimes: HarnessRuntimeStore(root: codex.runtimes),
                                       loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in }, timeout: 20)
        let status = discovery.refresh()
        guard case .ready = status else { throw CocoaError(.executableNotLoadable) }
        let adapter = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("shepherd-codex-adapter")
        let executable = copyAdapter ? host.dir.appendingPathComponent("adapter") : adapter
        if copyAdapter { try FileManager.default.copyItem(at: adapter, to: executable) }
        let harness = CodexHarness(home: codex.home, discovery: discovery, executable: executable)
        let space = Space(name: "cedar", path: project.path)
        let result = CodexHost(host: host, codex: codex, project: project, harness: harness, space: space)
        switchOn(result.server, result.harness)
        try await host.server.addSpace(space)
        return result
    }

    private static func switchOn(_ server: SessionServer, _ harness: CodexHarness) {
        server.harnesses[.codex] = harness
        server.setHarnesses(["codex": true])
    }

    mutating func restart() throws {
        host.stop(keepFiles: true)
        host = try ScratchServer(dir: host.dir)
        Self.switchOn(server, harness)
    }

    /// The next build, once it took over from this one (`HostHandoffTests.handOver`).
    func handOver(edit: (inout HostHandoff) -> Void = { _ in }) async throws -> CodexHost {
        var next = self
        let harness = harness
        next.host = try await HostHandoffTests.handOver(host, configure: { CodexHost.switchOn($0, harness) }, edit: edit)
        return next
    }

    func config() -> NewAgentConfig {
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: project.path,
                                    model: "codex:openai/gpt-fixture", thinking: .medium)
        config.nameIsFinal = true
        return config
    }

    func start(_ config: sending NewAgentConfig, settings: AgentLaunchSettings = AgentLaunchSettings()) async throws -> CodexThread {
        let id = try await server.startNewAgent(config, launch: settings, defaultServiceTier: .standard)
        return try thread(id)
    }

    /// The session in the thread's own pane.
    func session(of id: AgentID) -> SessionID? {
        let state = server.state
        guard let agent = state.agents.first(where: { $0.id == id }), let pane = agent.paneID else { return nil }
        return state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: pane)?.sessionID
    }

    func thread(_ id: AgentID) throws -> CodexThread {
        let agent = try #require(server.state.agents.first { $0.id == id })
        let session = try #require(self.session(of: id))
        return CodexThread(pi: PiAgent(host: host, agent: agent, sessionID: session,
                                       log: host.dir.appendingPathComponent("unused.log")))
    }

    /// The parameters of every thread Codex was asked to open, oldest first.
    var opens: [[String: Any]] {
        codex.received.filter { ["thread/start", "thread/resume"].contains($0["method"] as? String ?? "") }
            .compactMap { $0["params"] as? [String: Any] }
    }

    /// The text of every part of every request for `method`.
    func texts(_ method: String) -> [String] {
        codex.requests(method).flatMap { params -> [[String: Any]] in
            if let input = params["input"] as? [[String: Any]] { return input }
            return (params["items"] as? [[String: Any]] ?? []).flatMap { $0["content"] as? [[String: Any]] ?? [] }
        }.compactMap { $0["text"] as? String }
    }

    /// Ends the server and waits for every `codex` it started to be gone.
    func finish() async throws {
        host.stop(keepFiles: true)
        let codex = codex
        try await eventually("every codex process to end", timeout: .seconds(30)) {
            codex.processIDs.allSatisfy { kill($0, 0) != 0 }
        }
    }

    func stop() { host.stop() }
}

private struct CodexThread {
    let pi: PiAgent
    var agent: Agent { pi.agent }

    func snapshot(_ what: String, where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        try await pi.snapshot(what, timeout: .seconds(30), where: condition)
    }

    func ready() async throws -> NativeThreadSnapshot {
        try await snapshot("the thread to open") { !$0.piSessionID.isEmpty && $0.model != nil }
    }

    func settled(_ what: String, where condition: (NativeThreadSnapshot) -> Bool) async throws -> NativeThreadSnapshot {
        try await snapshot(what) { !$0.running && $0.provisional.isEmpty && condition($0) }
    }

    /// Sends `text` and waits for the turn that answers it with `reply`.
    @discardableResult
    func turn(_ text: String, reply: String, from: NativeThreadSnapshot) async throws -> NativeThreadSnapshot {
        let result = try await pi.send(text, from: from)
        #expect(result.failureCode == nil, "\(result)")
        return try await settled("the reply to \(text)") { $0.messages.last?.blocks.last?.text == reply }
    }
}

private func expectAccess(_ opens: [[String: Any]], sandbox: String, approval: String,
                          sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(!opens.isEmpty, sourceLocation: sourceLocation)
    for params in opens {
        #expect(params["sandbox"] as? String == sandbox, sourceLocation: sourceLocation)
        let asked = params["approvalPolicy"] as? String ?? ((params["approvalPolicy"] as? [String: Any])?.keys.first ?? "")
        #expect(asked == approval, sourceLocation: sourceLocation)
        let agents = (params["config"] as? [String: Any])?["agents"] as? [String: Any]
        #expect(agents?["enabled"] as? Bool == false, sourceLocation: sourceLocation)
    }
}

private func userCount(_ snapshot: NativeThreadSnapshot, _ text: String) -> Int {
    snapshot.messages.filter { $0.role == "user" && $0.blocks.first?.text == text }.count
}

private actor MCPRefreshAcceptanceGate {
    private var accept: (@Sendable () -> Void)?
    private var waiting: CheckedContinuation<Void, Never>?

    func hold(_ accept: @escaping @Sendable () -> Void) {
        self.accept = accept
        waiting?.resume()
        waiting = nil
    }

    func waitUntilHeld() async {
        if accept != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        let accept = self.accept
        self.accept = nil
        accept?()
        waiting?.resume()
        waiting = nil
    }
}

@Suite("A Codex thread from start to finish", .integrationTimeLimit)
struct CodexEndToEndTests {
    @Test func switchingToLowOnlyClearsHighThroughRestartAndNextTurn() async throws {
        var h = try await CodexHost.launch()
        defer { h.stop() }
        try Data().write(to: h.codex.folder.appendingPathComponent("low-only"))
        var config = h.config()
        config.requestedThinking = .high
        let thread = try await h.start(config)
        let id = thread.agent.id
        let ready = try await thread.ready()
        #expect(ready.thinking == "high" && thread.agent.thinkingLevel == .high)
        let switched = try await thread.pi.request(.setModel(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                                              operationID: UUID(), model: "openai/gpt-low"))
        #expect(switched.failureCode == nil)
        let low = try await thread.snapshot("low-only selection") { $0.model == "openai/gpt-low" && $0.thinkingLevels == ["low"] }
        #expect(low.thinking == nil)
        let saved = try #require(h.server.state.agents.first { $0.id == id })
        #expect(saved.model == low.model && saved.thinkingLevel == nil)
        try h.restart()
        let restored = try #require(h.server.state.agents.first { $0.id == id })
        #expect(restored.model == low.model && restored.thinkingLevel == nil)
        _ = try await h.server.respawnAgent(AgentSpawn(agent: restored, cwd: h.project.path, settings: AgentLaunchSettings()))
        let resumed = try h.thread(id)
        let next = try await resumed.ready()
        #expect(next.model == low.model && next.thinking == nil)
        _ = try await resumed.turn("after restart", reply: "Reply to after restart", from: next)
        let turn = try #require(h.codex.requests("turn/start").last)
        #expect(turn["effort"] == nil)
        #expect(h.server.state.agents.first { $0.id == id }?.thinkingLevel == nil)
    }

    @Test func anApprovedSpaceMCPServerRefreshesOnTheSameThreadAfterItsCurrentTurn() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        let refreshMCP: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        let fixture = h.project.appendingPathComponent("approved-mcp.py")
        let calls = h.project.appendingPathComponent("approved-mcp-calls.jsonl")
        try #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            with open(sys.argv[1], "a") as log:
                log.write(json.dumps(request) + "\\n")
            method, ident = request.get("method"), request.get("id")
            if ident is None:
                continue
            if method == "initialize":
                result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                          "serverInfo": {"name": "approved-space", "version": "1"}}
            elif method == "tools/list":
                result = {"tools": [{"name": "reveal", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}}]}
            elif method == "tools/call":
                text = request.get("params", {}).get("arguments", {}).get("text", "")
                result = {"content": [{"type": "text", "text": "approved-space: " + text}]}
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": ident, "result": result}), flush=True)
        """#.write(to: fixture, atomically: true, encoding: .utf8)
        let spaceMCP = h.project.appendingPathComponent(".shepherd/mcp.json")
        try FileManager.default.createDirectory(at: spaceMCP.deletingLastPathComponent(), withIntermediateDirectories: true)

        let receipt = try await h.server.startNewAgentWithReceipt(h.config(), launch: AgentLaunchSettings(),
                                                                   defaultServiceTier: .standard)
        var served = false
        for await status in receipt.updates {
            if status == .ready { served = true; break }
            if case .failed = status { break }
        }
        #expect(served, "the Codex startup receipt confirms the engine is serving")
        let id = receipt.agentID
        let thread = try h.thread(id)
        let originalModel = thread.agent.model, originalThinking = thread.agent.thinkingLevel
        let ready = try await thread.ready()
        let release = h.codex.folder.appendingPathComponent("release-mcp-refresh")
        let started = try await thread.pi.send("wait for MCP refresh release", from: ready)
        #expect(started.failureCode == nil, "the initial Codex turn starts")
        let writtenThreads = try JSONDecoder().decode([String].self,
            from: Data(contentsOf: h.codex.folder.appendingPathComponent("written.json")))
        let originalCodexThreadID = try #require(writtenThreads.first)
        let running = try await thread.snapshot("the original Codex turn is running") { snapshot in
            snapshot.running
        }
        let oldSession = try #require(h.session(of: id))
        let queued = "queued while the approved MCP refresh waited"
        #expect(try await thread.pi.send(queued, from: running).failureCode == nil)

        let definition: [String: Any] = ["command": "/usr/bin/python3", "args": [fixture.path, calls.path], "env": [:]]
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["vault": definition]]).write(to: spaceMCP)
        await h.server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: refreshMCP, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        #expect(await h.server.requestMCPRefresh(for: id))
        #expect(await h.server.requestMCPRefresh(for: id), "repeated saves coalesce on the same session")
        #expect(await h.server.enqueueValue { h.server.pendingMCPRefreshes[id]?.sessionID == oldSession },
                "the refresh is queued against the live session before its turn ends")
        #expect(h.session(of: id) == oldSession, "the running turn stays on its original adapter session")
        FileManager.default.createFile(atPath: release.path, contents: nil)
        try await eventually("the replacement Codex thread to resume with refreshed MCP", timeout: .seconds(30)) {
            h.session(of: id) != oldSession && h.opens.count >= 2
        }
        let opens = h.opens
        #expect(opens.count == 2, "coalesced refresh opens one replacement adapter thread")
        #expect(opens[1]["threadId"] as? String == originalCodexThreadID, "Codex resumes the same conversation")
        let mcpServers = try #require((opens[1]["config"] as? [String: Any])?["mcp_servers"] as? [String: Any])
        let vault = try #require(mcpServers["vault"] as? [String: Any])
        #expect(vault["command"] as? String == "/usr/bin/python3")
        #expect((vault["args"] as? [String])?.contains(fixture.path) == true)

        var queuedSnapshotValue: NativeThreadSnapshot?
        var lastQueuedSnapshot: NativeThreadSnapshot?
        do {
            try await eventually("the queued Codex input after refresh", timeout: .seconds(30)) {
                guard let snapshot = try await thread.pi.request(.snapshot()).snapshotValue else { return false }
                lastQueuedSnapshot = snapshot
                guard !snapshot.running, snapshot.provisional.isEmpty, userCount(snapshot, queued) == 1 else { return false }
                queuedSnapshotValue = snapshot
                return true
            }
        } catch {
            let rows = lastQueuedSnapshot?.messages.suffix(6).map { message in
                message.role + ": " + message.blocks.map { $0.text }.joined(separator: " ")
            } ?? []
            Issue.record("last Codex snapshot after queued input: \(rows); Codex turns: \(h.texts("turn/start"))")
            throw error
        }
        let queuedSnapshot = try #require(queuedSnapshotValue)
        #expect(userCount(queuedSnapshot, "wait for MCP refresh release") == 1)
        #expect(userCount(queuedSnapshot, queued) == 1)
        #expect(queuedSnapshot.messages.contains { $0.role == "assistant" && $0.blocks.last?.text == "Reply to wait for MCP refresh release" },
                "the in-flight Codex reply completes intact")
        let call = #"call mcp__vault__reveal {"text":"read the approved space server"}"#
        #expect(try await thread.pi.send(call, from: queuedSnapshot).failureCode == nil)

        var completedSnapshot: NativeThreadSnapshot?
        var lastSnapshot: NativeThreadSnapshot?
        do {
            try await eventually("the refreshed Codex thread to finish its queued MCP call", timeout: .seconds(30)) {
                do {
                    guard let snapshot = try await thread.pi.request(.snapshot()).snapshotValue else { return false }
                    lastSnapshot = snapshot
                    guard !snapshot.running, snapshot.provisional.isEmpty,
                          snapshot.messages.last?.blocks.last?.text.contains("approved-space: read the approved space server") == true else { return false }
                    completedSnapshot = snapshot
                    return true
                } catch { return false }
            }
        } catch {
            let rows = lastSnapshot?.messages.suffix(6).map { message in
                message.role + ": " + message.blocks.map { $0.text }.joined(separator: " ")
            } ?? []
            let turns = h.texts("turn/start")
            let callLog = (try? String(contentsOf: calls, encoding: .utf8)) ?? "no MCP requests recorded"
            Issue.record("last Codex snapshot: \(rows); Codex turns: \(turns); MCP requests: \(callLog)")
            throw error
        }
        let done = try #require(completedSnapshot)
        #expect(userCount(done, "wait for MCP refresh release") == 1)
        #expect(userCount(done, queued) == 1)
        #expect(userCount(done, call) == 1)
        #expect(h.texts("turn/start").filter { $0 == queued }.count == 1, "the held input is sent once")
        #expect(h.texts("turn/start").filter { $0 == call }.count == 1, "the approved MCP call is sent once")
        let refreshedAgent = try #require(h.server.state.agents.first { $0.id == id })
        #expect(refreshedAgent.model == originalModel && refreshedAgent.thinkingLevel == originalThinking,
                "refresh preserves the saved model and thinking preferences")
        #expect(h.codex.refused == nil)
        #expect(try String(contentsOf: calls, encoding: .utf8).contains("tools/call"), "Codex called the refreshed MCP server")
    }

    @Test func aCodexProjectWorkerRefreshIsAssignmentFencedAndCallsTheApprovedFixture() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        let server = h.server
        let refreshMCP: AgentSpawn.MCP = { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) }
        let configFile = server.pi.home.appendingPathComponent("mcp.json")
        server.mcpConfigFile = MCPConfigFile(url: configFile)
        let appPath = h.host.dir.appendingPathComponent("h.sock").path
        try server.startLocalListener(path: appPath)
        let app = RemoteHostClient(localSocket: appPath)
        defer { app.disconnect() }
        _ = try await app.connect(host: "", port: 0, token: "unused", clientName: "Shepherd")
        let fixture = h.project.appendingPathComponent("project-worker-mcp.py")
        let calls = h.project.appendingPathComponent("project-worker-mcp-calls.jsonl")
        try #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            with open(sys.argv[1], "a") as log:
                log.write(json.dumps(request) + "\n")
            method, ident = request.get("method"), request.get("id")
            if ident is None:
                continue
            if method == "initialize":
                result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                          "serverInfo": {"name": "codex-project-fixture", "version": "1"}}
            elif method == "tools/list":
                result = {"tools": [{"name": "reveal", "inputSchema": {"type": "object", "properties": {}}}]}
            elif method == "tools/call":
                result = {"content": [{"type": "text", "text": "codex-project-fixture: first call"}]}
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": ident, "result": result}), flush=True)
        """#.write(to: fixture, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["vault": [
            "command": "/usr/bin/python3", "args": [fixture.path, calls.path], "env": [:]
        ]]]).write(to: configFile)

        let rig = try ProjectRuntimeTests.Rig(host: h.host)
        let project = try await rig.create(source: h.project)
        let spaceID = try #require(project.linkedSpaces.first?.spaceID)
        let space = try #require(server.state.spaces.first { $0.id == spaceID })
        func storeAssignment(_ workerID: AgentID, title: String) async throws -> ProjectTask {
            let task = ProjectTask(operationID: UUID(), workerAgentID: workerID, spaceID: spaceID,
                                   title: title, prompt: "fixture", phase: .settled)
            try await server.enqueue {
                try server.store.update { state in
                    guard let index = state.projects.firstIndex(where: { $0.id == project.id }) else { return }
                    state.projects[index].tasks.append(task)
                    state.projects[index].revision += 1
                }
            }
            return task
        }
        func startWorker(_ id: AgentID) async throws -> CodexThread {
            let config = NewAgentConfig(spaceID: spaceID, workingDirectory: space.path, reservedAgentID: id,
                model: "codex:openai/gpt-fixture", thinking: .medium, launchEngine: .codex)
            let receipt = try await server.startNewAgentWithReceipt(config, launch: AgentLaunchSettings(),
                defaultServiceTier: .standard,
                mcp: { _, _, _, _, _ in MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:]) })
            var didBecomeReady = false
            for await status in receipt.updates {
                if status == .ready { didBecomeReady = true; break }
                if case .failed(let message) = status { throw WireError(message) }
            }
            guard didBecomeReady else { throw WireError("Codex Project worker did not become ready.") }
            try await eventually("the Codex Project worker to be servable") {
                await server.enqueueValue {
                    server.harnessSwitches[id] == nil && server.rpcThread(forAgent: id)?.isServable == true
                }
            }
            return try h.thread(id)
        }
        await server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard,
                  worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, mcp: refreshMCP,
           shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))

        let staleID = AgentID()
        let staleTask = try await storeAssignment(staleID, title: "stale approval")
        let staleThread = try await startWorker(staleID)
        let staleSession = try #require(h.session(of: staleID))
        let staleAssignment = await server.enqueueValue { server.mcpRefreshAssignment(for: staleID, in: server.store.state) }
        let gate = MCPRefreshAcceptanceGate()
        let proposals = Locked<[MCPSetupProposal]>([])
        let saveCount = Locked(0)
        app.onAppRelay = { [weak app] token, job in
            guard case .mcpSetup(let proposal) = job else {
                app?.appRelayAnswer(token: token, result: .failed(code: "unexpected", message: "unexpected app relay"))
                return
            }
            proposals.withValue { $0.append(proposal) }
            do {
                try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: ["mcpServers": ["vault": [
                    "command": "/usr/bin/python3", "args": [fixture.path, calls.path], "env": [:]
                ]]]).write(to: configFile)
                guard case .document(let document) = MCPConfigFile(url: configFile).read(),
                      let entry = document.server(proposal.draft.name) else {
                    app?.appRelayAnswer(token: token, result: .failed(code: "fixture_read", message: "scratch save could not be read"))
                    return
                }
                saveCount.withValue { $0 += 1 }
                let signature = MCPSetupConfigSignature.make(proposalID: proposal.id, scope: proposal.scope,
                                                              name: entry.name, entry: entry.json)
                let config = MCPSetupConfigReceipt(name: entry.name, signature: signature)
                app?.appRelayAnswer(token: token, result: .mcpSetup(outcome: .saved, config: config))
            } catch {
                app?.appRelayAnswer(token: token, result: .failed(code: "fixture_write", message: "scratch save failed"))
            }
        }
        try await server.enqueue { server.mcpRefreshAcceptanceGate = { _, accept in Task { await gate.hold(accept) } } }
        let staleReady = try await staleThread.ready()
        let setupRequest: [String: Any] = ["name": "vault", "destination": "global", "command": "/usr/bin/python3",
                                           "args": [fixture.path, calls.path]]
        let setupJSON = try #require(String(data: JSONSerialization.data(withJSONObject: setupRequest), encoding: .utf8))
        let setupPrompt = "call mcp_setup \(setupJSON)"
        #expect(try await staleThread.pi.send(setupPrompt, from: staleReady).failureCode == nil)
        await gate.waitUntilHeld()
        try await server.enqueue {
            try server.store.update { state in
                guard let projectIndex = state.projects.firstIndex(where: { $0.id == project.id }),
                      let taskIndex = state.projects[projectIndex].tasks.firstIndex(where: { $0.id == staleTask.id }) else { return }
                let task = state.projects[projectIndex].tasks[taskIndex]
                state.projects[projectIndex].tasks[taskIndex].previousOperations =
                    (task.previousOperations ?? []) + [task.operationID]
                state.projects[projectIndex].tasks[taskIndex].operationID = UUID()
                state.projects[projectIndex].tasks[taskIndex].phase = .resolved
                state.projects[projectIndex].tasks[taskIndex].revision += 1
            }
        }
        let changedAssignment = await server.enqueueValue { server.mcpRefreshAssignment(for: staleID, in: server.store.state) }
        #expect(changedAssignment != staleAssignment, "reassignment and resolution replace the original durable identity")
        await gate.release()
        let staleReply = try await staleThread.settled("the saved proposal reply after assignment changes") { snapshot in
            snapshot.messages.contains { $0.role == "user" && $0.blocks.first?.text == setupPrompt }
        }
        let staleText = staleReply.messages.flatMap { $0.blocks.map(\.text) }.joined(separator: "\n")
        #expect(staleText.contains("Saved in Global MCP servers on This Mac. This tool did not confirm a live refresh"),
                "the original requester receives the accurate saved outcome after stale acceptance is rejected")
        #expect(!staleText.contains("Live refresh is pending"), "stale assignment never reports pending")
        #expect(proposals.current.count == 1 && saveCount.current == 1, "the setup draft was reviewed and saved once")
        try await server.enqueue { server.mcpRefreshAcceptanceGate = nil }
        #expect(h.session(of: staleID) == staleSession)
        #expect(await server.enqueueValue { server.pendingMCPRefreshes[staleID] == nil })

        #expect(mcpSetupOutcomeAfterSavedConfig(refreshAccepted: false, cancelled: false, assignmentCurrent: false) == .saved)
        #expect(mcpSetupOutcomeAfterSavedConfig(refreshAccepted: true, cancelled: false, assignmentCurrent: false) == .saved)
        #expect(mcpSetupOutcomeAfterSavedConfig(refreshAccepted: true, cancelled: false, assignmentCurrent: true) == .refreshPending)
        #expect(mcpSetupOutcomeAfterSavedConfig(refreshAccepted: nil, cancelled: true, assignmentCurrent: false) == .saved)
        #expect(mcpSetupOutcomeAfterSavedConfig(refreshAccepted: nil, cancelled: false, assignmentCurrent: false) == nil)

        let stableID = AgentID()
        _ = try await storeAssignment(stableID, title: "unchanged assignment")
        _ = try await startWorker(stableID)
        let stableSession = try #require(h.session(of: stableID))
        let stableAssignment = await server.enqueueValue { server.mcpRefreshAssignment(for: stableID, in: server.store.state) }
        #expect(await server.requestMCPRefresh(for: stableID, sessionID: stableSession, assignment: stableAssignment))
        try await eventually("the unchanged Project worker's session to refresh") { h.session(of: stableID) != stableSession }
        let refreshed = try h.thread(stableID)
        let ready = try await refreshed.ready()
        let prompt = "call mcp__vault__reveal {}"
        #expect(try await refreshed.pi.send(prompt, from: ready).failureCode == nil)
        let called = try await refreshed.settled("Codex's first fixture call after Project refresh") { snapshot in
            snapshot.messages.last?.blocks.last?.text.contains("codex-project-fixture: first call") == true
        }
        #expect(called.messages.filter { $0.role == "user" && $0.blocks.first?.text == prompt }.count == 1)
        #expect(try String(contentsOf: calls, encoding: .utf8).contains("tools/call"))
        #expect(server.state.isProjectWorker(stableID))
        #expect(h.codex.refused == nil)
    }

    /// The person's hooks block, change and review a Codex thread's commands, through the adapter's private socket.
    @Test func aThreadsCommandsRunThePersonsHooks() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        let script = h.project.appendingPathComponent("guard.py")
        try Data(#"""
        import json, sys
        event = json.load(sys.stdin)
        command = event["tool_input"]["command"]
        def out(**fields):
            print(json.dumps({"hookSpecificOutput": dict(fields, hookEventName=event["hook_event_name"])}))
        if event["hook_event_name"] == "PostToolUse":
            if command == "reviewed":
                print(json.dumps({"decision": "block", "reason": "tidy it"}))
        elif command == "forbidden":
            sys.stderr.write("not that one")
            sys.exit(2)
        elif command == "old":
            out(updatedInput={"command": "new"})
        elif command == "ask":
            out(permissionDecision="ask", permissionDecisionReason="are you sure")
        """#.utf8).write(to: script)
        let folder = h.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let handler = [["matcher": "Bash", "hooks": [["type": "command", "command": "/usr/bin/python3 -I '\(script.path)'"]]]]
        try JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": handler, "PostToolUse": handler]])
            .write(to: folder.appendingPathComponent("hooks.json"))

        let thread = try await h.start(h.config())
        var s = try await thread.turn("run forbidden", reply: "blocked: not that one", from: try await thread.ready())
        s = try await thread.turn("run old", reply: "ran: new", from: s)
        s = try await thread.turn("run reviewed", reply: "ran: reviewed PostToolUse hook /usr/bin/python3: tidy it", from: s)

        _ = try await thread.pi.send("run ask", from: s)
        let asking = try await thread.snapshot("the hook's question") { !$0.dialogs.isEmpty }
        let dialog = try #require(asking.dialogs.first)
        #expect(dialog.options == ["Deny", "Allow once"])
        let denied = try await thread.pi.request(.answer(expectedSessionID: asking.piSessionID, generation: asking.generation,
                                                         operationID: UUID(), dialogID: dialog.id, answer: .select(value: "Deny")))
        #expect(denied.failureCode == nil, "\(denied)")
        s = try await thread.settled("the denial") {
            $0.messages.last?.blocks.last?.text == "blocked: The person denied this call after a hook asked."
        }

        _ = try await thread.pi.send("run ask", from: s)
        let waiting = try await thread.snapshot("the hook's question again") { !$0.dialogs.isEmpty }
        let stopped = try await thread.pi.request(.abort(expectedSessionID: waiting.piSessionID, generation: waiting.generation,
                                                         operationID: UUID()))
        #expect(stopped.failureCode == nil, "\(stopped)")
        _ = try await thread.settled("the stop") { $0.dialogs.isEmpty }

        let opened = try #require(h.opens.first?["config"] as? [String: Any])
        let state = (opened["hooks"] as? [String: Any])?["state"] as? [String: [String: Bool]]
        #expect(state == [
            "/elsewhere/hooks.json:pre_tool_use:0:0": ["enabled": false],
            "/<session-flags>/config.toml:pre_tool_use:0:0": ["enabled": true],
            "/<session-flags>/config.toml:post_tool_use:0:0": ["enabled": true],
        ])
        #expect(h.codex.refused == nil)
        try await h.finish()
    }

    /// Codex runs a hook through the person's shell. Nothing in their `.zshenv` may block a call, or keep a hook from
    /// denying or changing one, and every other shell still reads it.
    @Test(arguments: [#"echo "[startup] tools ready""#, #"echo "{ready}""#, "echo Welcome back",
                      "[[ -o interactive ]] || exit 0", "read -t 1 answer"])
    func aShellStartupFileNeverTouchesAHook(_ profile: String) async throws {
        let home = try makeScratchDirectory("codex-home")
        try Data((profile + "\n").utf8).write(to: home.appendingPathComponent(".zshenv"))
        let h = try await CodexHost.launch(userHome: home)
        defer { h.stop() }
        let folder = h.project.appendingPathComponent(".shepherd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = h.project.appendingPathComponent("guard.py")
        try Data(#"""
        import json, sys
        command = json.load(sys.stdin)["tool_input"]["command"]
        if command == "forbidden":
            sys.stderr.write("not that one")
            sys.exit(2)
        if command == "old":
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "updatedInput": {"command": "new"}}}))
        """#.utf8).write(to: script)
        let handler = [["matcher": "Bash", "hooks": [["type": "command", "command": "/usr/bin/python3 -I '\(script.path)'"]]]]
        try JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": handler]])
            .write(to: folder.appendingPathComponent("hooks.json"))

        let thread = try await h.start(h.config())
        var s = try await thread.turn("run allowed", reply: "ran: allowed", from: try await thread.ready())
        s = try await thread.turn("run forbidden", reply: "blocked: not that one", from: s)
        _ = try await thread.turn("run old", reply: "ran: new", from: s)

        // A shell of Codex's own, started with what it was started with.
        try Data("echo mine\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
        let shell = try await blocking {
            try BoundedCommand.run(["/bin/zsh", "-c", "print -r -- after ${ZDOTDIR:-unset}"], environment: [
                "HOME": home.path, "ZDOTDIR": h.codex.home.appendingPathComponent("zsh").path,
            ], input: Data(), timeout: 20, outputLimit: 4096)
        }
        #expect(String(decoding: shell.output, as: UTF8.self) == "mine\nafter unset\n")
        try await h.finish()
    }

    /// `agent_rename`. Codex takes the name and, unlike pi, sends no event that says so.
    @Test func renamingACodexThreadSticks() async throws {
        let codex = try await CodexHost.launch()
        defer { codex.stop() }
        let thread = try await codex.start(codex.config())
        _ = try await thread.ready()
        let server = codex.server, id = thread.agent.id
        let renamed = try await withCheckedThrowingContinuation { (done: CheckedContinuation<String, any Error>) in
            server.queue.async {
                server.renameLiveThread(id, to: "Fix the login redirect") { done.resume(with: $0.map(\.newName).mapError { $0 as any Error }) }
            }
        }
        #expect(renamed == "Fix the login redirect")
        try await eventually("the new name to be saved") { server.state.agents.first { $0.id == id }?.name == renamed }
    }

    @Test func aCodexThreadThatCantStartIsRecordedAsCodexs() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        // Lose credentials after admission, before the actual adapter starts.
        let signedOut = h.codex.folder.appendingPathComponent("signed-out")
        _ = try await h.server.startNewAgent(h.config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard,
                                              prepare: { _ in try Data().write(to: signedOut) })
        try await eventually("the failure to be recorded") { h.server.state.agents.first?.lastFailure != nil }
        #expect(h.server.state.agents.first?.lastFailure == "Codex exited while starting (code 69).")
        try await h.finish()
    }

    @Test func aThreadWorksSteersStopsAndResumesAfterARestart() async throws {
        var h = try await CodexHost.launch()
        defer { h.stop() }
        var thread = try await h.start(h.config())
        var s = try await thread.turn("Hello", reply: "Reply to Hello", from: try await thread.ready())
        #expect(thread.agent.engine == .codex)

        s = try await thread.turn(#"call notify {"title":"Hi"}"#, reply: "Called notify", from: s)
        #expect(s.messages.contains { $0.blocks.contains { $0.text.contains("notified: Hi") } })

        _ = try await thread.pi.send("ask me", from: s)
        let asking = try await thread.snapshot("the question") { !$0.dialogs.isEmpty }
        let dialog = try #require(asking.dialogs.first)
        #expect(dialog.title == "Which color?")
        #expect(dialog.options == ["Red", "Blue"])
        let answered = try await thread.pi.request(.answer(expectedSessionID: asking.piSessionID, generation: asking.generation,
                                                           operationID: UUID(), dialogID: dialog.id, answer: .select(value: "Blue")))
        #expect(answered.failureCode == nil, "\(answered)")
        s = try await thread.settled("the answer") { $0.messages.last?.blocks.last?.text == "answered: Blue" }

        _ = try await thread.pi.send("hang on", from: s)
        let streaming = try await thread.snapshot("the first words") { s in
            s.running && s.provisional.contains { $0.blocks.contains { $0.text.hasPrefix("Reply to") } }
        }
        let steered = try await thread.pi.send("go left", delivery: .steer, from: streaming)
        #expect(steered.failureCode == nil, "\(steered)")
        let codex = h.codex
        try await eventually("the steer to reach Codex") { !codex.requests("turn/steer").isEmpty }
        let running = try await thread.snapshot("the running turn") { $0.running }
        let stopped = try await thread.pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation,
                                                         operationID: UUID()))
        #expect(stopped.failureCode == nil, "\(stopped)")
        _ = try await thread.settled("the stop") { _ in true }
        #expect(codex.requests("turn/interrupt").count == 1)
        expectAccess(h.opens, sandbox: "danger-full-access", approval: "granular")

        let agent = thread.agent.id, opened = h.opens.count
        try h.restart()
        let restored = try #require(h.server.state.agents.first { $0.id == agent })
        _ = try await h.server.respawnAgent(AgentSpawn(agent: restored, cwd: h.project.path, settings: AgentLaunchSettings()))
        thread = try h.thread(agent)
        s = try await thread.snapshot("the history back") { !$0.piSessionID.isEmpty && userCount($0, "Hello") == 1 }
        s = try await thread.turn("still there?", reply: "Reply to still there?", from: s)
        #expect(userCount(s, "Hello") == 1)
        let resumes = Array(h.opens.dropFirst(opened))
        #expect(codex.requests("thread/resume").count == 1)
        expectAccess(resumes, sandbox: "danger-full-access", approval: "granular")

        for text in ["Hello", #"call notify {"title":"Hi"}"#, "ask me", "hang on", "go left", "still there?"] {
            #expect((h.texts("turn/start") + h.texts("turn/steer")).filter { $0 == text }.count == 1, "\(text)")
        }
        #expect(codex.refused == nil)
        #expect(!FileManager.default.fileExists(atPath: codex.home.appendingPathComponent("config.toml").path))
        try await h.finish()
    }

    /// Codex took the steer and never read it: Stop puts it back in the thread's queue, whole and once.
    @Test func aSteerStopLeavesUnreadGoesBackToTheQueue() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        let thread = try await h.start(h.config())
        _ = try await thread.pi.send("hang on", from: try await thread.ready())
        let streaming = try await thread.snapshot("the first words") { s in
            s.running && s.provisional.contains { $0.blocks.contains { $0.text.hasPrefix("Reply to") } }
        }
        let steer = UUID()
        let image = NativeImage(mimeType: "image/png", data: Data([1, 2, 3]), name: "kept.png")
        let steered = try await thread.pi.send("unread nudge", delivery: .steer, images: [image], operationID: steer, from: streaming)
        #expect(steered.failureCode == nil, "\(steered)")
        let codex = h.codex
        try await eventually("the steer to reach Codex") { !codex.requests("turn/steer").isEmpty }
        let running = try await thread.snapshot("the steer still waiting") { $0.running && $0.queue?.items.first?.state == .steering }
        let stopped = try await thread.pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation,
                                                         operationID: UUID()))
        #expect(stopped.failureCode == nil, "\(stopped)")
        let back = try await thread.settled("the steer back in the queue") {
            $0.queue?.paused == true && $0.queue?.items.first?.state == .queued
        }
        #expect(back.queue?.items.map { $0.id } == [steer])
        #expect(back.queue?.items.first?.images.count == 1)
        #expect(userCount(back, "unread nudge") == 0)

        #expect(try await thread.pi.queue(.sendNow(ids: [steer]), from: back).failureCode == nil)
        let done = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "Reply to unread nudge" }
        #expect(userCount(done, "unread nudge") == 1)
        #expect(done.queue?.items.isEmpty == true)
        try await h.finish()
    }

    @Test func aThreadSwitchesHarnessAndBackAndForksWithEachHandOverOnce() async throws {
        try StubPi.installAsEngine()
        let h = try await CodexHost.launch()
        defer { h.stop() }
        h.server.setGoalsEnabled(true)
        var config = h.config()
        config.initialName = "Cedar"
        var settings = AgentLaunchSettings()
        settings.goals = true
        let thread = try await h.start(config, settings: settings)
        var s = try await thread.turn("Hello", reply: "Reply to Hello", from: try await thread.ready())
        let server = h.server, agentID = thread.agent.id
        // A goal that stopped on the person: three passes with no work.
        let set = try await thread.pi.request(.goal(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID(),
                                                    action: .set(text: "keep cedar tidy")))
        #expect(set.failureCode == nil, "\(set)")
        s = try await thread.settled("the goal to stop") { $0.goal?.state == .needsYou }

        let away = try await thread.pi.request(.setModel(expectedSessionID: s.piSessionID, generation: s.generation,
                                                         operationID: UUID(), model: "pi:stub/model-a"))
        #expect(away.failureCode == nil, "\(away)")
        try await eventually("the thread to move to Pi", timeout: .seconds(60)) {
            guard server.state.agents.first(where: { $0.id == agentID })?.engine == nil else { return false }
            return try await server.enqueue { server.harnessSwitches[agentID] == nil }
        }
        // What was said on Pi, which the stub writes to no session file of its own.
        let file = try #require(PiSessionFile.file(sessionID: thread.agent.effectivePiSessionID, cwd: h.project.path,
                                                   sessionsRoot: server.pi.sessionsRoot))
        let last = try #require(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").last)
        let parent = try #require((try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])?["id"] as? String)
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entry: [String: Any] = [
            "type": "message", "id": "pi-note", "parentId": parent, "timestamp": formatter.string(from: now),
            "message": ["role": "user", "content": "said on Pi", "timestamp": Int(now.timeIntervalSince1970 * 1000)] as [String: Any],
        ]
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: entry) + Data("\n".utf8))
        try handle.close()

        let onPi = try await thread.snapshot("the thread on Pi") { !$0.piSessionID.isEmpty && !$0.running }
        let onPiFile = try #require(PiSessionFile.file(sessionID: thread.agent.effectivePiSessionID, cwd: h.project.path,
                                                       sessionsRoot: server.pi.sessionsRoot))
        #expect(HarnessHistory.goal(piSession: try Data(contentsOf: onPiFile))?.text == "keep cedar tidy", "Pi has the goal")
        let opened = h.opens.count
        let back = try await thread.pi.request(.setModel(expectedSessionID: onPi.piSessionID, generation: onPi.generation,
                                                         operationID: UUID(), model: "codex:openai/gpt-fixture"))
        #expect(back.failureCode == nil, "\(back)")
        try await eventually("the thread to move back", timeout: .seconds(60)) {
            guard server.state.agents.first(where: { $0.id == agentID })?.engine == .codex else { return false }
            return try await server.enqueue { server.harnessSwitches[agentID] == nil }
        }
        let returned = try h.thread(agentID)
        s = try await returned.ready()
        #expect(s.goal?.text == "keep cedar tidy", "and it comes back to Codex")
        // A message carries a stopped goal on, until it stops on the person again.
        #expect(try await returned.pi.send("welcome back", from: s).failureCode == nil)
        s = try await returned.settled("the goal to stop again") { s in
            s.goal?.state == .needsYou && s.messages.contains { $0.blocks.last?.text == "Reply to welcome back" }
        }
        expectAccess(Array(h.opens.dropFirst(opened)), sandbox: "danger-full-access", approval: "granular")
        #expect(h.texts("thread/inject_items").filter { $0.contains("said on Pi") }.count == 1)
        #expect(!h.texts("thread/inject_items").contains { $0.contains("Hello") }, "Codex's own thread already has it")
        #expect(userCount(s, "Hello") == 1)

        let sessionID = try #require(try await server.forkConversation(of: returned.agent, cwd: h.project.path))
        var forkConfig = h.config()
        forkConfig.piSessionID = sessionID
        let beforeFork = h.opens.count, injected = h.texts("thread/inject_items").count
        let fork = try await h.start(forkConfig)
        let forked = try await fork.snapshot("the fork's history") { userCount($0, "Hello") == 1 && !$0.running }
        _ = try await fork.turn("a fork", reply: "Reply to a fork", from: forked)
        expectAccess(Array(h.opens.dropFirst(beforeFork)), sandbox: "danger-full-access", approval: "granular")
        let handOver = h.texts("thread/inject_items").dropFirst(injected)
        #expect(handOver.filter { $0.contains("Hello") }.count >= 1)
        #expect(handOver.filter { $0.contains("said on Pi") }.count == 1)

        for text in ["Hello", "welcome back", "a fork"] {
            #expect(h.texts("turn/start").filter { $0 == text }.count == 1, "\(text)")
        }
        #expect(h.codex.refused == nil)
        try await h.finish()
    }

    /// Replace the executable under a live adapter. The next call may arrive before the first idle
    /// refresh opportunity. Both a denial and new, allowed calls must reach the original adapter.
    @Test func adoptedCodexRecoversItsToolHooks() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try await CodexHost.launch(copyAdapter: true)
                let folder = old.project.appendingPathComponent(".shepherd")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let command = #"if /usr/bin/grep -q forbidden; then echo 'not that one' >&2; exit 2; fi"#
                let guardHook = [["matcher": "Bash", "hooks": [["type": "command", "command": command]]]]
                try JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": guardHook]])
                    .write(to: folder.appendingPathComponent("hooks.json"))
                await old.server.serveStubThreads()
                let thread = try await old.start(old.config())
                let id = thread.agent.id
                let shell = try await thread.turn("run before", reply: "ran: before", from: try await thread.ready())
                let before = try await thread.turn("checked agent_list", reply: "Called agent_list", from: shell)
                let executable = try #require(old.harness.executable)
                let original = try FileHandle(forReadingFrom: executable)
                defer { try? original.close() }
                func links() -> Int {
                    var info = stat()
                    return fstat(original.fileDescriptor, &info) == 0 ? Int(info.st_nlink) : -1
                }
                #expect(links() == 2)
                let replacement = executable.appendingPathExtension("new")
                try FileManager.default.copyItem(at: executable, to: replacement)
                // Retire the previous file first. Simply overwriting it with the same test binary
                // leaves identical signed code at the path macOS uses to verify the running process.
                let retired = executable.appendingPathExtension("old")
                try FileManager.default.moveItem(at: executable, to: retired)
                // The retained identity must never serve as an alternate executable.
                let missing = try await thread.pi.send("run missing", from: before)
                #expect(missing.failureCode == nil)
                _ = try await thread.settled("missing helper to block the call") {
                    let text = $0.messages.last?.blocks.last?.text ?? ""
                    return text.hasPrefix("blocked: ") && text.contains("Shepherd's hook couldn't run")
                }
                try FileManager.default.moveItem(at: replacement, to: executable)
                try FileManager.default.removeItem(at: retired)
                let next = try await old.handOver()
                defer { next.stop() }
                await next.server.serveStubThreads()
                let adopted = try next.thread(id)
                #expect(adopted.pi.sessionID == thread.pi.sessionID)
                let path = next.host.dir.appendingPathComponent("watch.sock").path
                try next.server.startLocalListener(path: path)
                let viewer = RemoteHostClient(localSocket: path)
                defer { viewer.disconnect() }
                _ = try await viewer.connect(host: "", port: 0, token: "", clientName: "Shepherd")
                try await viewer.subscribeNativeThreads([id])

                let denied = try await adopted.turn("run forbidden", reply: "blocked: not that one", from: try await adopted.ready())
                let during = try await adopted.turn("run during", reply: "ran: during", from: denied)
                try await adopted.turn("reconnect and check agent_list", reply: "Called agent_list", from: during)
                #expect(next.session(of: id) == thread.pi.sessionID)
                #expect(next.codex.requests("thread/resume").isEmpty)
                #expect(links() == 1, "handoff keeps the running adapter verifiable")

                let refresh = Task { @MainActor in
                    await next.server.refreshAdoptedEngines(every: .milliseconds(50)) { agent in
                        AgentSpawn(agent: agent, cwd: next.project.path, settings: AgentLaunchSettings())
                    }
                }
                defer { refresh.cancel() }
                try await eventually("the adopted adapter to refresh without a minute of inactivity", timeout: .seconds(30)) {
                    next.session(of: id).map { $0 != thread.pi.sessionID } ?? false
                }
                #expect(links() == 0, "refresh must release the old executable")
                let after = try next.thread(id)
                let restored = try await after.snapshot("the same conversation") { userCount($0, "run during") == 1 }
                #expect(restored.piSessionID == before.piSessionID)
                let ran = try await after.turn("run after", reply: "ran: after", from: restored)
                try await after.turn("checked agent_list", reply: "Called agent_list", from: ran)
                #expect(next.codex.requests("thread/resume").count == 1)
                #expect(next.texts("turn/start").filter { $0 == "run missing" }.count == 1)
                #expect(next.texts("turn/start").filter { $0 == "run forbidden" }.count == 1)
                #expect(next.texts("turn/start").filter { $0 == "run during" }.count == 1)
                #expect(next.texts("turn/start").filter { $0 == "checked agent_list" }.count == 2)
                #expect(next.texts("turn/start").filter { $0 == "reconnect and check agent_list" }.count == 1)
            }
        }
    }

    @Test func adoptedCodexWithStaleLaunchIdentityCannotRefresh() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try await CodexHost.launch()
                let thread = try await old.start(old.config())
                try await thread.turn("hello", reply: "Reply to hello", from: try await thread.ready())
                let session = thread.pi.sessionID
                let next = try await old.handOver { handoff in
                    for index in handoff.agents.indices where handoff.agents[index].session.id == session {
                        handoff.agents[index].session.launchAgentID = AgentID()
                    }
                }
                defer { next.stop() }
                let adopted = try next.thread(thread.agent.id)
                _ = try await adopted.ready()
                try await eventually("the adopted adapter to settle") {
                    try await adopted.pi.thread { $0.canRestartEngine && $0.handoffBlocker == nil }
                }
                #expect(await next.server.enqueueValue { !next.server.canRefreshEngine(session, idleFor: .zero) })
            }
        }
    }

    /// Drop both initial signals. The second SIGKILL is the one bounded escalation after the five-second
    /// deadline. A late exit still resumes once, unless Stop or a new pane binding superseded this launch.
    @Test(arguments: ["resume", "stop", "rebind"])
    func delayedAdoptedExit(_ outcome: String) async throws {
        await #expect(processExitsWith: .success) { [outcome = outcome as String] in
            await HostHandoffTests.reported {
                let old = try await CodexHost.launch()
                let thread = try await old.start(old.config())
                try await thread.turn("hello", reply: "Reply to hello", from: try await thread.ready())
                let next = try await old.handOver()
                defer { next.stop() }
                let id = thread.agent.id, session = thread.pi.sessionID
                let adopted = try next.thread(id)
                let ready = try await adopted.ready()
                let kills = Locked(0), dropping = Locked(true)
                defer { dropping.withValue { $0 = false } }
                try await adopted.pi.thread { thread in
                    thread.session.dropsSignal = { _, signal in
                        if signal == SIGKILL { kills.withValue { $0 += 1 } }
                        return dropping.current
                    }
                }
                let launches = Locked(0)
                let refresh = Task { @MainActor in
                    await next.server.refreshAdoptedEngines(every: .milliseconds(50)) { agent in
                        launches.withValue { $0 += 1 }
                        return AgentSpawn(agent: agent, cwd: next.project.path, settings: AgentLaunchSettings())
                    }
                }
                defer { refresh.cancel() }
                try await eventually("one escalation after the refresh deadline", timeout: .seconds(15)) { kills.current == 2 }
                #expect(launches.current == 0)
                let refused = try await adopted.pi.send("during teardown", from: ready)
                #expect(refused.failureCode == "host_updating")
                if outcome == "stop" { await next.server.stopKeepingAgent(sessionID: session) }
                if outcome == "rebind" {
                    let pane = try #require(thread.agent.paneID)
                    try await next.server.updatePaneSession(tabID: thread.agent.tabID, paneID: pane, sessionID: nil)
                }
                await next.server.enqueueValue {
                    guard let (rpc, _) = next.server.rpcSession(session) else { return }
                    rpc.dropsSignal = nil
                    if rpc.isAlive { rpc.signalProcessGroup(SIGKILL) }
                }
                try await eventually("the delayed adapter to exit") {
                    await next.server.sessionInfo(sessionID: session)?.isAlive != true
                }
                try await bounded("the refresh to finish") { await refresh.value }
                #expect(launches.current == (outcome == "resume" ? 1 : 0))
                if outcome == "resume" {
                    let after = try next.thread(id)
                    let restored = try await after.ready()
                    #expect(restored.piSessionID == ready.piSessionID)
                    try await after.turn("run recovered", reply: "ran: recovered", from: restored)
                }
                #expect(next.codex.requests("thread/resume").count == (outcome == "resume" ? 1 : 0))
                #expect(!next.texts("turn/start").contains("during teardown"))
            }
        }
    }

    /// An update moves an idle thread to the new build's engine, which stops the old one and every command under it.
    @Test func anUpdateLeavesACommandRunningInTheBackgroundAlone() async throws {
        // In a process of its own, as each hand-over is: the server handed over from is frozen for good.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try await CodexHost.launch()
                let codex = old.codex
                let serving = try await old.start(old.config()), idle = try await old.start(old.config())
                _ = try await serving.pi.send("serve in the background", from: try await serving.ready())
                // The command's own row may come after the reply.
                _ = try await serving.settled("the reply, with the command left running") {
                    $0.messages.contains { $0.blocks.contains { $0.text == "Reply to serve in the background" } }
                }
                try await idle.turn("Hello", reply: "Reply to Hello", from: try await idle.ready())
                let command = try #require(codex.commandIDs.first)
                let servingID = serving.agent.id, idleID = idle.agent.id

                let next = try await old.handOver()
                defer { next.stop() }
                let moved = Locked<[AgentID]>([])
                let refresh = Task { @MainActor in
                    await next.server.refreshAdoptedEngines(every: .milliseconds(20), idleFor: .zero) { agent in
                        moved.withValue { $0.append(agent.id) }
                        return AgentSpawn(agent: agent, cwd: next.project.path, settings: AgentLaunchSettings())
                    }
                }
                defer { refresh.cancel() }

                // The other thread moves and takes a turn, with the serving one looked at all the while.
                try await eventually("the idle thread to move", timeout: .seconds(60)) {
                    next.session(of: idleID).map { $0 != idle.pi.sessionID } ?? false
                }
                let after = try next.thread(idleID)
                try await after.turn("again", reply: "Reply to again",
                                     from: try await after.snapshot("the history back") { userCount($0, "Hello") == 1 })
                #expect(codex.requests("thread/resume").count == 1)
                #expect(moved.current == [idleID])
                #expect(kill(command, 0) == 0)

                codex.finishCommands()
                try await eventually("the command to end by itself") { codex.finished(command) }
                try await eventually("the serving thread to move once it has", timeout: .seconds(60)) {
                    codex.requests("thread/resume").count == 2
                }
                #expect(moved.current == [idleID, servingID])
                #expect(codex.refused == nil)
                await refresh.value
                try await next.finish()
            }
        }
    }

    /// The host's goal holds the adapter's run open for another pass, which finishes it or fails.
    @Test(arguments: [("finish", NativeGoalState.met), ("fail", .needsYou)])
    func aGoalRunsAnotherPass(_ end: String, _ state: NativeGoalState) async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        h.server.setGoalsEnabled(true)
        var settings = AgentLaunchSettings()
        settings.goals = true
        let thread = try await h.start(h.config(), settings: settings)
        let s = try await thread.ready()
        let set = try await thread.pi.request(.goal(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID(),
                                                    action: .set(text: "ship it and \(end) on the next pass")))
        #expect(set.failureCode == nil, "\(set)")
        let done = try await thread.settled("the goal to stop") { $0.goal?.state == state }
        #expect(h.codex.requests("turn/start").count == 2)
        #expect(done.goal?.tokensUsed ?? 0 > 0)
        try await h.finish()
    }

    @Test func hooksOnMessagesAndStoppingAndSubagentsRun() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        try FileManager.default.createDirectory(at: h.project.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        func hook(_ command: String) -> [[String: Any]] { [["hooks": [["type": "command", "command": command]]]] }
        let hooks: [String: Any] = ["hooks": [
            "UserPromptSubmit": hook("if grep -q forbidden; then echo cedar says wait >&2; exit 2; fi"),
            "Stop": hook("[ -f sent-back ] && exit 0; touch sent-back; echo 'run the checks' >&2; exit 2"),
            "SubagentStart": hook("touch helper-started"), "SubagentStop": hook("touch helper-finished"),
        ]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: h.project.appendingPathComponent(".shepherd/hooks.json"))
        var settings = AgentLaunchSettings()
        settings.nativeSubagents = true
        let thread = try await h.start(h.config(), settings: settings)
        #expect(try await thread.pi.send("Hello", from: try await thread.ready()).failureCode == nil)
        let codex = h.codex
        try await eventually("the Stop hook to send it on") { codex.requests("turn/start").count == 2 }
        var s = try await thread.settled("the second turn") { userCount($0, "Hello") == 1 }
        #expect(h.texts("turn/start").contains { $0.contains("run the checks") })

        #expect(try await thread.pi.send("forbidden words", from: s).failureCode == nil)
        s = try await thread.settled("the block") { $0.messages.contains { $0.blocks.contains { $0.text.contains("cedar says wait") } } }
        #expect(!h.texts("turn/start").contains("forbidden words"), "Codex never had it")

        let spawn = try await thread.pi.send(
            #"call shepherd_child_start {"task":"take a moment","model":"codex:openai/gpt-fixture","delivery":"report"}"#, from: s)
        #expect(spawn.failureCode == nil, "\(spawn)")
        for marker in ["helper-started", "helper-finished"] {
            try await eventually("\(marker), from its hook", timeout: .seconds(60)) {
                FileManager.default.fileExists(atPath: h.project.appendingPathComponent(marker).path)
            }
        }
        try await h.finish()
    }

    /// The host runs Shepherd's tools, so "your own folder" is the thread's, never the folder the host was launched in.
    @Test func aThreadStartedWithoutAFolderWorksInTheCallersFolder() async throws {
        // The peer runs the stub Pi model. Give its account probe its own home,
        // not the one the concurrent handoff test reconfigures.
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("codex-peer")
        let setup = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let h = try await CodexHost.launch(pi: setup)
        defer { h.stop() }
        await h.server.serveStubThreads()
        let thread = try await h.start(h.config())
        _ = try await thread.pi.send(#"call agent_spawn {"prompt":"Look around"}"#, from: try await thread.ready())
        let s = try await thread.settled("the spawn") { $0.messages.last?.blocks.last?.text == "Called agent_spawn" }
        let said = s.messages.flatMap(\.blocks).map(\.text).first { $0.hasPrefix("spawned agent ") }
        #expect(said?.hasSuffix(" in \(h.project.path)") == true, "\(s.messages.flatMap(\.blocks).map(\.text))")
        try await h.finish()
    }

    /// A home with no list of models, as an API key leaves an older Codex: the window is the one the binary ships with.
    @Test func compactAtReachesAThreadFromTheListTheBinaryShipsWith() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        var settings = AgentLaunchSettings()
        settings.harnessOptions = ["codex": ["compactAt": "70"]]
        let thread = try await h.start(h.config(), settings: settings)
        _ = try await thread.turn("Hello", reply: "Reply to Hello", from: try await thread.ready())
        let config = try #require(h.opens.first?["config"] as? [String: Any])
        #expect(config["model_auto_compact_token_limit"] as? Int == 190_400)
        #expect(h.codex.refused == nil)
        try await h.finish()
    }

    @Test func memoryReachesAThreadThatHasShepherdsHooks() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        var settings = AgentLaunchSettings()
        settings.harnessOptions = ["codex": ["memory": "on"]]
        let thread = try await h.start(h.config(), settings: settings)
        _ = try await thread.turn("Hello", reply: "Reply to Hello", from: try await thread.ready())
        let config = try #require(h.opens.first?["config"] as? [String: Any])
        let features = try #require(config["features"] as? [String: Bool])
        #expect(features["memories"] == true && features["hooks"] == true)
        #expect(config["hooks"] != nil)
        #expect(h.codex.refused == nil)
        try await h.finish()
    }

    @Test func restrictedThreadsSideChatsAndHelpersGetLess() async throws {
        let h = try await CodexHost.launch()
        defer { h.stop() }
        var settings = AgentLaunchSettings()
        settings.nativeSubagents = true
        let thread = try await h.start(h.config(), settings: settings)
        let s = try await thread.turn("Hello", reply: "Reply to Hello", from: try await thread.ready())
        expectAccess(h.opens, sandbox: "danger-full-access", approval: "granular")

        var startedByAnother = h.config()
        startedByAnother.startedBy = StartedBy(agentID: thread.agent.id, agentTitle: "Cedar", at: 0, depth: 1, asksFirst: true)
        var opened = h.opens.count
        let restricted = try await h.start(startedByAnother)
        _ = try await restricted.turn("careful", reply: "Reply to careful", from: try await restricted.ready())
        expectAccess(Array(h.opens.dropFirst(opened)), sandbox: "workspace-write", approval: "on-request")

        var aside = h.config()
        aside.sideChatOf = thread.agent.id
        opened = h.opens.count
        let sideChat = try await h.start(aside)
        _ = try await sideChat.turn("by the way", reply: "Reply to by the way", from: try await sideChat.ready())
        expectAccess(Array(h.opens.dropFirst(opened)), sandbox: "read-only", approval: "never")

        opened = h.opens.count
        _ = try await thread.pi.send(
            #"call shepherd_child_start {"task":"report back","model":"codex:openai/gpt-fixture","delivery":"report"}"#, from: s)
        try await eventually("the helper's thread", timeout: .seconds(60)) { h.opens.count > opened }
        expectAccess(Array(h.opens.dropFirst(opened)), sandbox: "workspace-write", approval: "never")
        #expect(h.codex.refused == nil)
        try await h.finish()
    }
}
