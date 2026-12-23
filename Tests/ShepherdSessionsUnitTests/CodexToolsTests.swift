import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite("Codex tools")
struct CodexToolsTests {
    private func launch(_ arguments: [String]) -> AgentHarnessLaunch {
        var launch = AgentHarnessLaunch(model: nil, thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                        instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
        launch.mcp.arguments = arguments
        launch.mcp.environment = ["HEADER": "fixture-header", "VALUE": "fixture-name", "UNUSED": "unrelated"]
        return launch
    }

    private func servers(_ agent: Agent, _ arguments: [String]) throws -> [String: CodexFrame] {
        let json = try CodexTools.servers(agent: agent, cwd: "/fixture/project", launch: launch(arguments))
        #expect(!json.contains("unrelated") && !json.contains("/fixture/socket"))
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: CodexFrame])
    }

    private let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())

    @Test func stdioAndHTTPServersAreOptionalAndCarryNoShepherdValue() throws {
        let servers = try servers(agent, [
            #"{"name":"docs","command":["my server","$(no)","--stdio"],"cwd":"sub folder","env":{"NAME":"${VALUE}","SHEPHERD_SOCKET":"x"}}"#,
            #"{"name":"search","url":"https://example.invalid/mcp","headers":{"Authorization":"${HEADER}"}}"#,
            #"{"name":"shepherd","command":["imposter"]}"#,
        ])
        #expect(servers.keys.sorted() == ["docs", "search"])
        let docs = try #require(servers["docs"])
        #expect(docs["command"] as? String == "my server")
        #expect(docs["args"] as? [String] == ["$(no)", "--stdio"])
        #expect(docs["cwd"] as? String == "/fixture/project/sub folder")
        #expect(docs["env"] as? [String: String] == ["NAME": "fixture-name"])
        #expect(docs["required"] as? Bool == false)
        #expect(docs["default_tools_approval_mode"] == nil, "the adapter approves, and only in a full-access thread")
        let search = try #require(servers["search"])
        #expect(search["url"] as? String == "https://example.invalid/mcp")
        #expect(search["http_headers"] as? [String: String] == ["Authorization": "fixture-header"])
        #expect(search["required"] as? Bool == false)
    }

    @Test func exactToolListsAreKeptAndAnythingWiderLeavesTheServerOut() throws {
        let servers = try servers(agent, [
            #"{"name":"subset","command":["s"],"tools":["read","list"]}"#,
            #"{"name":"none","command":["s"],"tools":[]}"#,
            #"{"name":"denied","command":["s"],"exclude":["write"]}"#,
            #"{"name":"pattern","command":["s"],"tools":["read_*"]}"#,
            #"{"name":"denypattern","command":["s"],"exclude":["*_write"]}"#,
            #"{"name":"loop","command":["s"],"readOnly":{"writes":[]}}"#,
        ])
        #expect(servers.keys.sorted() == ["denied", "none", "subset"])
        #expect(servers["subset"]?["enabled_tools"] as? [String] == ["read", "list"])
        #expect(servers["none"]?["enabled_tools"] as? [String] == [])
        #expect(servers["denied"]?["disabled_tools"] as? [String] == ["write"])
    }

    @Test func sideChatsAndCoordinatorsGetNone() throws {
        let server = [#"{"name":"docs","command":["s"]}"#]
        var side = agent
        side.sideChatOf = AgentID()
        #expect(try servers(side, server).isEmpty)
        var coordinator = agent
        coordinator.coordinatorFor = ProjectID()
        #expect(try servers(coordinator, server).isEmpty)
    }

    @Test(arguments: [("full", false, true, "approve"), ("restricted", false, true, nil), ("readOnly", false, false, nil),
                      ("restricted", true, false, nil)] as [(String, Bool, Bool, String?)])
    func theAdapterOffersThemByAccess(_ run: (String, Bool, Bool, String?)) throws {
        let (access, helper, offered, approval) = run
        let fixture = CodexAdapterTests.Fixture()
        var env = ["SHEPHERD_CODEX_ACCESS": access, "SHEPHERD_CODEX_MCP": #"{"docs":{"command":"d","required":false}}"#]
        if helper { env["SHEPHERD_CODEX_CHILD_DIR"] = fixture.directory.path }
        let bridge = try fixture.bridge(env)
        try fixture.greet(bridge)
        let config = try #require(try fixture.params("thread/start")["config"] as? CodexFrame)
        let docs = (config["mcp_servers"] as? CodexFrame)?["docs"] as? CodexFrame
        #expect((docs != nil) == offered)
        #expect(docs?["default_tools_approval_mode"] as? String == approval)
    }

    @Test func shepherdsOwnServerIsRequiredApprovedAndTakesNoMuseFields() {
        let server = CodexTools.shepherd(["transport": "stdio", "framing": "lineDelimitedJson", "command": "/app",
                                          "args": ["--tools-mcp"], "env": ["SHEPHERD_MUSE_RELAY": "/socket"]])
        #expect(Set(server.keys) == ["command", "args", "env", "required", "tool_timeout_sec", "default_tools_approval_mode"])
        #expect(server["required"] as? Bool == true)
        #expect(server["tool_timeout_sec"] as? Int == 86_400)
        #expect(server["default_tools_approval_mode"] as? String == "approve")
    }

    @Test func aServerThatDoesNotStartIsNamedOnce() throws {
        let fixture = CodexAdapterTests.Fixture()
        let bridge = try fixture.bridge()
        try fixture.greet(bridge)
        let failed: CodexFrame = ["method": "mcpServer/startupStatus/updated",
                                  "params": ["threadId": "native", "name": "docs", "status": "failed", "error": "secret words"] as CodexFrame]
        try bridge.receiveServer(failed)
        try fixture.answer(bridge, "thread/start", CodexAdapterTests.Fixture.opened("native"))
        try bridge.receiveServer(failed)
        let notices = fixture.messages.compactMap { $0["content"] as? String }
        #expect(notices == ["Codex couldn't start the MCP server docs. The thread continues without it."])
    }
}
