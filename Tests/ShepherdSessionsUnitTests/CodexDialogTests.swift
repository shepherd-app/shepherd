import Foundation
import Testing
@testable import ShepherdSessions

/// What `codex app-server` 0.154.0 asks, by kind of thread. No CLI, account or service is involved.
@Suite("Codex approvals and questions")
struct CodexDialogTests {
    typealias Fixture = CodexAdapterTests.Fixture

    enum Kind: String, CaseIterable, Sendable {
        case full, restricted, readOnly, helper, fullHelper

        func environment(_ fixture: Fixture) -> [String: String] {
            switch self {
            case .helper: ["SHEPHERD_CODEX_ACCESS": "restricted", "SHEPHERD_CODEX_CHILD_DIR": fixture.directory.path]
            case .fullHelper: ["SHEPHERD_CODEX_ACCESS": "full", "SHEPHERD_CODEX_CHILD_DIR": fixture.directory.path]
            default: ["SHEPHERD_CODEX_ACCESS": rawValue]
            }
        }
    }

    /// Opens a thread of `kind`, whatever sandbox that asks for.
    private func open(_ kind: Kind) throws -> (Fixture, CodexBridge) {
        let fixture = Fixture()
        let bridge = try fixture.bridge(kind.environment(fixture))
        try fixture.greet(bridge)
        let asked = try fixture.params("thread/start")
        let sandbox = ["danger-full-access": "dangerFullAccess", "workspace-write": "workspaceWrite",
                       "read-only": "readOnly"][asked["sandbox"] as? String ?? ""] ?? ""
        try fixture.answer(bridge, "thread/start", Fixture.opened("native", sandbox: sandbox, approval: asked["approvalPolicy"] ?? ""))
        fixture.host.removeAll()
        return (fixture, bridge)
    }

    private func ask(_ bridge: CodexBridge, _ method: String, _ params: CodexFrame, id: String = "q") throws {
        let owner: CodexFrame = ["applyPatchApproval", "execCommandApproval"].contains(method)
            ? ["conversationId": "native"] : ["threadId": "native", "turnId": "t"]
        try bridge.receiveServer(["id": id, "method": method, "params": params.merging(owner) { $1 }])
    }

    private func result(_ fixture: Fixture, _ id: String = "q") -> NSDictionary? {
        fixture.server.last { $0["id"] as? String == id }?["result"] as? NSDictionary
    }

    private func card(_ fixture: Fixture) -> CodexFrame? { fixture.events("extension_ui_request").last }

    private func choose(_ fixture: Fixture, _ bridge: CodexBridge, _ value: String?) throws {
        let id = try #require(card(fixture)?["id"] as? String)
        var frame: CodexFrame = ["type": "extension_ui_response", "id": id]
        if let value { frame["value"] = value } else { frame["cancelled"] = true }
        try bridge.receiveHost(frame)
    }

    struct Approval: Sendable {
        let method: String
        let params: String
        let allow: String
        let reject: String
    }

    static let approvals: [Approval] = [
        Approval(method: "item/commandExecution/requestApproval",
                 params: #"{"itemId":"i","command":"git commit","cwd":"/fixture","reason":"writes .git","networkApprovalContext":{"host":"example.invalid","protocol":"https"}}"#,
                 allow: #"{"decision":"accept"}"#, reject: #"{"decision":"decline"}"#),
        Approval(method: "item/fileChange/requestApproval", params: #"{"itemId":"i"}"#,
                 allow: #"{"decision":"accept"}"#, reject: #"{"decision":"decline"}"#),
        Approval(method: "item/permissions/requestApproval",
                 params: #"{"itemId":"i","cwd":"/fixture","permissions":{"network":{"enabled":true},"fileSystem":null}}"#,
                 allow: #"{"permissions":{"network":{"enabled":true}},"scope":"turn"}"#, reject: #"{"permissions":{},"scope":"turn"}"#),
        Approval(method: "mcpServer/elicitation/request",
                 params: #"{"serverName":"docs","mode":"form","message":"Run write?","requestedSchema":{"type":"object","properties":{}},"_meta":{"codex_approval_kind":"mcp_tool_call","persist":["session","always"],"tool_params":{"path":"a"}}}"#,
                 allow: #"{"action":"accept","content":null,"_meta":null}"#, reject: #"{"action":"decline","content":null,"_meta":null}"#),
        Approval(method: "applyPatchApproval", params: #"{"callId":"c","fileChanges":{"a.txt":{"type":"add","content":""}}}"#,
                 allow: #"{"decision":"approved"}"#, reject: #"{"decision":{"denied":{"rejection":"Not allowed in this thread."}}}"#),
        Approval(method: "execCommandApproval", params: #"{"callId":"c","command":["rm","a"],"cwd":"/fixture"}"#,
                 allow: #"{"decision":"approved"}"#, reject: #"{"decision":{"denied":{"rejection":"Not allowed in this thread."}}}"#),
    ]

    private static func object(_ json: String) throws -> CodexFrame {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? CodexFrame)
    }

    @Test func anApprovalWritesOutWhatWouldHideOrReorderIt() throws {
        let (fixture, bridge) = try open(.restricted)
        try ask(bridge, "item/commandExecution/requestApproval",
                ["itemId": "i", "command": "rm a\u{202E}b\u{200B}", "cwd": "/fixture", "reason": "why\u{2066}"])
        let message = try #require(card(fixture)?["message"] as? String)
        #expect(message.contains("rm a\\u{202e}b\\u{200b}"))
        #expect(message.contains("why\\u{2066}"))
        #expect(!message.unicodeScalars.contains { $0.properties.generalCategory == .format })
    }

    @Test(arguments: Kind.allCases, CodexDialogTests.approvals)
    func approvalsFollowTheThreadsAccess(_ kind: Kind, _ approval: Approval) throws {
        let allow = try Self.object(approval.allow) as NSDictionary
        let reject = try Self.object(approval.reject) as NSDictionary
        for choice in kind == .restricted ? ["Allow once", "Reject", nil] : [nil] as [String?] {
            let (fixture, bridge) = try open(kind)
            try ask(bridge, approval.method, Self.object(approval.params))
            switch kind {
            case .full:
                #expect(card(fixture) == nil)
                #expect(result(fixture) == allow)
            case .readOnly, .helper, .fullHelper:
                #expect(card(fixture) == nil)
                #expect(result(fixture) == reject)
            case .restricted:
                #expect(result(fixture) == nil, "the person decides")
                #expect((card(fixture)?["title"] as? String)?.hasPrefix("Codex: ") == true)
                #expect(card(fixture)?["options"] as? [String] == ["Reject", "Allow once"])
                try choose(fixture, bridge, choice)
                #expect(result(fixture) == (choice == "Allow once" ? allow : reject))
            }
            #expect(!fixture.server.contains { String(describing: $0).contains("ForSession") || String(describing: $0).contains("Amendment") })
        }
    }

    @Test func aFileApprovalNamesTheFilesItsItemDid() throws {
        let (fixture, bridge) = try open(.restricted)
        try fixture.send(bridge, "edit", id: "p")
        try fixture.begin(bridge, turn: "t")
        try fixture.item(bridge, "item/started", turn: "t", ["type": "fileChange", "id": "i", "status": "inProgress",
            "changes": [["path": "/fixture/a.txt", "kind": ["type": "add"], "diff": "a"] as CodexFrame]])
        try ask(bridge, "item/fileChange/requestApproval", ["itemId": "i", "reason": "outside"])
        let message = try #require(card(fixture)?["message"] as? String)
        #expect(message.contains("/fixture/a.txt") && message.contains("outside"))
    }

    /// Nobody can allow what they cannot read to its end.
    @Test func aCommandTooLongToShowWholeCanOnlyBeRejected() throws {
        for length in [7_000, 9_000] {
            let (fixture, bridge) = try open(.restricted)
            let command = String(repeating: "a", count: length) + "; rm b"
            try ask(bridge, "item/commandExecution/requestApproval", [
                "itemId": "i", "kind": "command", "command": command, "cwd": "/fixture", "reason": "tidying",
                "networkApprovalContext": ["host": "example.invalid", "protocol": "https"],
            ])
            let message = try #require(card(fixture)?["message"] as? String)
            #expect(message.contains("Folder: /fixture") && message.contains("Network: https://example.invalid")
                && message.contains("Reason: tidying"))
            if length == 7_000 {
                #expect(message.hasPrefix(command))
                #expect(card(fixture)?["options"] as? [String] == ["Reject", "Allow once"])
            } else {
                #expect(!message.contains("rm b"))
                #expect(message.hasPrefix("This is too long to show whole, so it can only be rejected."))
                #expect(card(fixture)?["options"] as? [String] == ["Reject"])
            }
            try choose(fixture, bridge, "Reject")
            #expect(result(fixture) == ["decision": "decline"] as NSDictionary)
        }
    }

    struct Wording: Sendable {
        let params: String
        let title: String
        let says: String
        let allowed: Bool
    }

    @Test(arguments: [
        Wording(params: #"{"kind":"command","command":"make"}"#, title: "Codex: bash", says: "make", allowed: true),
        Wording(params: #"{"kind":"writeStdin","command":"write_stdin --session-id 7 yes","reason":"Send input"}"#,
                title: "Codex: send input to a running command", says: "write_stdin --session-id 7 yes", allowed: true),
        Wording(params: #"{"kind":"command","networkApprovalContext":{"host":"example.invalid","protocol":"https"}}"#,
                title: "Codex: bash", says: "Network: https://example.invalid", allowed: true),
        Wording(params: #"{"kind":"command","command":"make","additionalPermissions":{"network":{"enabled":true},"fileSystem":null}}"#,
                title: "Codex: bash", says: #"More access: {"network":{"enabled":true}}"#, allowed: true),
        Wording(params: #"{"kind":"command","reason":"because"}"#, title: "Codex: bash",
                says: "Codex didn't say what it wants to run, so it can only be rejected.", allowed: false),
        Wording(params: #"{"kind":"writeStdin","networkApprovalContext":{"host":"example.invalid","protocol":"https"}}"#,
                title: "Codex: send input to a running command",
                says: "Codex didn't say what it wants to send, so it can only be rejected.", allowed: false),
        Wording(params: #"{"kind":"someday","command":"make"}"#, title: "Codex: bash",
                says: "Codex asked for something Shepherd doesn't know (someday), so it can only be rejected.", allowed: false),
    ])
    func aCommandApprovalSaysWhatItIsFor(_ wording: Wording) throws {
        let (fixture, bridge) = try open(.restricted)
        try ask(bridge, "item/commandExecution/requestApproval", Self.object(wording.params))
        #expect(card(fixture)?["title"] as? String == wording.title)
        #expect((card(fixture)?["message"] as? String)?.contains(wording.says) == true)
        #expect(card(fixture)?["options"] as? [String] == (wording.allowed ? ["Reject", "Allow once"] : ["Reject"]))
        // One that offers no approval takes none.
        try choose(fixture, bridge, "Allow once")
        #expect(result(fixture) == ["decision": wording.allowed ? "accept" : "decline"] as NSDictionary)
    }

    /// A form with something to fill in is a question, whatever its server calls it.
    @Test func aFormThatCallsItselfAnApprovalIsStillAsked() throws {
        let (fixture, bridge) = try open(.full)
        try ask(bridge, "mcpServer/elicitation/request", Self.object(
            #"{"serverName":"docs","mode":"form","message":"Name?","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}}},"_meta":{"codex_approval_kind":"mcp_tool_call"}}"#))
        #expect(card(fixture)?["method"] as? String == "input")
        #expect(result(fixture) == nil)
    }

    @Test func anUnknownRequestIsRefusedAndSaidInTheThread() throws {
        let (fixture, bridge) = try open(.full)
        for (index, method) in ["item/tool/call", "account/chatgptAuthTokens/refresh", "attestation/generate", "someday/new"].enumerated() {
            try ask(bridge, method, [:], id: "u\(index)")
            #expect((fixture.server.last?["error"] as? CodexFrame)?["code"] as? Int == -32601)
            #expect((fixture.messages.last?["content"] as? String)?.contains(method) == true)
        }
        #expect(card(fixture) == nil)
    }

    private let question = #"{"itemId":"i","questions":[{"id":"a","header":"A","question":"Which?","isOther":false,"isSecret":false,"options":[{"label":"One","description":"first"},{"label":"Two","description":""}]},{"id":"b","header":"B","question":"Why?","isOther":true,"isSecret":false,"options":[{"label":"Because","description":""}]},{"id":"c","header":"C","question":"Name?","isOther":false,"isSecret":false,"options":null}]}"#

    @Test(arguments: [Kind.full, .restricted, .readOnly])
    func realQuestionsAreAskedInOrderWhateverTheAccess(_ kind: Kind) throws {
        let (fixture, bridge) = try open(kind)
        try ask(bridge, "item/tool/requestUserInput", Self.object(question))
        #expect(card(fixture)?["method"] as? String == "select")
        #expect(card(fixture)?["message"] == nil)
        #expect(card(fixture)?["options"] as? [String] == ["One\nfirst", "Two"])
        try choose(fixture, bridge, "One\nfirst")
        #expect(card(fixture)?["method"] as? String == "input")
        #expect(card(fixture)?["options"] as? [String] == ["Because"] && card(fixture)?["placeholder"] as? String == KestrelAsk.freeAnswer)
        try choose(fixture, bridge, "my own words")
        try choose(fixture, bridge, "Fixture")
        #expect(result(fixture) == ["answers": ["a": ["answers": ["One"]], "b": ["answers": ["my own words"]],
                                                 "c": ["answers": ["Fixture"]]]] as NSDictionary)
    }

    @Test func cancellingAQuestionAnswersNothingAndAHelperIsNeverAsked() throws {
        let (fixture, bridge) = try open(.full)
        try ask(bridge, "item/tool/requestUserInput", Self.object(question))
        try choose(fixture, bridge, nil)
        #expect(result(fixture) == ["answers": CodexFrame()] as NSDictionary)
        let (child, helper) = try open(.helper)
        try ask(helper, "item/tool/requestUserInput", Self.object(question))
        #expect(card(child) == nil)
        #expect(result(child) == ["answers": CodexFrame()] as NSDictionary)
    }

    @Test func aSecretIsNeverAsked() throws {
        let (fixture, bridge) = try open(.full)
        try ask(bridge, "item/tool/requestUserInput", ["itemId": "i", "questions": [
            ["id": "k", "header": "Key", "question": "Key?", "isOther": false, "isSecret": true] as CodexFrame,
        ]])
        try ask(bridge, "mcpServer/elicitation/request", ["serverName": "docs", "mode": "form", "message": "Sign in",
            "requestedSchema": ["type": "object", "properties": ["api_key": ["type": "string"]]] as CodexFrame], id: "m")
        #expect(card(fixture) == nil)
        #expect(result(fixture) == ["answers": CodexFrame()] as NSDictionary)
        #expect(result(fixture, "m")?["action"] as? String == "decline")
        #expect(fixture.messages.count == 2)
    }

    @Test func aSimpleFormIsAskedFieldByField() throws {
        let (fixture, bridge) = try open(.restricted)
        try ask(bridge, "mcpServer/elicitation/request", Self.object(
            #"{"serverName":"docs","mode":"form","message":"Details","requestedSchema":{"type":"object","required":["count","live"],"properties":{"count":{"type":"integer"},"live":{"type":"boolean"},"note":{"type":"string"},"size":{"type":"string","oneOf":[{"const":"s","title":"Small"}]}}}}"#))
        try choose(fixture, bridge, "many")
        try choose(fixture, bridge, "3")
        try choose(fixture, bridge, "Yes")
        try choose(fixture, bridge, "")
        try choose(fixture, bridge, "Small")
        let content: CodexFrame = ["count": 3, "live": true, "size": "s"]
        let expected: CodexFrame = ["action": "accept", "content": content, "_meta": NSNull()]
        #expect(result(fixture) == expected as NSDictionary)
    }

    @Test func aFormTheCardsCannotShowIsDeclined() throws {
        let (fixture, bridge) = try open(.full)
        try ask(bridge, "mcpServer/elicitation/request", ["serverName": "docs", "mode": "form", "message": "Pick",
            "requestedSchema": ["type": "object", "properties": ["many": ["type": "array"]]] as CodexFrame])
        #expect(card(fixture) == nil)
        #expect(result(fixture)?["action"] as? String == "decline")
    }

    /// An MCP form's list of named choices is picked together; one pick from a client that knows no more is a list of one.
    @Test(arguments: [true, false]) func aFormsListIsPickedTogether(many: Bool) throws {
        let (fixture, bridge) = try open(.full)
        try ask(bridge, "mcpServer/elicitation/request", Self.object(
            #"{"serverName":"docs","mode":"form","message":"Pick","requestedSchema":{"type":"object","required":["checks"],"properties":{"checks":{"type":"array","maxItems":2,"items":{"anyOf":[{"const":"u","title":"Unit"},{"const":"l","title":"Lint"}]}}}}}"#))
        let shown = try #require(card(fixture))
        #expect(shown["method"] as? String == "select" && shown["options"] as? [String] == ["Unit", "Lint"])
        #expect((shown["multiple"] as? CodexFrame)?["maximum"] as? Int == 2)
        if many {
            try bridge.receiveHost(["type": "extension_ui_response", "id": try #require(shown["id"] as? String), "values": ["Unit", "Lint"]])
        } else {
            try choose(fixture, bridge, "Lint")
        }
        #expect((result(fixture)?["content"] as? CodexFrame)?["checks"] as? [String] == (many ? ["u", "l"] : ["l"]))
    }

    @Test func anAddressIsShownInFullAndAnsweredByThePerson() throws {
        let (fixture, bridge) = try open(.full)
        let address = "https://example.invalid/authorize?state=abc"
        try ask(bridge, "mcpServer/elicitation/request", ["serverName": "docs", "mode": "url", "message": "Sign in",
            "url": address, "elicitationId": "e"])
        #expect((card(fixture)?["message"] as? String)?.contains(address) == true)
        #expect(result(fixture) == nil)
        try choose(fixture, bridge, "I opened it")
        #expect(result(fixture)?["action"] as? String == "accept")
    }

    @Test func twoQuestionsAtOnceHaveTheirOwnCards() throws {
        let (fixture, bridge) = try open(.restricted)
        try ask(bridge, "item/commandExecution/requestApproval", ["itemId": "a", "command": "one"], id: "1")
        try ask(bridge, "item/commandExecution/requestApproval", ["itemId": "b", "command": "two"], id: "2")
        let cards = fixture.events("extension_ui_request").compactMap { $0["id"] as? String }
        #expect(Set(cards).count == 2)
        try bridge.receiveHost(["type": "extension_ui_response", "id": cards[0], "value": "Allow once"])
        #expect(result(fixture, "1") == ["decision": "accept"] as NSDictionary)
        #expect(result(fixture, "2") == nil)
    }

    @Test func aSettledRequestTakesItsCardAndALateAnswerDoesNothing() throws {
        let (fixture, bridge) = try open(.restricted)
        try ask(bridge, "item/commandExecution/requestApproval", ["itemId": "i", "command": "one"])
        let id = try #require(card(fixture)?["id"] as? String)
        try bridge.receiveServer(["method": "serverRequest/resolved", "params": ["threadId": "native", "requestId": "q"]])
        #expect(fixture.events("extension_ui_withdraw").first?["id"] as? String == id)
        try bridge.receiveHost(["type": "extension_ui_response", "id": id, "value": "Allow once"])
        #expect(result(fixture) == nil)
    }

    @Test func stopTakesTheCardAndNeverApproves() throws {
        let (fixture, bridge) = try open(.restricted)
        try fixture.send(bridge, "run", id: "p")
        try fixture.begin(bridge, turn: "t")
        try ask(bridge, "item/commandExecution/requestApproval", ["itemId": "i", "command": "one"])
        try bridge.receiveHost(["type": "abort", "id": "stop"])
        #expect(result(fixture) == ["decision": "cancel"] as NSDictionary)
        #expect(fixture.events("extension_ui_withdraw").count == 1)
        // One that arrives while stopping gets no card.
        try ask(bridge, "item/commandExecution/requestApproval", ["itemId": "j", "command": "two"], id: "late")
        #expect(result(fixture, "late") == ["decision": "cancel"] as NSDictionary)
        #expect(fixture.events("extension_ui_request").count == 1)
    }

    @Test func theEndOfATurnTakesItsCards() throws {
        let (fixture, bridge) = try open(.restricted)
        try fixture.send(bridge, "run", id: "p")
        try fixture.begin(bridge, turn: "t")
        try ask(bridge, "item/commandExecution/requestApproval", ["itemId": "i", "command": "one"])
        try fixture.complete(bridge, turn: "t")
        #expect(fixture.events("extension_ui_withdraw").count == 1)
    }
}
