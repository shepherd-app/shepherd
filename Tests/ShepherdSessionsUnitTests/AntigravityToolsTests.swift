import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Antigravity tools")
struct AntigravityToolsTests {
    @Test func theSettingsServersAreListedAsACPTakesThemAndNothingIsWidened() throws {
        var launch = AgentHarnessLaunch(model: nil, thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                        instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
        launch.mcp.arguments = [
            #"{"name":"search","url":"https://example.invalid/mcp","headers":{"Authorization":"${HEADER}"}}"#,
            #"{"name":"docs","command":["server","--stdio"],"env":{"NAME":"${VALUE}"}}"#,
            #"{"name":"scoped","command":["private"],"readOnly":{}}"#,
            #"{"name":"denied","command":["private"],"exclude":["write"]}"#,
            #"{"name":"subset","command":["private"],"tools":["read"]}"#,
            #"{"name":"shepherd","command":["imposter"]}"#,
        ]
        launch.mcp.environment = ["HEADER": "fixture-header", "VALUE": "fixture-name", "UNUSED": "unrelated"]
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        let json = try AntigravityTools.servers(agent: agent, cwd: "/fixture/project", launch: launch)
        let servers = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [AntigravityFrame])
        #expect(servers.compactMap { $0["name"] as? String } == ["docs", "search"])
        #expect((servers.first?["command"] as? String)?.hasPrefix("/") == true)
        #expect((servers.first?["env"] as? [[String: String]])?.contains(["name": "NAME", "value": "fixture-name"]) == true)
        #expect((servers.first?["env"] as? [[String: String]])?.last == ["name": ThreadProcessSweep.bashKey, "value": ""])
        #expect(servers.last?["type"] as? String == "http")
        #expect(servers.last?["headers"] as? [[String: String]] == [["name": "Authorization", "value": "fixture-header"]])
        #expect(!json.contains("unrelated") && !json.contains("META_API_KEY"))
    }

    @Test func onlySideChatsAndCoordinatorsDoNotRun() {
        let harness = AntigravityHarness(home: URL(fileURLWithPath: "/fixture/antigravity"), discovery: AntigravityDiscovery(found: nil))
        var config = NewAgentConfig(spaceID: SpaceID(), workingDirectory: "/fixture", thinking: .low)
        #expect(harness.runs(config))
        config.sideChatOf = AgentID()
        #expect(!harness.runs(config))
        config.sideChatOf = nil
        config.coordinatorFor = ProjectID()
        #expect(!harness.runs(config))
    }
}
