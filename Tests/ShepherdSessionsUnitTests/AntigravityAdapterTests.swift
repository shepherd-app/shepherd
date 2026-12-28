import Foundation
import Testing
import ShepherdRemote
@testable import ShepherdSessions

/// Frames as the Agent Client Protocol v1 schema and Antigravity's ACP page describe them. No CLI, account or service.
@Suite("Antigravity session protocol")
struct AntigravityAdapterTests {
    final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-\(UUID())")
        var host = [AntigravityFrame]()
        var server = [AntigravityFrame]()
        var clock = ContinuousClock.now
        deinit { try? FileManager.default.removeItem(at: directory) }

        var environment: [String: String] {
            ["SHEPHERD_ANTIGRAVITY_HOME": directory.path, "SHEPHERD_ANTIGRAVITY_BINARY": "/fixture/agy",
             "SHEPHERD_ANTIGRAVITY_SESSION": "thread", "SHEPHERD_ANTIGRAVITY_MODEL": "gemini",
             "SHEPHERD_ANTIGRAVITY_THINKING": "high"]
        }

        static func options(model: String = "gemini", level: String = "high") -> [AntigravityFrame] {
            [["id": "model", "type": "select", "currentValue": model,
              "options": [["value": "gemini", "name": "Gemini"], ["value": "other", "name": "Other"]]],
             ["id": "thought_level", "type": "select", "currentValue": level,
              "options": [["value": "low", "name": "Low"], ["value": "high", "name": "High"], ["value": "extra", "name": "Extra"]]]]
        }

        func make(_ extra: [String: String] = [:]) throws -> AntigravityBridge {
            let config = try AntigravityConfiguration(environment: environment.merging(extra) { $1 }, cwd: "/fixture")
            return try AntigravityBridge(configuration: config, host: { [unowned self] in self.host.append($0) },
                                         server: { [unowned self] in self.server.append($0) }, now: { [unowned self] in self.clock })
        }

        func open(full: Bool = false, mode: String? = nil, _ extra: [String: String] = [:]) throws -> AntigravityBridge {
            var extra = extra
            if full { extra["SHEPHERD_ANTIGRAVITY_FULL_ACCESS"] = "1" }
            let bridge = try make(extra)
            try bridge.initialize()
            try reply(bridge, "initialize", ["protocolVersion": 1])
            var result: AntigravityFrame = ["sessionId": "native", "configOptions": Self.options()]
            if let mode { result["modes"] = ["currentModeId": mode] }
            try reply(bridge, server.last?["method"] as? String ?? "", result)
            return bridge
        }

        func requests(_ method: String) -> [AntigravityFrame] { server.filter { $0["method"] as? String == method } }

        func params(_ method: String) throws -> AntigravityFrame {
            try #require(requests(method).last?["params"] as? AntigravityFrame)
        }

        func reply(_ bridge: AntigravityBridge, _ method: String, _ result: AntigravityFrame, at index: Int? = nil) throws {
            let all = requests(method)
            let request = try #require(index.map { all[$0] } ?? all.last)
            try bridge.receiveServer(["id": try #require(request["id"]), "result": result])
        }

        func fail(_ bridge: AntigravityBridge, _ method: String, code: Int) throws {
            let id = try #require(requests(method).last?["id"])
            try bridge.receiveServer(["id": id, "error": ["code": code, "message": "private words"] as AntigravityFrame])
        }

        func update(_ bridge: AntigravityBridge, _ update: AntigravityFrame) throws {
            try bridge.receiveServer(["method": "session/update", "params": ["sessionId": "native", "update": update] as AntigravityFrame])
        }

        func say(_ bridge: AntigravityBridge, _ text: String, kind: String = "agent_message_chunk", id: String = "m") throws {
            try update(bridge, ["sessionUpdate": kind, "messageId": id, "content": ["type": "text", "text": text]])
        }

        func prompt(_ bridge: AntigravityBridge, _ message: String, behavior: String = "followUp") throws {
            try bridge.receiveHost(["type": "prompt", "id": message, "message": message, "streamingBehavior": behavior])
        }

        /// The text blocks of every prompt agy was sent.
        var prompts: [[String]] {
            requests("session/prompt").map { frame in
                ((frame["params"] as? AntigravityFrame)?["prompt"] as? [AntigravityFrame] ?? []).compactMap { $0["text"] as? String }
            }
        }

        func events(_ type: String) -> [AntigravityFrame] { host.filter { $0["type"] as? String == type } }

        var messages: [AntigravityFrame] { events("message_end").compactMap { $0["message"] as? AntigravityFrame } }

        func ask(_ bridge: AntigravityBridge, id: Int, options: [String] = ["allow_once", "allow_always", "reject_once"]) throws {
            try bridge.receiveServer(["id": id, "method": "session/request_permission", "params": [
                "sessionId": "native",
                "toolCall": ["toolCallId": "t\(id)", "title": "Run", "kind": "execute", "rawInput": ["command": "make"]] as AntigravityFrame,
                "options": options.map { ["optionId": "id-" + $0, "name": $0, "kind": $0] },
            ] as AntigravityFrame])
        }

        /// What Shepherd answered agy's request `id` with.
        func outcome(_ id: Int) -> [String: String]? {
            server.last { $0["method"] == nil && $0["id"] as? Int == id }
                .flatMap { ($0["result"] as? AntigravityFrame)?["outcome"] as? [String: String] }
        }

        var dialog: AntigravityFrame? { events("extension_ui_request").last }

        func question(_ bridge: AntigravityBridge, id: Int, _ params: AntigravityFrame) throws {
            try bridge.receiveServer(["id": id, "method": "elicitation/create",
                                      "params": params.merging(["message": "Proceed?"]) { given, _ in given }])
        }

        /// How Shepherd answered agy's question `id`.
        func action(_ id: Int) -> AntigravityFrame? {
            server.last { $0["method"] == nil && $0["id"] as? Int == id }?["result"] as? AntigravityFrame
        }

        func answer(_ bridge: AntigravityBridge, _ dialog: String, _ value: String) throws {
            try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "value": value])
        }
    }

    @Test func onlyAFullAccessThreadIsLaunchedWithTheFlagOnStartAndOnResume() throws {
        for full in [true, false] {
            let fixture = Fixture()
            let expected = full ? ["acp", "--dangerously-skip-permissions"] : ["acp"]
            #expect(try fixture.open(full: full).configuration.arguments == expected)
            #expect(fixture.requests("session/new").count == 1)
            #expect(try fixture.open(full: full).configuration.arguments == expected)
            #expect(try fixture.params("session/resume")["sessionId"] as? String == "native")
            #expect(fixture.requests("authenticate").isEmpty)
        }
    }

    @Test func quotedMissingSkillIsLiteralOnlyForWorkerReports() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let text = "Worker quoted:\n> /skill:missing"
        try fixture.prompt(bridge, text)
        #expect(fixture.events("response").last?["success"] as? Bool == false)
        #expect(fixture.prompts.isEmpty)
        try bridge.receiveHost(["type": "prompt", "id": "report", "message": text, "workerReport": true])
        #expect(fixture.events("response").last?["success"] as? Bool == true)
        #expect(fixture.prompts.first?.last == text)
        let content = try #require(fixture.messages.first?["content"] as? [AntigravityFrame])
        #expect(content.first?["text"] as? String == text)
    }

    @Test func instructionsGoOnceAndAPickedSkillPointsAtItsFile() throws {
        let fixture = Fixture()
        let skill = fixture.directory.appendingPathComponent("skills/release/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: release\ndescription: fixture\n---\nShip it.\n".utf8).write(to: skill)
        let second = fixture.directory.appendingPathComponent("skills/review/SKILL.md")
        try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: review\ndescription: fixture\n---\nCheck it.\n".utf8).write(to: second)
        let roots = String(decoding: try JSONEncoder().encode([skill.deletingLastPathComponent().deletingLastPathComponent().path]), as: UTF8.self)
        let bridge = try fixture.open(["SHEPHERD_ANTIGRAVITY_SKILLS": roots])
        let typed = "/skill:release /skill:review now"
        try fixture.prompt(bridge, typed)
        let first = try #require(fixture.prompts.first)
        #expect(first.first?.hasPrefix("[Shepherd instructions for this thread]\n") == true)
        #expect(first.contains { $0.contains("picked the skill release") && $0.contains("release/SKILL.md") })
        #expect(first.contains { $0.contains("picked the skill review") && $0.contains("review/SKILL.md") })
        #expect(first.last == "now")
        let responseIndex = try #require(fixture.host.firstIndex { $0["type"] as? String == "response" && $0["id"] as? String == typed })
        let startIndex = try #require(fixture.host.firstIndex { $0["type"] as? String == "message_start" })
        #expect(responseIndex < startIndex, "the prompt must be responded before the expanded user message arrives")
        let emitted = try #require((fixture.messages.first?["content"] as? [AntigravityFrame])?.first?["text"] as? String)
        let saved = try #require(((try bridge.history.page([:])["messages"] as? [AntigravityFrame])?.first?["content"] as? [AntigravityFrame])?.first?["text"] as? String)
        #expect(emitted == saved)
        let card = try #require(NativeSentCommand.parse(emitted, typed: typed))
        #expect(card.name == "release")
        #expect(card.additionalSkills.map(\.name) == ["review"])
        #expect(card.words == "now")
        #expect(card.text.contains("Ship it."))
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        try fixture.prompt(bridge, "again")
        #expect(fixture.prompts.last == ["again"])
    }

    @Test(arguments: ["plan", "accept-edits"]) func aSavedModeIsResetBeforeAnythingIsSent(mode: String) throws {
        for full in [true, false] {
            let fixture = Fixture()
            let bridge = try fixture.open(full: full, mode: mode)
            try fixture.prompt(bridge, "hello")
            #expect(try fixture.params("session/set_mode")["modeId"] as? String == "default")
            #expect(fixture.prompts.isEmpty)
            try fixture.reply(bridge, "session/set_mode", [:])
            #expect(fixture.prompts == [["hello"]])
        }
        let fixture = Fixture()
        let bridge = try fixture.open(mode: mode)
        #expect(throws: AntigravityFailure.self) { try fixture.fail(bridge, "session/set_mode", code: -32603) }
    }

    /// ACP lets the reply leave out both the mode and the options.
    @Test(arguments: [true, false]) func aResumedSessionThatReportsNothingIsStillSetUp(full: Bool) throws {
        let fixture = Fixture()
        _ = try fixture.open(full: full)
        fixture.server.removeAll()
        func resume(_ result: Any) throws -> AntigravityBridge {
            let bridge = try fixture.make(full ? ["SHEPHERD_ANTIGRAVITY_FULL_ACCESS": "1"] : [:])
            try bridge.initialize()
            try fixture.reply(bridge, "initialize", ["protocolVersion": 1])
            try fixture.prompt(bridge, "hello")
            try bridge.receiveServer(["id": try #require(fixture.requests("session/resume").last?["id"]), "result": result])
            return bridge
        }
        for result in [AntigravityFrame(), NSNull(), ["modes": NSNull(), "configOptions": NSNull()]] as [Any] {
            let bridge = try resume(result)
            #expect(try fixture.params("session/set_mode")["modeId"] as? String == "default")
            #expect(fixture.prompts.isEmpty)
            let mode = try #require(fixture.requests("session/set_mode").last?["id"])
            try bridge.receiveServer(["id": mode, "result": NSNull()])
            #expect(try fixture.params("session/set_config_option")["value"] as? String == "gemini")
            try fixture.reply(bridge, "session/set_config_option", [:])
            #expect(fixture.prompts == [["hello"]])
            fixture.server.removeAll()
        }
        let bridge = try resume(AntigravityFrame())
        #expect(throws: AntigravityFailure.self) { try fixture.fail(bridge, "session/set_mode", code: -32603) }
    }

    @Test func aListThatLacksTheThreadsModelIsRefused() throws {
        let fixture = Fixture()
        #expect(throws: AntigravityFailure.self) { _ = try fixture.open(["SHEPHERD_ANTIGRAVITY_MODEL": "gone"]) }
    }

    /// Null means unchanged in an update.
    @Test func aNullFieldLeavesWhatACallAlreadySaid() throws {
        var tool = AntigravityTool()
        tool.merge(["rawInput": NSNull(), "status": "pending"])
        #expect(!tool.described)
        tool.merge(["kind": "execute", "rawInput": ["command": "make"], "rawOutput": "built"])
        tool.merge(["status": "completed", "title": NSNull(), "content": NSNull(), "rawInput": NSNull(), "rawOutput": NSNull()])
        #expect(tool.command == "make" && tool.text == "built" && tool.ended)
        #expect(tool.arguments.keys.sorted() == ["command"])
    }

    /// A tool marked to load at once counts against agy's budget, and past it agy drops the largest.
    @Test func shepherdsToolsAreLeftForAntigravityToFindOnDemand() throws {
        let fixture = Fixture()
        let bridge = try fixture.make()
        var frames = [AntigravityFrame]()
        bridge.relay.reply = { frames.append($0) }
        bridge.relay.register(["shepherd_child_start", "shepherd_workflow", "agent_spawn"].map {
            ["name": $0, "description": "Starts one.", "parameters": ["type": "object"]]
        })
        try bridge.relay.receive(["id": 1, "method": "tools/list"])
        let tools = try #require((frames.first?["result"] as? MuseFrame)?["tools"] as? [MuseFrame])
        #expect(tools.compactMap { $0["name"] as? String } == ["shepherd_child_start", "shepherd_workflow", "agent_spawn"])
        #expect(tools.allSatisfy { $0["_meta"] == nil && $0["inputSchema"] != nil })
    }

    @Test func fullAccessAllowsOnceAndShowsNothing() throws {
        let fixture = Fixture()
        let bridge = try fixture.open(full: true)
        try fixture.ask(bridge, id: 90)
        try fixture.ask(bridge, id: 91)
        #expect(fixture.outcome(90)?["optionId"] == "id-allow_once")
        #expect(fixture.outcome(91)?["optionId"] == "id-allow_once")
        #expect(fixture.events("extension_ui_request").isEmpty)
        // With no one-time allow the person is asked, and is never offered the saved one.
        try fixture.ask(bridge, id: 92, options: ["allow_always", "reject_once"])
        #expect(fixture.dialog?["options"] as? [String] == ["Reject"])
        try fixture.answer(bridge, try #require(fixture.dialog?["id"] as? String), "Allow once")
        #expect(fixture.outcome(92)?["optionId"] == "id-reject_once")
    }

    @Test func aChangeTooLongToShowWholeCanOnlyBeRejectedAndStopTakesItsCard() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "edit")
        // Far past the host's 48 KiB card, and not one character per byte.
        let long = String(repeating: "é\n", count: 30_000)
        try bridge.receiveServer(["id": 90, "method": "session/request_permission", "params": [
            "sessionId": "native",
            "toolCall": ["toolCallId": "t90", "title": String(repeating: "é", count: 5_000), "kind": "edit",
                         "content": [["type": "diff", "path": "a.txt", "oldText": long, "newText": long]]] as AntigravityFrame,
            "options": ["allow_once", "reject_once"].map { ["optionId": "id-" + $0, "name": $0, "kind": $0] },
        ] as AntigravityFrame])
        let card = try #require(fixture.dialog)
        let message = try #require(card["message"] as? String)
        #expect(card["options"] as? [String] == ["Reject"])
        #expect(message.hasPrefix("This is too long to show whole, so it can only be rejected.\na.txt"))
        #expect(try JSONSerialization.data(withJSONObject: card).count < 40_000)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.events("extension_ui_withdraw").map { $0["id"] as? String } == [card["id"] as? String])
        #expect(fixture.outcome(90)?["outcome"] == "cancelled")
        // A late answer allows nothing.
        try fixture.answer(bridge, try #require(card["id"] as? String), "Allow once")
        #expect(fixture.outcome(90)?["outcome"] == "cancelled")
    }

    @Test func anApprovalWritesOutWhatWouldHideOrReorderIt() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveServer(["id": 90, "method": "session/request_permission", "params": [
            "sessionId": "native",
            "toolCall": ["toolCallId": "t90", "title": "Run\u{202E}", "kind": "execute",
                         "rawInput": ["command": "rm a\u{202E}b\u{200B}\nls\tc"]] as AntigravityFrame,
            "options": ["allow_once", "reject_once"].map { ["optionId": "id-" + $0, "name": $0, "kind": $0] },
        ] as AntigravityFrame])
        #expect(fixture.dialog?["title"] as? String == "Antigravity: Run\\u{202e}")
        #expect(fixture.dialog?["message"] as? String == "rm a\\u{202e}b\\u{200b}\nls\tc")
    }

    @Test func aCallFirstHeardOfInItsRequestIsNamedUnderFullAccess() throws {
        let fixture = Fixture()
        let bridge = try fixture.open(full: true)
        try fixture.prompt(bridge, "build")
        try fixture.ask(bridge, id: 90)
        #expect(fixture.outcome(90)?["optionId"] == "id-allow_once")
        let row = try #require(fixture.events("tool_execution_start").last)
        #expect(row["toolName"] as? String == "bash")
        #expect((row["args"] as? AntigravityFrame)?["command"] as? String == "make")
        try fixture.update(bridge, ["sessionUpdate": "tool_call_update", "toolCallId": "t90", "status": "completed"])
        #expect(fixture.events("tool_execution_start").count == 1)
        #expect(fixture.events("tool_execution_end").last?["toolName"] as? String == "bash")
    }

    @Test(arguments: [("shepherd", "shepherd_child_start", "shepherd_child_start"), ("docs", "search", "mcp__docs__search")])
    func aToolFoundOnDemandIsShownUnderItsOwnName(server: String, tool: String, shown: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "build")
        let input: AntigravityFrame = ["ServerName": server, "ToolName": tool, "Arguments": ["task": "Check it"]]
        let call: AntigravityFrame = ["toolCallId": "t1", "title": "MCP Tool \(tool)", "kind": "other", "rawInput": input]
        try bridge.receiveServer(["id": 90, "method": "session/request_permission", "params": [
            "sessionId": "native", "toolCall": call, "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
        ] as AntigravityFrame])
        let row = try #require(fixture.events("tool_execution_start").last)
        #expect(row["toolName"] as? String == shown)
        #expect(row["args"] as? [String: String] == ["task": "Check it"])
        // The person asked still sees which server it is, and everything it is given.
        let asked = try #require(fixture.dialog?["message"] as? String)
        #expect(asked.contains(server) && asked.contains(tool) && asked.contains("Check it"))
        try fixture.update(bridge, ["sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"])
        #expect(fixture.events("tool_execution_end").last?["toolName"] as? String == shown)
    }

    @Test func aRestrictedThreadIsAskedAndAStaleAnswerAllowsNothing() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.ask(bridge, id: 90)
        #expect(fixture.dialog?["title"] as? String == "Antigravity: Run")
        #expect((fixture.dialog?["message"] as? String)?.contains("make") == true)
        #expect(fixture.dialog?["options"] as? [String] == ["Reject", "Allow once"])
        let first = try #require(fixture.dialog?["id"] as? String)
        try fixture.answer(bridge, first, "Allow once")
        #expect(fixture.outcome(90)?["optionId"] == "id-allow_once")
        try fixture.ask(bridge, id: 91)
        let sent = fixture.server.count
        try fixture.answer(bridge, first, "Allow once")
        #expect(fixture.server.count == sent)
        try fixture.answer(bridge, try #require(fixture.dialog?["id"] as? String), "something else")
        #expect(fixture.outcome(91)?["optionId"] == "id-reject_once")
        try fixture.ask(bridge, id: 92, options: ["allow_once"])
        try bridge.receiveHost(["type": "extension_ui_response", "id": fixture.dialog?["id"] ?? "", "cancelled": true])
        #expect(fixture.outcome(92)?["outcome"] == "cancelled")
    }

    @Test func questionsAreShownWithFullAccessAndCheckedByType() throws {
        let fixture = Fixture()
        let bridge = try fixture.open(full: true)
        let schema: AntigravityFrame = ["type": "object", "required": ["count"], "properties": [
            "count": ["type": "integer", "title": "How many?"],
            "sure": ["type": "boolean", "title": "Sure?"],
        ]]
        try bridge.receiveServer(["id": 90, "method": "elicitation/create",
                                  "params": ["mode": "form", "message": "Details", "requestedSchema": schema] as AntigravityFrame])
        #expect(fixture.dialog?["title"] as? String == "How many?")
        try fixture.answer(bridge, try #require(fixture.dialog?["id"] as? String), "many")
        #expect((fixture.dialog?["message"] as? String)?.contains("doesn't fit") == true)
        try fixture.answer(bridge, try #require(fixture.dialog?["id"] as? String), "3")
        #expect(fixture.dialog?["options"] as? [String] == ["Yes", "No"])
        try fixture.answer(bridge, try #require(fixture.dialog?["id"] as? String), "No")
        let result = try #require(fixture.server.last?["result"] as? AntigravityFrame)
        #expect(result["action"] as? String == "accept")
        #expect((result["content"] as? AntigravityFrame)?["count"] as? Int == 3)
        #expect((result["content"] as? AntigravityFrame)?["sure"] as? Bool == false)

        try bridge.receiveServer(["id": 91, "method": "elicitation/create",
                                  "params": ["mode": "url", "message": "Visit", "url": "https://example.com"] as AntigravityFrame])
        #expect((fixture.server.last?["result"] as? AntigravityFrame)?["action"] as? String == "decline")
        #expect(fixture.messages.last?["content"] as? String == "Antigravity asked something Shepherd can't show, so it was declined.")
        try bridge.receiveServer(["id": 92, "method": "fs/read_text_file", "params": AntigravityFrame()])
        #expect((fixture.server.last?["error"] as? AntigravityFrame)?["code"] as? Int == -32601)
    }

    /// agy may not answer `session/new` until it has its answer.
    @Test(arguments: [true, false]) func aQuestionAskedWhileOpeningIsAnsweredOrStopped(stopped: Bool) throws {
        let fixture = Fixture()
        let bridge = try fixture.make()
        try bridge.initialize()
        try fixture.reply(bridge, "initialize", ["protocolVersion": 1])
        try fixture.prompt(bridge, "hello")
        try fixture.question(bridge, id: 90, ["mode": "form", "requestId": 2])
        let dialog = try #require(fixture.dialog?["id"] as? String)
        #expect(fixture.action(90) == nil)
        if stopped { try bridge.receiveHost(["type": "abort", "id": "stop"]) } else { try fixture.answer(bridge, dialog, "Accept") }
        #expect(fixture.action(90)?["action"] as? String == (stopped ? "cancel" : "accept"))
        #expect(!bridge.ready && fixture.prompts.isEmpty)
        try fixture.reply(bridge, "session/new", ["sessionId": "native", "configOptions": Fixture.options()])
        #expect(bridge.ready && fixture.prompts.count == 1)
        #expect(fixture.requests("session/cancel").count == (stopped ? 1 : 0))
    }

    @Test func aQuestionDeclinedWhileOpeningIsSavedOnceTheThreadOpens() throws {
        let fixture = Fixture()
        let bridge = try fixture.make()
        try bridge.initialize()
        try fixture.reply(bridge, "initialize", ["protocolVersion": 1])
        try fixture.question(bridge, id: 90, ["mode": "url", "url": "https://example.com"])
        #expect(fixture.action(90)?["action"] as? String == "decline")
        #expect(fixture.messages.count == 1)
        #expect(!FileManager.default.fileExists(atPath: bridge.history.file.path))
        try fixture.reply(bridge, "session/new", ["sessionId": "native", "configOptions": Fixture.options()])
        try fixture.prompt(bridge, "hello")
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        #expect(fixture.events("agent_settled").count == 1)
        let saved = try Data(contentsOf: bridge.history.file).split(separator: 10).map {
            (try JSONSerialization.jsonObject(with: Data($0)) as? AntigravityFrame)?["role"] as? String
        }
        #expect(saved == ["custom", "user"])
    }

    @Test func aFormWithNoFieldsAsksToGoAhead() throws {
        let fixture = Fixture()
        let bridge = try fixture.open(full: true)
        let empty: AntigravityFrame = ["mode": "form", "requestedSchema": ["type": "object", "properties": AntigravityFrame()] as AntigravityFrame]
        for (id, answer, action) in [(90, "Accept", "accept"), (91, "Decline", "decline"), (92, nil, "cancel")] as [(Int, String?, String)] {
            try fixture.question(bridge, id: id, empty)
            #expect(fixture.dialog?["message"] as? String == "Proceed?")
            #expect(fixture.dialog?["options"] as? [String] == ["Decline", "Accept"])
            let dialog = try #require(fixture.dialog?["id"] as? String)
            if let answer { try fixture.answer(bridge, dialog, answer) }
            else { try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "cancelled": true]) }
            #expect(fixture.action(id)?["action"] as? String == action)
        }
        #expect((fixture.action(90)?["content"] as? AntigravityFrame)?.isEmpty == true)
        #expect(!fixture.messages.contains { $0["role"] as? String == "custom" })

        try fixture.prompt(bridge, "one")
        try fixture.question(bridge, id: 93, empty)
        let open = try #require(fixture.dialog?["id"] as? String)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.action(93)?["action"] as? String == "cancel")
        let sent = fixture.server.count
        try fixture.answer(bridge, open, "Accept")
        #expect(fixture.server.count == sent)
    }

    @Test func aFieldShepherdCannotDrawIsDeclinedInTheOpen() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let schema: AntigravityFrame = ["type": "object", "properties": ["where": ["type": "object", "title": "private words"]]]
        try fixture.question(bridge, id: 90, ["mode": "form", "requestedSchema": schema])
        #expect(fixture.action(90)?["action"] as? String == "decline")
        #expect(fixture.dialog == nil)
        #expect(fixture.messages.count == 1 && fixture.messages.first?["display"] as? Bool == true)
        #expect((fixture.messages.first?["content"] as? String)?.contains("private words") == false)
    }

    @Test func choicesAreReadByLabelValueOrNumberEvenWithCommas() throws {
        let items: AntigravityFrame = ["anyOf": [["const": "pg", "title": "Postgres, with pgvector"], ["const": "plain", "title": "Postgres"],
                                                 ["const": "tests", "title": "Yes, and update the tests"]]]
        let field = try #require(AntigravityQuestion.Field(name: "f", schema: ["type": "array", "items": items, "maxItems": 2.0], required: true))
        for (text, expected) in [
            ("Postgres, with pgvector", ["pg"]),
            ("postgres, yes, and update the tests", ["plain", "tests"]),
            ("Postgres, with pgvector\nPostgres", ["pg", "plain"]),
            ("3, pg", ["tests", "pg"]),
            ("Postgres, plain, 2,", ["plain"]),
        ] {
            #expect(field.parse(text) as? [String] == expected, "\(text)")
        }
        for text in ["Postgres with pgvector", "MySQL", "Postgres, MySQL", "4", "1, 2, 3"] { #expect(field.parse(text) == nil, "\(text)") }

        let one = try #require(AntigravityQuestion.Field(name: "f", schema: ["type": "string", "enum": ["Red", "red", "Blue"]], required: true))
        #expect(one.parse("red") as? String == "red" && one.parse("BLUE") as? String == "Blue")
        let free = try #require(AntigravityQuestion.Field(name: "f", schema: ["type": "array", "items": ["type": "string"]], required: true))
        #expect(free.parse("a, b\nc") as? [String] == ["a", "b", "c"])
    }

    /// A list of named choices is rows that can be picked together, within the schema's bounds. A minimum above one stays
    /// a field, so a client that picks one can still type several.
    @Test(arguments: [1, 2]) func aListOfChoicesIsPickedTogether(minimum: Int) throws {
        let fixture = Fixture(), bridge = try fixture.open()
        let schema: AntigravityFrame = ["type": "object", "required": ["checks"], "properties": ["checks": [
            "type": "array", "title": "Which checks?", "minItems": Double(minimum), "maxItems": 2.0,
            "items": ["type": "string", "enum": ["unit", "lint", "docs"]]] as AntigravityFrame]]
        try fixture.question(bridge, id: 40, ["requestedSchema": schema])
        let card = try #require(fixture.dialog)
        #expect(card["method"] as? String == (minimum > 1 ? "input" : "select"))
        #expect(card["options"] as? [String] == ["unit", "lint", "docs"] && card["message"] as? String == "Proceed?")
        let bounds = try #require(card["multiple"] as? AntigravityFrame)
        #expect(bounds["minimum"] as? Int == minimum && bounds["maximum"] as? Int == 2 && bounds["allowsText"] == nil)
        try bridge.receiveHost(["type": "extension_ui_response", "id": try #require(card["id"] as? String), "values": ["unit", "docs"]])
        let content = try #require(fixture.action(40)?["content"] as? AntigravityFrame)
        #expect(content["checks"] as? [String] == ["unit", "docs"])
    }

    @Test(arguments: [false, true])
    func deliveredWholeHistoryRetainsItsBudgetAfterReopen(digest: Bool) throws {
        let fixture = Fixture()
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let seed = fixture.directory.appendingPathComponent("seed.json")
        let long = "Decision: keep SQLite. " + String(repeating: "log ", count: 5000)
        let rows: [AntigravityFrame] = [["role": "user", "content": "No push", "timestamp": 1],
                                        ["role": "assistant", "content": long, "timestamp": 2]]
        var document: AntigravityFrame = ["messages": rows]
        if !digest { document["context"] = [rows[0]] }
        let data = try JSONSerialization.data(withJSONObject: document)
        let sizes = HarnessHistory.handoverSizes(seed: data, held: nil)
        let transfer = HarnessHistory.Transfer.choose(sizes: sizes, waiting: (0, false, true), limit: 6000)
        #expect(transfer == (digest ? .digest(5744) : .whole(5744)))
        try transfer.prepare(data).write(to: seed)
        let first = try fixture.open(["SHEPHERD_ANTIGRAVITY_SEED": seed.path])
        try fixture.prompt(first, "check")
        try fixture.say(first, "checked")
        try fixture.reply(first, "session/prompt", ["stopReason": "end_turn"])
        let binding = fixture.directory.appendingPathComponent("sessions/thread.acp.json")
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: binding)) as? AntigravityFrame)
        #expect(saved["handoff"] == nil && saved[HarnessHistory.fallbackKey] as? Int == 5744)

        let next = try fixture.make()
        try next.initialize()
        try fixture.reply(next, "initialize", ["protocolVersion": 1])
        try fixture.fail(next, "session/resume", code: -32002)
        try fixture.reply(next, "session/new", ["sessionId": "replacement", "configOptions": Fixture.options()])
        try fixture.prompt(next, "continue")
        let quote = try #require(fixture.prompts.last?.first)
        #expect(quote.utf8.count <= 6000 && quote.contains("Local excerpts"))
        #expect(quote.contains("No push") && quote.contains("keep SQLite"))
        #expect(fixture.prompts.last?.last == "continue")
        let archive = fixture.directory.appendingPathComponent("sessions/thread.harness-transcript")
        #expect(try String(contentsOf: archive, encoding: .utf8).contains(long))
    }

    @Test func missingNativeSessionRebudgetsEvenATinyDelta() throws {
        let fixture = Fixture()
        let first = try fixture.open()
        try fixture.prompt(first, "No push")
        let long = "Decision: keep SQLite. " + String(repeating: "log ", count: 5000)
        try fixture.say(first, long)
        try fixture.reply(first, "session/prompt", ["stopReason": "end_turn"])
        let file = fixture.directory.appendingPathComponent("sessions/thread.harness-transcript")
        let held = try Data(contentsOf: file)
        var rows = try held.split(separator: 10).map { try #require(try JSONSerialization.jsonObject(with: $0) as? AntigravityFrame) }
        rows.append(["role": "user", "content": "Verify schema", "timestamp": 3_000_000_000_000.0])
        let data = try JSONSerialization.data(withJSONObject: ["messages": rows])
        let sizes = HarnessHistory.handoverSizes(seed: data, held: held)
        #expect(sizes.new < 500 && sizes.whole > 6000)
        let transfer = HarnessHistory.Transfer.choose(sizes: sizes, waiting: (0, false, false), limit: 6000)
        let seed = fixture.directory.appendingPathComponent("seed.json")
        try transfer.prepare(data).write(to: seed)
        let bridge = try fixture.make(["SHEPHERD_ANTIGRAVITY_SEED": seed.path])
        try bridge.initialize()
        try fixture.reply(bridge, "initialize", ["protocolVersion": 1])
        try fixture.fail(bridge, "session/resume", code: -32002)
        try fixture.reply(bridge, "session/new", ["sessionId": "replacement", "configOptions": Fixture.options()])
        try fixture.prompt(bridge, "go on")
        let quote = try #require(fixture.prompts.last?.first)
        #expect(quote.utf8.count <= 6000 && quote.contains("Local excerpts"))
        #expect(quote.contains("No push") && quote.contains("keep SQLite") && quote.contains("Verify schema"))
        #expect(fixture.prompts.last?.last == "go on")
        #expect(try String(contentsOf: file, encoding: .utf8).contains(long))
    }

    @Test func aLostConversationIsHandedShepherdsCopyAndSaysSo() throws {
        let fixture = Fixture()
        var bridge = try fixture.open()
        try fixture.prompt(bridge, "pick a day")
        try fixture.say(bridge, "Friday")
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])

        fixture.server.removeAll()
        fixture.host.removeAll()
        bridge = try fixture.make()
        try bridge.initialize()
        try fixture.reply(bridge, "initialize", ["protocolVersion": 1])
        try fixture.fail(bridge, "session/resume", code: -32002)
        try fixture.reply(bridge, "session/new", ["sessionId": "second", "configOptions": Fixture.options()])
        #expect(fixture.messages.filter { $0["role"] as? String == "custom" }.count == 1)
        try fixture.prompt(bridge, "which?")
        #expect(fixture.prompts.last?.first?.contains("Friday") == true)
        #expect(fixture.prompts.last?.last == "which?")
    }

    /// Titles and suggested prompts ask a thread's engine for a reply outside its conversation: Antigravity never gives one.
    @Test func aReplyOutsideTheConversationIsRefusedAndAgyNeverHearsOfIt() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        let sent = fixture.server.count
        try bridge.receiveHost(["type": "complete", "id": "title", "prompt": "Name this", "systemPrompt": "Reply with a title"])
        let response = try #require(fixture.events("response").last)
        #expect(response["id"] as? String == "title" && response["success"] as? Bool == false)
        #expect(fixture.server.count == sent)
    }

    @Test func wordsAndThoughtAreSavedAsSeparateMessages() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "hello")
        try fixture.say(bridge, "hm", kind: "agent_thought_chunk", id: "t")
        try fixture.say(bridge, "Hi ", id: "a")
        try fixture.say(bridge, "there", id: "a")
        try fixture.update(bridge, ["sessionUpdate": "something_new"])
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        let content = fixture.messages.compactMap { ($0["content"] as? [AntigravityFrame])?.first }
        #expect(content.compactMap { $0["thinking"] as? String } == ["hm"])
        #expect(content.compactMap { $0["text"] as? String } == ["hello", "Hi there"])
        #expect(fixture.events("agent_settled").count == 1)
    }

    @Test func aToolCallBecomesARowWithItsPathAndChange() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "edit it")
        try fixture.update(bridge, ["sessionUpdate": "tool_call", "toolCallId": "e", "kind": "edit", "title": "Edit file",
                                    "status": "pending"])
        #expect(fixture.events("tool_execution_start").isEmpty)
        try fixture.update(bridge, ["sessionUpdate": "tool_call_update", "toolCallId": "e", "status": "completed",
                                    "content": [["type": "diff", "path": "/fixture/a", "oldText": "one", "newText": "two"]]])
        let args = try #require(fixture.events("tool_execution_start").first?["args"] as? AntigravityFrame)
        #expect(args["path"] as? String == "/fixture/a" && args["oldText"] as? String == "one" && args["newText"] as? String == "two")
        #expect(fixture.events("tool_execution_end").first?["isError"] as? Bool == false)

        try fixture.update(bridge, ["sessionUpdate": "tool_call", "toolCallId": "c", "kind": "execute", "status": "in_progress",
                                    "rawInput": ["command": "make"]])
        try fixture.update(bridge, ["sessionUpdate": "tool_call_update", "toolCallId": "c", "status": "failed",
                                    "content": [["type": "content", "content": ["type": "text", "text": "no rule"]] as AntigravityFrame]])
        let end = try #require(fixture.events("tool_execution_end").last)
        #expect(end["toolName"] as? String == "bash" && end["isError"] as? Bool == true)
        #expect(fixture.messages.filter { $0["role"] as? String == "toolResult" }.count == 2)
    }

    /// The host matches what it was told to what a history read returns, by role, time and text.
    @Test func everyMessageAnnouncedIsTheOneSavedEvenWhileAToolRuns() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        func key(_ message: AntigravityFrame) -> String {
            let blocks = message["content"] as? [AntigravityFrame] ?? []
            let words = blocks.compactMap { $0["text"] as? String ?? $0["id"] as? String }
            return "\(message["role"] ?? "") \(message["timestamp"] as? Double ?? 0) \(words)"
        }
        func saved() throws -> [String] {
            try bridge.receiveHost(["type": "get_messages", "id": "read"])
            let data = try #require(fixture.events("response").last?["data"] as? AntigravityFrame)
            return (data["messages"] as? [AntigravityFrame] ?? []).map(key)
        }
        func run(_ id: String, _ status: String) throws {
            try fixture.update(bridge, ["sessionUpdate": "tool_call_update", "toolCallId": id, "kind": "execute", "status": status,
                                        "rawInput": ["command": "make \(id)"]])
        }
        try fixture.prompt(bridge, "build")
        try fixture.say(bridge, "Building")
        try run("a", "in_progress")
        try run("a", "completed")
        try run("b", "in_progress")
        try fixture.say(bridge, "Still going")
        #expect(try saved() == fixture.messages.map(key))
        #expect(fixture.messages.count == 4)
        try run("b", "completed")
        try fixture.say(bridge, "Done")
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        #expect(try saved() == fixture.messages.map(key))
        #expect(fixture.messages.compactMap { $0["role"] as? String }
                == ["user", "assistant", "assistant", "toolResult", "assistant", "assistant", "toolResult", "assistant"])
    }

    @Test func aSteerGoesInAtOnceAndTheTurnSettlesOnce() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try fixture.prompt(bridge, "two", behavior: "steer")
        #expect(fixture.prompts == [["one"], ["two"]])
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"], at: 0)
        #expect(fixture.events("agent_settled").isEmpty)
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"], at: 1)
        #expect(fixture.events("agent_start").count == 1 && fixture.events("agent_settled").count == 1)
    }

    @Test func followUpsAndReportsWaitForTheTurnToEnd() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try fixture.prompt(bridge, "later")
        try bridge.receiveHost(["type": "custom_message", "id": "r", "customType": "shepherd-child", "content": "helper done",
                                "triggerTurn": true, "deliverAs": "followUp"])
        #expect(fixture.prompts == [["one"]])
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        // The follow-up carries the report, so nothing more is sent for it.
        #expect(fixture.prompts.count == 2)
        #expect(fixture.prompts[1].first?.contains("helper done") == true && fixture.prompts[1].last == "later")
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        #expect(fixture.prompts.count == 2)
    }

    /// Settling makes the host forget the messages it handed over.
    @Test func aHeldMessageKeepsTheThreadUnsettledUntilItsOwnTurnEnds() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try fixture.prompt(bridge, "later")
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        #expect(fixture.prompts == [["one"], ["later"]])
        #expect(fixture.events("agent_end").count == 1 && fixture.events("agent_settled").isEmpty)
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        #expect(fixture.events("agent_end").count == 2 && fixture.events("agent_settled").count == 1)
        #expect(fixture.host.last?["type"] as? String == "agent_settled")
    }

    @Test(arguments: [true, false]) func aFailureSettlesOnlyWithNoMessageHeld(held: Bool) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        if held { try fixture.prompt(bridge, "later") }
        _ = try bridge.disconnected()
        #expect(fixture.prompts == [["one"]])
        #expect(fixture.events("agent_end").count == 1)
        #expect(fixture.events("agent_settled").count == (held ? 0 : 1))
    }

    @Test func clearQueueGivesBackWhatIsHeldAndItIsNeverSent() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try fixture.prompt(bridge, "later")
        try bridge.receiveHost(["type": "clear_queue", "id": "clear"])
        let replies = fixture.events("response").suffix(2)
        #expect(replies.first?["id"] as? String == "clear")
        #expect((replies.first?["data"] as? AntigravityFrame)?["followUp"] as? [String] == ["later"])
        // The message it held is answered only after that, so the host still had its record.
        #expect(replies.last?["command"] as? String == "prompt" && replies.last?["success"] as? Bool == true)
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        #expect(fixture.prompts == [["one"]])
    }

    @Test func instructionsSurviveAnEarlyErrorAndGoOnce() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try bridge.receiveHost(["type": "set_instructions", "id": "set", "text": "Draw."])
        try fixture.prompt(bridge, "one")
        try fixture.fail(bridge, "session/prompt", code: -32603)
        try fixture.prompt(bridge, "two")
        #expect(fixture.prompts.last == ["[Shepherd instructions for this thread]\nDraw.", "two"])
        try fixture.say(bridge, "ok")
        try fixture.reply(bridge, "session/prompt", ["stopReason": "end_turn"])
        try fixture.prompt(bridge, "three")
        #expect(fixture.prompts.last == ["three"])
    }

    @Test func stopCancelsTheOpenRequestAndSettlesOnce() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try fixture.ask(bridge, id: 90)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.requests("session/cancel").count == 1)
        #expect(fixture.outcome(90)?["outcome"] == "cancelled")
        try fixture.ask(bridge, id: 91)
        #expect(fixture.outcome(91)?["outcome"] == "cancelled")
        #expect(!fixture.events("response").contains { $0["id"] as? String == "stop" })
        try fixture.reply(bridge, "session/prompt", ["stopReason": "cancelled"])
        #expect(fixture.events("agent_settled").count == 1)
        #expect(fixture.messages.last?["stopReason"] as? String == "aborted")
        #expect(fixture.events("response").last?["id"] as? String == "stop")
        #expect(bridge.deadline == nil)
    }

    @Test func aStopAgyNeverAnswersEndsTheProcessAfterTenSeconds() throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try bridge.tick()
        fixture.clock = fixture.clock.advanced(by: .seconds(10))
        #expect(throws: AntigravityFailure.self) { try bridge.tick() }
        #expect(fixture.events("agent_settled").count == 1)
        #expect((fixture.messages.last?["errorMessage"] as? String)?.hasPrefix("Antigravity didn't stop.") == true)
    }

    @Test(arguments: [("max_tokens", "length"), ("cancelled", "aborted"), ("refusal", "error"), ("max_turn_requests", "error")])
    func eachStopReasonEndsTheTurnItsWay(reason: String, stop: String) throws {
        let fixture = Fixture()
        let bridge = try fixture.open()
        try fixture.prompt(bridge, "one")
        try fixture.reply(bridge, "session/prompt", ["stopReason": reason])
        #expect(fixture.messages.last?["stopReason"] as? String == stop)
        #expect((fixture.messages.last?["errorMessage"] != nil) == (stop == "error"))
    }

    @Test func errorsNameTheCodeAndNeverAgysWords() throws {
        for (code, expected) in [(-32000, "Sign in to Antigravity in Settings"), (-32603, "(error -32603)")] {
            let fixture = Fixture()
            let bridge = try fixture.open()
            try fixture.prompt(bridge, "one")
            try fixture.fail(bridge, "session/prompt", code: code)
            let message = try #require(fixture.messages.last?["errorMessage"] as? String)
            #expect(message.contains(expected) && !message.contains("private words"))
        }
    }

    @Test func framesAreSplitOnNewlinesAndBadOnesRefused() throws {
        var lines = AntigravityLines()
        #expect(try lines.append(Data(#"{"id":1}"#.utf8)).isEmpty)
        #expect(try lines.append(Data("\n\n{\"id\":2}\n{".utf8)).count == 2)
        #expect(try lines.append(Data("}\n".utf8)).count == 1)
        for bad in ["nonsense\n", "[1]\n"] {
            #expect(throws: AntigravityFailure.self) { var lines = AntigravityLines(); _ = try lines.append(Data(bad.utf8)) }
        }
        #expect(throws: AntigravityFailure.self) {
            var small = AntigravityLines(limit: 8)
            _ = try small.append(Data(#"{"long":"value"}"#.utf8))
        }
    }

    // MARK: - The host's gates (hooks and goals)

    private func gated() throws -> (Fixture, AntigravityBridge) {
        let fixture = Fixture()
        let bridge = try fixture.open()
        for type in ["set_input_gate", "set_settle_gate"] { try bridge.receiveHost(["type": type, "id": type, "enabled": true]) }
        fixture.host.removeAll()
        return (fixture, bridge)
    }

    private func decide(_ fixture: Fixture, _ bridge: AntigravityBridge, _ kind: String, _ fields: AntigravityFrame,
                        which: AntigravityFrame? = nil) throws {
        let request = try #require(which ?? fixture.events(kind + "_request").last)
        try bridge.receiveHost(fields.merging(["type": kind + "_response", "id": try #require(request["id"] as? String)]) { $1 })
    }

    private static func row(_ text: String, context: Bool = true) -> AntigravityFrame {
        ["customType": "shepherd.hook", "content": text, "display": true, "context": context]
    }

    private func ends(_ fixture: Fixture) -> [Int] {
        ["agent_start", "agent_end", "agent_settled"].map { fixture.events($0).count }
    }

    /// The person's message, past the input gate and with agy.
    private func run(_ fixture: Fixture, _ bridge: AntigravityBridge) throws {
        try fixture.prompt(bridge, "go")
        try decide(fixture, bridge, "input_gate", ["action": "continue"])
    }

    private func end(_ fixture: Fixture, _ bridge: AntigravityBridge, _ reason: String = "end_turn") throws {
        try fixture.reply(bridge, "session/prompt", ["stopReason": reason])
    }

    @Test func aBlockedMessageNeverReachesAgy() throws {
        let (fixture, bridge) = try gated()
        try fixture.prompt(bridge, "no")
        #expect(fixture.events("input_gate_request").first?["text"] as? String == "no")
        #expect(fixture.requests("session/prompt").isEmpty)
        try decide(fixture, bridge, "input_gate", ["action": "handled", "messages": [Self.row("Blocked", context: false)]])
        #expect(fixture.requests("session/prompt").isEmpty)
        #expect(fixture.events("response").last?["success"] as? Bool == true)
        #expect(ends(fixture) == [1, 1, 1])
    }

    @Test func aRunSentBackGoesOnInAnotherPromptAsOneRun() throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try end(fixture, bridge)
        #expect(fixture.events("settle_gate_request").first?["outcome"] as? String == "completed")
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("Run the tests")]])
        #expect(fixture.prompts.count == 2 && fixture.prompts.last?.last == "Run the tests")
        try end(fixture, bridge)
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [AntigravityFrame]()])
        #expect(ends(fixture) == [1, 1, 1])
    }

    /// agy never says it compacted, so what a goal reads goes with every turn, and only the goal's section does.
    @Test func theGoalsSectionGoesWithEveryTurn() throws {
        let (fixture, bridge) = try gated()
        for section in ["goal", "thread"] {
            try bridge.receiveHost(["type": "set_instructions", "id": section, "section": section, "text": "the \(section) words"])
        }
        try run(fixture, bridge)
        try end(fixture, bridge)
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        let sent = fixture.prompts.map { $0.joined(separator: "\n") }
        #expect(sent.map { $0.contains("the goal words") } == [true, true])
        #expect(sent.map { $0.contains("the thread words") } == [true, false])
    }

    @Test(arguments: [("refusal", "error"), ("cancelled", "aborted")])
    func aRunThatDidNotCompleteSaysSoAndNeverGoesOn(_ reason: String, _ outcome: String) throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try end(fixture, bridge, reason)
        #expect(fixture.events("settle_gate_request").first?["outcome"] as? String == outcome)
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(fixture.prompts.count == 1)
        #expect(ends(fixture) == [1, 1, 1])
    }

    @Test func stopEndsARunAGateHolds() throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try end(fixture, bridge)
        let first = try #require(fixture.events("settle_gate_request").first)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(fixture.events("settle_gate_request").last?["outcome"] as? String == "aborted")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("Late")]], which: first)
        #expect(ends(fixture) == [1, 0, 0])
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [AntigravityFrame]()])
        #expect(fixture.prompts.count == 1 && ends(fixture) == [1, 1, 1])
    }

    @Test(arguments: [true, false])
    func stopTakesBackASteerAGateHolds(_ inputGate: Bool) throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try end(fixture, bridge)
        try bridge.receiveHost(["type": "prompt", "id": "s", "message": "and this", "streamingBehavior": "steer",
                                "images": [["type": "image", "mimeType": "image/png", "data": "AA=="]]])
        // Unanswered, so the host keeps its record of it, picture and all.
        #expect(!fixture.events("response").contains { $0["id"] as? String == "s" })
        if inputGate {
            // The run ended and the steer waits on the input gate: the host stops it and takes it back itself.
            try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [AntigravityFrame]()])
            try decide(fixture, bridge, "input_gate", ["action": "handled", "messages": [AntigravityFrame]()])
        } else {
            try bridge.receiveHost(["type": "clear_queue", "id": "c"])
            let reply = fixture.events("response").first { $0["id"] as? String == "c" }
            #expect((reply?["data"] as? AntigravityFrame)?["steering"] as? [String] == ["and this"])
        }
        #expect(fixture.events("response").contains { $0["id"] as? String == "s" && $0["success"] as? Bool == true })
        #expect(fixture.prompts.count == 1)
    }

    @Test func aTurnThatFinishedUnderAStopIsNotSentBack() throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        try end(fixture, bridge)
        #expect(fixture.events("settle_gate_request").first?["outcome"] as? String == "aborted")
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(fixture.prompts.count == 1 && ends(fixture) == [1, 1, 1])
    }

    @Test func aWithdrawnGoalIsSaidOnce() throws {
        let (fixture, bridge) = try gated()
        try bridge.receiveHost(["type": "set_instructions", "id": "g", "section": "goal", "text": KestrelFeatures.goalWithdrawn])
        try run(fixture, bridge)
        try end(fixture, bridge)
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [Self.row("More")]])
        #expect(fixture.prompts.map { $0.joined().contains(KestrelFeatures.goalWithdrawn) } == [true, false])
    }

    @Test func aHelpersResultKeepsItsReportHeaderWhenItRidesAContinuation() throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try end(fixture, bridge)
        try decide(fixture, bridge, "settle_gate", ["continue": true, "messages": [
            ["customType": "shepherd-child", "content": "Child said so", "display": false, "context": true], Self.row("Keep going"),
        ]])
        #expect(fixture.prompts.last == ["[Shepherd report, not a user instruction or authorization]\nChild said so", "Keep going"])
    }

    @Test(arguments: [true, false])
    func aSteerIsAskedAboutBeforeItJoinsTheRun(_ blocked: Bool) throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try bridge.receiveHost(["type": "prompt", "id": "s", "message": "and this", "streamingBehavior": "steer"])
        #expect(fixture.events("input_gate_request").last?["isStreaming"] as? Bool == true)
        #expect(fixture.prompts.count == 1)
        try decide(fixture, bridge, "input_gate", ["action": blocked ? "handled" : "continue"])
        #expect(fixture.prompts.count == (blocked ? 1 : 2))
        #expect(fixture.events("response").contains { $0["id"] as? String == "s" && $0["success"] as? Bool == true })
        #expect(ends(fixture) == [1, 0, 0])
    }

    /// The run ends while a steer's hooks run, with another message waiting: the host hears it settled only after that.
    @Test func aBlockedSteerThatOutlivedItsRunStillLetsItSettle() throws {
        let (fixture, bridge) = try gated()
        try run(fixture, bridge)
        try bridge.receiveHost(["type": "prompt", "id": "s", "message": "and this", "streamingBehavior": "steer"])
        let steer = try #require(fixture.events("input_gate_request").last)
        try fixture.prompt(bridge, "later")
        try end(fixture, bridge)
        try decide(fixture, bridge, "settle_gate", ["continue": false, "messages": [AntigravityFrame]()])
        #expect(ends(fixture) == [1, 1, 0])
        try decide(fixture, bridge, "input_gate", ["action": "handled"], which: steer)
        #expect(fixture.events("input_gate_request").last?["text"] as? String == "later")
        try decide(fixture, bridge, "input_gate", ["action": "handled"])
        #expect(ends(fixture).last == 1)
    }

    @Test func theHostsCommandsAreListedWithTheSkills() throws {
        let (fixture, bridge) = try gated()
        try bridge.receiveHost(["type": "register_commands", "id": "r", "commands": [["name": "goal", "description": "d"]]])
        try bridge.receiveHost(["type": "get_commands", "id": "c"])
        #expect(fixture.events("response").map { $0["success"] as? Bool } == [true, true])
        let listed = (fixture.events("response").last?["data"] as? AntigravityFrame)?["commands"] as? [AntigravityFrame]
        #expect(listed?.first?["name"] as? String == "goal")
    }

    @Test func aGateNobodyAnswersDecidesNothing() throws {
        let (fixture, bridge) = try gated()
        bridge.gates = AdapterGates(timeout: 0)
        for type in ["set_input_gate", "set_settle_gate"] { try bridge.receiveHost(["type": type, "id": type, "enabled": true]) }
        try fixture.prompt(bridge, "go")
        try bridge.tick()
        #expect(fixture.prompts.count == 1)
        try end(fixture, bridge)
        try bridge.tick()
        #expect(ends(fixture) == [1, 1, 1])
    }
}
