import Foundation
import Testing
import ShepherdCore
import ShepherdRemote
import ShepherdProtocol
@testable import ShepherdSessions

/// Reduced MSP v1 fixtures from the SDK's approval-round-trip and cancel-mid-turn transcripts.
/// No CLI, environment lookup, credentials or service are involved.
@Suite("Muse Code session protocol")
struct MuseAdapterTests {
    final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muse-\(UUID())")
        var host = [MuseFrame]()
        var server = [MuseFrame]()
        var environment: [String: String] {
            ["SHEPHERD_MUSE_HOME": directory.path, "SHEPHERD_MUSE_BINARY": "/fixture/muse",
             "SHEPHERD_MUSE_SESSION": "thread", "SHEPHERD_MUSE_MODEL": "spark", "SHEPHERD_MUSE_THINKING": "high"]
        }
        deinit {
            // Muse Code's folders are left read-only, which nothing can delete from.
            for case let url as URL in FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) ?? .init() {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                }
            }
            try? FileManager.default.removeItem(at: directory)
        }

        func open(_ extra: [String: String] = [:], cwd: String = "/fixture", savedMode: String? = nil,
                  ready: (MuseBridge) throws -> Void = { _ in }) throws -> MuseBridge {
            let config = try MuseConfiguration(environment: environment.merging(extra) { _, new in new }, cwd: cwd)
            let bridge = try MuseBridge(configuration: config, host: { [unowned self] in host.append($0) },
                                        server: { [unowned self] in server.append($0) })
            try bridge.initialize()
            try ready(bridge)
            try bridge.receiveHost(["id": "state", "type": "get_state"])
            try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                          "grantedCapabilities": ["sessionMcp"]] as MuseFrame])
            var session: MuseFrame = ["sessionId": "native", "modelId": config.model]
            if let savedMode { session["approvalMode"] = ["mode": savedMode] }
            try bridge.receiveServer(["id": 2, "result": ["session": session]])
            return bridge
        }

        func params(_ method: String) throws -> MuseFrame {
            try #require(server.last { $0["method"] as? String == method }?["params"] as? MuseFrame)
        }
    }

    @Test func interactiveResumeWaitsForApprovalModeBeforeDispatch() throws {
        let fixture = Fixture()
        let grant = ["SHEPHERD_MUSE_FULL_ACCESS": "1"]
        _ = try fixture.open(grant)
        let start = try fixture.params("session/start")
        #expect(start["permissionProfile"] as? String == ":unrestricted")
        #expect(start["approvalMode"] as? String == "allowAll")
        fixture.host.removeAll()
        let bridge = try fixture.open(grant)
        let resume = try fixture.params("session/resume")
        #expect(resume["permissionProfile"] as? String == ":unrestricted")
        let mode = try fixture.params("session/setApprovalMode")
        #expect(mode["sessionId"] as? String == "native")
        #expect(mode["mode"] as? String == "allowAll")
        #expect(fixture.host.isEmpty)
        let requestID = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveServer(["id": requestID, "result": ["effectiveMode": ["mode": "allowAll"]]])
        #expect(fixture.host.first?["id"] as? String == "state")
    }

    @Test func restrictedResumeClearsBothSavedGrantsBeforeDispatch() throws {
        let fixture = Fixture()
        _ = try fixture.open(["SHEPHERD_MUSE_FULL_ACCESS": "1"])
        fixture.host.removeAll()
        let bridge = try fixture.open(["SHEPHERD_MUSE_READ_ONLY": "1"], savedMode: "allowAll")
        let resume = try fixture.params("session/resume")
        #expect(resume["permissionProfile"] as? String == ":auto-review")
        let change = try fixture.params("session/setApprovalMode")
        #expect(change["mode"] as? String == "promptUnmatched")
        #expect(fixture.host.isEmpty)
        let requestID = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveServer(["id": requestID, "result": ["effectiveMode": ["mode": "promptUnmatched"]]])
        #expect(fixture.host.first?["id"] as? String == "state")
    }

    @Test func restrictedSessionsIgnoreInheritedAccess() throws {
        for restriction in ["SHEPHERD_MUSE_READ_ONLY", "SHEPHERD_MUSE_CHILD_DIR"] {
            let fixture = Fixture()
            _ = try fixture.open(["SHEPHERD_MUSE_FULL_ACCESS": "1", restriction: restriction == "SHEPHERD_MUSE_CHILD_DIR" ? fixture.directory.path : "1"])
            let start = try fixture.params("session/start")
            #expect(start["permissionProfile"] == nil)
            #expect(start["approvalMode"] as? String == "promptUnmatched")
        }
    }

    @Test func explicitMuseSessionCanStartWithoutAPickerCatalog() throws {
        let qualified = "muse:meta/muse-spark-1.3:max"
        let level = try #require(qualified.firstMatch(of: HostChildren.thinkingSuffix))
        let current = String(qualified[..<level.range.lowerBound])
        let (engine, model) = AgentEngine.parse(current)
        #expect(engine == .muse && model == "meta/muse-spark-1.3")
        let fixture = Fixture()
        let bridge = try fixture.open(["SHEPHERD_MUSE_MODEL": String(model.dropFirst("meta/".count)),
                                       "SHEPHERD_MUSE_THINKING": String(level.output.1)])
        let start = try fixture.params("session/start")
        #expect(start["modelId"] as? String == "muse-spark-1.3")
        #expect(bridge.model == "muse-spark-1.3" && bridge.thinking == "max")
        let empty = ModelListing(models: [], defaultModel: nil, newThreadModels: [], enabledHarnesses: ["muse"])
        #expect(HarnessModelPicker(listing: empty.forNewThreads).rail().last?.signIn == false)
        let running = HarnessModelPicker(listing: empty.forRunningThread(current: current))
        let row = try #require(running.sections(tab: .harness(.muse), current: current).first?.rows.first)
        #expect(row.id == current && row.isCurrent && running.rail().last?.signIn == false)
    }

    @Test func standaloneKeyCannotSilentlyReplaceSubscription() throws {
        for state in ["loggedOut", "apiKey", "accountLogin", "unknown"] {
            let fixture = Fixture()
            var env = fixture.environment
            env["SHEPHERD_MUSE_REQUIRE_LOGIN"] = "1"
            let bridge = try MuseBridge(configuration: MuseConfiguration(environment: env, cwd: "/fixture"),
                                        host: { _ in }, server: { fixture.server.append($0) })
            try bridge.initialize()
            try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                          "experimentalApi": true] as MuseFrame])
            #expect(fixture.server.last?["method"] as? String == "account/read")
            let result: MuseFrame = ["id": 2, "result": ["state": state]]
            if state == "accountLogin" {
                try bridge.receiveServer(result)
            } else if state == "unknown" {
                do {
                    try bridge.receiveServer(result)
                    Issue.record("Unknown account allowed")
                } catch let error as MuseFailure {
                    #expect(error.message == "Couldn’t check the Muse Code account. Try again.")
                }
            } else {
                #expect(throws: MuseFailure.self) { try bridge.receiveServer(result) }
            }
            #expect(fixture.server.contains { $0["method"] as? String == "session/start" } == (state == "accountLogin"))
        }
    }

    @Test func shepherdSkillPicksUseTheSelectedFileNotMuseNames() throws {
        let fixture = Fixture()
        let roots = ["project", "installed"].map { fixture.directory.appendingPathComponent($0) }
        for root in roots {
            let folder = root.appendingPathComponent("taste")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("---\nname: taste\ndescription: Design review\ndisable-model-invocation: true\n---\nFrom \(root.lastPathComponent)".utf8)
                .write(to: folder.appendingPathComponent("SKILL.md"))
        }
        let env = ["SHEPHERD_MUSE_SKILLS": String(decoding: try JSONEncoder().encode(roots.map(\.path)), as: UTF8.self)]
        let bridge = try fixture.open(env)
        #expect(bridge.configuration.config["developerPrompt"] == nil)
        try bridge.receiveHost(["type": "get_commands", "id": "skills"])
        let data = try #require(fixture.host.last?["data"] as? MuseFrame)
        let commands = try #require(data["commands"] as? [MuseFrame])
        #expect(commands.compactMap { $0["name"] as? String } == ["skill:taste"])
        #expect(commands.first?["source"] as? String == "skill")
        let message = "/skill:taste Review $taste and `$taste` $HOME"
        try bridge.receiveHost(["type": "prompt", "message": message, "id": "prompt"])
        let config = try #require(bridge.configuration.skillConfig)
        let account = MuseHarness.environment(home: fixture.directory, inherited: ["CODEX_HOME": "/personal"])
        let child = bridge.configuration.childEnvironment(account)
        #expect(child["XDG_CONFIG_HOME"] == fixture.directory.appendingPathComponent("config").path)
        #expect(child["MUSE_HOME"] == fixture.directory.path)
        #expect(child["TBH_CREDENTIAL_BACKEND"] == "file")
        #expect(child["CODEX_HOME"] == config.path)
        let root = config.appendingPathComponent("skills")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(files.count == 1)
        let selector = try #require(files.first)
        let manifest = try String(contentsOf: root.appendingPathComponent("\(selector)/SKILL.md"), encoding: .utf8)
        #expect(manifest.contains("From project"))
        #expect(!manifest.contains("From installed"))
        #expect(fixture.server.last?["method"] as? String == "skill/list")
        let requestID = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveServer(["id": requestID, "result": ["skills": [["selector": selector, "source": "user"]]]])
        let params = try fixture.params("turn/start")
        let input = try #require(params["input"] as? [MuseFrame])
        #expect(params["displayText"] as? String == message)
        #expect(input.first?["type"] as? String == "skill")
        #expect(input.first?["selector"] as? String == selector)
        #expect(input.count == 1)
        #expect(input.first?["arguments"] as? String == "Review and `$taste` $HOME")
        let command = try #require(params["commandId"] as? String)
        try bridge.event("item/completed", ["item": ["itemId": "u", "kind": "userMessage", "text": message, "commandId": command]])
        let saved = try bridge.history.page([:])
        let item = try #require((saved["messages"] as? [MuseFrame])?.first)
        let text = try #require((item["content"] as? [MuseFrame])?.first?["text"] as? String)
        let card = try #require(NativeSentCommand.parse(text, typed: message))
        #expect(card.name == "taste")
        #expect(card.words == "Review and `$taste` $HOME")
        #expect(card.text.contains("From project"))
        try FileManager.default.removeItem(at: roots[0])
        try bridge.receiveHost(["type": "refresh_skills", "id": "refresh"])
        #expect((fixture.host.last?["data"] as? MuseFrame)?["changed"] as? Bool == true)
        #expect(try MuseSkills(roots).selection("$taste", in: config)?.transcript.contains("From installed") == true)
        try FileManager.default.removeItem(at: roots[1])
        #expect(try MuseSkills(roots).selection("$taste", in: config) == nil)
    }

    @Test func missingMuseRegistrationDoesNotSendPastedInstructions() throws {
        let fixture = Fixture()
        let folder = fixture.directory.appendingPathComponent("frontend-design")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Design instructions".utf8).write(to: folder.appendingPathComponent("SKILL.md"))
        let roots = try JSONEncoder().encode([fixture.directory.path])
        let bridge = try fixture.open(["SHEPHERD_MUSE_SKILLS": String(decoding: roots, as: UTF8.self)])
        try bridge.receiveHost(["type": "prompt", "message": "/skill:frontend-design use that skill", "id": "prompt"])
        let request = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveServer(["id": request, "result": ["skills": [["selector": "frontend-design", "source": "bundled"]]]])
        #expect(fixture.host.last?["success"] as? Bool == false)
        #expect(!fixture.server.contains { $0["method"] as? String == "turn/start" })
    }

    @Test func privateLaunch() throws {
        let fixture = Fixture()
        var env = fixture.environment
        env["SHEPHERD_MUSE_MCP"] = #"[{"name":"fixture","transport":"stdio","command":"example"}]"#
        env["XDG_CONFIG_HOME"] = "/fixture/config"
        env["OTHER_API_KEY"] = "unrelated"
        env["META_API_KEY"] = "fixture"
        let bridge = try fixture.open(env)
        let start = try fixture.params("session/start")
        let config = try #require(start["config"] as? MuseFrame)
        let servers = try #require(config["mcpServers"] as? [String: MuseFrame])
        #expect(servers["fixture"]?["transport"] as? String == "stdio")
        #expect(start["approvalMode"] as? String == "promptUnmatched")
        #expect(!fixture.server.contains { $0["method"] as? String == "usage/read" })
        let child = bridge.configuration.childEnvironment(env)
        #expect(child["META_API_KEY"] == "fixture")
        #expect(child["XDG_CONFIG_HOME"] == "/fixture/config")
        #expect(child["MUSE_SHELL_DROP_META_API_KEY"] == "1")
        #expect(child["OTHER_API_KEY"] == nil && !child.keys.contains { $0.hasPrefix("SHEPHERD_") })
        env["SHEPHERD_MUSE_READ_ONLY"] = "1"
        let readOnly = try MuseConfiguration(environment: env)
        #expect(readOnly.arguments == ["serve", "--disable-shell", "--disable-write", "--contributor-mode", "off"])
        #expect(readOnly.config["mcpServers"] == nil)
    }

    @Test func measuredContextAndCompactionDoNotUsePiPolicy() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.event("session/contextUsage", ["usedTokens": 700, "windowTokens": 1000, "pressure": "blocked"])
        #expect(fixture.host.last?["type"] as? String == "session_stats_changed")
        #expect((bridge.stats["contextUsage"] as? MuseFrame)?["pressure"] as? String == "blocked")
        try bridge.event("item/completed", ["item": ["kind": "compaction", "itemId": "c1",
            "trigger": "manual", "status": "completed", "outcome": "compacted", "tokensBefore": 700,
            "tokensAfter": 200, "text": "Brief"] as MuseFrame])
        #expect(fixture.host.last?["reason"] as? String == "manual")
        let after = try #require(bridge.stats["contextUsage"] as? MuseFrame)
        #expect(after["percent"] as? Double == 20 && after["pressure"] == nil)
        try bridge.event("session/contextUsage", ["usedTokens": 220, "pressure": "normal"])
        let usage = try #require(bridge.stats["contextUsage"] as? MuseFrame)
        #expect(usage["tokens"] as? Int == 220 && usage["contextWindow"] == nil)
        try bridge.changeContextModel("new-model")
        #expect(bridge.stats["contextUsage"] == nil)
    }

    @Test func streamAndReopen() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let state = try #require(fixture.host.first?["data"] as? MuseFrame)
        #expect(state["sessionId"] as? String == "thread")
        #expect((state["model"] as? MuseFrame)?["provider"] as? String == "meta")
        #expect(fixture.server.last?["method"] as? String == "usage/read")
        try bridge.receiveHost(["type": "prompt", "message": "hello", "id": "prompt"])
        let params = try fixture.params("turn/start")
        let command = try #require(params["commandId"] as? String)
        #expect((UUID(uuidString: command)?.uuid.6 ?? 0) >> 4 == 7)
        #expect(params["reasoningEffort"] as? String == "high")
        try bridge.receiveServer(["id": 4, "result": ["status": "accepted", "turnId": "t", "disposition": "started"]])
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.event("item/completed", ["item": ["itemId": "u", "kind": "userMessage", "text": "hello", "commandId": command]])
        try bridge.event("item/started", ["item": ["itemId": "a", "kind": "agentMessage"]])
        try bridge.event("item/delta", ["itemId": "a", "delta": "hi"])
        let delta = try #require(fixture.host.last?["assistantMessageEvent"] as? MuseFrame)
        #expect(delta["delta"] as? String == "hi")
        try bridge.event("item/completed", ["item": ["itemId": "a", "kind": "agentMessage", "text": "hi!"]])
        try bridge.event("session/contextUsage", ["usedTokens": 100, "windowTokens": 1000])
        #expect((bridge.stats["contextUsage"] as? MuseFrame)?["percent"] as? Double == 10)
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "completed"])
        #expect(fixture.host.last?["type"] as? String == "agent_settled")
        let resumed = try fixture.open()
        let resume = try fixture.params("session/resume")
        #expect(resume["sessionId"] as? String == "native")
        let page = try resumed.history.page(["maxBytes": 1])
        #expect(page["next"] as? String == "1")
        let tail = try resumed.history.page(["after": "1"])
        let messages = try #require(tail["messages"] as? [MuseFrame])
        #expect(messages.count == 1)
        #expect((messages.first?["content"] as? [MuseFrame])?.first?["text"] as? String == "hi!")
    }

    @Test func hostInstructionsGoWithTheFirstPromptAndAgainOnlyWhenTheyChangeOrAreCompacted() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func instruct(_ text: String) throws {
            try bridge.receiveHost(["type": "set_instructions", "id": "set", "section": "design", "text": text])
            #expect(fixture.host.last?["success"] as? Bool == true)
        }
        func input(_ words: String) throws -> [String] {
            try bridge.receiveHost(["type": "prompt", "message": words, "id": words])
            let blocks = try #require(try fixture.params("turn/start")["input"] as? [MuseFrame])
            return blocks.compactMap { $0["text"] as? String }
        }
        try instruct("Draw boards.")
        #expect(try input("one") == ["[Shepherd instructions for this thread]\nDraw boards.", "one"])
        try instruct("Draw boards.")
        #expect(try input("two") == ["two"])
        try instruct("Two boards now.")
        #expect(try input("three") == ["[Shepherd instructions for this thread]\nTwo boards now.", "three"])
        try bridge.event("item/completed", ["item": ["kind": "compaction", "itemId": "c", "trigger": "auto",
            "status": "completed", "outcome": "compacted", "text": "Brief"] as MuseFrame])
        #expect(try input("four") == ["[Shepherd instructions for this thread]\nTwo boards now.", "four"])
    }

    @Test func aRowForTheThreadAloneNeverReachesTheModel() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.receiveHost(["type": "custom_message", "id": "row", "customType": "shepherd.hook",
                                "content": "Hook ran: chime (Notification)", "display": true, "context": false])
        #expect(fixture.host.contains { $0["type"] as? String == "message_end" })
        #expect(!fixture.server.contains { $0["method"] as? String == "turn/steer" })
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "completed"])
        try bridge.receiveHost(["type": "prompt", "message": "next", "id": "next"])
        let input = try #require(try fixture.params("turn/start")["input"] as? [MuseFrame])
        #expect(input.compactMap { $0["text"] as? String } == ["next"])
    }

    @Test func approvalIsNotAReceipt() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let approval: MuseFrame = ["approvalId": "a", "toolName": "write_file", "rawArgs": "{}",
                                   "currentRequirementId": ["approvalId": "a", "sourceIndex": 0] as MuseFrame,
                                   "availableChoices": [["choiceId": "once", "decision": "approved", "scope": "once"],
                                                        ["choiceId": "always", "decision": "approvedForSession", "scope": "session"],
                                                        ["choiceId": "no", "decision": "abort"]]]
        try bridge.event("approval/requested", approval)
        try bridge.receiveServer(["id": 1, "method": "approval/request", "params": approval])
        #expect(fixture.host.filter { $0["type"] as? String == "extension_ui_request" }.count == 1)
        #expect(fixture.server.last?["result"] is MuseFrame)
        #expect(!fixture.server.contains { $0["method"] as? String == "approval/decide" })
        let dialog = try #require(fixture.host.last?["id"] as? String)
        try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "cancelled": true])
        var decision = try fixture.params("approval/decide")
        #expect(decision["choiceId"] as? String == "no")
        var next = approval
        next["currentRequirementId"] = ["approvalId": "a", "sourceIndex": 1] as MuseFrame
        try bridge.event("approval/updated", next)
        let newDialog = try #require(fixture.host.last?["id"] as? String)
        try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "value": "Allow once"])
        #expect(fixture.server.filter { $0["method"] as? String == "approval/decide" }.count == 1)
        try bridge.receiveHost(["type": "extension_ui_response", "id": newDialog, "value": "Allow once"])
        decision = try fixture.params("approval/decide")
        #expect(decision["choiceId"] as? String == "once")
        #expect((decision["requirementId"] as? MuseFrame)?["sourceIndex"] as? Int == 1)
    }

    @Test func rejectedHandoffRetriesOnlyBeforeAcceptanceAndOnlyOnce() throws {
        let fixture = Fixture()
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let long = "keep this" + String(repeating: " context", count: 5000)
        try JSONSerialization.data(withJSONObject: ["messages": [["role": "user", "content": long]]]).write(to: seed)
        let bridge = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        try bridge.receiveHost(["type": "prompt", "id": "once", "message": "continue"])
        func reject() throws {
            let id = try #require(fixture.server.last?["id"] as? Int)
            try bridge.receiveServer(["id": id, "error": ["data": ["kind": "inputTooLarge"]]])
        }
        try reject()
        let quote = try #require(bridge.history.handoff)
        #expect(quote.contains("keep this") && quote.utf8.count < long.utf8.count)
        #expect(try fixture.params("turn/start")["displayText"] as? String == "continue")
        try reject()
        #expect(fixture.server.filter { $0["method"] as? String == "turn/start" }.count == 2)
        #expect(fixture.host.filter { $0["id"] as? String == "once" }.count == 1)
    }

    @Test func handoffIsDataAndNeverAnAutomaticTurn() throws {
        let fixture = Fixture()
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try Data(#"{"messages":[{"role":"user","content":"prior text","timestamp":123}]}"#.utf8).write(to: seed)
        let bridge = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        #expect(!fixture.server.contains { $0["method"] as? String == "turn/start" })
        let start = try fixture.params("session/start")
        #expect((start["config"] as? MuseFrame)?["developerPrompt"] == nil)
        try bridge.receiveHost(["type": "prompt", "message": "continue"])
        let turn = try fixture.params("turn/start")
        let input = try #require(turn["input"] as? [MuseFrame])
        #expect((input.first?["text"] as? String)?.contains("prior text") == true)
        #expect(turn["displayText"] as? String == "continue")
        try bridge.event("item/completed", ["item": ["itemId": "u", "kind": "userMessage", "text": "continue"]])
        let resumed = try fixture.open()
        #expect(resumed.history.handoff == nil)
        let page = try resumed.history.page([:])
        #expect((page["messages"] as? [MuseFrame])?.count == 2)
    }

    /// A thread moved to Muse, back before anything was sent, and to Muse again: Muse is still owed the first history.
    @Test func anUnsentHandoffSurvivesTheNextOne() throws {
        let fixture = Fixture()
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let first = #"{"role":"user","content":"first decision","timestamp":123}"#
        try Data(#"{"messages":[\#(first)]}"#.utf8).write(to: seed)
        _ = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        try Data(#"{"messages":[\#(first),{"role":"user","content":"later words","timestamp":456}]}"#.utf8).write(to: seed)
        let bridge = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        try bridge.receiveHost(["type": "prompt", "message": "continue"])
        let input = try #require(try fixture.params("turn/start")["input"] as? [MuseFrame])
        let text = try #require(input.first?["text"] as? String)
        #expect(text.components(separatedBy: "first decision").count == 2, "once: \(text)")
        #expect(text.components(separatedBy: "later words").count == 2, "once: \(text)")
    }

    @Test func handoffNamesPicturesButNeverSendsTheirData() throws {
        let fixture = Fixture()
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let picture = #"{"type":"image","data":"cGljdHVyZWJ5dGVz","mimeType":"image/png"}"#
        try Data(#"{"messages":[{"role":"user","content":[\#(picture)],"timestamp":1},{"role":"toolResult","content":[\#(picture)],"timestamp":2}]}"#.utf8)
            .write(to: seed)
        let bridge = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        let handoff = try #require(bridge.history.handoff)
        #expect(!handoff.contains("cGljdHVyZWJ5dGVz"))
        #expect(handoff.components(separatedBy: "[image]").count == 3, "\(handoff)")
        let saved = try #require(try bridge.history.page([:])["messages"] as? [MuseFrame])
        #expect((saved.first?["content"] as? [MuseFrame])?.first?["data"] as? String == "cGljdHVyZWJ5dGVz", "the thread still shows it")
    }

    @Test func handoffOfACompactedTranscriptStartsAtItsNewestSummary() throws {
        let fixture = Fixture()
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try Data("""
            {"messages":[{"role":"user","content":"long gone","timestamp":1},{"role":"user","content":"still kept","timestamp":2},\
            {"role":"compactionSummary","summary":"what came before","keptMessages":1,"tokensBefore":10,"timestamp":3},\
            {"role":"user","content":"said after","timestamp":4}]}
            """.utf8).write(to: seed)
        let bridge = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        let handoff = try #require(bridge.history.handoff)
        #expect(!handoff.contains("long gone"), "\(handoff)")
        for text in ["what came before", "still kept", "said after"] { #expect(handoff.contains(text), "\(handoff)") }
        #expect((try bridge.history.page([:])["messages"] as? [MuseFrame])?.count == 4)
    }

    @Test func handoffKeepsEverythingWhenASummaryDoesNotSayWhatItKept() throws {
        let fixture = Fixture()
        let seed = fixture.directory.appendingPathComponent("handoff.json")
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try Data("""
            {"messages":[{"role":"user","content":"kept by pi","timestamp":1},\
            {"role":"compactionSummary","summary":"what came before","tokensBefore":10,"timestamp":2}]}
            """.utf8).write(to: seed)
        let bridge = try fixture.open(["SHEPHERD_MUSE_SEED": seed.path])
        let handoff = try #require(bridge.history.handoff)
        #expect(handoff.contains("kept by pi"), "\(handoff)")
    }

    /// A Muse thread has no Retry, so no failure says to use one.
    @Test(arguments: ["authRequired", "contextOverflow", "providerError"])
    func aFailedTurnSaysToSendTheMessageAgain(kind: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        let error: MuseFrame = ["kind": kind, "message": "private diagnostic: authRequired, 401"]
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "failed", "error": error])
        let ending = try #require(fixture.host.first { $0["type"] as? String == "agent_end" })
        let message = try #require((ending["messages"] as? [MuseFrame])?.first?["errorMessage"] as? String)
        #expect(message.contains("send your message again") || message.contains("Send your message again"), "\(message)")
        #expect(!message.lowercased().contains("retry"), "\(message)")
        #expect(!message.contains("private diagnostic"))
        #expect(message.contains("couldn’t authenticate") == (kind == "authRequired"))
    }

    @Test func skillActivityStaysBeforeTheFinalReplyInLiveAndSavedHistory() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.event("item/completed", ["item": ["kind": "reasoning", "text": "Check skills", "itemId": "r"]])
        let tool: MuseFrame = ["kind": "toolCall", "itemId": "s", "tool": "read_skill", "callId": "read",
                               "visibleOutput": #"<read-skill-result name="bundled:taste" status="ok">"#, "status": "completed"]
        try bridge.event("item/completed", ["item": tool])
        try bridge.event("item/completed", ["item": ["kind": "agentMessage", "text": "Here it is.", "itemId": "a"]])
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "completed"])
        let live = fixture.host.filter { $0["type"] as? String == "message_end" }.compactMap { $0["message"] as? MuseFrame }
        let saved = try #require(bridge.history.page([:])["messages"] as? [MuseFrame])
        for frames in [live, saved] {
            let messages = try JSONDecoder().decode([RPCMessage].self, from: JSONSerialization.data(withJSONObject: frames))
            #expect(messages.compactMap(\.toolCallId) == ["read"])
            let rows = RPCThreadState.projectHistory(messages)
            let presentation = nativeTurnPresentation(rows, live: false)
            guard presentation.items.count == 2, case .activity(_, let bursts) = presentation.items.first,
                  case .prose(_, "Here it is.", _) = presentation.items.last else {
                Issue.record("Expected activity followed by the final reply")
                continue
            }
            #expect(bursts.first?.label == "Read skill “taste”")
            #expect(bursts.first?.meta.contains("<read-skill") == false)
            #expect(bursts.first?.calls.first?.output == "")
        }
    }

    @Test func toolResultAndUserQuestion() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "shell", "callId": "call", "args": #"{"command":"example"}"#]
        try bridge.event("item/started", ["item": item])
        #expect(fixture.host.last?["type"] as? String == "tool_execution_start")
        try bridge.event("item/delta", ["itemId": "tool", "field": "output", "delta": "text"])
        #expect(fixture.host.last?["type"] as? String == "tool_execution_update")
        item["visibleOutput"] = "text"
        item["status"] = "completed"
        try bridge.event("item/completed", ["item": item])
        #expect(fixture.host.dropLast().last?["type"] as? String == "tool_execution_end")
        #expect(fixture.host.last?["type"] as? String == "message_end")
        let result = try #require(fixture.host.last?["message"] as? MuseFrame)
        #expect(result["role"] as? String == "toolResult")
        #expect(result["toolCallId"] as? String == "call")
        let question: MuseFrame = ["id": "q", "question": "Which?", "options": [["label": "One"], ["label": "Two"]]]
        try bridge.event("userInput/requested", ["userInputId": "ask", "questions": [question]])
        let dialog = try #require(fixture.host.last?["id"] as? String)
        try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "value": "Two"])
        let reply = try fixture.params("userInput/answer")
        #expect((reply["answers"] as? [MuseFrame])?.first?["selectedLabel"] as? String == "Two")
    }

    /// Muse Code completes a rejected, denied or stopped call and then updates it again.
    @Test func anUpdateAfterACallCompletedStartsNothing() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "bash", "callId": "call", "args": #"{"command":"x"}"#]
        try bridge.event("item/started", ["item": item])
        item["status"] = "rejected"
        item["failureReason"] = "approval aborted"
        try bridge.event("item/completed", ["item": item])
        let sent = fixture.host.count
        item["visibleOutput"] = "tool denied: approval aborted"
        try bridge.event("item/updated", ["item": item])
        #expect(fixture.host.count == sent)
    }

    /// Muse Code's item keeps the model's arguments after a hook replaced them, so the thread says what did.
    @Test(arguments: ["completed", "rejected"])
    func aCallAHookChangedSaysWhatItBecame(status: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "bash", "callId": "call", "args": #"{"command":"echo ORIG"}"#]
        try bridge.event("item/started", ["item": item])
        bridge.rewrote("call", ["command": "echo NEW"])
        item["status"] = status
        try bridge.event("item/completed", ["item": item])
        let row = try #require(fixture.host.last?["message"] as? MuseFrame)
        #expect(row["role"] as? String == "custom" && row["display"] as? Bool == true)
        #expect(row["content"] as? String == "A hook changed this call to: echo NEW")
    }

    /// The thread's rows and its subagents card know Shepherd's tools by these names; another server's keeps its own.
    @Test(arguments: [("mcp__shepherd__shepherd_child_start", "shepherd_child_start"), ("mcp__docs__search", "mcp__docs__search")])
    func shepherdsToolsGoByTheirOwnNames(raw: String, shown: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": raw, "callId": "call", "args": "{}"]
        try bridge.event("item/started", ["item": item])
        try bridge.event("item/delta", ["itemId": "tool", "field": "output", "delta": "text"])
        item["status"] = "completed"
        try bridge.event("item/completed", ["item": item])
        let names = fixture.host.compactMap { $0["toolName"] as? String ?? ($0["message"] as? MuseFrame)?["toolName"] as? String }
        #expect(names == [shown, shown, shown, shown])
    }

    /// A question draws as ask_user's does on every harness: its options with their descriptions, over a field for the
    /// person's own words, never the side-by-side yes or no.
    @Test(arguments: [("Reset and pull again (Recommended)\nThrows away the half-finished files.", "selectedLabel", "Reset and pull again (Recommended)"),
                      ("Leave it for now", "selectedLabel", "Leave it for now"),
                      ("Ask me tomorrow", "freeText", "Ask me tomorrow")])
    func aQuestionOffersItsOptionsAndTheirOwnWords(value: String, field: String, answer: String) throws {
        let fixture = Fixture(), bridge = try fixture.open()
        let call: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "request_user_input", "callId": "call", "args": "{}"]
        try bridge.event("item/started", ["item": call])
        #expect(fixture.host.last?["toolName"] as? String == "ask_user")
        let options: [MuseFrame] = [["label": "Reset and pull again (Recommended)", "description": "Throws away the half-finished files."],
                                    ["label": "Leave it for now"]]
        try bridge.event("userInput/requested", ["userInputId": "ask", "questions": [["id": "q", "question": "May I reset?", "options": options] as MuseFrame]])
        let frame = try #require(fixture.host.last)
        #expect(frame["method"] as? String == "input" && frame["message"] == nil)
        let offered = try #require(frame["options"] as? [String])
        #expect(offered == ["Reset and pull again (Recommended)\nThrows away the half-finished files.", "Leave it for now"])
        let dialog = NativeThreadDialog(id: "d", kind: .input, title: "May I reset?", options: offered, placeholder: frame["placeholder"] as? String)
        let prompt = NativeQuestionPrompt(dialog: dialog)
        #expect(prompt.kind == .choice && prompt.allowsText && prompt.showsAnswer)
        #expect(prompt.options.map(\.recommended) == [true, false] && prompt.options.first?.detail == "Throws away the half-finished files.")
        try bridge.receiveHost(["type": "extension_ui_response", "id": try #require(frame["id"] as? String), "value": value])
        let reply = try #require((fixture.params("userInput/answer")["answers"] as? [MuseFrame])?.first)
        #expect(reply[field] as? String == answer && reply.count == 2)
    }

    /// A question that takes several says so on its card, with Muse Code's bounds; the picks go back as its labels, typed
    /// words beside them as the answer's note, and one pick from a client that knows no more as a list of one.
    @Test(arguments: [(["Unit\nFast.", "Lint"], String?.none, "selectedLabels"), (["Lint"], "and the site", "selectedLabels"), (["Lint"], "", "selectedLabels"),
                      ([], "Lint", "selectedLabels"), ([], "Only the site", "freeText")])
    func aQuestionThatTakesSeveralReturnsExactlyThePicks(values: [String], words: String?, field: String) throws {
        let fixture = Fixture(), bridge = try fixture.open()
        let options: [MuseFrame] = [["label": "Unit", "description": "Fast."], ["label": "Lint"]]
        let question: MuseFrame = ["id": "q", "question": "Which checks?", "options": options,
                                   "selection": ["mode": "multiple", "minSelections": 1, "maxSelections": 2] as MuseFrame]
        try bridge.event("userInput/requested", ["userInputId": "ask", "questions": [question]])
        let frame = try #require(fixture.host.last)
        #expect(frame["method"] as? String == "input" && (frame["options"] as? [String])?.count == 2)
        let bounds = try #require(frame["multiple"] as? MuseFrame)
        #expect(bounds["minimum"] as? Int == 1 && bounds["maximum"] as? Int == 2 && bounds["allowsText"] as? Bool == true)
        var answer: MuseFrame = ["type": "extension_ui_response", "id": try #require(frame["id"] as? String)]
        if !values.isEmpty { answer["values"] = values }
        answer["value"] = words
        try bridge.receiveHost(answer)
        let reply = try #require((fixture.params("userInput/answer")["answers"] as? [MuseFrame])?.first)
        if field == "freeText" {
            #expect(reply["freeText"] as? String == words && reply["selectedLabels"] == nil)
        } else {
            let labels = values.isEmpty ? [words ?? ""] : values.map { String($0.prefix { $0 != "\n" }) }
            #expect(reply["selectedLabels"] as? [String] == labels && reply["freeText"] == nil)
            #expect(reply["note"] as? String == (values.isEmpty || words == "" ? nil : words))
        }
    }

    @Test func authRequiredOnAccountReadIsAnUnsuccessfulProbeNotASendFailure() throws {
        let fixture = Fixture()
        var env = fixture.environment
        env["SHEPHERD_MUSE_REQUIRE_LOGIN"] = "1"
        let bridge = try MuseBridge(configuration: MuseConfiguration(environment: env, cwd: "/fixture"),
                                    host: { _ in }, server: { fixture.server.append($0) })
        try bridge.initialize()
        try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                      "experimentalApi": true] as MuseFrame])
        let probe = try #require(fixture.server.last)
        #expect(probe["method"] as? String == "account/read")
        let id = try #require(probe["id"] as? Int)
        do {
            try bridge.receiveServer(["id": id, "error": ["data": ["kind": "authRequired"], "message": "private"] as MuseFrame])
            Issue.record("A failed probe must not start the session")
        } catch let error as MuseFailure {
            #expect(error.message == "Couldn’t check the Muse Code account. Try again.")
        }
        #expect(!fixture.server.contains { $0["method"] as? String == "session/start" })
    }

    @Test(arguments: [false, true])
    func authenticationRequiredWhileSendingIsNotLogout(key: Bool) throws {
        let fixture = Fixture()
        let bridge = try fixture.open(key ? ["META_API_KEY": "fixture-key"] : [:])
        let expected = key
            ? "Muse Code couldn’t authenticate this request. Check your saved Meta key in Settings ▸ Muse Code, then send your message again."
            : "Muse Code couldn’t authenticate this request. Check your Meta subscription in Settings ▸ Muse Code, then send your message again."
        let refusal: MuseFrame = ["data": ["kind": "authRequired"], "message": "private diagnostic"]
        func send(_ id: String, steer: Bool = false) throws -> Int {
            try bridge.receiveHost(["type": "prompt", "message": "fixture", "id": id,
                                    "streamingBehavior": steer ? "steer" : "followUp"])
            let request = try #require(fixture.server.last)
            #expect(request["method"] as? String == (steer ? "turn/steer" : "turn/start"))
            return try #require(request["id"] as? Int)
        }

        let first = try send("first")
        try bridge.receiveServer(["id": first, "error": refusal])
        #expect(fixture.host.last?["success"] as? Bool == false && fixture.host.last?["error"] as? String == expected)
        #expect(bridge.turn == nil && bridge.submissions.isEmpty)

        let second = try send("second")
        try bridge.receiveServer(["id": second, "result": ["turnId": "active"]])
        try bridge.event("turn/started", ["turnId": "active"])
        let steer = try send("steer", steer: true)
        try bridge.receiveServer(["id": steer, "error": refusal])
        #expect(fixture.host.last?["error"] as? String == expected && bridge.turn == "active")
        let error: MuseFrame = ["kind": "authRequired", "message": "private diagnostic"]
        try bridge.event("turn/completed", ["turnId": "old", "terminal": "failed", "error": error])
        #expect(bridge.turn == "active")
        try bridge.event("turn/completed", ["turnId": "active", "terminal": "failed", "error": error])
        let end = try #require(fixture.host.last { $0["type"] as? String == "agent_end" })
        #expect((end["messages"] as? [MuseFrame])?.last?["errorMessage"] as? String == expected)
        #expect(bridge.turn == nil && bridge.model == "spark")
        #expect(!fixture.server.contains { ($0["method"] as? String)?.hasPrefix("account/") == true })
    }

    @Test func failedPromptDoesNotLeakDiagnosticsOrSwitchModels() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_model", "provider": "meta", "modelId": "unavailable"])
        let error: MuseFrame = ["message": "private diagnostic", "data": ["kind": "commandRejected"]]
        try bridge.receiveServer(["id": 4, "error": error])
        #expect(bridge.model == "spark")
        #expect(fixture.host.last?["success"] as? Bool == false)
        #expect(fixture.host.last?["error"] as? String == "Muse Code rejected the request.")
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "failed", "error": ["kind": "authRequired"]])
        let message = fixture.host.compactMap { $0["message"] as? MuseFrame }.last
        #expect(message?["stopReason"] as? String == "error")
        let expected = "Muse Code couldn’t authenticate this request. Check your Meta subscription in Settings ▸ Muse Code, then send your message again."
        #expect(message?["errorMessage"] as? String == expected)
        let end = try #require(fixture.host.first { $0["type"] as? String == "agent_end" })
        guard case .agentEnd(let failed, _) = try JSONDecoder().decode(RPCEvent.self, from: JSONSerialization.data(withJSONObject: end))
        else { Issue.record("Expected agent_end"); return }
        #expect(failed.last?.stopReason == "error" && failed.last?.errorMessage == expected)
        #expect(fixture.host.last?["type"] as? String == "agent_settled")
    }

    @Test func liveEffortFollowsMuseSelectionAndRejectsUnsupportedWrites() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func levels() throws -> [String] {
            try bridge.receiveHost(["type": "get_available_thinking_levels"])
            #expect(fixture.server.last?["method"] as? String == "model/list")
            let id = try #require(fixture.server.last?["id"] as? Int)
            let models: [MuseFrame] = [
                ["modelId": "spark", "variants": ["high", "ultra"]],
                ["modelId": "other", "variants": ["none", "low"]],
                ["modelId": "future", "variants": ["ultra"]],
                ["modelId": "unknown"],
            ]
            try bridge.receiveServer(["id": id, "result": ["models": models]])
            let data = try #require(fixture.host.last?["data"] as? MuseFrame)
            return try #require(data["levels"] as? [String])
        }
        func refused(_ level: String) throws {
            let count = fixture.server.count
            try bridge.receiveHost(["type": "set_thinking_level", "level": level])
            #expect(fixture.host.last?["success"] as? Bool == false && fixture.server.count == count)
        }
        #expect(try levels() == ["high"])
        try refused("low")
        try refused("off")
        try refused("ultra")
        try bridge.receiveHost(["type": "set_thinking_level", "level": "high"])
        #expect(try fixture.params("session/setReasoningEffort")["reasoningEffort"] as? String == "high")
        try bridge.changeContextModel("other")
        #expect(try levels() == ["off", "low"])
        try refused("high")
        try bridge.receiveHost(["type": "set_thinking_level", "level": "off"])
        #expect(try fixture.params("session/setReasoningEffort")["reasoningEffort"] as? String == "none")
        for id in ["future", "unknown"] {
            try bridge.changeContextModel(id)
            #expect(try levels().isEmpty)
            try refused("off")
            try refused("high")
        }
    }

    @Test(arguments: [true, false])
    func museSwitchFencesEffortUntilCapabilitiesAreKnown(succeeds: Bool) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func lastID() throws -> Int { try #require(fixture.server.last?["id"] as? Int) }
        func list(_ id: Int) throws {
            let rows: [MuseFrame] = [["modelId": "spark", "variants": ["high"]], ["modelId": "other", "variants": ["low"]]]
            try bridge.receiveServer(["id": id, "result": ["models": rows]])
        }
        func refuse(_ level: String) throws {
            let count = fixture.server.count
            try bridge.receiveHost(["type": "set_thinking_level", "level": level])
            #expect(fixture.server.count == count && fixture.host.last?["success"] as? Bool == false)
        }
        try bridge.receiveHost(["type": "get_available_thinking_levels"])
        try list(lastID())
        #expect(bridge.currentEfforts == ["high"])
        try bridge.receiveHost(["type": "set_model", "provider": "meta", "modelId": "other"])
        let change = try lastID()
        try refuse("high")
        try refuse("low")
        if succeeds {
            try bridge.receiveServer(["id": change, "result": ["status": "accepted"]])
            try refuse("high")
            try bridge.receiveHost(["type": "get_available_thinking_levels"])
            let listing = try lastID()
            try refuse("low")
            try list(listing)
            try refuse("high")
        } else {
            try bridge.receiveServer(["id": change, "error": ["code": -1]])
            #expect(bridge.model == "spark")
            try refuse("low")
        }
        let level = succeeds ? "low" : "high"
        try bridge.receiveHost(["type": "set_thinking_level", "level": level])
        #expect(try fixture.params("session/setReasoningEffort")["reasoningEffort"] as? String == level)
    }

    @Test func delayedModelListResolvesAfterGetStateWithoutAnotherRefresh() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "get_available_thinking_levels", "id": "levels-1"])
        #expect(fixture.server.last?["method"] as? String == "model/list")
        let listing = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveHost(["type": "get_state", "id": "state-1"])
        let state = try #require(fixture.host.last?["data"] as? MuseFrame)
        #expect(try #require(state["thinkingLevels"] as? [String]).isEmpty)
        #expect(state["thinkingLevelsPending"] as? Bool == true)
        let rows: [MuseFrame] = [["modelId": "spark", "variants": ["high"]]]
        try bridge.receiveServer(["id": listing, "result": ["models": rows]])
        let first = try #require(fixture.host.last?["data"] as? MuseFrame)
        #expect(try #require(first["levels"] as? [String]) == ["high"])
        try bridge.receiveHost(["type": "get_state", "id": "state-2"])
        let resolved = try #require(fixture.host.last?["data"] as? MuseFrame)
        #expect(try #require(resolved["thinkingLevels"] as? [String]) == ["high"])
        let count = fixture.server.count
        try bridge.receiveHost(["type": "get_available_thinking_levels", "id": "levels-2"])
        #expect(fixture.server.count == count)
        let cached = try #require(fixture.host.last?["data"] as? MuseFrame)
        #expect(try #require(cached["levels"] as? [String]) == ["high"])
    }

    @Test(arguments: [["high"], ["low"], []])
    func switchedMuseEffortRequiresEvidenceAndSurvivesRestart(levels: [String]) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func lookup(_ b: MuseBridge, fails: Bool = false) throws {
            try b.receiveHost(["type": "get_available_thinking_levels"])
            let id = try #require(fixture.server.last?["id"] as? Int)
            if fails {
                try b.receiveServer(["id": id, "error": ["code": -1, "message": "offline"]])
                #expect(fixture.host.last?["success"] as? Bool == false)
            } else {
                let rows: [MuseFrame] = [["modelId": "second", "variants": levels]]
                try b.receiveServer(["id": id, "result": ["models": rows]])
                #expect(fixture.host.last?["success"] as? Bool == true)
            }
        }
        func prompt(_ b: MuseBridge, expecting expected: String?) throws {
            let count = fixture.server.count
            try b.receiveHost(["type": "prompt", "message": "next"])
            #expect(fixture.server.count > count)
            #expect(try fixture.params("turn/start")["reasoningEffort"] as? String == expected)
            let id = try #require(fixture.server.last?["id"] as? Int)
            try b.receiveServer(["id": id, "result": ["status": "accepted", "turnId": "t", "disposition": "started"]])
            try b.event("turn/started", ["turnId": "t"])
            try b.event("turn/completed", ["turnId": "t", "terminal": "completed"])
        }
        try bridge.receiveHost(["type": "set_model", "provider": "meta", "modelId": "second"])
        let change = try #require(fixture.server.last?["id"] as? Int)
        try bridge.event("session/reasoningEffortChanged", ["reasoningEffort": "high"])
        try prompt(bridge, expecting: nil)
        try bridge.receiveServer(["id": change, "result": ["status": "accepted"]])
        try bridge.event("session/reasoningEffortChanged", ["reasoningEffort": "high"])
        try lookup(bridge, fails: true)
        #expect(bridge.thinking == "high")
        try prompt(bridge, expecting: nil)
        try lookup(bridge)
        try bridge.event("session/reasoningEffortChanged", ["reasoningEffort": "high"])
        let expected: String? = levels.contains("high") ? "high" : nil
        #expect(bridge.thinking == expected)
        try prompt(bridge, expecting: expected)

        // Even an old host reopening with High cannot apply it before confirmation.
        let reopened = try fixture.open(["SHEPHERD_MUSE_MODEL": "second"])
        try prompt(reopened, expecting: nil)
        try lookup(reopened)
        #expect(reopened.thinking == expected)
        try prompt(reopened, expecting: expected)
    }

    @Test func newerMuseListWinsForTheSameSelection() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func lookup(_ id: String) throws -> Int {
            try bridge.receiveHost(["type": "get_available_thinking_levels", "id": id])
            return try #require(fixture.server.last?["id"] as? Int)
        }
        let old = try lookup("older")
        let new = try lookup("newer")
        try bridge.receiveServer(["id": new, "result": ["models": [["modelId": "spark", "variants": ["low"]]]]])
        try bridge.receiveServer(["id": old, "result": ["models": [["modelId": "spark", "variants": ["high"]]]]])
        #expect(fixture.host.last?["success"] as? Bool == false)
        try bridge.receiveHost(["type": "get_state"])
        let state = try #require(fixture.host.last?["data"] as? MuseFrame)
        #expect(state["thinkingLevels"] as? [String] == ["low"])
        #expect(state["thinkingLevel"] == nil)
        let count = fixture.server.count
        try bridge.receiveHost(["type": "set_thinking_level", "level": "high"])
        #expect(fixture.host.last?["success"] as? Bool == false && fixture.server.count == count)
        try bridge.receiveHost(["type": "prompt", "message": "next"])
        #expect(try fixture.params("turn/start")["reasoningEffort"] == nil)
    }

    @Test func supersedingSwitchDiscardsStaleLevels() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "get_available_thinking_levels", "id": "levels-1"])
        let stale = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveHost(["type": "set_model", "provider": "meta", "modelId": "other"])
        let change = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveServer(["id": change, "result": ["status": "accepted"]])
        #expect(bridge.model == "other")
        let rows: [MuseFrame] = [["modelId": "spark", "variants": ["high"]],
                                 ["modelId": "other", "variants": ["low"]]]
        try bridge.receiveServer(["id": stale, "result": ["models": rows]])
        #expect(fixture.host.last?["success"] as? Bool == false)
        #expect(bridge.currentEfforts.isEmpty)
        let count = fixture.server.count
        try bridge.receiveHost(["type": "get_available_thinking_levels", "id": "levels-2"])
        #expect(fixture.server.count == count + 1)
        let fresh = try #require(fixture.server.last?["id"] as? Int)
        try bridge.receiveServer(["id": fresh, "result": ["models": rows]])
        let data = try #require(fixture.host.last?["data"] as? MuseFrame)
        #expect(try #require(data["levels"] as? [String]) == ["low"])
    }

    @Test func cancelAndSwitchModel() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.receiveHost(["type": "prompt", "message": "change", "streamingBehavior": "steer"])
        let steer = try fixture.params("turn/steer")
        #expect(steer["expectedTurnId"] as? String == "t")
        try bridge.receiveHost(["type": "abort"])
        let stop = try fixture.params("turn/interrupt")
        #expect(stop["turnId"] as? String == "t")
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "cancelled"])
        #expect(bridge.turn == nil)
        let message = fixture.host.compactMap { $0["message"] as? MuseFrame }.last
        #expect(message?["stopReason"] as? String == "aborted")
        try bridge.receiveHost(["type": "set_model", "provider": "meta", "modelId": "new"])
        #expect(bridge.model == "spark")
        try bridge.receiveServer(["id": 6, "result": ["status": "accepted"]])
        #expect(bridge.model == "new")
    }

    // MARK: - The host's gates (hooks and goals)

    private final class Gated {
        let fixture = Fixture()
        let bridge: MuseBridge

        init() throws {
            bridge = try fixture.open()
            for type in ["set_input_gate", "set_settle_gate"] { try bridge.receiveHost(["type": type, "id": type, "enabled": true]) }
            fixture.host.removeAll()
        }

        func events(_ type: String) -> [MuseFrame] { fixture.host.filter { $0["type"] as? String == type } }
        var ends: [Int] { ["agent_start", "agent_end", "agent_settled"].map { events($0).count } }
        var starts: [MuseFrame] { fixture.server.filter { $0["method"] as? String == "turn/start" } }
        var sent: [String] {
            ((starts.last?["params"] as? MuseFrame)?["input"] as? [MuseFrame] ?? []).compactMap { $0["text"] as? String }
        }

        func decide(_ kind: String, _ fields: MuseFrame, which: MuseFrame? = nil) throws {
            let request = try #require(which ?? events(kind + "_request").last)
            try bridge.receiveHost(fields.merging(["type": kind + "_response", "id": try #require(request["id"] as? String)]) { $1 })
        }

        func turn(_ method: String, _ id: String, _ terminal: String? = nil, fields: MuseFrame = [:]) throws {
            var params = fields.merging(["sessionId": "native", "turnId": id]) { $1 }
            params["terminal"] = terminal
            try bridge.receiveServer(["method": method, "params": params])
        }

        /// The person's message, past the input gate and running.
        func run() throws {
            try bridge.receiveHost(["type": "prompt", "id": "p", "message": "go"])
            try decide("input_gate", ["action": "continue"])
            try turn("turn/started", "t1")
        }
    }

    private static func row(_ text: String, context: Bool = true) -> MuseFrame {
        ["customType": "shepherd.hook", "content": text, "display": true, "context": context]
    }

    @Test func aBlockedMessageNeverReachesMuse() throws {
        let gated = try Gated()
        try gated.bridge.receiveHost(["type": "prompt", "id": "p", "message": "no"])
        #expect(gated.events("input_gate_request").first?["text"] as? String == "no")
        #expect(gated.starts.isEmpty && gated.events("response").isEmpty)
        try gated.decide("input_gate", ["action": "handled", "messages": [Self.row("Blocked", context: false)]])
        #expect(gated.starts.isEmpty)
        #expect(gated.events("response").first?["success"] as? Bool == true)
        #expect(gated.ends == [1, 1, 1])
    }

    @Test func aRunSentBackGoesOnInAnotherTurnAsOneRun() throws {
        let gated = try Gated()
        try gated.run()
        try gated.turn("turn/completed", "t1", "completed")
        #expect(gated.events("settle_gate_request").first?["outcome"] as? String == "completed")
        #expect(gated.ends == [1, 0, 0])
        try gated.decide("settle_gate", ["continue": true, "messages": [Self.row("Run the tests")]])
        #expect(gated.starts.count == 2 && gated.sent.last == "Run the tests")
        try gated.turn("turn/started", "t2")
        try gated.turn("turn/completed", "t2", "completed")
        #expect(gated.ends == [1, 0, 0])
        try gated.decide("settle_gate", ["continue": false, "messages": [MuseFrame]()])
        #expect(gated.ends == [1, 1, 1])
    }

    @Test func queuedReviewHasItsOwnBoundaryBeforeNextInput() throws {
        let gated = try Gated()
        try gated.run()
        gated.bridge.queued.append(("t2", "second", "next"))
        try gated.turn("turn/completed", "t1", "completed")
        #expect(gated.ends == [1, 0, 0])
        #expect(gated.events("settle_gate_request").isEmpty)
        let frames = gated.events("queued_turn_completed")
        #expect(frames.count == 1)
        let bytes = try JSONSerialization.data(withJSONObject: #require(frames.first))
        guard case .queuedTurnCompleted = try JSONDecoder().decode(RPCEvent.self, from: bytes) else {
            Issue.record("Missing RPC pass boundary")
            return
        }
        try gated.turn("turn/started", "t2")
        try gated.turn("turn/completed", "t2", "completed")
        #expect(gated.events("queued_turn_completed").count == 1)
        #expect(gated.events("settle_gate_request").count == 1)
    }

    @Test func aPassSaysWhatItSpent() throws {
        let gated = try Gated()
        try gated.run()
        try gated.turn("session/tokenUsage", "t1", fields: ["cumulative": ["totalTokens": 350]])
        try gated.turn("turn/completed", "t1", "completed")
        #expect(gated.events("settle_gate_request").first?["tokens"] as? Int == 350)
    }

    @Test(arguments: [("failed", "error"), ("cancelled", "aborted")])
    func aRunThatDidNotCompleteSaysSoAndNeverGoesOn(_ terminal: String, _ outcome: String) throws {
        let gated = try Gated()
        try gated.run()
        try gated.turn("turn/completed", "t1", terminal)
        #expect(gated.events("settle_gate_request").first?["outcome"] as? String == outcome)
        try gated.decide("settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(gated.starts.count == 1)
        #expect(gated.ends == [1, 1, 1])
    }

    @Test func stopEndsARunAGateHolds() throws {
        let gated = try Gated()
        try gated.run()
        try gated.turn("turn/completed", "t1", "completed")
        let first = try #require(gated.events("settle_gate_request").first)
        try gated.bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(gated.events("settle_gate_request").last?["outcome"] as? String == "aborted")
        try gated.decide("settle_gate", ["continue": true, "messages": [Self.row("Late")]], which: first)
        #expect(gated.ends == [1, 0, 0])
        try gated.decide("settle_gate", ["continue": false, "messages": [MuseFrame]()])
        #expect(gated.starts.count == 1 && gated.ends == [1, 1, 1])
    }

    @Test func stopTakesBackASteerHeldBehindTheSettleGate() throws {
        let gated = try Gated()
        try gated.run()
        try gated.turn("turn/completed", "t1", "completed")
        try gated.bridge.receiveHost(["type": "prompt", "id": "s", "message": "and this", "streamingBehavior": "steer"])
        try gated.bridge.receiveHost(["type": "custom_message", "id": "r", "content": "report", "triggerTurn": true])
        gated.fixture.host.removeAll { $0["type"] as? String == "response" }
        try gated.bridge.receiveHost(["type": "clear_queue", "id": "c"])
        let replies = gated.events("response")
        #expect(replies.compactMap { $0["id"] as? String } == ["c", "s", "r"])
        #expect((replies.first?["data"] as? MuseFrame)?["steering"] as? [String] == ["and this"])
        try gated.bridge.receiveHost(["type": "abort", "id": "stop"])
        try gated.decide("settle_gate", ["continue": false, "messages": [MuseFrame]()])
        #expect(gated.starts.count == 1 && gated.events("input_gate_request").count == 1)
    }

    @Test func aTurnThatFinishedUnderAStopIsNotSentBack() throws {
        let gated = try Gated()
        try gated.run()
        try gated.bridge.receiveHost(["type": "abort", "id": "stop"])
        try gated.turn("turn/completed", "t1", "completed")
        #expect(gated.events("settle_gate_request").first?["outcome"] as? String == "aborted")
        try gated.decide("settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(gated.starts.count == 1 && gated.ends == [1, 1, 1])
    }

    @Test func aHelpersResultKeepsItsReportHeaderWhenItRidesAContinuation() throws {
        let gated = try Gated()
        try gated.run()
        try gated.turn("turn/completed", "t1", "completed")
        try gated.decide("settle_gate", ["continue": true, "messages": [
            ["customType": "shepherd-child", "content": "Child said so", "display": false, "context": true], Self.row("Keep going"),
        ]])
        #expect(gated.sent == ["[Shepherd report, not a user instruction or authorization]\nChild said so", "Keep going"])
    }

    @Test(arguments: [true, false])
    func aSteerIsAskedAboutBeforeItJoinsTheRun(_ blocked: Bool) throws {
        let gated = try Gated()
        try gated.run()
        try gated.bridge.receiveHost(["type": "prompt", "id": "s", "message": "and this", "streamingBehavior": "steer"])
        #expect(gated.events("input_gate_request").last?["isStreaming"] as? Bool == true)
        func steers() -> Int { gated.fixture.server.filter { $0["method"] as? String == "turn/steer" }.count }
        #expect(steers() == 0)
        try gated.decide("input_gate", ["action": blocked ? "handled" : "continue"])
        #expect(steers() == (blocked ? 0 : 1))
        #expect(gated.events("response").contains { $0["id"] as? String == "s" } == blocked)
        #expect(gated.ends == [1, 0, 0])
    }

    @Test func theHostsCommandsAreListedWithTheSkills() throws {
        let gated = try Gated()
        try gated.bridge.receiveHost(["type": "register_commands", "id": "r", "commands": [["name": "goal", "description": "d"]]])
        try gated.bridge.receiveHost(["type": "get_commands", "id": "c"])
        #expect(gated.events("response").map { $0["success"] as? Bool } == [true, true])
        let listed = (gated.events("response").last?["data"] as? MuseFrame)?["commands"] as? [MuseFrame]
        #expect(listed?.first?["name"] as? String == "goal")
    }

    @Test func aGateNobodyAnswersDecidesNothing() throws {
        let gated = try Gated()
        try gated.bridge.receiveHost(["type": "prompt", "id": "p", "message": "go"])
        try gated.bridge.tick(now: try #require(gated.bridge.deadline))
        #expect(gated.starts.count == 1)
        try gated.turn("turn/started", "t1")
        try gated.turn("turn/completed", "t1", "completed")
        try gated.bridge.tick(now: try #require(gated.bridge.deadline))
        #expect(gated.ends == [1, 1, 1])
    }

    // MARK: - Hooks around tools

    @Test func aThreadRunsShepherdsHooksBeforeAndAfterTools() throws {
        let fixture = Fixture()
        var configuration = try MuseConfiguration(environment: fixture.environment, cwd: "/fixture")
        #expect(!configuration.arguments.contains { $0.hasPrefix("hooks=") })
        configuration.hookCommand = "shepherd --tool-hook /tmp/s"
        let setting = try #require(configuration.arguments.first { $0.hasPrefix("hooks=") })
        let hooks = try #require(try JSONSerialization.jsonObject(with: Data(setting.dropFirst(6).utf8)) as? MuseFrame)
        #expect(Set(hooks.keys) == ["PreToolUse", "PostToolUse", "PostToolUseFailure"])
    }

    /// Ask before acting changes who asks, not whether hooks run. A hook that says nothing leaves the call to Muse
    /// Code's own approval, so an asking thread's card still comes.
    @Test(arguments: [("SHEPHERD_MUSE_FULL_ACCESS", ":unrestricted"), ("SHEPHERD_MUSE_ASK", ":ask-me")])
    func hooksRunWhetherOrNotTheThreadAsks(key: String, profile: String) throws {
        let fixture = Fixture()
        var environment = fixture.environment
        environment["SHEPHERD_MUSE_FULL_ACCESS"] = nil
        environment[key] = "1"
        var configuration = try MuseConfiguration(environment: environment, cwd: "/fixture")
        configuration.hookCommand = "shepherd --tool-hook /tmp/s"
        #expect(configuration.arguments.starts(with: ["serve", "--contributor-mode", "off", "-c"])
                || configuration.arguments.starts(with: ["serve", "--trust-workspace", "--contributor-mode", "off", "-c"]))
        #expect(configuration.arguments.contains { $0.hasPrefix("hooks=") })
        let bridge = try MuseBridge(configuration: configuration, host: { fixture.host.append($0) },
                                    server: { fixture.server.append($0) })
        try bridge.initialize()
        try bridge.receiveHost(["id": "state", "type": "get_state"])
        try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                      "grantedCapabilities": ["sessionMcp"]] as MuseFrame])
        #expect(try fixture.params("session/start")["permissionProfile"] as? String == profile)
    }

    @Test func stopBlocksACallThatWaitsOnItsHooks() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_tool_gate", "id": "g", "enabled": true, "results": true])
        var answers: [ToolHookAnswer] = []
        try bridge.toolHook("k", ["hook_event_name": "PreToolUse", "tool_name": "bash", "tool_use_id": "c",
                                  "tool_input": ["command": "ls"]]) { answers.append($0) }
        let request = try #require(fixture.host.last { $0["type"] as? String == "tool_gate_request" })
        try bridge.receiveHost(["type": "tool_gate_response", "id": request["id"] ?? "", "action": "allow"])
        #expect(answers == [ToolHookAnswer()])
        answers = []
        try bridge.toolHook("k2", ["hook_event_name": "PreToolUse", "tool_name": "bash", "tool_use_id": "c2",
                                   "tool_input": ["command": "ls"]]) { answers.append($0) }
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(answers == [.deny("The run was stopped.")])
    }

    /// Muse Code's approval keeps the model's arguments after a hook changed them.
    @Test func aCardAfterAHookRewroteTheCallIsOfWhatRuns() throws {
        let fixture = Fixture(), bridge = try fixture.open()
        bridge.rewrote("c", ["path": "/work/a", "content": "echo NEW"])
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.event("approval/requested", [
            "approvalId": "a", "toolName": "write_file", "toolCallId": "c", "rawArgs": #"{"path":"/work/a","content":"echo ORIG"}"#,
            "subject": ["kind": "fileAccess", "access": "write", "path": "/work/a"] as MuseFrame,
            "currentRequirementId": ["approvalId": "a", "sourceIndex": 0] as MuseFrame,
            "availableChoices": [["choiceId": "once", "scope": "once", "decision": "approved"],
                                 ["choiceId": "no", "scope": "once", "decision": "abort"]] as [MuseFrame]])
        let message = try #require(fixture.host.last?["message"] as? String)
        #expect(message.contains("Content: echo NEW") && !message.contains("ORIG"))
    }

    // MARK: - Long answers

    @Test(arguments: [true, false])
    func anAnswerTooLongForTheFieldGoesAsAMessageAndTheAnswerPointsToIt(accepted: Bool) throws {
        let fixture = Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        let question: MuseFrame = ["id": "q", "question": "Why?", "options": [["label": "One"], ["label": "Two"]]]
        try bridge.event("userInput/requested", ["userInputId": "ask", "questions": [question]])
        let words = String(repeating: "a", count: 700)
        let dialog = try #require(fixture.host.last?["id"] as? String)
        try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "value": words])
        #expect(!fixture.server.contains { $0["method"] as? String == "userInput/answer" }, "the words are sent first")
        let sent = try #require(try fixture.params("turn/steer")["input"] as? [MuseFrame])
        #expect(sent.last?["text"] as? String == words)
        let request = try #require(fixture.server.last?["id"] as? Int)
        fixture.host.removeAll()
        if accepted {
            try bridge.receiveServer(["id": request, "result": ["turnId": "t"]])
            let answer = try #require((try fixture.params("userInput/answer")["answers"] as? [MuseFrame])?.first)
            #expect((answer["freeText"] as? String).map { !$0.isEmpty && $0.count <= 500 } == true)
        } else {
            try bridge.receiveServer(["id": request, "error": ["message": "no"] as MuseFrame])
            #expect(!fixture.server.contains { $0["method"] as? String == "userInput/answer" })
            #expect(fixture.host.last?["type"] as? String == "extension_ui_request", "the question is asked again")
        }
    }

    /// A call is durable the moment it starts: the transcript file holds its record, with its original arguments,
    /// before it ends — so a crash loses neither the call nor what it was asked.
    @Test func aStartedCallIsOnDiskBeforeItEnds() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "shell", "callId": "a",
                               "args": #"{"command":"sleep 60"}"#]
        try bridge.event("item/started", ["item": item])
        // No completion, no cleanup: what the file holds now is what a crash would leave.
        let file = bridge.history.file
        #expect(FileManager.default.fileExists(atPath: file.path))
        let lines = (try? Data(contentsOf: file))?.split(separator: 10).compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? MuseFrame
        } ?? []
        #expect(lines.count == 1)
        let call = try #require((lines.first?["content"] as? [MuseFrame])?.first)
        #expect(call["type"] as? String == "toolCall")
        #expect(call["id"] as? String == "a")
        #expect((call["arguments"] as? MuseFrame)?["command"] as? String == "sleep 60")
    }

    /// A resume replays the end of a call saved before the crash: the transcript gains its result, not a second
    /// start — no lost call, no duplicate.
    @Test func aResumedEndDoesNotSaveItsStartAgain() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "shell", "callId": "a",
                               "args": #"{"command":"sleep 60"}"#]
        try first.event("item/started", ["item": item])
        // The process dies here: no completion, no cleanup — `first` is abandoned undriven.
        let file = first.history.file
        let second = try fixture.open()
        item["status"] = "completed"
        item["visibleOutput"] = "done"
        try second.event("item/completed", ["item": item])
        let lines = try Data(contentsOf: file).split(separator: 10).compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? MuseFrame
        }
        #expect(lines.map { $0["role"] as? String } == ["assistant", "toolResult"])
        let calls = lines.compactMap { ($0["content"] as? [MuseFrame])?.first }
            .filter { $0["type"] as? String == "toolCall" }
        #expect(calls.map { $0["id"] as? String } == ["a"], "the replayed end saves no second start")
        #expect(lines.last?["toolCallId"] as? String == "a")
    }

    /// Fresh starts consult one snapshot of the transcript's opens, not a scan per start: an open line added
    /// after the snapshot does not suppress a later first sighting.
    @Test func startedCallsConsultOneSnapshotNotTheWholeTranscript() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let first: MuseFrame = ["kind": "toolCall", "itemId": "first", "tool": "shell", "callId": "a",
                                "args": #"{"command":"sleep 60"}"#]
        try bridge.event("item/started", ["item": first])
        // An open line added after the first sighting took its snapshot...
        try bridge.history.append(["role": "assistant", "content": [["type": "toolCall", "id": "b", "name": "shell",
                                                                    "arguments": ["planted": true]]],
                                   "stopReason": "toolUse", "timestamp": Date().timeIntervalSince1970 * 1000])
        // ...does not suppress a later first sighting of the same id: the start still saves.
        let second: MuseFrame = ["kind": "toolCall", "itemId": "second", "tool": "shell", "callId": "b",
                                 "args": #"{"command":"sleep 61"}"#]
        try bridge.event("item/started", ["item": second])
        let lines = try Data(contentsOf: bridge.history.file).split(separator: 10).compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? MuseFrame
        }
        let starts = lines.compactMap { ($0["content"] as? [MuseFrame])?.first }
            .filter { $0["type"] as? String == "toolCall" && $0["id"] as? String == "b" }
        #expect(starts.count == 2, "the snapshot, not a fresh scan, decides")
    }

    /// A replayed end consumes its preexisting open: a later call reusing the id saves its own start.
    @Test func aConsumedReplayLetsAReusedIDSaveAgain() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "shell", "callId": "a",
                               "args": #"{"command":"sleep 60"}"#]
        try first.event("item/started", ["item": item])
        // The process dies here: no completion, no cleanup — `first` is abandoned undriven.
        let file = first.history.file
        let second = try fixture.open()
        item["status"] = "completed"
        item["visibleOutput"] = "done"
        try second.event("item/completed", ["item": item])
        let reuse: MuseFrame = ["kind": "toolCall", "itemId": "tool-again", "tool": "shell", "callId": "a",
                                "args": #"{"command":"sleep 61"}"#]
        try second.event("item/started", ["item": reuse])
        let lines = try Data(contentsOf: file).split(separator: 10).compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? MuseFrame
        }
        let starts = lines.compactMap { ($0["content"] as? [MuseFrame])?.first }
            .filter { $0["type"] as? String == "toolCall" && $0["id"] as? String == "a" }
        #expect(starts.count == 2, "the replay saves none, the reuse saves its own")
        #expect(lines.filter { $0["role"] as? String == "toolResult" }.count == 1)
    }
}
