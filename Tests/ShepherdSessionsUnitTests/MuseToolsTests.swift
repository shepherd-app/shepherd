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
