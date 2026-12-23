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
        agent.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1)
        #expect(MuseHarness.fullAccess(for: agent))
        agent.startedBy?.asksFirst = true
        #expect(!MuseHarness.fullAccess(for: agent))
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

    /// Trusting a folder starts every server its repo names, so it is trusted only when Shepherd gives the thread them all.
    @Test func aFolderIsTrustedOnlyWhenTheThreadMayUseEveryServerItsRepoStarts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("muse-folder-\(UUID())").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("home/repo"), inner = repo.appendingPathComponent("packages/app")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        var launch = AgentHarnessLaunch(model: nil, thinking: nil, userHome: root.appendingPathComponent("home").path,
                                        socketPath: "/fixture/socket", instructionsDirectory: root)
        func write(_ servers: String, _ folder: URL) throws {
            try Data(#"{"mcpServers":{\#(servers)}}"#.utf8).write(to: folder.appendingPathComponent(".mcp.json"))
        }
        func folder(_ cwd: URL) -> MuseTools.Folder { MuseTools.Folder(cwd: cwd.path, launch: launch) }

        #expect(folder(repo).problem == nil && folder(repo).servers.isEmpty)
        #expect(folder(root.appendingPathComponent("home")).problem?.contains("home folder") == true)
        // Outside a repository Muse reads the thread's own folder alone.
        try write(#""docs":{"command":"docs"}"#, repo)
        #expect(folder(inner).problem == nil)
        #expect(folder(repo).problem?.contains("“docs”") == true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(folder(inner).problem?.contains("“docs”") == true)
        launch.mcp.repo = ["docs"]
        #expect(folder(inner).problem == nil && folder(inner).servers == ["docs"])
        try write(#""tracker":{"command":"tracker"}"#, inner)
        #expect(folder(inner).problem?.contains("“tracker”") == true, "every file up to the root counts")
        try write(#""tracker":{"command":"tracker","enabled":false}"#, inner)
        #expect(folder(inner).problem == nil && folder(inner).servers == ["docs"])
        try write(#""tracker":{"command":"tracker","disabled":true}"#, inner)
        #expect(folder(inner).problem != nil, "Muse starts one that is only marked disabled")
        launch.mcp.repo = ["docs", "tracker", "shepherd"]
        try write(#""shepherd":{"command":"imposter"}"#, inner)
        #expect(folder(inner).problem?.contains("named “shepherd”") == true)
    }

    @Test func aServerMuseStartsItselfIsNotGivenAgain() throws {
        var launch = AgentHarnessLaunch(model: nil, thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                        instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
        launch.mcp.arguments = [#"{"name":"my_docs","command":["docs"]}"#, #"{"name":"notes","command":["notes"]}"#]
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        let json = try MuseTools.servers(agent: agent, cwd: "/fixture/project", launch: launch, except: ["my-docs"])
        let servers = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: MuseFrame])
        #expect(servers.keys.sorted() == ["notes"])
    }

    @Test func aThreadWithoutShepherdsToolsIsToldWhyAndTrustsNothing() throws {
        let env = ["SHEPHERD_MUSE_HOME": "/fixture/home", "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "fixture",
                   "SHEPHERD_MUSE_MODEL": "fixture", KestrelLaunch.hostToolsKey: "1", MuseTools.problemKey: "The fixture says no.",
                   "SHEPHERD_MUSE_MCP": #"{"docs":{"transport":"stdio","command":"docs"}}"#]
        let configuration = try MuseConfiguration(environment: env)
        #expect(!configuration.hostTools && configuration.config["mcpServers"] == nil)
        #expect(!configuration.arguments.contains("--trust-workspace"))
        #expect((configuration.config["developerPrompt"] as? String)?.contains("The fixture says no.") == true)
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
        #expect(bridge.configuration.arguments.contains("--trust-workspace"), "Muse starts no session server without it")
        env["SHEPHERD_MUSE_CHILD_DIR"] = root.appendingPathComponent("child").path
        let child = try MuseConfiguration(environment: env)
        #expect(!child.hostTools)
        #expect(!child.arguments.contains("--trust-workspace"))
        for arguments in [bridge.configuration.arguments, child.arguments] {
            #expect(Array(arguments.suffix(4)) == MuseConfiguration.shepherdSubagents)
        }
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
