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

    private static let tools = [KestrelLaunch.hostToolsKey: "1"]

    private func open(_ fixture: MuseAdapterTests.Fixture, cwd: String = "/fixture", _ extra: [String: String] = [:]) throws -> MuseBridge {
        try fixture.open(Self.tools.merging(extra) { $1 }, cwd: cwd) { try $0.receiveHost(["type": "register_tools", "tools": [MuseFrame]()]) }
    }

    private func folder(_ fixture: MuseAdapterTests.Fixture, _ cwd: String = "/fixture") -> URL {
        MuseTools.folder(MuseTools.workspaceName(cwd), in: fixture.directory)
    }

    private func mode(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func link(_ folder: URL) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent(".agents/memory").path)
    }

    private func started(_ fixture: MuseAdapterTests.Fixture) throws -> String {
        try #require(try fixture.params("session/start")["workspaceRoot"] as? String)
    }

    private func prompt(_ fixture: MuseAdapterTests.Fixture, _ method: String) throws -> String {
        try #require((try fixture.params(method)["config"] as? MuseFrame)?["developerPrompt"] as? String)
    }

    /// Muse trusts a folder of Shepherd's, never the repo, whose servers and hooks it would start.
    @Test func aNewSessionSitsInShepherdsFolderAndWorksInTheThreads() throws {
        let fixture = MuseAdapterTests.Fixture(), folder = folder(fixture)
        var bridge = try open(fixture)
        #expect(bridge.configuration.arguments.contains("--trust-workspace"))
        #expect(try started(fixture) == folder.path)
        #expect(folder.path.hasPrefix(fixture.directory.path + "/workspaces/") && folder.lastPathComponent.count == 16)
        #expect(try prompt(fixture, "session/start").contains("Your working folder is /fixture."))
        #expect(try prompt(fixture, "session/start").contains("Project memory is kept in /fixture/.agents/memory."))
        try bridge.receiveHost(["type": "prompt", "message": "Hello", "id": "prompt"])
        #expect(try fixture.params("turn/start")["workspaceRoots"] as? [String] == ["/fixture"])

        #expect(try link(folder) == "/fixture/.agents/memory")
        for part in ["", ".git", ".agents"] {
            #expect(try mode(folder.appendingPathComponent(part)) == 0o500, "\(part) is locked")
        }
        #expect(throws: (any Error).self) { try Data().write(to: folder.appendingPathComponent("stray")) }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        bridge = try open(fixture)
        #expect(bridge.configuration.hostTools, "it reopens with the tools")
        #expect(try mode(folder) == 0o500, "and is locked again")
        #expect(try prompt(fixture, "session/resume").contains("Your working folder is /fixture."))
    }

    @Test func eachFolderThreadsWorkInHasItsOwn() throws {
        let one = MuseAdapterTests.Fixture(), other = folder(one, "/fixture/two")
        _ = try open(one)
        let first = try started(one)
        try FileManager.default.removeItem(at: one.directory.appendingPathComponent("sessions"))
        _ = try open(one, cwd: "/fixture/two")
        #expect(try started(one) == other.path && other.path != first)
        #expect(try link(other) == "/fixture/two/.agents/memory")
        #expect(try link(URL(fileURLWithPath: first)) == "/fixture/.agents/memory")
    }

    /// Foundation writes a link's target decomposed, which must still name the same folder.
    @Test func anAccentedFolderKeepsItsTools() throws {
        let fixture = MuseAdapterTests.Fixture(), cwd = "/fixture/caf\u{e9}"
        for _ in 0..<2 {
            #expect(try open(fixture, cwd: cwd).configuration.hostTools)
        }
        #expect(folder(fixture, cwd) == folder(fixture, "/fixture/cafe\u{301}"))
    }

    @Test func aFolderAnEarlierStartLeftHalfMadeIsFinished() throws {
        let fixture = MuseAdapterTests.Fixture(), folder = folder(fixture)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".git/HEAD"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.appendingPathComponent(".git").path)
        #expect(try open(fixture).configuration.hostTools)
        #expect(try String(contentsOf: folder.appendingPathComponent(".git/HEAD"), encoding: .utf8) == "ref: refs/heads/main\n")
        #expect(try link(folder) == "/fixture/.agents/memory")
    }

    /// The session still sits there, untrusted, so it has its tools again once the folder is cleaned.
    @Test(arguments: [".mcp.json", ".git/config", ".agents/hooks.json"])
    func aThreadStartedWhileItsFolderHoldsAStrayFileHasToolsOnceItIsGone(stray: String) throws {
        let fixture = MuseAdapterTests.Fixture(), folder = folder(fixture)
        _ = try MuseTools.workspace(MuseTools.workspaceName("/fixture"), in: fixture.directory, cwd: "/fixture")
        let file = folder.appendingPathComponent(stray)
        let parent = file.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
        try Data("{}".utf8).write(to: file)

        var bridge = try open(fixture)
        #expect(!bridge.configuration.hostTools && !bridge.configuration.arguments.contains("--trust-workspace"))
        #expect(try started(fixture) == folder.path)
        #expect(try prompt(fixture, "session/start").contains(folder.path), "it says which folder")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
        try FileManager.default.removeItem(at: file)
        bridge = try open(fixture)
        #expect(bridge.configuration.hostTools && bridge.configuration.arguments.contains("--trust-workspace"))
    }

    @Test func aMemoryFolderOfItsOwnOrALinkElsewhereIsNotTrusted() throws {
        for link in [false, true] {
            let fixture = MuseAdapterTests.Fixture(), folder = folder(fixture), memory = folder.appendingPathComponent(".agents/memory")
            _ = try MuseTools.workspace(MuseTools.workspaceName("/fixture"), in: fixture.directory, cwd: "/fixture")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appendingPathComponent(".agents").path)
            try FileManager.default.removeItem(at: memory)
            if link {
                try FileManager.default.createSymbolicLink(atPath: memory.path, withDestinationPath: "/elsewhere/.agents/memory")
            } else {
                try FileManager.default.createDirectory(at: memory, withIntermediateDirectories: false)
            }
            #expect(!(try open(fixture).configuration.hostTools))
        }
    }

    @Test func aMovedThreadResumesInTheFolderItStartedIn() throws {
        let fixture = MuseAdapterTests.Fixture(), folder = folder(fixture)
        _ = try open(fixture)
        let bridge = try open(fixture, cwd: "/fixture/moved")
        #expect(bridge.configuration.hostTools)
        #expect(try link(folder) == "/fixture/.agents/memory")
        #expect(!FileManager.default.fileExists(atPath: self.folder(fixture, "/fixture/moved").path))
        #expect(try prompt(fixture, "session/resume").contains("Project memory is kept in /fixture/moved/.agents/memory."))
        try bridge.receiveHost(["type": "new_session", "id": "new"])
        #expect(try started(fixture) == self.folder(fixture, "/fixture/moved").path)
    }

    @Test func aHandoverThatReplacesTheWholeSessionForgetsItsFolder() throws {
        let fixture = MuseAdapterTests.Fixture()
        _ = try open(fixture)
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try Data(#"{"messages":[{"role":"user","content":"prior text","timestamp":123}]}"#.utf8).write(to: seed)
        _ = try open(fixture, cwd: "/fixture/moved", ["SHEPHERD_MUSE_SEED": seed.path])
        #expect(try started(fixture) == folder(fixture, "/fixture/moved").path, "a new session, in the folder the thread is in now")
    }

    /// Its session sits in the repo for good, so trusting it would start the repo's servers and hooks.
    @Test func aSessionStartedInTheRepoTrustsNothingAndIsToldWhy() throws {
        let fixture = MuseAdapterTests.Fixture()
        _ = try fixture.open()
        #expect(try started(fixture) == "/fixture")
        let bridge = try fixture.open(Self.tools.merging(["SHEPHERD_HOST_CHILDREN": "1", "SHEPHERD_NATIVE_CHILDREN": "1",
                                                          "SHEPHERD_MUSE_MCP": #"{"docs":{"transport":"stdio","command":"docs"}}"#]) { $1 })
        #expect(!bridge.configuration.hostTools)
        #expect(bridge.configuration.arguments == ["serve", "--contributor-mode", "off"], "nor does it lose Muse's own subagents")
        let config = try #require(try fixture.params("session/resume")["config"] as? MuseFrame)
        #expect(config["mcpServers"] == nil)
        #expect((config["developerPrompt"] as? String)?.contains("Start a new thread to use them.") == true)
        try bridge.receiveHost(["type": "new_session", "id": "new"])
        #expect(try started(fixture) == folder(fixture).path)
        let next = try prompt(fixture, "session/start")
        #expect(next.contains("They come back when this thread restarts.") && !next.contains("Start a new thread"))
    }

    /// With nowhere of Shepherd's to sit, the session uses the repo and trusts nothing.
    @Test func aFolderThatCantBeMadeLeavesTheSessionInTheRepo() throws {
        let fixture = MuseAdapterTests.Fixture()
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try Data().write(to: fixture.directory.appendingPathComponent("workspaces"))
        let bridge = try open(fixture)
        #expect(!bridge.configuration.hostTools && !bridge.configuration.arguments.contains("--trust-workspace"))
        #expect(try started(fixture) == "/fixture")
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
        // Its folder is left locked, which only the fixture unlocks to delete.
        let fixture = MuseAdapterTests.Fixture(), root = fixture.directory
        var env = ["SHEPHERD_MUSE_HOME": root.path, "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "fixture",
                   "SHEPHERD_MUSE_MODEL": "fixture", KestrelLaunch.hostToolsKey: "1"]
        var sent = [MuseFrame]()
        let bridge = try MuseBridge(configuration: MuseConfiguration(environment: env, cwd: "/fixture"), host: { _ in }, server: { sent.append($0) })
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
