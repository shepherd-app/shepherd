import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// design_show's result names the kept copy its board card draws (ThreadBoardShown): read from
/// the live event and from history, carried on the thread's row and over the wire, and never
/// taken from another tool or a failed call.
@Suite("Board card receipt")
struct DesignBoardCardTests {
    static let copy = UUID(uuidString: "0D3B2C1A-0000-4000-8000-000000000001")!

    private func history(_ name: String, details: [String: Any], isError: Bool = false) throws -> RPCMessage {
        let payload: [String: Any] = ["role": "toolResult", "toolName": name, "toolCallId": "call", "isError": isError,
                                      "content": [["type": "text", "text": "Showed it."]], "details": details]
        return try JSONDecoder().decode(RPCMessage.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    @Test func historyAndTheLiveEventBothNameTheCopy() throws {
        let row = RPCThreadState.project(entryID: "t:call", message: try history("design_show", details: ["board": Self.copy.uuidString]))
        #expect(row.designBoard == Self.copy)

        let event = Data(#"{"type":"tool_execution_end","toolCallId":"call","toolName":"design_show","isError":false,"result":{"content":[],"details":{"board":"0D3B2C1A-0000-4000-8000-000000000001"}}}"#.utf8)
        guard case .toolExecutionEnd(_, _, let result, _, _) = try JSONDecoder().decode(RPCEvent.self, from: event) else {
            Issue.record("not a tool end"); return
        }
        #expect(result?.designBoard == Self.copy)
    }

    @Test func nativeMCPReceiptIsConsumedOnlyForASuccessfulShow() throws {
        let receipt = NativeThreadMessage.boardReceipt(Self.copy, text: "Showed it.")
        for (name, failed) in [("design_show", false), ("design_show", true), ("board_render", false), ("design_get", false)] {
            let frame: [String: Any] = ["type": "tool_execution_end", "toolCallId": "call", "toolName": name,
                                        "result": ["content": [["type": "text", "text": receipt]]], "isError": failed]
            let data = try JSONSerialization.data(withJSONObject: frame)
            guard case .toolExecutionEnd(_, _, let result, _, _) = try JSONDecoder().decode(RPCEvent.self, from: data) else {
                Issue.record("missing end"); return
            }
            let shown = name == "design_show" && !failed
            #expect(result?.designBoard == (shown ? Self.copy : nil))
            #expect(result?.content == [.text(shown ? "Showed it." : receipt)])
        }
    }

    @Test func nestedHistoryKeepsOnlySuccessfulShowCards() throws {
        let entries = [("design_show", "ok"), ("board_render", "ok"), ("design_show", "error")]
        let calls = entries.enumerated().map { ["id": String($0.offset), "name": $0.element.0, "status": $0.element.1] }
        let details = calls.map { ["id": $0["id"]!, "board": Self.copy.uuidString, "output": "Done"] }
        let frame: [String: Any] = ["role": "toolResult", "toolCallId": "parent", "toolName": "codemode",
                                    "nestedCalls": ["calls": calls, "complete": true], "details": ["calls": details]]
        let message = try JSONDecoder().decode(RPCMessage.self, from: JSONSerialization.data(withJSONObject: frame))
        let rows = RPCThreadState.nestedRows(message, parentEntryID: "parent")
        #expect(rows.map(\.designBoard) == [Self.copy, nil, nil])
    }

    @Test func inspectionImagesStayOutOfTheTranscriptEvenInAMixedScript() {
        let image = RPCContentBlock.image(mimeType: "image/png", data: "AQ==")
        for name in ["board_render", "board_interact"] {
            let raw = RPCMessage(role: "toolResult", content: [.text("OK"), image], toolName: name)
            let row = RPCThreadState.project(entryID: "t", message: raw)
            #expect(row.blocks.map(\.text) == ["OK"])
        }
        let mixed = RPCMessage(role: "toolResult", content: [image, image], toolName: "codemode",
                               details: .object(["inspectionImages": .array([.number(0)])]))
        #expect(RPCThreadState.project(entryID: "t", message: mixed).blocks.count == 1)
    }

    @Test func anotherToolAFailedCallOrABadIDDrawNoCard() throws {
        for message in [try history("design_get", details: ["board": Self.copy.uuidString]),
                        try history("design_show", details: ["board": Self.copy.uuidString], isError: true),
                        try history("design_show", details: ["board": "../escape"]),
                        try history("design_show", details: [:])] {
            #expect(RPCThreadState.project(entryID: "t", message: message).designBoard == nil)
        }
    }

    @Test func theRowCarriesItOverTheWireAndOlderRowsReadWithout() throws {
        let row = NativeThreadMessage(entryID: "tool", role: "toolResult", blocks: [], toolName: "design_show")
        var shown = row
        shown.designBoard = Self.copy
        #expect(try JSONDecoder().decode(NativeThreadMessage.self, from: JSONEncoder().encode(shown)) == shown)
        #expect(try JSONDecoder().decode(NativeThreadMessage.self, from: JSONEncoder().encode(row)).designBoard == nil)
        let bad = Data(#"{"entryID":"tool","role":"toolResult","blocks":[],"truncated":false,"designBoard":7}"#.utf8)
        #expect(try JSONDecoder().decode(NativeThreadMessage.self, from: bad).designBoard == nil)
    }
}
