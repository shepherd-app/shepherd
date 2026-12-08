import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// What the host reads in an MCP tool's answer, with no model: a metric's number at a path or the
/// last one it says, a source's items named by a stable id, and the bridge's one line.
@Suite("Loop MCP results")
struct LoopMCPTests {
    static func text(_ text: String, isError: Bool = false) -> Data {
        try! JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": text]], "isError": isError])
    }

    static func structured(_ value: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": "see structured"]], "structuredContent": value])
    }

    @Test func aMetricIsTheNumberAtItsPathOrTheLastNumberSaid() throws {
        #expect(try LoopMCP.number(in: Self.structured(["data": ["total": 42]]), path: "data.total") == 42)
        #expect(try LoopMCP.number(in: Self.text(#"{"issues":[{"key":"A"},{"key":"B"},{"key":"C"}]}"#), path: "issues") == 3, "a list counts its items")
        #expect(try LoopMCP.number(in: Self.text(#"{"rows":[{"p95":"412 ms"}]}"#), path: "rows.0.p95") == 412)
        #expect(try LoopMCP.number(in: Self.text("17"), path: nil) == 17)
        #expect(try LoopMCP.number(in: Self.text("There are 1,204 open issues, 3 new today."), path: nil) == 3)
        #expect(try LoopMCP.number(in: Self.text("[1, 2]"), path: nil) == 2)
        #expect(throws: LoopMCP.Failure("The tool answered no number.")) { try LoopMCP.number(in: Self.text("all clear"), path: nil) }
        #expect(throws: LoopMCP.Failure("The tool's data.total is no number.")) {
            try LoopMCP.number(in: Self.structured(["data": ["total": "unknown"]]), path: "data.total")
        }
        #expect(throws: LoopMCP.Failure("The tool answered with an error: rate limited")) {
            try LoopMCP.number(in: Self.text("rate limited", isError: true), path: nil)
        }
    }

    @Test func itemsAreTheListAtTheirPathNamedByTheirId() throws {
        let messages = Self.text(#"{"ok":true,"messages":[{"ts":"1002.1","text":"Checkout crashes"},{"ts":1003,"text":"lunch?"},{"text":"no id"}]}"#)
        let items = try LoopMCP.items(in: messages, path: "messages", id: "ts")
        #expect(items.map(\.id) == ["1002.1", "1003"], "a number id reads as text; an item with none is skipped")
        #expect(items[0].text.contains("\"text\" : \"Checkout crashes\""))
        // Without a path: the result itself when it's a list, else its first list.
        #expect(try LoopMCP.items(in: Self.text(#"[{"id":"A-1"}]"#), path: nil, id: "id").map(\.id) == ["A-1"])
        let nested = Self.structured(["data": ["issues": [["issue": ["key": "ACME-7"]]]]])
        #expect(try LoopMCP.items(in: nested, path: "data.issues", id: "issue.key").map(\.id) == ["ACME-7"])
        #expect(throws: LoopMCP.Failure("The tool's result has no list at results.")) {
            try LoopMCP.items(in: messages, path: "results", id: "ts")
        }
        #expect(throws: LoopMCP.Failure("The tool's result has no list of items. Name where they are.")) {
            try LoopMCP.items(in: Self.text("3 messages"), path: nil, id: "id")
        }
    }

    @Test func anItemsTextIsBounded() throws {
        let long = String(repeating: "x", count: 10_000)
        let items = try LoopMCP.items(in: Self.text(#"[{"id":"1","body":"\#(long)"}]"#), path: nil, id: "id")
        #expect(items[0].text.utf8.count <= LoopMCP.itemBytes)
    }

    @Test func sincePlaceholdersAreFilledInTheArguments() throws {
        let call = LoopMCPCall(server: "chat", tool: "search", arguments: #"{"q":"in:#bugs","after":"{{since}}","oldest":{{sinceUnix}}}"#)
        let request = try #require(LoopMCP.Request(call, since: Date(timeIntervalSince1970: 1_800_000_000)))
        let object = try #require(JSONSerialization.jsonObject(with: request.arguments) as? [String: Any])
        #expect(object["after"] as? String == "2027-01-15T08:00:00Z")
        #expect(object["oldest"] as? Int == 1_800_000_000)
        #expect(object["q"] as? String == "in:#bugs")
        #expect(LoopMCP.Request(LoopMCPCall(server: "chat", tool: "search", arguments: "[1]"), since: Date()) == nil)
    }

    @Test func theBridgesLineIsTheResultOrAFailureAPersonCanActOn() throws {
        let ok = Data(#"{"ok":true,"result":{"content":[{"type":"text","text":"7"}]}}"#.utf8)
        #expect(try LoopMCP.number(in: try LoopMCP.answer(ok, status: 0), path: nil) == 7)
        let signIn = Data(#"{"ok":false,"code":"needs_sign_in","message":"tracker needs a sign-in: Settings ▸ MCP servers ▸ tracker ▸ Sign in."}"#.utf8)
        #expect(throws: LoopMCP.Failure("tracker needs a sign-in: Settings ▸ MCP servers ▸ tracker ▸ Sign in.", permanent: true)) {
            try LoopMCP.answer(signIn, status: 0)
        }
        let timeout = Data(#"{"ok":false,"code":"timeout","message":"chat didn't answer"}"#.utf8)
        #expect(throws: LoopMCP.Failure("chat didn't answer", permanent: false)) { try LoopMCP.answer(timeout, status: 0) }
        #expect(throws: LoopMCP.Failure("The MCP helper stopped (status 1).")) { try LoopMCP.answer(Data("boom".utf8), status: 1) }
    }

    /// A step thread's scope: the loop's servers and its write policy, for shepherd-loop-scope.ts.
    @Test func aStepsScopeNamesTheLoopsServersAndWritePolicy() {
        let spec = LoopSpec(goal: "g", mcpServers: ["team-chat"], writes: LoopWritePolicy(steps: [.build], tools: ["team-chat/post_*"]))
        #expect(LoopScopeExtension.scope(spec) == #"{"servers":["team-chat"],"writes":{"steps":["build"],"tools":["team-chat\/post_*"]}}"#)
        let launch = MCPLaunch(extensions: ["builtin:mcp"], environment: ["SHEPHERD_MCP_SECRET_X": "1"]).scopedToLoop(spec) { "/s/shepherd-loop-scope.ts" }
        #expect(launch.extensions == ["builtin:mcp", "/s/shepherd-loop-scope.ts"], "after pi's MCP")
        #expect(launch.environment[LoopScopeExtension.environmentKey] == LoopScopeExtension.scope(spec))
        #expect(launch.environment["SHEPHERD_MCP_SECRET_X"] == "1")
    }
}
