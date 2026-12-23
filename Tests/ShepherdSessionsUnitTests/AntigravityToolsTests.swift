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

    @Test func onlyShepherdsRelayMarksItsToolsToLoadAtOnce() throws {
        var replies = [MuseFrame]()
        for meta in [["antigravity/alwaysLoad": true] as MuseFrame?, nil] {
            let relay = MuseToolRelay { _ in }
            relay.toolMeta = meta
            relay.reply = { replies.append($0) }
            relay.register([["name": "helper", "parameters": ["type": "object"]]])
            try relay.receive(["id": 1, "method": "tools/list"])
        }
        let tools = replies.compactMap { (($0["result"] as? MuseFrame)?["tools"] as? [MuseFrame])?.first }
        try #require(tools.count == 2)
        #expect((tools[0]["_meta"] as? [String: Bool]) == ["antigravity/alwaysLoad": true])
        #expect(tools[1]["_meta"] == nil && tools[1]["name"] as? String == "helper")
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
