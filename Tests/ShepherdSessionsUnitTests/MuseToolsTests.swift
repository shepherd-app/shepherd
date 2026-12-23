import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite("Muse Code tools")
struct MuseToolsTests {
    @Test func onlyOrdinaryThreadsOptInToFullAccess() {
        var agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        #expect(MuseHarness.fullAccess(for: agent, environment: [:]))
        for key in ["SHEPHERD_AUTOMATION", "SHEPHERD_LOOP_STEP"] {
            #expect(!MuseHarness.fullAccess(for: agent, environment: [key: "1"]))
        }
        agent.sideChatOf = AgentID()
        #expect(!MuseHarness.fullAccess(for: agent, environment: [:]))
        agent.sideChatOf = nil
        agent.coordinatorFor = ProjectID()
        #expect(!MuseHarness.fullAccess(for: agent, environment: [:]))
        agent.coordinatorFor = nil
        agent.designID = DesignID()
        #expect(MuseHarness.fullAccess(for: agent))
    }

    /// A thread another thread started runs as its starter does, so restricted work can't start a freer thread.
    @Test func aStartedThreadHasItsStartersAccess() {
        var agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        for (asksFirst, full) in [(false, true), (true, false), (nil, false)] as [(Bool?, Bool)] {
            agent.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: asksFirst)
            #expect(MuseHarness.fullAccess(for: agent) == full, "an older build didn't say, so that thread still asks")
        }
        let restricted: [(inout Agent) -> Void] = [
            { $0.automationOrigin = AutomationOrigin(automationID: AutomationID()) },
            { $0.dispatchedFrom = DispatchedFrom(hostID: UUID(), hostName: "Studio", agentTitle: "Lead", dispatchID: UUID(), at: 1) },
        ]
        for change in restricted {
            var other = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
            change(&other)
            #expect(!MuseHarness.fullAccess(for: other))
        }
    }

    @Test func aScheduledRunCannotStartAFreerThread() {
        let space = Space(name: "Runs", path: "/fixture", hidden: true)
        let run = Agent(name: "Run", spaceID: space.id, tabID: TabID()), thread = Agent(name: "Thread", spaceID: SpaceID(), tabID: TabID())
        var state = ShepherdState()
        (state.spaces, state.agents) = ([space], [run, thread])
        #expect(SessionServer.asksFirst(run, in: state) && !SessionServer.asksFirst(thread, in: state))
    }

    /// Muse trusts Shepherd's empty folder, never the repo, whose servers and hooks it would start.
    @Test func aNewSessionSitsInShepherdsFolderAndWorksInTheThreads() throws {
        let fixture = MuseAdapterTests.Fixture(), tools = [KestrelLaunch.hostToolsKey: "1"]
        let folder = fixture.directory.appendingPathComponent("workspace").path
        func register(_ bridge: MuseBridge) throws { try bridge.receiveHost(["type": "register_tools", "tools": [MuseFrame]()]) }
        var bridge = try fixture.open(tools, ready: register)
        #expect(bridge.configuration.arguments.contains("--trust-workspace"))
        let start = try fixture.params("session/start")
        #expect(start["workspaceRoot"] as? String == folder)
        #expect(((start["config"] as? MuseFrame)?["developerPrompt"] as? String)?.contains("Your working folder is /fixture.") == true)
        try bridge.receiveHost(["type": "prompt", "message": "Hello", "id": "prompt"])
        #expect(try fixture.params("turn/start")["workspaceRoots"] as? [String] == ["/fixture"])

        bridge = try fixture.open(tools, ready: register)
        #expect(bridge.configuration.hostTools, "it reopens with the tools")
        let resume = try fixture.params("session/resume")
        #expect(((resume["config"] as? MuseFrame)?["developerPrompt"] as? String)?.contains("Your working folder is /fixture.") == true)

        try Data("{}".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent(".mcp.json"))
        bridge = try fixture.open(tools)
        #expect(!bridge.configuration.hostTools && !bridge.configuration.arguments.contains("--trust-workspace"))
    }

    /// Its session sits in the repo for good, so trusting it would start the repo's servers and hooks.
    @Test func aSessionAnOlderBuildStartedTrustsNothingAndIsToldWhy() throws {
        let fixture = MuseAdapterTests.Fixture()
        _ = try fixture.open()
        #expect(try fixture.params("session/start")["workspaceRoot"] as? String == "/fixture")
        let bridge = try fixture.open([KestrelLaunch.hostToolsKey: "1", "SHEPHERD_HOST_CHILDREN": "1", "SHEPHERD_NATIVE_CHILDREN": "1",
                                       "SHEPHERD_MUSE_MCP": #"{"docs":{"transport":"stdio","command":"docs"}}"#])
        #expect(!bridge.configuration.hostTools)
        #expect(bridge.configuration.arguments == ["serve"], "nor does it lose Muse's own subagents")
        let config = try #require(try fixture.params("session/resume")["config"] as? MuseFrame)
        #expect(config["mcpServers"] == nil)
        #expect((config["developerPrompt"] as? String)?.contains("Start a new thread to use them.") == true)
        try bridge.receiveHost(["type": "new_session", "id": "new"])
        #expect((try fixture.params("session/start")["workspaceRoot"] as? String)?.hasSuffix("/workspace") == true)
    }

    @Test func musesOwnSubagentsAreOffOnlyWhereShepherdsReplaceThem() throws {
        let env = ["SHEPHERD_MUSE_HOME": "/fixture/home", "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "fixture",
                   "SHEPHERD_MUSE_MODEL": "fixture", KestrelLaunch.hostToolsKey: "1", "SHEPHERD_HOST_CHILDREN": "1"]
        func off(_ extra: [String: String]) throws -> Bool {
            try MuseConfiguration(environment: env.merging(extra) { $1 }).arguments.contains(#"run.subagent_delegation_mode="off""#)
        }
        #expect(try off(["SHEPHERD_NATIVE_CHILDREN": "1"]))
        #expect(try !off(["SHEPHERD_NATIVE_CHILDREN": "0"]))
        #expect(try off(["SHEPHERD_NATIVE_CHILDREN": "0", "SHEPHERD_MUSE_CHILD_DIR": "/fixture/child"]))
        func claude(_ on: String) -> Bool {
            ClaudeAdapter.disallowedTools(environment: ["SHEPHERD_HOST_CHILDREN": "1", "SHEPHERD_NATIVE_CHILDREN": on]).contains("Agent")
        }
        #expect(claude("1") && !claude("0"), "Claude Code's likewise")
    }

    /// Muse's own subagents had their parent's access, so Shepherd's Muse helpers do too; a read-only one never does.
    @Test func aWorkerHelperHasFullAccessOnlyWhenItsMuseParentDoes() throws {
        let env = ["SHEPHERD_MUSE_HOME": "/fixture/home", "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "fixture",
                   "SHEPHERD_MUSE_MODEL": "fixture", "SHEPHERD_MUSE_CHILD_DIR": "/fixture/child"]
        func full(_ extra: [String: String]) throws -> Bool { try MuseConfiguration(environment: env.merging(extra) { $1 }).fullAccess }
        #expect(try !full([:]))
        #expect(try !full(["SHEPHERD_MUSE_FULL_ACCESS": "1"]))
        #expect(try full([MuseConfiguration.helperAccessKey: "1"]))
        #expect(try !full([MuseConfiguration.helperAccessKey: "1", "SHEPHERD_MUSE_READ_ONLY": "1"]))
    }

    @Test func stableMCPConfigurationDoesNotWidenPolicies() throws {
        var launch = AgentHarnessLaunch(model: nil, thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                        instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
        launch.mcp.arguments = [
            #"{"name":"docs","command":["my server","$(no)","--stdio"],"cwd":"sub folder","env":{"NAME":"${VALUE}"}}"#,
            #"{"name":"search","url":"https://example.invalid/mcp","headers":{"Authorization":"${HEADER}"}}"#,
            #"{"name":"scoped","command":["private"],"readOnly":{}}"#,
            #"{"name":"denied","command":["private"],"exclude":["write"]}"#,
            #"{"name":"subset","command":["private"],"tools":["read"]}"#,
            #"{"name":"shepherd","command":["imposter"]}"#,
        ]
        launch.mcp.environment = ["HEADER": "fixture-header", "VALUE": "fixture-name", "UNUSED": "unrelated"]
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        let json = try MuseTools.servers(agent: agent, cwd: "/fixture/project", launch: launch)
        let servers = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: MuseFrame])
        #expect(servers.keys.sorted() == ["docs", "search"])
        let args = try #require(servers["docs"]?["args"] as? [String])
        #expect(Array(args.suffix(4)) == ["/fixture/project/sub folder", "my server", "$(no)", "--stdio"])
        #expect(!args.joined().contains("fixture-name"))
        #expect((servers["docs"]?["env"] as? [String: String])?["NAME"] == "fixture-name")
        #expect(servers["search"]?["transport"] as? String == "streamableHttp")
        #expect((servers["search"]?["headers"] as? [String: String])?["Authorization"] == "fixture-header")
        #expect(!json.contains("unrelated") && !json.contains("/fixture/socket"))
    }

    @Test func relayScopesCallsAndPreservesResults() throws {
        var requests = [MuseFrame](), replies = [MuseFrame]()
        let relay = MuseToolRelay { requests.append($0) }
        relay.reply = { replies.append($0) }
        relay.register([["name": "helper", "parameters": ["type": "object"], "description": "Test helper"]])
        try relay.receive(["id": 1, "method": "tools/list"])
        let tools = try #require((replies.last?["result"] as? MuseFrame)?["tools"] as? [MuseFrame])
        #expect((tools.first?["inputSchema"] as? MuseFrame)?["type"] as? String == "object")
        try relay.receive(["id": 2, "method": "tools/call", "params": ["name": "not_registered"]])
        #expect(replies.last?["error"] != nil && requests.isEmpty)
        try relay.receive(["id": 3, "method": "tools/call", "params": ["name": "helper", "arguments": ["task": "read"]] as MuseFrame])
        let first = try #require(requests.last?["id"] as? String)
        #expect(requests.last?["toolName"] as? String == "helper")
        #expect((requests.last?["arguments"] as? MuseFrame)?["task"] as? String == "read")
        try relay.receive(["method": "notifications/cancelled", "params": ["requestId": 3]])
        #expect(requests.last?["type"] as? String == "tool_cancel")
        #expect(requests.last?["id"] as? String == first)
        try relay.receive(["id": 3, "method": "tools/call", "params": ["name": "helper"]])
        let second = try #require(requests.last?["id"] as? String)
        #expect(first != second)
        try relay.answer(["id": first, "content": "late"])
        #expect(replies.count == 2)
        let image = ["type": "image", "mimeType": "image/png", "data": "QUJD"]
        try relay.answer(["id": second, "content": [image]])
        #expect(replies.last?["id"] as? Int == 3)
        #expect((replies.last?["result"] as? MuseFrame)?["content"] as? [[String: String]] == [image])
        try relay.receive(["id": "next", "method": "tools/call", "params": ["name": "helper"]])
        let third = try #require(requests.last?["id"] as? String)
        try relay.answer(["id": third, "content": "failed", "isError": true])
        let error = try #require(replies.last?["result"] as? MuseFrame)
        #expect(error["isError"] as? Bool == true)
        #expect((error["content"] as? [MuseFrame])?.first?["text"] as? String == "failed")
    }

    @Test func registrationPrecedesOpeningAndChildrenStayIsolated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var env = ["SHEPHERD_MUSE_HOME": root.path, "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "fixture",
                   "SHEPHERD_MUSE_MODEL": "fixture", KestrelLaunch.hostToolsKey: "1"]
        var sent = [MuseFrame]()
        let bridge = try MuseBridge(configuration: MuseConfiguration(environment: env), host: { _ in }, server: { sent.append($0) })
        try bridge.initialize()
        let params = try #require(sent.first?["params"] as? MuseFrame)
        #expect((params["clientInfo"] as? MuseFrame)?["name"] as? String == "shepherd")
        #expect(((params["capabilities"] as? MuseFrame)?["requestedCapabilities"] as? [String])?.contains("sessionMcp") == true)
        try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                     "grantedCapabilities": ["sessionMcp"]] as MuseFrame])
        #expect(sent.last?["method"] as? String == "initialized")
        env["SHEPHERD_MUSE_CHILD_DIR"] = root.appendingPathComponent("child").path
        let child = try MuseConfiguration(environment: env)
        #expect(!child.hostTools)
        #expect(!child.arguments.contains("--trust-workspace"))
        #expect(child.home.path == root.path)
        #expect(child.historyHome.path == env["SHEPHERD_MUSE_CHILD_DIR"])
    }

    @Test func childReportQueuesAsHiddenContext() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try MuseConfiguration(environment: ["SHEPHERD_MUSE_HOME": root.path, "SHEPHERD_MUSE_BINARY": "/fixture/muse",
                                                        "SHEPHERD_MUSE_SESSION": "fixture", "SHEPHERD_MUSE_MODEL": "fixture"])
        var sent = [MuseFrame](), host = [MuseFrame]()
        let bridge = try MuseBridge(configuration: config, host: { host.append($0) }, server: { sent.append($0) })
        try bridge.initialize()
        try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable"] as MuseFrame])
        try bridge.receiveServer(["id": 2, "result": ["session": ["sessionId": "native", "activeTurnId": "active"]]])
        let count = sent.count
        try bridge.receiveHost(["type": "custom_message", "customType": "shepherd-peer-report", "content": "context", "deliverAs": "context"])
        #expect(sent.count == count)
        try bridge.receiveHost(["type": "custom_message", "customType": "shepherd-child", "content": "finished", "triggerTurn": true, "deliverAs": "followUp"])
        #expect(sent.last?["method"] as? String == "turn/start")
        let params = try #require(sent.last?["params"] as? MuseFrame)
        #expect(params["ifBusy"] as? String == "queue")
        let input = try #require(params["input"] as? [MuseFrame])
        #expect(input.count == 2)
        #expect((input.last?["text"] as? String)?.hasSuffix("finished") == true)
        let command = try #require(params["commandId"] as? String)
        try bridge.event("item/completed", ["item": ["kind": "userMessage", "itemId": "report", "commandId": command]])
        let messages = host.compactMap { $0["message"] as? MuseFrame }
        #expect(messages.count == 2)
        #expect(messages.allSatisfy { $0["role"] as? String == "custom" && $0["display"] as? Bool == false })
    }
}
